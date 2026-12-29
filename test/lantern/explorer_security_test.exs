defmodule Lantern.ExplorerSecurityTest do
  use ExUnit.Case, async: false
  import Phoenix.LiveViewTest
  alias Lantern.Explorer
  @moduletag :integration
  @table "lantern_security_test"

  setup do
    source = Lantern.TestDB.url()
    exec = fn sql -> Lantern.Connection.run(source, &Postgrex.query!(&1, sql, [])) end
    exec.("CREATE TABLE #{@table} (name text PRIMARY KEY)")
    exec.("INSERT INTO #{@table} VALUES ('Ada'), ('Grace')")

    exec.(
      "CREATE FUNCTION lantern_test_write() RETURNS void LANGUAGE sql VOLATILE AS 'DELETE FROM #{@table}'"
    )

    on_exit(fn ->
      exec.("DROP FUNCTION lantern_test_write()")
      exec.("DROP TABLE IF EXISTS #{@table}, lantern_test_copy")
    end)

    %{source: source}
  end

  defp mount_grid(opts) do
    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, flash: %{}},
      endpoint: Lantern.TestEndpoint
    }

    {:ok, socket} = update_grid(socket, opts)
    event(socket, "select_table", %{"table" => @table})
  end

  defp update_grid(socket, opts) do
    Explorer.update(
      Map.merge(
        %{source: Lantern.TestDB.url(), id: "grid", allow_sql_workspace: true},
        Map.new(opts)
      ),
      socket
    )
  end

  defp event(socket, name, params \\ %{}) do
    {:noreply, socket} = Explorer.handle_event(name, params, socket)
    socket
  end

  for sql <- [
        "EXPLAIN ANALYZE DELETE FROM #{@table}",
        "WITH d AS (DELETE FROM #{@table} RETURNING *) SELECT * FROM d",
        "SELECT * INTO lantern_test_copy FROM #{@table}",
        "SELECT lantern_test_write()"
      ] do
    test "Postgres refuses #{sql} while locked", %{source: source} do
      socket = mount_grid(lockable: true)
      result = event(socket, "run_sql", %{"sql" => unquote(sql)})
      assert result.assigns.sql_error =~ "read-only transaction"
      assert {:ok, %{count: 2}} = Lantern.query(source, @table)
    end
  end

  test "read-only allows a CTE, rejects a second statement and blocks unsafe functions", %{
    source: source
  } do
    assert {:ok, %{rows: [["on"]]}} =
             Lantern.run_query(
               source,
               "WITH x AS (SELECT current_setting('transaction_read_only')) SELECT * FROM x",
               read_only: true
             )

    assert {:error, _} =
             Lantern.run_query(source, "SELECT 1; DELETE FROM #{@table}", read_only: true)

    assert {:ok, %{count: 2}} = Lantern.query(source, @table)

    for name <-
          ~w(dblink_connect postgres_fdw pg_terminate_backend pg_cancel_backend set_config setval lo_unlink) do
      assert {:error, msg} =
               Lantern.run_query(source, ~s|SELECT pg_catalog."#{name}"()|, read_only: true)

      assert msg =~ "blocked"
    end
  end

  test "defaults cap streamed results and reject invalid limits", %{source: source} do
    assert {:ok, %{rows: rows, truncated: true}} =
             Lantern.run_query(source, "SELECT generate_series(1, 501)")

    assert rows == Enum.map(1..500, &[&1])
    assert {:error, _} = Lantern.run_query(source, "SELECT 1", statement_timeout: 0)
    assert {:error, _} = Lantern.query(source, @table, max_rows: 0)
    assert {:error, _} = Lantern.query(source, @table, max_bytes: -1)
    assert {:error, msg} = Lantern.run_query(source, "SELECT $1::integer")
    refute msg =~ "Postgrex.Query"
  end

  test "table filter runs read-only", %{source: source} do
    assert {:error, msg} =
             Lantern.query(source, @table, where_clause: "lantern_test_write() IS NULL")

    assert msg =~ "read-only"
  end

  test "row caps on both paths and explorer", %{source: source} do
    assert {:ok, %{rows: [[1]], truncated: true}} =
             Lantern.run_query(source, "SELECT generate_series(1,1000)", max_rows: 1)

    assert {:ok, %{rows: [[_]], count: 2}} = Lantern.query(source, @table, max_rows: 1)
    socket = mount_grid(max_rows: 1)
    assert length(socket.assigns.rows) == 1

    assert [[1]] =
             event(socket, "run_sql", %{"sql" => "SELECT generate_series(1,3)"}).assigns.sql_rows
  end

  test "byte budget rolls back oversized results", %{source: source} do
    assert {:error, _} =
             Lantern.run_query(source, "DELETE FROM #{@table} RETURNING repeat('a',500)",
               max_bytes: 100
             )

    assert {:error, _} = Lantern.query(source, @table, max_bytes: 1)
    assert {:ok, %{count: 2}} = Lantern.query(source, @table)
  end

  test "server timeout on both paths", %{source: source} do
    assert {:error, msg} =
             Lantern.run_query(source, "SELECT pg_sleep(0.2)", statement_timeout: 30)

    assert msg =~ "statement timeout"

    assert {:error, msg} =
             Lantern.query(source, @table,
               where_clause: "pg_sleep(0.2) IS NULL",
               statement_timeout: 30
             )

    assert msg =~ "statement timeout"
  end

  test "malformed unlock stays locked" do
    assert event(mount_grid(lockable: true), "unlock", %{"confirm" => %{}}).assigns.locked
  end

  test "unlock veto and lock callback" do
    socket = mount_grid(lockable: true, authorize_unlock: fn "main" -> {:error, "denied"} end)
    assert event(socket, "unlock", %{"confirm" => "main"}).assigns.locked

    socket =
      mount_grid(
        lockable: true,
        authorize_unlock: fn "" -> :ok end,
        on_lock: fn -> send(self(), :locked) end
      )

    refute event(socket, "unlock").assigns.locked
    socket |> event("unlock") |> event("lock")
    assert_received :locked
  end

  test "authorization vetoes row, schema and writable SQL before execution", %{source: source} do
    socket =
      mount_grid(
        authorize_change: fn action ->
          send(self(), action)
          {:error, "denied"}
        end
      )

    assert event(socket, "save_insert", %{"name" => "Jim"}).assigns.error == "denied"
    assert_received :insert
    assert event(socket, "drop_table", %{"confirm" => @table}).assigns.error == "denied"
    assert_received :drop_table

    assert event(socket, "run_sql", %{"sql" => "SELECT lantern_test_write()"}).assigns.sql_error ==
             "denied"

    assert_received :sql
    assert {:ok, %{count: 2}} = Lantern.query(source, @table)
  end

  test "workspace audits reads and every writable statement" do
    for read_only <- [true, false] do
      socket =
        mount_grid(
          read_only: read_only,
          on_query: &send(self(), {:query, &1}),
          on_change: &send(self(), {:change, &1})
        )

      event(socket, "run_sql", %{"sql" => "SELECT 1"})
      assert_received {:query, %{sql: "SELECT 1", read_only: ^read_only, row_count: 1}}

      if read_only do
        refute_received {:change, _}
      else
        assert_received {:change, %{action: :sql, details: %{sql: "SELECT 1"}}}
      end
    end
  end

  test "a committed rename is recorded even if type change fails" do
    socket = mount_grid(on_change: &send(self(), &1))

    assert event(socket, "update_column", %{
             "from" => "name",
             "name" => "title",
             "type" => "integer"
           }).assigns.error

    assert_received %{action: :rename_column, details: %{from: "name", to: "title"}}
  end

  test "lock and host read_only clear staged state" do
    socket = mount_grid(lockable: true, locked: false)

    socket =
      Phoenix.Component.assign(socket,
        pending_changes: [%{}],
        sql_pending: "DELETE",
        editing: 0,
        dialog: :drop
      )

    {:ok, blocked} = update_grid(socket, read_only: true)

    for result <- [event(socket, "lock"), blocked] do
      assert %{pending_changes: [], sql_pending: nil, editing: nil, dialog: nil} = result.assigns
    end
  end

  test "missing confirmation cannot drop table", %{source: source} do
    assert event(mount_grid([]), "drop_table").assigns.drop_error
    assert {:ok, %{count: 2}} = Lantern.query(source, @table)
  end

  test "storage scoped by user and branch", %{source: source} do
    html = render_component(Explorer, source: source, id: "grid", storage_key: "user:branch")
    assert html =~ ~s(data-storage-key="user:branch")
    socket = mount_grid(storage_key: "user:branch") |> event("run_sql", %{"sql" => "SELECT 1"})
    {:ok, next} = update_grid(socket, storage_key: "other:branch")

    stale =
      event(next, "restore_sql_state", %{
        "storage_key" => "user:branch",
        "saved_queries" => [],
        "sql_history" => ["SELECT 1"]
      })

    assert stale.assigns.sql_history == []
  end

  test "guarded confirmation checks current authority and records committed SQL", %{
    source: source
  } do
    sql = "DELETE FROM #{@table}"
    socket = mount_grid(sql_mode: :guarded) |> event("run_sql", %{"sql" => sql})
    assert socket.assigns.sql_pending == sql

    {:ok, denied} =
      update_grid(socket,
        sql_mode: :guarded,
        authorize_change: fn :sql -> {:error, "revoked"} end
      )

    assert event(denied, "confirm_sql").assigns.sql_error == "revoked"
    assert {:ok, %{count: 2}} = Lantern.query(source, @table)
    {:ok, allowed} = update_grid(socket, sql_mode: :guarded, on_change: &send(self(), &1))
    refute event(allowed, "confirm_sql").assigns.sql_error
    assert_received %{action: :sql, details: %{sql: ^sql}}
    assert {:ok, %{count: 0}} = Lantern.query(source, @table)
  end

  test "a veto on the last staged action blocks the whole batch", %{source: source} do
    socket =
      mount_grid(
        authorize_change: fn
          :update ->
            send(self(), :first)
            :ok

          :delete ->
            {:error, "revoked"}
        end
      )

    socket =
      Phoenix.Component.assign(socket,
        pending_changes: [
          %{action: :update, key: %{"name" => "Ada"}, changes: %{"name" => "Alan"}},
          %{action: :delete, keys: [%{"name" => "Grace"}]}
        ]
      )

    assert event(socket, "apply_pending").assigns.error == "revoked"
    assert_received :first
    assert {:ok, %{rows: [["Ada"], ["Grace"]]}} = Lantern.query(source, @table, sort_by: "name")
  end

  test "a refused statement renders a separate alert outside the LiveCode editor" do
    socket =
      mount_grid(read_only: true)
      |> event("set_view", %{"view" => "sql"})
      |> event("run_sql", %{"sql" => "DELETE FROM #{@table}"})

    html =
      socket.assigns
      |> Map.put(:myself, %Phoenix.LiveComponent.CID{cid: 1})
      |> Map.put(:__changed__, nil)
      |> Explorer.render()
      |> Phoenix.HTML.Safe.to_iodata()
      |> IO.iodata_to_binary()

    assert html =~ ~r|</div>\s*<div class="lt-error" role="alert">[^<]*read-only transaction|

    assert event(socket, "run_sql", %{"action" => "analyze", "sql" => %{}}).assigns.sql_error ==
             "Expected a SQL statement."
  end

  test "Analyze honors SQL-only read protection and reports the failed attempt" do
    socket = mount_grid(sql_mode: :read_only, on_query: &send(self(), &1))
    result = event(socket, "run_sql", %{"action" => "analyze", "sql" => "DELETE FROM #{@table}"})
    assert result.assigns.sql_error =~ "read-only transaction"

    assert_received %{
      read_only: true,
      row_count: nil,
      sql: "EXPLAIN ANALYZE DELETE FROM " <> @table
    }
  end

  test "alter_column records type before a later NOT NULL fails", %{source: source} do
    Lantern.Connection.run(source, fn conn ->
      Postgrex.query!(conn, "ALTER TABLE #{@table} ADD COLUMN n integer", [])
    end)

    socket =
      mount_grid(
        on_change: &send(self(), &1),
        authorize_change: fn :alter_column ->
          send(self(), :check)
          :ok
        end
      )

    assert event(socket, "alter_column", %{"column" => "n", "type" => "bigint"}).assigns.error
    assert_received :check
    assert_received %{action: :alter_column, details: %{column: "n", type: "bigint"}}
    assert_received :check
    refute_received %{action: :alter_column}
  end
end
