defmodule Lantern.ExplorerRowEditorTest do
  @moduledoc """
  A field nobody touched must never be staged or inserted.

  These tests render the form, work out what a browser would submit for each
  control as rendered (`submitted/2`), and hand exactly that to the event.
  """
  use ExUnit.Case, async: false

  alias Lantern.Explorer

  @moduletag :integration

  @parent "lantern_re_parent"
  @table "lantern_re_child"
  @enum "lantern_re_role"
  @slots "lantern_re_slot"

  # One column per widget. `parent_id` and `owner_id` point at parents that the
  # capped lookup list (100 options) does not reach.
  @columns ~w(parent_id owner_id role active flag meta born seen_at notes tags ratio blob slot)

  setup_all do
    with_conn(fn conn ->
      drop(conn)
      Postgrex.query!(conn, "CREATE TYPE #{@enum} AS ENUM ('admin', 'member')", [])
      Postgrex.query!(conn, "CREATE TABLE #{@parent} (id int PRIMARY KEY, name text)", [])

      Postgrex.query!(
        conn,
        "INSERT INTO #{@parent} SELECT i, 'p' || lpad(i::text, 3, '0') FROM generate_series(1, 150) i",
        []
      )

      Postgrex.query!(conn, "CREATE TABLE #{@slots} (at timestamptz PRIMARY KEY)", [])
      Postgrex.query!(conn, "INSERT INTO #{@slots} VALUES ('2024-02-03 04:05:06.123456+00')", [])

      Postgrex.query!(
        conn,
        """
        CREATE TABLE #{@table} (
          id serial PRIMARY KEY,
          parent_id int REFERENCES #{@parent}(id),
          owner_id int NOT NULL REFERENCES #{@parent}(id),
          role #{@enum} NOT NULL DEFAULT 'member',
          active boolean,
          flag boolean NOT NULL DEFAULT false,
          meta jsonb,
          born date,
          seen_at timestamptz,
          notes text,
          tags text[],
          ratio numeric,
          blob bytea,
          slot timestamptz REFERENCES #{@slots}(at),
          title text
        )
        """,
        []
      )
    end)

    on_exit(fn -> with_conn(&drop/1) end)
  end

  setup do
    with_conn(fn conn ->
      Postgrex.query!(conn, "TRUNCATE #{@table} RESTART IDENTITY", [])

      Postgrex.query!(
        conn,
        """
        INSERT INTO #{@table}
          (parent_id, owner_id, role, active, flag, meta, born, seen_at, notes, tags, ratio, blob, slot, title)
        VALUES (150, 149, 'member', false, false, '{"b": 1,  "a": [1, 2]}', '2024-02-03',
                '2024-02-03 04:05:06.123456+00', E'line one\\r\\nline two', '{"a b","c,d"}', 'NaN', '\\x0102',
                '2024-02-03 04:05:06.123456+00', 'old')
        """,
        []
      )
    end)

    {:ok, socket} =
      Explorer.update(%{source: Lantern.TestDB.url(), id: "lt"}, %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, flash: %{}},
        endpoint: Lantern.TestEndpoint
      })

    {:ok, socket: event(socket, "select_table", %{"table" => @table})}
  end

  for col <- @columns do
    test "an untouched #{col} is not staged when another field changes", %{socket: socket} do
      socket = stage_title(socket, "new")

      assert [%{action: :update, changes: changes}] = socket.assigns.pending_changes
      assert changes["title"] == "new"
      refute Map.has_key?(changes, unquote(col))
    end
  end

  test "a foreign-key select offers the current value beyond the capped list", %{socket: socket} do
    html = socket |> event("edit_row", %{"index" => "0"}) |> render()

    assert submitted(html, "parent_id") == "150"
    assert submitted(html, "owner_id") == "149"
  end

  test "a value staged earlier survives the next stage", %{socket: socket} do
    socket = event(socket, "edit_row", %{"index" => "0"})

    staged = %{"active" => "true", "role" => "admin", "blob" => "\\x0304"}
    params = socket |> render() |> form_params() |> Map.merge(staged)

    socket = socket |> event("save_row", params) |> stage_title("new")

    assert [%{changes: changes}] = socket.assigns.pending_changes
    assert changes == Map.put(staged, "title", "new")
  end

  test "setting a staged field back to its stored value unstages it", %{socket: socket} do
    stage = fn socket, fields ->
      socket = event(socket, "edit_row", %{"index" => "0"})
      event(socket, "save_row", socket |> render() |> form_params() |> Map.merge(fields))
    end

    socket = stage.(socket, %{"active" => "true", "title" => "new"})
    socket = stage.(socket, %{"active" => "false"})
    assert [%{changes: changes}] = socket.assigns.pending_changes
    assert changes == %{"title" => "new"}

    assert stage.(socket, %{"title" => "old"}).assigns.pending_changes == []
  end

  test "an untouched insert form leaves every column to its default", %{socket: socket} do
    html = socket |> event("new_row") |> render()

    for col <- @columns do
      assert submitted(html, col) == "", "#{col} would be inserted without being chosen"
    end
  end

  test "contains filters an enum column" do
    assert {:ok, %{rows: [_row]}} =
             Lantern.query(Lantern.TestDB.url(), @table,
               filters: [%{column: "role", op: "contains", value: "emb"}]
             )
  end

  test "row panel values carry no markup whitespace", %{socket: socket} do
    html = socket |> event("open_row", %{"index" => "0"}) |> render(read_only: true)

    assert html =~ ~s(<span class="lt-row-val">old</span>)
  end

  # --- helpers ---------------------------------------------------------------

  # Opens row 0, submits the form as rendered with only `title` changed.
  defp stage_title(socket, title) do
    socket = event(socket, "edit_row", %{"index" => "0"})
    params = socket |> render() |> form_params() |> Map.put("title", title)
    event(socket, "save_row", params)
  end

  defp form_params(html) do
    Map.new(["title" | @columns], &{&1, submitted(html, &1)}) |> Map.put("_index", "0")
  end

  # What a browser submits for the control named `name`, untouched.
  defp submitted(html, name) do
    name = Regex.escape(name)

    cond do
      m = Regex.run(~r/<select\b[^>]*\bname="#{name}"[^>]*>(.*?)<\/select>/s, html) ->
        options = Regex.scan(~r/<option\b[^>]*>/, Enum.at(m, 1)) |> Enum.map(&hd/1)
        # No selected option: the browser takes the first one.
        attr(Enum.find(options, &(&1 =~ ~r/\sselected\b/)) || hd(options), "value")

      m = Regex.run(~r/<textarea\b[^>]*\bname="#{name}"[^>]*>(.*?)<\/textarea>/s, html) ->
        m
        |> Enum.at(1)
        |> String.replace_prefix("\n", "")
        |> unescape()
        |> String.replace("\r\n", "\n")

      m = Regex.run(~r/<input\b[^>]*\bname="#{name}"[^>]*>/, html) ->
        value = attr(hd(m), "value")

        case attr(hd(m), "type") do
          # Text inputs drop line breaks; number inputs blank what is not a number.
          "text" -> String.replace(value, ["\r", "\n"], "")
          "number" -> if match?({_, ""}, Float.parse(value)), do: value, else: ""
          _ -> value
        end
    end
  end

  defp attr(tag, name) do
    case Regex.run(~r/\s#{name}="([^"]*)"/, tag) do
      [_, value] -> unescape(value)
      nil -> ""
    end
  end

  defp unescape(text) do
    Enum.reduce(
      [{"&quot;", "\""}, {"&#39;", "'"}, {"&lt;", "<"}, {"&gt;", ">"}, {"&amp;", "&"}],
      text,
      fn {from, to}, acc -> String.replace(acc, from, to) end
    )
  end

  defp render(socket, extra \\ []) do
    socket.assigns
    |> Map.merge(Map.new(extra))
    |> Map.put(:myself, %Phoenix.LiveComponent.CID{cid: 1})
    |> Map.put(:__changed__, nil)
    |> Explorer.render()
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  defp event(socket, name, params \\ %{}) do
    {:noreply, socket} = Explorer.handle_event(name, params, socket)
    socket
  end

  defp drop(conn) do
    Postgrex.query!(conn, "DROP TABLE IF EXISTS #{@table}", [])
    Postgrex.query!(conn, "DROP TABLE IF EXISTS #{@parent}", [])
    Postgrex.query!(conn, "DROP TABLE IF EXISTS #{@slots}", [])
    Postgrex.query!(conn, "DROP TYPE IF EXISTS #{@enum}", [])
  end

  defp with_conn(fun) do
    {:ok, source} = Lantern.Source.from(Lantern.TestDB.url())
    {:ok, conn} = Postgrex.start_link(Lantern.Source.to_postgrex_opts(source))

    try do
      fun.(conn)
    after
      GenServer.stop(conn)
    end
  end
end
