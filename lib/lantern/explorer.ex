defmodule Lantern.Explorer do
  @moduledoc """
  An embeddable Postgres table browser & editor `LiveComponent`.

  Drop it into any LiveView and hand it a connection source — Lantern manages
  the rest (table picker, grid, filtering, sorting, pagination, inline editing,
  row insertion, and bulk delete).

      <.live_component
        module={Lantern.Explorer}
        id="lantern"
        source={"postgres://user:pass@host:5432/db"}
      />

  `:source` is anything `Lantern.Source.from/1` accepts. The component
  owns all of its state and runs each query synchronously over a short-lived
  connection, so the host LiveView has nothing to supervise.

  ## Options

  Pass these attributes when mounting:

    * `:source` — required. See `Lantern.Source`.
    * `:title` — heading text. Default `"Data"`.
    * `:class` — extra class/classes for the root `.lantern` element.
    * `:theme` — `:system`/`"system"` (default), `:light`/`"light"`, or
      `:dark`/`"dark"`; rendered as `data-theme` for CSS targeting.
    * `:style` — inline root style, useful for setting `--lt-*` CSS variables.
    * `:allow_raw_filter` — when `true`, exposes a raw SQL filter input that
      is appended after `WHERE`. Default `false`. **Enable only for trusted
      operators**: a user-supplied fragment can call functions and read other
      tables under the connection role's
      privileges. Lantern explicitly never sees the filter as
      parameterizable input — it's a literal SQL fragment.
    * `:allow_sql_workspace` — when `true`, exposes a SQL workspace. Default `false`.
    * `:sql_mode` — `:trusted` (default), `:guarded`, `:read_only` or `:off`.
    * `:read_only` — when `true`, the explorer is browse-only: inline editing,
      row insertion, bulk delete, and all DDL are hidden in the UI and refused
      server-side, and SQL runs in a PostgreSQL read-only transaction.
      Default `false`. Useful for public or untrusted-viewer deployments.
    * `:lockable` — when `true` (and `:read_only` is `false`), editing starts
      locked behind a toolbar lock button (`Read only` / `Editing ...`). While
      locked, all write controls are hidden, all write events are refused
      server-side, and SQL runs in a PostgreSQL read-only transaction. Default `false`.
    * `:locked` — initial lock state when `:lockable` is `true`. Default `true`.
    * `:can_unlock` — when `false`, the lock button cannot be unlocked (e.g. for
      non-managers) and server-side unlock is refused. Default `true`.
    * `:target_label` — optional name of the active database/branch (e.g.
      `"staging"` or `"main"`), shown on the lock button, pending-changes bar,
      and confirmation dialogs.
    * `:confirm_unlock_text` — optional string (e.g. `"main"`). When set, the
      unlock dialog warns that changes reach production immediately and requires
      typing this exact text before unlocking.
    * `:notice` — optional subtle footer text (e.g. for masked branches).
    * `:authorize_unlock` and `:authorize_change` — callbacks taking trimmed confirmation
      text or an action atom respectively. Return `:ok` or `{:error, message}`.
    * `:on_lock` — zero-arity notification when the user locks editing.
    * `:on_query` — receives `%{sql: sql, read_only: boolean, row_count: count}`
      for workspace SQL attempts after authorization. Count is nil on error.
    * `:storage_key` — user and branch scope for browser SQL state. Defaults to component id.
    * `:max_rows`, `:max_bytes`, `:statement_timeout` — see `Lantern.run_query/3`.
    * `:on_change` — optional 1-arity callback invoked after every committed
      data or schema change with `%{action: atom, schema: String.t(), table: String.t() | nil, details: map}`.

  ## Styling

  Dependency-free: a plain `Phoenix.LiveComponent` with inlined Heroicons (MIT)
  and semantic `lt-*` class names — no Fluxon or icon library required. All
  markup lives under a `.lantern` root and every class is a single-class
  selector, so integrators override freely.

  Import the bundled `lantern.css` for good-looking defaults out of the box; it
  is driven entirely by `--lt-*` CSS variables, so re-theming means overriding a
  handful of variables (no Tailwind needed). Column resizing, the "set NULL"
  button, and live JSON validation need the `LanternGrid` JS hook registered in
  your LiveSocket — see the README for setup.

  Editing notes: rows are edited/deleted by primary key, so a table without one
  is insert-only — you can still add rows, but existing rows can't be edited or
  deleted. An empty input is written as SQL `NULL`.
  """
  use Phoenix.LiveComponent

  alias Lantern.Coercion
  alias LanternUI.Components.DatePicker
  import LiveCode.Editor, only: [editor: 1]

  @page_size 50

  # Every event that stages or commits a change. When `:read_only` is set these
  # are refused server-side, so hiding the buttons isn't the only safeguard.
  @write_events ~w(
    save_row save_insert delete_selected apply_pending discard_pending remove_pending
    new_row edit_row
    open_create_table create_table sync_new_table add_column_row remove_column_row
    open_columns add_column alter_column rename_column update_column drop_column drop_constraint
    create_index drop_index open_rename_table start_rename_table cancel_rename_table rename_table
    open_drop_table drop_table
  )

  @impl true
  def update(assigns, socket) do
    storage_key = Map.get(assigns, :storage_key) || Map.get(assigns, :id, "lantern")

    reset? =
      socket.assigns[:loaded] != true or socket.assigns.source != assigns.source or
        socket.assigns.storage_key != storage_key

    limits = assigns |> Map.take([:max_rows, :max_bytes, :statement_timeout]) |> Map.to_list()

    page_size =
      case limits[:max_rows] do
        n when is_integer(n) and n > 0 -> min(n, @page_size)
        _ -> @page_size
      end

    was_lockable = socket.assigns[:lockable] == true
    was_blocked = reset? or write_blocked?(socket.assigns)

    lockable = Map.get(assigns, :lockable, false) == true
    read_only = Map.get(assigns, :read_only, false) == true
    can_unlock = Map.get(assigns, :can_unlock, true) == true

    socket =
      socket
      |> assign(:source, assigns.source)
      |> assign(:storage_key, storage_key)
      |> assign(:limits, limits)
      |> assign(:page_size, page_size)
      |> assign(:authorize_unlock, assigns[:authorize_unlock])
      |> assign(:authorize_change, assigns[:authorize_change])
      |> assign(:on_lock, assigns[:on_lock])
      |> assign(:on_query, assigns[:on_query])
      |> assign(:allow_raw_filter, Map.get(assigns, :allow_raw_filter, false))
      |> assign(:allow_sql_workspace, Map.get(assigns, :allow_sql_workspace, false))
      |> assign(:read_only, read_only)
      |> assign(:lockable, lockable)
      |> assign(:can_unlock, can_unlock)
      |> assign(:target_label, Map.get(assigns, :target_label, nil))
      |> assign(:confirm_unlock_text, Map.get(assigns, :confirm_unlock_text, nil))
      |> assign(:notice, Map.get(assigns, :notice, nil))
      |> assign(:on_change, Map.get(assigns, :on_change, nil))
      |> assign(:sql_mode, normalize_sql_mode(Map.get(assigns, :sql_mode, :trusted)))
      |> assign(:title, Map.get(assigns, :title, "Data"))
      |> assign(:dom_id, Map.get(assigns, :id, "lantern"))
      |> assign(:class, Map.get(assigns, :class, nil))
      |> assign(:theme, normalize_theme(Map.get(assigns, :theme, :system)))
      |> assign(:style, Map.get(assigns, :style, nil))

    locked =
      lockable and
        (not can_unlock or read_only or
           Map.get(assigns, :locked, reset? or not was_lockable or socket.assigns.locked) != false)

    socket = assign(socket, :locked, locked)

    cond do
      reset? -> {:ok, init_state(socket)}
      not was_blocked and write_blocked?(socket.assigns) -> {:ok, clear_edits(socket)}
      true -> {:ok, socket}
    end
  end

  defp clear_edits(socket) do
    view =
      if socket.assigns.active_view == :new_table, do: :data, else: socket.assigns.active_view

    assign(socket,
      pending_changes: [],
      sql_pending: nil,
      show_pending_sql: false,
      editing: nil,
      inserting: false,
      renaming_table: false,
      dialog: nil,
      active_view: view,
      new_table_name: "",
      new_columns: [empty_column(:first)]
    )
  end

  defp init_state(socket) do
    {schemas, schema_error} =
      case Lantern.list_schemas(socket.assigns.source) do
        {:ok, []} -> {["public"], nil}
        {:ok, schemas} -> {schemas, nil}
        {:error, reason} -> {[], reason}
      end

    selected_schema = if "public" in schemas, do: "public", else: List.first(schemas)

    {tables, table_stats, views, enums, table_error} =
      if selected_schema do
        case load_table_list(socket.assigns.source, selected_schema) do
          {:ok, tables, table_stats, views, enums} -> {tables, table_stats, views, enums, nil}
          {:error, reason} -> {[], %{}, [], [], reason}
        end
      else
        {[], %{}, [], [], nil}
      end

    error = schema_error || table_error

    # Default to the first table so the grid is populated on load.
    selected = List.first(tables)

    socket =
      socket
      |> assign(:loaded, true)
      |> assign(:schemas, schemas)
      |> assign(:selected_schema, selected_schema)
      |> assign(:tables, tables)
      |> assign(:table_stats, table_stats)
      |> assign(:views, views)
      |> assign(:enums, enums)
      |> assign(:selected_table, selected)
      |> assign(:columns, [])
      |> assign(:primary_keys, [])
      |> assign(:fk_options, %{})
      |> assign(:col_meta, %{})
      |> assign(:sort_by, nil)
      |> assign(:sort_dir, :asc)
      |> assign(:where_clause, "")
      |> assign(:page, 0)
      |> assign(:rows, [])
      |> assign(:count, 0)
      |> assign(:result_columns, [])
      |> assign(:selected, MapSet.new())
      |> assign(:editing, nil)
      |> assign(:inserting, false)
      |> assign(:open_row, nil)
      |> assign(:sidebar_open, true)
      |> assign(:mobile_nav_open, false)
      |> assign(:enums_open, false)
      |> assign(:renaming_table, false)
      |> assign(:show_pending_sql, false)
      |> assign(:unlock_error, nil)
      |> assign(:drop_error, nil)
      |> assign(:schema_columns, [])
      |> assign(:fullscreen, false)
      |> assign(:dialog, nil)
      |> assign(:table_info, nil)
      |> assign(:active_view, :data)
      |> assign(:table_search, "")
      |> assign(:safe_filters, [])
      |> assign(:show_row_count, true)
      |> assign(:bytea_display, :hex)
      |> assign(:editor_font_size, "12px")
      |> assign(:hidden_columns, MapSet.new())
      |> assign(:count_kind, :exact)
      |> assign(:sql_text, default_sql(selected_schema, selected))
      |> assign(:sql_columns, [])
      |> assign(:sql_rows, [])
      |> assign(:sql_truncated, false)
      |> assign(:sql_duration_ms, nil)
      |> assign(:sql_chart_open, false)
      |> assign(:sql_error, nil)
      |> assign(:sql_history, [])
      |> assign(:saved_queries, [])
      |> assign(:sql_query_name, "")
      |> assign(:sql_pending, nil)
      |> assign(:chart_kind, :bar)
      |> assign(:chart_column, nil)
      |> assign(:chart_label_column, nil)
      |> assign(:pending_changes, [])
      |> assign(:new_table_name, "")
      |> assign(:new_columns, [empty_column(:first)])
      |> assign(:error, error)

    if selected, do: socket |> load_schema() |> load_rows(), else: socket
  end

  # ---------------------------------------------------------------------------
  # Events — navigation & lock
  # ---------------------------------------------------------------------------

  @impl true
  def handle_event(event, _params, %{assigns: %{read_only: true}} = socket)
      when event in @write_events do
    {:noreply, socket}
  end

  def handle_event(event, _params, %{assigns: %{lockable: true, locked: true}} = socket)
      when event in @write_events do
    {:noreply, socket}
  end

  def handle_event("ask_unlock", _params, socket) do
    if socket.assigns.lockable and socket.assigns.can_unlock and not socket.assigns.read_only do
      {:noreply, assign(socket, dialog: :unlock, unlock_error: nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("unlock", params, socket) do
    expected = socket.assigns.confirm_unlock_text
    confirm = Map.get(params, "confirm", "")
    typed = is_binary(confirm) && String.trim(confirm)

    cond do
      not (socket.assigns.lockable and socket.assigns.locked and socket.assigns.can_unlock and
               not socket.assigns.read_only) ->
        {:noreply, socket}

      not is_binary(typed) or (is_binary(expected) and expected != "" and typed != expected) ->
        {:noreply, assign(socket, :unlock_error, "Type #{expected} to continue.")}

      true ->
        case authorize(socket.assigns.authorize_unlock, typed) do
          :ok -> {:noreply, assign(socket, locked: false, dialog: nil, unlock_error: nil)}
          {:error, reason} -> {:noreply, assign(socket, :unlock_error, reason)}
        end
    end
  end

  def handle_event("lock", _params, socket) do
    if socket.assigns.lockable and not socket.assigns.locked do
      if socket.assigns.on_lock, do: socket.assigns.on_lock.()
      {:noreply, socket |> assign(:locked, true) |> clear_edits()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle_enums", _params, socket) do
    {:noreply, assign(socket, :enums_open, not socket.assigns.enums_open)}
  end

  def handle_event("toggle_mobile_nav", _params, socket) do
    {:noreply, assign(socket, :mobile_nav_open, not socket.assigns.mobile_nav_open)}
  end

  def handle_event("toggle_pending_sql", _params, socket) do
    {:noreply, assign(socket, :show_pending_sql, not socket.assigns.show_pending_sql)}
  end

  def handle_event("toggle_sql_chart", _params, socket) do
    {:noreply, assign(socket, :sql_chart_open, not socket.assigns.sql_chart_open)}
  end

  def handle_event("mobile_pick", %{"target" => "sql"}, socket) do
    if sql_workspace_enabled?(socket) do
      {:noreply,
       socket |> assign(active_view: :sql, mobile_nav_open: false) |> ensure_schema_columns()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("mobile_pick", %{"target" => table}, socket)
      when is_binary(table) and table != "" do
    handle_event("select_table", %{"table" => table}, assign(socket, :mobile_nav_open, false))
  end

  def handle_event("mobile_pick", _params, socket), do: {:noreply, socket}

  def handle_event("copy_row_json", %{"index" => index}, socket) do
    with {:ok, index} <- parse_index(index),
         row when not is_nil(row) <- Enum.at(socket.assigns.rows, index) do
      map =
        row_to_map(
          row,
          socket.assigns.result_columns,
          socket.assigns.result_columns,
          socket.assigns.col_meta
        )

      {:noreply, push_event(socket, "lantern:copy", %{content: Jason.encode!(map, pretty: true)})}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("select_schema", %{"schema" => schema}, socket) do
    schema = if schema in socket.assigns.schemas, do: schema, else: socket.assigns.selected_schema

    socket =
      socket
      |> assign(:selected_schema, schema)
      |> assign(:schema_columns, [])
      |> assign(:sort_by, nil)
      |> assign(:sort_dir, :asc)
      |> assign(:where_clause, "")
      |> assign(:safe_filters, [])
      |> assign(:page, 0)
      |> assign(:selected, MapSet.new())
      |> assign(:editing, nil)
      |> assign(:inserting, false)
      |> assign(:renaming_table, false)
      |> assign(:dialog, nil)
      |> reload_tables(nil)

    {:noreply, socket}
  end

  def handle_event("search_tables", %{"q" => query}, socket) do
    {:noreply, assign(socket, :table_search, query)}
  end

  def handle_event("set_view", %{"view" => "structure"}, socket) do
    {:noreply,
     socket
     |> assign(active_view: :structure, open_row: nil, editing: nil, inserting: false)
     |> load_table_info()}
  end

  def handle_event("set_view", %{"view" => "data"}, socket) do
    {:noreply, assign(socket, active_view: :data, mobile_nav_open: false)}
  end

  def handle_event("set_view", %{"view" => "sql"}, socket) do
    if sql_workspace_enabled?(socket) do
      {:noreply,
       socket
       |> assign(active_view: :sql, mobile_nav_open: false)
       |> ensure_schema_columns()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("set_view", %{"view" => "new_table"}, socket) do
    if write_blocked?(socket.assigns) do
      {:noreply, socket}
    else
      {:noreply,
       assign(socket,
         active_view: :new_table,
         new_table_name: "",
         new_columns: [empty_column(:first)],
         editing: nil,
         inserting: false,
         mobile_nav_open: false
       )
       |> clear_error()}
    end
  end

  def handle_event("sql_change", %{"sql" => sql}, socket) do
    {:noreply, assign(socket, :sql_text, sql)}
  end

  def handle_event(
        "restore_sql_state",
        %{"storage_key" => key, "saved_queries" => saved, "sql_history" => history},
        %{assigns: %{storage_key: key}} = socket
      )
      when is_list(saved) and is_list(history) do
    saved =
      saved
      |> Enum.flat_map(fn
        %{"name" => name, "sql" => sql} when is_binary(name) and is_binary(sql) ->
          [%{name: name, sql: sql}]

        %{} = item ->
          name = Map.get(item, :name)
          sql = Map.get(item, :sql)
          if is_binary(name) and is_binary(sql), do: [%{name: name, sql: sql}], else: []

        _ ->
          []
      end)
      |> Enum.take(20)

    history = history |> Enum.filter(&is_binary/1) |> Enum.take(25)
    {:noreply, assign(socket, saved_queries: saved, sql_history: history)}
  end

  def handle_event("restore_sql_state", _params, socket), do: {:noreply, socket}

  def handle_event("run_sql", %{"sql" => sql}, socket) when not is_binary(sql) do
    {:noreply, assign(socket, :sql_error, "Expected a SQL statement.")}
  end

  def handle_event("run_sql", %{"sql" => sql, "action" => "explain"}, socket) do
    run_workspace_sql(socket, "EXPLAIN #{String.trim_trailing(sql, ";")}")
  end

  def handle_event("run_sql", %{"sql" => sql, "action" => "analyze"}, socket) do
    run_workspace_sql(socket, "EXPLAIN ANALYZE #{String.trim_trailing(sql, ";")}")
  end

  def handle_event("run_sql", %{"sql" => sql}, socket) do
    run_workspace_sql(socket, sql)
  end

  def handle_event("save_sql_query", %{"sql" => sql, "name" => name}, socket) do
    name = String.trim(name)

    if sql_workspace_enabled?(socket) and name != "" and String.trim(sql) != "" do
      saved =
        socket.assigns.saved_queries
        |> Enum.reject(&(&1.name == name))
        |> then(&[%{name: name, sql: sql} | &1])
        |> Enum.take(20)

      {:noreply,
       socket |> assign(saved_queries: saved, sql_query_name: "") |> persist_sql_state()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("load_sql_query", %{"index" => index}, socket) do
    with {:ok, index} <- parse_index(index),
         query when not is_nil(query) <- Enum.at(socket.assigns.saved_queries, index) do
      {:noreply,
       socket
       |> assign(active_view: :sql, sql_text: query.sql, sql_error: nil, mobile_nav_open: false)
       |> ensure_schema_columns()}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("load_sql_history", %{"index" => index}, socket) do
    with {:ok, index} <- parse_index(index),
         sql when is_binary(sql) <- Enum.at(socket.assigns.sql_history, index) do
      {:noreply,
       socket
       |> assign(active_view: :sql, sql_text: sql, sql_error: nil, mobile_nav_open: false)
       |> ensure_schema_columns()}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("delete_sql_query", %{"index" => index}, socket) do
    with {:ok, index} <- parse_index(index),
         true <- index < length(socket.assigns.saved_queries) do
      {:noreply,
       socket
       |> assign(:saved_queries, List.delete_at(socket.assigns.saved_queries, index))
       |> persist_sql_state()}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("export_sql", %{"format" => format}, socket) when format in ["json", "csv"] do
    content = export_sql_content(format, socket.assigns)
    ext = if format == "json", do: "json", else: "csv"
    mime = if format == "json", do: "application/json", else: "text/csv"

    {:noreply,
     push_event(socket, "lantern:download", %{
       filename: "query-results.#{ext}",
       mime: mime,
       content: content
     })}
  end

  def handle_event("copy_sql_json", _params, socket) do
    {:noreply,
     push_event(socket, "lantern:copy", %{content: export_sql_content("json", socket.assigns)})}
  end

  def handle_event("confirm_sql", _params, socket) do
    case socket.assigns.sql_pending do
      nil -> {:noreply, socket}
      sql -> run_workspace_sql(assign(socket, sql_pending: nil), sql, true)
    end
  end

  def handle_event("cancel_sql", _params, socket) do
    {:noreply, assign(socket, sql_pending: nil)}
  end

  def handle_event("toggle_column", %{"column" => column}, socket) do
    hidden = socket.assigns.hidden_columns
    visible_count = length(visible_columns(socket.assigns.result_columns, hidden))

    hidden =
      cond do
        MapSet.member?(hidden, column) ->
          MapSet.delete(hidden, column)

        visible_count > 1 ->
          MapSet.put(hidden, column)

        true ->
          hidden
      end

    {:noreply, assign(socket, :hidden_columns, hidden)}
  end

  def handle_event("show_all_columns", _params, socket) do
    {:noreply, assign(socket, :hidden_columns, MapSet.new())}
  end

  def handle_event("settings", params, socket) do
    {:noreply,
     assign(socket,
       show_row_count: Map.get(params, "show_row_count") == "true",
       bytea_display: parse_bytea_display(Map.get(params, "bytea_display")),
       editor_font_size: parse_editor_font_size(Map.get(params, "editor_font_size"))
     )
     |> load_rows()}
  end

  def handle_event("select_table", %{"table" => ""}, socket) do
    {:noreply, assign(socket, selected_table: nil, rows: [], count: nil, result_columns: [])}
  end

  def handle_event("select_table", %{"table" => table}, socket) do
    next_view = if socket.assigns.active_view == :structure, do: :structure, else: :data

    socket =
      socket
      |> assign(:selected_table, table)
      |> assign(:active_view, next_view)
      |> assign(:mobile_nav_open, false)
      |> assign(:renaming_table, false)
      |> assign(:sql_text, default_sql(socket.assigns.selected_schema, table))
      |> assign(:sql_columns, [])
      |> assign(:sql_rows, [])
      |> assign(:sql_truncated, false)
      |> assign(:sql_duration_ms, nil)
      |> assign(:sql_error, nil)
      |> assign(:sort_by, nil)
      |> assign(:sort_dir, :asc)
      |> assign(:where_clause, "")
      |> assign(:safe_filters, [])
      |> assign(:page, 0)
      |> assign(:selected, MapSet.new())
      |> assign(:editing, nil)
      |> assign(:inserting, false)
      |> assign(:open_row, nil)
      |> assign(:pending_changes, [])
      |> assign(:dialog, nil)
      |> load_schema()
      |> load_rows()

    socket = if next_view == :structure, do: load_table_info(socket), else: socket

    {:noreply, socket}
  end

  def handle_event("sort_column", %{"column" => col}, socket) do
    {sort_by, sort_dir} =
      if socket.assigns.sort_by == col do
        {col, toggle(socket.assigns.sort_dir)}
      else
        {col, :asc}
      end

    socket =
      socket
      |> assign(sort_by: sort_by, sort_dir: sort_dir, page: 0)
      |> load_rows()

    {:noreply, socket}
  end

  def handle_event("add_filter_chip", %{"column" => column, "op" => op} = params, socket)
      when is_binary(column) and column != "" do
    value = Map.get(params, "value", "")

    if op in ["is_null", "is_not_null"] or String.trim(value) != "" do
      filter = %{column: column, op: op, value: value}
      filters = socket.assigns.safe_filters ++ [filter]
      {:noreply, socket |> assign(safe_filters: filters, page: 0) |> load_rows()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("add_filter_chip", _params, socket), do: {:noreply, socket}

  def handle_event("safe_filters", params, socket) do
    filters = parse_filter_params(params)
    {:noreply, socket |> assign(safe_filters: filters, page: 0) |> load_rows()}
  end

  def handle_event("add_safe_filter", _params, socket) do
    {:noreply, assign(socket, :safe_filters, socket.assigns.safe_filters ++ [empty_filter()])}
  end

  def handle_event("remove_safe_filter", %{"index" => index}, socket) do
    with {:ok, index} <- parse_index(index),
         true <- index < length(socket.assigns.safe_filters) do
      filters = List.delete_at(socket.assigns.safe_filters, index)
      {:noreply, socket |> assign(safe_filters: filters, page: 0) |> load_rows()}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("clear_safe_filters", _params, socket) do
    {:noreply, socket |> assign(safe_filters: [], page: 0) |> load_rows()}
  end

  # Cell actions menu → "Filter by this value": replace the active filters with a
  # single safe `column = value` filter. A read operation, so it stays out of
  # @write_events and works under :read_only.
  def handle_event("filter_by_cell", %{"column" => column, "value" => value}, socket)
      when is_binary(column) and column != "" do
    filter = %{column: column, op: "eq", value: to_string(value)}
    {:noreply, socket |> assign(safe_filters: [filter], page: 0) |> load_rows()}
  end

  def handle_event("filter_by_cell", _params, socket), do: {:noreply, socket}

  def handle_event("filter", %{"where_clause" => clause}, socket) do
    if socket.assigns.allow_raw_filter do
      {:noreply, socket |> assign(where_clause: clause, page: 0) |> load_rows()}
    else
      {:noreply, assign(socket, where_clause: "")}
    end
  end

  def handle_event("apply_filter", %{"q" => clause}, socket) do
    if socket.assigns.allow_raw_filter do
      {:noreply, socket |> assign(where_clause: clause, page: 0) |> load_rows()}
    else
      {:noreply, assign(socket, where_clause: "")}
    end
  end

  def handle_event("page", %{"dir" => dir}, socket) do
    page =
      case dir do
        "next" -> socket.assigns.page + 1
        "prev" -> max(0, socket.assigns.page - 1)
        _ -> socket.assigns.page
      end

    {:noreply, socket |> assign(:page, page) |> load_rows()}
  end

  def handle_event("refresh", _params, socket) do
    {:noreply, load_rows(socket)}
  end

  def handle_event("export", %{"format" => format}, socket) when format in ["json", "csv"] do
    content = export_content(format, socket.assigns)
    ext = if format == "json", do: "json", else: "csv"
    mime = if format == "json", do: "application/json", else: "text/csv"
    filename = "#{socket.assigns.selected_schema}-#{socket.assigns.selected_table}.#{ext}"

    {:noreply,
     push_event(socket, "lantern:download", %{filename: filename, mime: mime, content: content})}
  end

  def handle_event("export_selected", %{"format" => format}, socket)
      when format in ["json", "csv"] do
    content = export_selected_content(format, socket.assigns)
    ext = if format == "json", do: "json", else: "csv"
    mime = if format == "json", do: "application/json", else: "text/csv"

    filename =
      "#{socket.assigns.selected_schema}-#{socket.assigns.selected_table}-selected.#{ext}"

    {:noreply,
     push_event(socket, "lantern:download", %{filename: filename, mime: mime, content: content})}
  end

  def handle_event("copy_selected_json", _params, socket) do
    {:noreply,
     push_event(socket, "lantern:copy", %{
       content: export_selected_content("json", socket.assigns)
     })}
  end

  def handle_event("copy_context", _params, socket) do
    socket = load_table_info(socket)
    content = table_context(socket.assigns.table_info || %{})
    {:noreply, push_event(socket, "lantern:copy", %{content: content})}
  end

  def handle_event("open_fk", %{"column" => column, "value" => value}, socket) do
    with %{fk: %{schema: schema, table: table, column: fk_column}} <-
           socket.assigns.col_meta[column],
         {:ok, tables, table_stats, views, enums} <-
           load_table_list(socket.assigns.source, schema),
         true <- table in tables do
      socket =
        socket
        |> assign(:selected_schema, schema)
        |> assign(:schema_columns, [])
        |> assign(:tables, tables)
        |> assign(:table_stats, table_stats)
        |> assign(:views, views)
        |> assign(:enums, enums)
        |> assign(:selected_table, table)
        |> assign(:active_view, :data)
        |> assign(:sql_text, default_sql(schema, table))
        |> assign(:sql_columns, [])
        |> assign(:sql_rows, [])
        |> assign(:sql_truncated, false)
        |> assign(:sql_duration_ms, nil)
        |> assign(:sql_error, nil)
        |> assign(:safe_filters, [%{column: fk_column, op: "eq", value: value}])
        |> assign(:where_clause, "")
        |> assign(:sort_by, nil)
        |> assign(:sort_dir, :asc)
        |> assign(:page, 0)
        |> assign(:selected, MapSet.new())
        |> assign(:pending_changes, [])
        |> assign(:dialog, nil)
        |> load_schema()
        |> load_rows()

      {:noreply, socket}
    else
      _ -> {:noreply, assign(socket, :error, "Could not open referenced row")}
    end
  end

  def handle_event("toggle_sidebar", _params, socket) do
    {:noreply, assign(socket, :sidebar_open, not socket.assigns.sidebar_open)}
  end

  def handle_event("toggle_fullscreen", _params, socket) do
    {:noreply, assign(socket, :fullscreen, not socket.assigns.fullscreen)}
  end

  def handle_event("exit_fullscreen", _params, socket) do
    {:noreply, assign(socket, :fullscreen, false)}
  end

  # ---------------------------------------------------------------------------
  # Events — selection
  # ---------------------------------------------------------------------------

  def handle_event("toggle_row", %{"index" => index}, socket) do
    with {:ok, index} <- parse_index(index),
         true <- index < length(socket.assigns.rows) do
      selected =
        if MapSet.member?(socket.assigns.selected, index) do
          MapSet.delete(socket.assigns.selected, index)
        else
          MapSet.put(socket.assigns.selected, index)
        end

      {:noreply, assign(socket, :selected, selected)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("toggle_all", _params, socket) do
    all = 0..(length(socket.assigns.rows) - 1)//1 |> MapSet.new()

    selected =
      if MapSet.size(socket.assigns.selected) == length(socket.assigns.rows),
        do: MapSet.new(),
        else: all

    {:noreply, assign(socket, :selected, selected)}
  end

  # Row detail drawer: open/close are pure reads (just view state pointing at a
  # row index), so they stay out of @write_events and work under :read_only. The
  # index is validated against the current rows; it's reset to nil whenever rows
  # reload (sort/page/refresh) in load_rows/1, since indexes go stale.
  def handle_event("open_row", %{"index" => index}, socket) do
    with {:ok, index} <- parse_index(index),
         true <- index < length(socket.assigns.rows) do
      {:noreply, assign(socket, :open_row, index)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("close_row", _params, socket) do
    {:noreply, assign(socket, :open_row, nil)}
  end

  # Chart controls are pure reads (view state over already-loaded rows / SQL
  # results), so they stay out of @write_events and work under :read_only.
  def handle_event("set_chart_kind", %{"kind" => kind}, socket)
      when kind in ~w(bar line pie) do
    {:noreply, assign(socket, :chart_kind, String.to_existing_atom(kind))}
  end

  def handle_event("set_chart_kind", _params, socket), do: {:noreply, socket}

  # Toggle a numeric data-grid column on/off as the charted column for the
  # currently loaded @rows. Clicking the active column again clears it.
  def handle_event("chart_column", %{"column" => column}, socket)
      when is_binary(column) and column != "" do
    next = if socket.assigns.chart_column == column, do: nil, else: column
    {:noreply, assign(socket, :chart_column, next)}
  end

  def handle_event("chart_column", _params, socket), do: {:noreply, socket}

  # Pick the X (label) column for the data-grid chart. Empty value falls back to
  # the automatic pick. A read, so it stays out of @write_events.
  def handle_event("set_chart_label", %{"column" => column}, socket) do
    next = if column in socket.assigns.result_columns, do: column, else: nil
    {:noreply, assign(socket, :chart_label_column, next)}
  end

  def handle_event("set_chart_label", _params, socket), do: {:noreply, socket}

  # ---------------------------------------------------------------------------
  # Events — editing
  # ---------------------------------------------------------------------------

  def handle_event("edit_row", %{"index" => index}, socket) do
    with {:ok, index} <- parse_index(index),
         true <- index < length(socket.assigns.rows) do
      {:noreply, assign(socket, open_row: index, editing: index, inserting: false)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("cancel_edit", _params, socket) do
    {:noreply, assign(socket, :editing, nil)}
  end

  def handle_event("save_row", params, socket) do
    with {:ok, index} <- parse_index(params["_index"]),
         row when not is_nil(row) <- Enum.at(socket.assigns.rows, index) do
      cols = socket.assigns.result_columns
      pks = socket.assigns.primary_keys
      col_meta = socket.assigns.col_meta

      stage_existing_row(socket, params, row, cols, pks, col_meta)
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("apply_pending", _params, socket) do
    pending = socket.assigns.pending_changes

    case authorized_write(socket, Enum.map(pending, & &1.action), fn ->
           Lantern.apply_changes(
             socket.assigns.source,
             socket.assigns.selected_table,
             pending,
             schema: socket.assigns.selected_schema
           )
         end) do
      {:ok, _count} ->
        Enum.each(pending, fn
          %{action: :update, key: key, changes: changes} ->
            notify_change(socket, :update, socket.assigns.selected_table, %{
              key: key,
              changes: changes
            })

          %{action: :delete, keys: keys} ->
            notify_change(socket, :delete, socket.assigns.selected_table, %{keys: keys})

          _ ->
            :ok
        end)

        {:noreply,
         socket
         |> assign(
           pending_changes: [],
           show_pending_sql: false,
           editing: nil,
           selected: MapSet.new()
         )
         |> load_rows()
         |> clear_error()}

      {:error, reason} ->
        {:noreply, assign(socket, :error, humanize(reason))}
    end
  end

  def handle_event("discard_pending", _params, socket) do
    {:noreply, assign(socket, pending_changes: [], show_pending_sql: false, editing: nil)}
  end

  def handle_event("remove_pending", %{"index" => index}, socket) do
    with {:ok, index} <- parse_index(index),
         true <- index < length(socket.assigns.pending_changes) do
      next = List.delete_at(socket.assigns.pending_changes, index)

      {:noreply,
       assign(socket,
         pending_changes: next,
         show_pending_sql: if(next == [], do: false, else: socket.assigns.show_pending_sql)
       )}
    else
      _ -> {:noreply, socket}
    end
  end

  # ---------------------------------------------------------------------------
  # Events — insert
  # ---------------------------------------------------------------------------

  def handle_event("new_row", _params, socket) do
    {:noreply, assign(socket, inserting: true, editing: nil)}
  end

  def handle_event("cancel_insert", _params, socket) do
    {:noreply, assign(socket, :inserting, false)}
  end

  def handle_event("save_insert", params, socket) do
    # Omit blank fields entirely so Postgres applies column defaults (sequences,
    # `DEFAULT`, etc.) rather than receiving an explicit NULL it might reject.
    values =
      params
      |> Map.drop(["_target"])
      |> Enum.map(fn {col, val} -> {col, blank_to_nil(val)} end)
      |> Enum.reject(fn {_col, val} -> is_nil(val) end)
      |> Map.new()

    case authorized_write(socket, :insert, fn ->
           Lantern.insert(socket.assigns.source, socket.assigns.selected_table, values,
             schema: socket.assigns.selected_schema
           )
         end) do
      {:ok, row} ->
        notify_change(socket, :insert, socket.assigns.selected_table, %{values: values, row: row})
        {:noreply, socket |> assign(:inserting, false) |> load_rows() |> clear_error()}

      {:error, reason} ->
        {:noreply, assign(socket, :error, humanize(reason))}
    end
  end

  # ---------------------------------------------------------------------------
  # Events — delete
  # ---------------------------------------------------------------------------

  def handle_event("delete_selected", _params, socket) do
    cols = socket.assigns.result_columns
    pks = socket.assigns.primary_keys
    col_meta = socket.assigns.col_meta

    keys =
      socket.assigns.selected
      |> Enum.map(&Enum.at(socket.assigns.rows, &1))
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&pk_key(&1, cols, pks, col_meta))

    change = %{action: :delete, keys: keys}

    {:noreply,
     socket
     |> assign(
       pending_changes: socket.assigns.pending_changes ++ [change],
       selected: MapSet.new()
     )
     |> clear_error()}
  end

  # ---------------------------------------------------------------------------
  # Events — schema changes (DDL)
  # ---------------------------------------------------------------------------

  def handle_event("open_create_table", _params, socket) do
    {:noreply,
     assign(socket,
       active_view: :new_table,
       dialog: nil,
       new_table_name: "",
       new_columns: [empty_column(:first)],
       editing: nil,
       inserting: false,
       mobile_nav_open: false
     )
     |> clear_error()}
  end

  # Keep the create-table draft in sync so adding/removing column rows preserves
  # already-typed values. Values are echoed back verbatim, so focused inputs
  # don't lose their caret.
  def handle_event("sync_new_table", params, socket) do
    {:noreply,
     assign(socket,
       new_table_name: Map.get(params, "table", socket.assigns.new_table_name),
       new_columns: parse_columns(params)
     )}
  end

  def handle_event("add_column_row", _params, socket) do
    {:noreply, assign(socket, :new_columns, socket.assigns.new_columns ++ [empty_column(:more)])}
  end

  def handle_event("remove_column_row", %{"index" => index}, socket) do
    with {:ok, index} <- parse_index(index),
         true <- index < length(socket.assigns.new_columns) do
      columns = List.delete_at(socket.assigns.new_columns, index)
      columns = if columns == [], do: [empty_column(:first)], else: columns
      {:noreply, assign(socket, :new_columns, columns)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("create_table", params, socket) do
    name = Map.get(params, "table", "")
    columns = parse_columns(params)

    case authorized_write(socket, :create_table, fn ->
           Lantern.create_table(socket.assigns.source, name, columns,
             schema: socket.assigns.selected_schema
           )
         end) do
      :ok ->
        notify_change(socket, :create_table, name, %{columns: columns})

        {:noreply,
         socket |> assign(active_view: :data, schema_columns: []) |> reload_tables(name)}

      {:error, reason} ->
        {:noreply,
         assign(socket, new_table_name: name, new_columns: columns, error: humanize(reason))}
    end
  end

  def handle_event("open_table_info", _params, socket) do
    {:noreply,
     socket
     |> assign(active_view: :structure, dialog: nil, editing: nil, inserting: false)
     |> load_table_info()
     |> clear_error()}
  end

  def handle_event("open_columns", _params, socket) do
    {:noreply,
     socket
     |> assign(active_view: :structure, dialog: nil, editing: nil, inserting: false)
     |> load_table_info()
     |> clear_error()}
  end

  def handle_event("add_column", params, socket) do
    column = %{
      name: Map.get(params, "name", ""),
      type: ddl_type(params),
      nullable: Map.get(params, "nullable", "true") == "true"
    }

    case authorized_write(socket, :add_column, fn ->
           Lantern.add_column(socket.assigns.source, socket.assigns.selected_table, column,
             schema: socket.assigns.selected_schema
           )
         end) do
      :ok ->
        notify_change(socket, :add_column, socket.assigns.selected_table, %{column: column})

        {:noreply,
         socket
         |> assign(:schema_columns, [])
         |> load_schema()
         |> load_rows()
         |> load_table_info()
         |> clear_error()}

      {:error, reason} ->
        {:noreply, assign(socket, :error, humanize(reason))}
    end
  end

  # Unified per-column Apply in Structure view: handles rename, type change, and
  # nullability in one action.
  def handle_event("update_column", params, socket) do
    from = Map.get(params, "from", "")
    to = params |> Map.get("name", from) |> String.trim()
    type = ddl_type(params)
    nullable = Map.get(params, "nullable", "false") == "true"
    meta = socket.assigns.col_meta[from]
    target = if to == "", do: from, else: to

    result =
      with :ok <- if(target != from, do: rename_step(socket, from, target), else: :ok),
           :ok <-
             if(is_nil(meta) or base_type(meta.type) != type,
               do: type_step(socket, target, type),
               else: :ok
             ) do
        if is_nil(meta) or meta.nullable != nullable,
          do: nullable_step(socket, target, nullable),
          else: :ok
      end

    finish_column_change(socket, result)
  end

  def handle_event("alter_column", params, socket) do
    column = Map.get(params, "column", "")

    result =
      with :ok <- type_step(socket, column, ddl_type(params)) do
        nullable_step(socket, column, params["nullable"] == "true")
      end

    finish_column_change(socket, result)
  end

  def handle_event("rename_column", %{"from" => from, "name" => to}, socket) do
    finish_column_change(socket, rename_step(socket, from, to))
  end

  def handle_event("drop_column", %{"column" => column}, socket) do
    case authorized_write(socket, :drop_column, fn ->
           Lantern.drop_column(socket.assigns.source, socket.assigns.selected_table, column,
             schema: socket.assigns.selected_schema
           )
         end) do
      :ok ->
        notify_change(socket, :drop_column, socket.assigns.selected_table, %{column: column})

        {:noreply,
         socket
         |> assign(:schema_columns, [])
         |> load_schema()
         |> load_rows()
         |> load_table_info()
         |> clear_error()}

      {:error, reason} ->
        {:noreply, assign(socket, :error, humanize(reason))}
    end
  end

  def handle_event("drop_constraint", %{"constraint" => constraint}, socket) do
    case authorized_write(socket, :drop_constraint, fn ->
           Lantern.drop_constraint(
             socket.assigns.source,
             socket.assigns.selected_table,
             constraint,
             schema: socket.assigns.selected_schema
           )
         end) do
      :ok ->
        notify_change(socket, :drop_constraint, socket.assigns.selected_table, %{
          constraint: constraint
        })

        {:noreply, socket |> load_schema() |> load_table_info() |> clear_error()}

      {:error, reason} ->
        {:noreply, assign(socket, :error, humanize(reason))}
    end
  end

  def handle_event("create_index", params, socket) do
    columns = params |> Map.get("columns", "") |> parse_column_list()
    index_name = Map.get(params, "name", "")

    case authorized_write(socket, :create_index, fn ->
           Lantern.create_index(
             socket.assigns.source,
             socket.assigns.selected_table,
             index_name,
             columns,
             schema: socket.assigns.selected_schema
           )
         end) do
      :ok ->
        notify_change(socket, :create_index, socket.assigns.selected_table, %{
          name: index_name,
          columns: columns
        })

        {:noreply, socket |> load_table_info() |> clear_error()}

      {:error, reason} ->
        {:noreply, assign(socket, :error, humanize(reason))}
    end
  end

  def handle_event("drop_index", %{"index" => index}, socket) do
    case authorized_write(socket, :drop_index, fn ->
           Lantern.drop_index(socket.assigns.source, index,
             schema: socket.assigns.selected_schema
           )
         end) do
      :ok ->
        notify_change(socket, :drop_index, socket.assigns.selected_table, %{index: index})
        {:noreply, socket |> load_table_info() |> clear_error()}

      {:error, reason} ->
        {:noreply, assign(socket, :error, humanize(reason))}
    end
  end

  def handle_event("open_rename_table", _params, socket) do
    {:noreply,
     assign(socket, renaming_table: true, editing: nil, inserting: false) |> clear_error()}
  end

  def handle_event("start_rename_table", _params, socket) do
    {:noreply,
     assign(socket, renaming_table: true, editing: nil, inserting: false) |> clear_error()}
  end

  def handle_event("cancel_rename_table", _params, socket) do
    {:noreply, assign(socket, :renaming_table, false)}
  end

  def handle_event("rename_table", %{"name" => new_name}, socket) do
    old_name = socket.assigns.selected_table

    case authorized_write(socket, :rename_table, fn ->
           Lantern.rename_table(socket.assigns.source, old_name, new_name,
             schema: socket.assigns.selected_schema
           )
         end) do
      :ok ->
        notify_change(socket, :rename_table, new_name, %{from: old_name, to: new_name})

        {:noreply,
         socket
         |> assign(renaming_table: false, schema_columns: [])
         |> reload_tables(new_name)}

      {:error, reason} ->
        {:noreply, assign(socket, :error, humanize(reason))}
    end
  end

  def handle_event("open_drop_table", _params, socket) do
    {:noreply, assign(socket, dialog: :drop_table, drop_error: nil)}
  end

  def handle_event("drop_table", params, socket) do
    table = socket.assigns.selected_table

    cond do
      not is_binary(table) or params["confirm"] != table ->
        {:noreply, assign(socket, :drop_error, "Type #{table} to confirm.")}

      true ->
        case authorized_write(socket, :drop_table, fn ->
               Lantern.drop_table(socket.assigns.source, table,
                 schema: socket.assigns.selected_schema
               )
             end) do
          :ok ->
            notify_change(socket, :drop_table, table, %{})

            {:noreply,
             socket
             |> assign(dialog: nil, drop_error: nil, active_view: :data, schema_columns: [])
             |> reload_tables(nil)}

          {:error, reason} ->
            {:noreply, assign(socket, :error, humanize(reason))}
        end
    end
  end

  def handle_event("close_dialog", _params, socket) do
    {:noreply, assign(socket, dialog: nil, unlock_error: nil, drop_error: nil)}
  end

  # ---------------------------------------------------------------------------
  # Data loading
  # ---------------------------------------------------------------------------

  defp load_table_list(source, schema) do
    with {:ok, tables} <- Lantern.list_tables(source, schema: schema) do
      stats =
        case Lantern.table_stats(source, schema: schema) do
          {:ok, stats} -> Map.new(stats, &{&1.name, &1})
          {:error, _reason} -> %{}
        end

      views =
        case Lantern.list_views(source, schema: schema) do
          {:ok, views} -> views
          {:error, _reason} -> []
        end

      enums =
        case Lantern.list_enums(source, schema: schema) do
          {:ok, enums} -> enums
          {:error, _reason} -> []
        end

      {:ok, tables, stats, views, enums}
    end
  end

  defp load_table_info(socket) do
    case Lantern.table_info(socket.assigns.source, socket.assigns.selected_table,
           schema: socket.assigns.selected_schema
         ) do
      {:ok, info} -> assign(socket, :table_info, info)
      {:error, _reason} -> socket
    end
  end

  defp load_schema(socket) do
    table = socket.assigns.selected_table
    source = socket.assigns.source
    schema = socket.assigns.selected_schema

    case Lantern.schema(source, table, schema: schema) do
      {:ok, %{columns: cols, primary_keys: pks, fk_options: fks}} ->
        assign(socket,
          columns: cols,
          primary_keys: pks,
          fk_options: fks,
          # Used in event handlers, so it must live in socket.assigns — not just
          # in render/1's local view.
          col_meta: Map.new(cols, &{&1.name, &1}),
          error: nil
        )

      {:error, reason} ->
        assign(socket,
          error: humanize(reason),
          columns: [],
          primary_keys: [],
          fk_options: %{},
          col_meta: %{}
        )
    end
  end

  defp ensure_schema_columns(%{assigns: %{schema_columns: []}} = socket) do
    case Lantern.schema_columns(socket.assigns.source, schema: socket.assigns.selected_schema) do
      {:ok, cols} -> assign(socket, :schema_columns, cols)
      {:error, _} -> socket
    end
  end

  defp ensure_schema_columns(socket), do: socket

  defp run_workspace_sql(socket, sql, confirmed \\ false) do
    a = socket.assigns
    read_only = write_blocked?(a) or a.sql_mode == :read_only

    cond do
      not sql_workspace_enabled?(socket) ->
        {:noreply, socket}

      not confirmed and not read_only and a.sql_mode == :guarded and destructive_sql?(sql) ->
        {:noreply, assign(socket, sql_text: sql, sql_pending: sql)}

      true ->
        execute_workspace_sql(socket, sql, read_only)
    end
  end

  defp execute_workspace_sql(socket, sql, read_only) do
    a = socket.assigns

    result =
      with :ok <- if(read_only, do: :ok, else: authorize(a.authorize_change, :sql)) do
        response = Lantern.run_query(a.source, sql, [read_only: read_only] ++ a.limits)

        if a.on_query do
          count =
            case response do
              {:ok, result} -> length(result.rows)
              {:error, _} -> nil
            end

          a.on_query.(%{sql: sql, read_only: read_only, row_count: count})
        end

        response
      end

    case result do
      {:ok, %{columns: columns, rows: rows} = result} ->
        unless read_only,
          do: notify_change(socket, :sql, nil, %{sql: sql, row_count: length(rows)})

        history =
          [sql | socket.assigns.sql_history]
          |> Enum.uniq()
          |> Enum.take(25)

        {:noreply,
         socket
         |> assign(
           sql_text: sql,
           sql_columns: columns,
           sql_rows: rows,
           sql_duration_ms: result.duration_ms,
           sql_truncated: result.truncated,
           sql_error: nil,
           sql_history: history
         )
         |> persist_sql_state()}

      {:error, reason} ->
        {:noreply, assign(socket, sql_text: sql, sql_error: humanize(reason))}
    end
  end

  defp load_rows(%{assigns: %{selected_table: nil}} = socket), do: socket

  defp load_rows(socket) do
    a = socket.assigns

    opts =
      [
        schema: a.selected_schema,
        where_clause: if(a.allow_raw_filter, do: a.where_clause, else: nil),
        filters: safe_filters(a.safe_filters),
        sort_by: a.sort_by,
        sort_dir: a.sort_dir,
        count: if(a.show_row_count, do: :exact, else: false),
        limit: a.page_size,
        offset: a.page * a.page_size
      ] ++ a.limits

    case Lantern.query(a.source, a.selected_table, opts) do
      {:ok, %{columns: cols, rows: rows, count: count, count_kind: count_kind}} ->
        # Drop any in-flight edit/insert and selection: row indexes don't
        # survive a sort, page change, or refresh, so reusing them would
        # silently apply edits to the wrong row.
        socket
        |> assign(result_columns: cols, rows: rows, count: count, count_kind: count_kind)
        |> assign(:selected, MapSet.new())
        |> assign(:editing, nil)
        |> assign(:inserting, false)
        |> assign(:open_row, nil)
        |> assign(:chart_column, reset_chart_column(a.chart_column, cols))
        |> assign(:chart_label_column, reset_chart_column(a.chart_label_column, cols))
        |> clear_error()

      {:error, reason} ->
        assign(socket, error: humanize(reason), rows: [], count: nil, count_kind: :none)
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp authorize(nil, _), do: :ok

  defp authorize(callback, arg) do
    case callback.(arg) do
      :ok -> :ok
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, "Not authorized"}
    end
  end

  defp authorized_write(socket, actions, write) do
    result =
      Enum.reduce_while(List.wrap(actions), :ok, fn action, :ok ->
        case authorize(socket.assigns.authorize_change, action) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)

    with :ok <- result, do: write.()
  end

  defp rename_step(socket, from, to) do
    column_step(socket, :rename_column, %{from: from, to: to}, fn a ->
      Lantern.rename_column(a.source, a.selected_table, from, to, schema: a.selected_schema)
    end)
  end

  defp type_step(socket, column, type) do
    column_step(socket, :alter_column, %{column: column, type: type}, fn a ->
      Lantern.alter_column_type(a.source, a.selected_table, column, type,
        schema: a.selected_schema
      )
    end)
  end

  defp nullable_step(socket, column, nullable) do
    column_step(socket, :alter_column, %{column: column, nullable: nullable}, fn a ->
      Lantern.set_column_nullable(a.source, a.selected_table, column, nullable,
        schema: a.selected_schema
      )
    end)
  end

  defp column_step(socket, action, details, write) do
    with :ok <- authorize(socket.assigns.authorize_change, action),
         :ok <- write.(socket.assigns) do
      notify_change(socket, action, socket.assigns.selected_table, details)
    end
  end

  defp finish_column_change(socket, result) do
    socket =
      socket |> assign(:schema_columns, []) |> load_schema() |> load_rows() |> load_table_info()

    case result do
      :ok -> {:noreply, clear_error(socket)}
      {:error, reason} -> {:noreply, assign(socket, :error, humanize(reason))}
    end
  end

  defp write_blocked?(assigns),
    do: assigns.read_only or (assigns.lockable and assigns.locked)

  defp notify_change(%{assigns: %{on_change: cb}} = socket, action, table, details)
       when is_function(cb, 1) do
    cb.(%{
      action: action,
      schema: socket.assigns.selected_schema,
      table: table,
      details: details
    })

    :ok
  end

  defp notify_change(_socket, _action, _table, _details), do: :ok

  defp sql_workspace_enabled?(socket),
    do: socket.assigns.allow_sql_workspace and socket.assigns.sql_mode != :off

  defp normalize_sql_mode(mode) when mode in [:off, "off"], do: :off
  defp normalize_sql_mode(mode) when mode in [:trusted, "trusted"], do: :trusted

  defp normalize_sql_mode(mode) when mode in [:read_only, "read_only", "read-only"],
    do: :read_only

  defp normalize_sql_mode(mode) when mode in [:guarded, "guarded"], do: :guarded

  defp normalize_sql_mode(_mode), do: :trusted

  defp dangerous_sql?(sql) do
    sql
    |> String.trim_leading()
    |> String.downcase()
    |> then(&(not String.starts_with?(&1, "select") and not String.starts_with?(&1, "explain")))
  end

  # Best-effort detector for statements the `:guarded` SQL mode holds for an
  # explicit confirm: DROP, TRUNCATE, and DELETE/UPDATE with no WHERE clause (a
  # full-table wipe/rewrite). Public + `@doc false` only so the detector — the
  # safety boundary — is unit-testable without a database. Heuristic, not a
  # parser: it errs toward prompting, and the WHERE check uses a word boundary so
  # a table literally named `wherehouse` can't slip a DELETE through unconfirmed.
  @doc false
  def destructive_sql?(sql) when is_binary(sql) do
    normalized = sql |> String.trim_leading() |> String.downcase()

    cond do
      String.starts_with?(normalized, "drop") -> true
      String.starts_with?(normalized, "truncate") -> true
      String.starts_with?(normalized, "delete") and not has_where_clause?(normalized) -> true
      String.starts_with?(normalized, "update") and not has_where_clause?(normalized) -> true
      true -> false
    end
  end

  def destructive_sql?(_), do: false

  defp has_where_clause?(normalized), do: normalized =~ ~r/\bwhere\b/

  defp persist_sql_state(socket) do
    push_event(socket, "lantern:persist-sql-state", %{
      storage_key: socket.assigns.storage_key,
      saved_queries: socket.assigns.saved_queries,
      sql_history: socket.assigns.sql_history
    })
  end

  defp sql_editor_context(assigns) do
    columns =
      case assigns.schema_columns do
        [_ | _] = cols ->
          cols

        _ ->
          Enum.map(
            assigns.columns,
            &%{table: assigns.selected_table, name: &1.name, type: &1.type}
          )
      end

    tables =
      Enum.map(assigns.tables ++ assigns.views, &%{schema: assigns.selected_schema, name: &1})

    %{
      schemas: assigns.schemas,
      tables: tables,
      columns: columns
    }
  end

  defp sql_error_token(nil), do: nil

  defp sql_error_token(error) when is_binary(error) do
    case Regex.run(~r/(?:column|relation|at or near)\s+"([^"]+)"/i, error) do
      [_, token] -> token
      _ -> nil
    end
  end

  defp format_number(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  defp format_number(other), do: to_string(other)

  defp filter_op_label("contains"), do: "contains"
  defp filter_op_label("eq"), do: "equals"
  defp filter_op_label("neq"), do: "not equals"
  defp filter_op_label("gt"), do: "greater than"
  defp filter_op_label("lt"), do: "less than"
  defp filter_op_label("is_null"), do: "is null"
  defp filter_op_label("is_not_null"), do: "is not null"
  defp filter_op_label(op), do: op

  defp pending_update_for_row(pending_changes, row, cols, pks, col_meta) do
    if pks == [] do
      %{}
    else
      key = pk_key(row, cols, pks, col_meta)

      Enum.reduce(pending_changes, %{}, fn
        %{action: :update, key: ^key, changes: changes}, acc -> Map.merge(acc, changes)
        _, acc -> acc
      end)
    end
  end

  defp pending_deleted_row?(pending_changes, row, cols, pks, col_meta) do
    if pks == [] do
      false
    else
      key = pk_key(row, cols, pks, col_meta)

      Enum.any?(pending_changes, fn
        %{action: :delete, keys: keys} -> key in keys
        _ -> false
      end)
    end
  end

  defp pending_change_sql(%{action: :update, changes: changes, key: key}, schema, table) do
    set_sql =
      Enum.map_join(changes, ", ", fn {col, val} ->
        "#{quote_preview(col)} = #{sql_literal_preview(val)}"
      end)

    where_sql =
      Enum.map_join(key, " AND ", fn {col, val} ->
        "#{quote_preview(col)} = #{sql_literal_preview(val)}"
      end)

    "UPDATE #{quote_preview(schema)}.#{quote_preview(table)} SET #{set_sql} WHERE #{where_sql};"
  end

  defp pending_change_sql(%{action: :delete, keys: keys}, schema, table) do
    where_sql =
      keys
      |> Enum.take(5)
      |> Enum.map_join(" OR ", fn key ->
        "(" <>
          Enum.map_join(key, " AND ", fn {col, val} ->
            "#{quote_preview(col)} = #{sql_literal_preview(val)}"
          end) <> ")"
      end)

    more = if length(keys) > 5, do: " /* +#{length(keys) - 5} more */", else: ""
    "DELETE FROM #{quote_preview(schema)}.#{quote_preview(table)} WHERE #{where_sql}#{more};"
  end

  defp sql_literal_preview(nil), do: "NULL"

  defp sql_literal_preview(val) do
    escaped = val |> to_string() |> String.replace("'", "''") |> String.slice(0, 80)
    "'#{escaped}'"
  end

  defp row_pk_display(row, cols, pks, col_meta) do
    case pks do
      [pk | _] ->
        row
        |> value_at(cols, pk)
        |> Coercion.display(col_meta[pk] && col_meta[pk][:type])
        |> to_string()
        |> String.slice(0, 18)

      _ ->
        ""
    end
  end

  defp range_label(page, page_size, rows, count, count_kind, is_view?) do
    cond do
      rows == [] ->
        "0 rows"

      is_view? ->
        "#{page * page_size + 1}–#{page * page_size + length(rows)} of a view"

      is_nil(count) ->
        "#{page * page_size + 1}–#{page * page_size + length(rows)}"

      count_kind == :exact ->
        "#{page * page_size + 1}–#{page * page_size + length(rows)} of #{format_number(count)}"

      true ->
        "#{page * page_size + 1}–#{page * page_size + length(rows)} of about #{format_number(count)}"
    end
  end

  defp target_suffix(nil, _prefix), do: ""
  defp target_suffix("", _prefix), do: ""
  defp target_suffix(label, prefix), do: " #{prefix} #{label}"

  defp default_sql(nil, _table), do: ""
  defp default_sql(_schema, nil), do: ""

  defp default_sql(schema, table) do
    ~s(SELECT * FROM #{Lantern.SQL.quote_table(schema, table)} LIMIT 100;)
  end

  defp toggle(:asc), do: :desc
  defp toggle(:desc), do: :asc

  defp normalize_theme(theme) when theme in [:light, "light"], do: "light"
  defp normalize_theme(theme) when theme in [:dark, "dark"], do: "dark"
  defp normalize_theme(_theme), do: nil

  defp parse_index(value) when is_binary(value) do
    case Integer.parse(value) do
      {index, ""} when index >= 0 -> {:ok, index}
      _ -> :error
    end
  end

  defp parse_index(value) when is_integer(value) and value >= 0, do: {:ok, value}
  defp parse_index(_), do: :error

  defp root_style(editor_font_size, nil), do: "--lt-editor-font-size: #{editor_font_size};"

  defp root_style(editor_font_size, style),
    do: "--lt-editor-font-size: #{editor_font_size}; #{style}"

  defp parse_bytea_display("utf8"), do: :utf8
  defp parse_bytea_display(_), do: :hex

  defp parse_editor_font_size(size) when size in ["12px", "14px", "16px"], do: size
  defp parse_editor_font_size(_), do: "14px"

  defp visible_columns(columns, hidden), do: Enum.reject(columns, &MapSet.member?(hidden, &1))

  defp export_content("json", assigns) do
    cols = visible_columns(assigns.result_columns, assigns.hidden_columns)

    assigns.rows
    |> Enum.map(&row_to_map(&1, assigns.result_columns, cols, assigns.col_meta))
    |> Jason.encode!(pretty: true)
  end

  defp export_content("csv", assigns) do
    cols = visible_columns(assigns.result_columns, assigns.hidden_columns)
    rows = Enum.map(assigns.rows, &row_to_map(&1, assigns.result_columns, cols, assigns.col_meta))

    csv_rows(cols, rows)
  end

  defp export_selected_content("json", assigns) do
    cols = visible_columns(assigns.result_columns, assigns.hidden_columns)

    assigns.rows
    |> selected_rows(assigns.selected)
    |> Enum.map(&row_to_map(&1, assigns.result_columns, cols, assigns.col_meta))
    |> Jason.encode!(pretty: true)
  end

  defp export_selected_content("csv", assigns) do
    cols = visible_columns(assigns.result_columns, assigns.hidden_columns)

    rows =
      assigns.rows
      |> selected_rows(assigns.selected)
      |> Enum.map(&row_to_map(&1, assigns.result_columns, cols, assigns.col_meta))

    csv_rows(cols, rows)
  end

  defp selected_rows(rows, selected) do
    selected
    |> Enum.sort()
    |> Enum.map(&Enum.at(rows, &1))
    |> Enum.reject(&is_nil/1)
  end

  defp chart_points(columns, rows) when length(columns) >= 2 and rows != [] do
    numeric_index = Enum.find_index(List.first(rows), &number_like?/1)

    if numeric_index && numeric_index > 0 do
      label_index = 0
      max = rows |> Enum.map(&to_float(Enum.at(&1, numeric_index))) |> Enum.max(fn -> 0 end)

      if max > 0 do
        rows
        |> Enum.take(12)
        |> Enum.map(fn row ->
          value = to_float(Enum.at(row, numeric_index))

          %{
            label:
              row
              |> Enum.at(label_index)
              |> Coercion.display()
              |> to_string()
              |> String.slice(0, 28),
            value: value,
            width: max(4, value / max * 100)
          }
        end)
      else
        []
      end
    else
      []
    end
  end

  defp chart_points(_columns, _rows), do: []

  defp number_like?(value), do: is_integer(value) or is_float(value) or match?(%Decimal{}, value)
  defp to_float(%Decimal{} = value), do: Decimal.to_float(value)
  defp to_float(value) when is_integer(value), do: value * 1.0
  defp to_float(value) when is_float(value), do: value

  # Build chart points for one chosen numeric column over the currently loaded
  # data-grid rows. Used by the "chart this column" affordance on numeric
  # headers. Labels come from the table's primary-key column(s) when available,
  # otherwise the 1-based row position. Non-numeric cells are skipped.
  defp chart_points_from_column(column, label_column, columns, rows, primary_keys) do
    case Enum.find_index(columns, &(&1 == column)) do
      nil ->
        []

      value_index ->
        label_indexes =
          case chart_label_index(label_column, columns, rows, primary_keys, value_index) do
            nil -> []
            idx -> [idx]
          end

        numeric_rows =
          rows
          |> Enum.with_index()
          |> Enum.filter(fn {row, _i} -> number_like?(Enum.at(row, value_index)) end)
          |> Enum.take(12)

        max =
          numeric_rows
          |> Enum.map(fn {row, _i} -> to_float(Enum.at(row, value_index)) end)
          |> Enum.max(fn -> 0 end)

        if numeric_rows == [] or max <= 0 do
          []
        else
          Enum.map(numeric_rows, fn {row, i} ->
            value = to_float(Enum.at(row, value_index))

            %{
              label: row_chart_label(row, label_indexes, i),
              value: value,
              width: max(4, value / max * 100)
            }
          end)
        end
    end
  end

  # Prefer primary-key column(s) for point labels; fall back to the first
  # non-value column; otherwise label by position (handled in row_chart_label/3).
  # Resolve the X (label) column for a single-column chart: the user's explicit
  # choice when valid, otherwise the first descriptive (non-numeric) column —
  # e.g. a name/sku — so bars/slices read meaningfully rather than by row id;
  # then a primary key, then any other column. Returns an index or nil ("#n").
  defp chart_label_index(label_column, columns, rows, primary_keys, value_index) do
    chosen = label_column && Enum.find_index(columns, &(&1 == label_column))

    if is_integer(chosen) and chosen != value_index do
      chosen
    else
      descriptive_label_index(columns, rows, value_index) ||
        pk_label_index(columns, primary_keys, value_index) ||
        first_other_index(columns, value_index)
    end
  end

  defp descriptive_label_index(columns, rows, value_index) do
    sample = List.first(rows) || []

    columns
    |> Enum.with_index()
    |> Enum.find_value(fn {_c, idx} ->
      value = Enum.at(sample, idx)
      if idx != value_index and not is_nil(value) and not number_like?(value), do: idx
    end)
  end

  defp pk_label_index(columns, primary_keys, value_index) do
    primary_keys
    |> Enum.map(&Enum.find_index(columns, fn c -> c == &1 end))
    |> Enum.find(&(is_integer(&1) and &1 != value_index))
  end

  defp first_other_index(columns, value_index) do
    columns
    |> Enum.with_index()
    |> Enum.find_value(fn {_c, idx} -> if idx != value_index, do: idx end)
  end

  defp row_chart_label(_row, [], i), do: "##{i + 1}"

  defp row_chart_label(row, indexes, _i) do
    indexes
    |> Enum.map(fn idx -> row |> Enum.at(idx) |> Coercion.display() |> to_string() end)
    |> Enum.join(" / ")
    |> String.slice(0, 28)
  end

  # Clear the charted column when it no longer exists in the freshly loaded
  # result columns (e.g. after a table change), since rows are positional.
  defp reset_chart_column(nil, _cols), do: nil
  defp reset_chart_column(column, cols), do: if(column in cols, do: column, else: nil)

  # ---- Inline SVG chart geometry (pure; keeps the HEEx declarative) ----------

  # Viewbox conventions shared by line/pie so the CSS/markup stays simple.
  @line_w 480
  @line_h 140
  @line_pad 8
  @pie_size 140

  # Line chart: evenly spaced points left-to-right, y scaled to [0, max].
  # Returns the polyline "points" string plus a list of %{x, y, label, value}
  # dots and the baseline y. Single point renders as one centered dot.
  defp line_geometry(points) do
    max = points |> Enum.map(& &1.value) |> Enum.max(fn -> 0 end)
    max = if max <= 0, do: 1.0, else: max
    n = length(points)

    inner_w = @line_w - 2 * @line_pad
    inner_h = @line_h - 2 * @line_pad
    baseline = @line_h - @line_pad

    dots =
      points
      |> Enum.with_index()
      |> Enum.map(fn {p, i} ->
        x =
          if n <= 1,
            do: @line_w / 2,
            else: @line_pad + inner_w * (i / (n - 1))

        y = baseline - inner_h * (p.value / max)
        %{x: Float.round(x, 2), y: Float.round(y, 2), label: p.label, value: p.value}
      end)

    polyline = dots |> Enum.map(fn d -> "#{d.x},#{d.y}" end) |> Enum.join(" ")

    %{width: @line_w, height: @line_h, baseline: baseline, polyline: polyline, dots: dots}
  end

  # Pie chart: one arc <path> per point, sized by value / sum. Colors cycle
  # through a small token-derived palette. Returns slices with the SVG path "d",
  # a color, the percentage, and the original label/value (for the legend).
  defp pie_geometry(points) do
    # A pie can only represent non-negative magnitudes; drop the rest so a stray
    # negative value can't produce a backwards arc.
    points = Enum.filter(points, &(&1.value > 0))
    total = points |> Enum.map(& &1.value) |> Enum.sum()

    if total <= 0 do
      %{size: @pie_size, slices: []}
    else
      r = @pie_size / 2 - 2
      cx = @pie_size / 2
      cy = @pie_size / 2

      {slices, _acc} =
        points
        |> Enum.with_index()
        |> Enum.map_reduce(0.0, fn {p, i}, start ->
          frac = p.value / total
          stop = start + frac

          slice = %{
            d: pie_slice_path(cx, cy, r, start, stop),
            color: chart_color(i),
            percent: Float.round(frac * 100, 1),
            label: p.label,
            value: p.value,
            full: frac >= 0.999
          }

          {slice, stop}
        end)

      %{size: @pie_size, slices: slices}
    end
  end

  # One pie wedge as a path: move to center, line to arc start, arc to arc end,
  # close. start/stop are fractions of the circle in [0, 1], clockwise from top.
  defp pie_slice_path(cx, cy, r, start, stop) do
    {sx, sy} = pie_point(cx, cy, r, start)
    {ex, ey} = pie_point(cx, cy, r, stop)
    large = if stop - start > 0.5, do: 1, else: 0

    "M #{f(cx)} #{f(cy)} L #{f(sx)} #{f(sy)} " <>
      "A #{f(r)} #{f(r)} 0 #{large} 1 #{f(ex)} #{f(ey)} Z"
  end

  defp pie_point(cx, cy, r, frac) do
    angle = 2 * :math.pi() * frac - :math.pi() / 2
    {cx + r * :math.cos(angle), cy + r * :math.sin(angle)}
  end

  defp f(n), do: :erlang.float_to_binary(n * 1.0, decimals: 2)

  # Small inline palette derived from the cell-type tokens plus the accent,
  # cycling so any number of slices stays themed. No new CSS vars needed.
  # (Plain list, not ~w, since the values contain parentheses.)
  @chart_palette [
    "var(--lt-cell-number)",
    "var(--lt-cell-temporal)",
    "var(--lt-cell-boolean)",
    "var(--lt-cell-json)",
    "var(--lt-accent)"
  ]
  defp chart_color(i), do: Enum.at(@chart_palette, rem(i, length(@chart_palette)))

  # `reverted` are the columns submitted with their stored value: an earlier
  # staged change to one of them is dropped.
  defp upsert_pending_change(
         pending,
         %{action: :update, key: key, changes: changes} = change,
         reverted
       ) do
    {matches, others} =
      Enum.split_with(pending, fn
        %{action: :update, key: ^key} -> true
        _ -> false
      end)

    merged_changes =
      matches
      |> Enum.reduce(%{}, fn %{changes: existing}, acc -> Map.merge(acc, existing) end)
      |> Map.drop(reverted)
      |> Map.merge(changes)

    if merged_changes == %{}, do: others, else: others ++ [%{change | changes: merged_changes}]
  end

  defp quote_preview(name), do: ~s("#{String.replace(to_string(name), "\"", "\"\"")}")

  defp export_sql_content("json", assigns) do
    assigns.sql_rows
    |> Enum.map(&row_to_map(&1, assigns.sql_columns, assigns.sql_columns, %{}))
    |> Jason.encode!(pretty: true)
  end

  defp export_sql_content("csv", assigns) do
    rows =
      Enum.map(assigns.sql_rows, &row_to_map(&1, assigns.sql_columns, assigns.sql_columns, %{}))

    csv_rows(assigns.sql_columns, rows)
  end

  defp csv_rows(cols, rows) do
    ([Enum.map_join(cols, ",", &csv_escape/1)] ++
       Enum.map(rows, fn row -> Enum.map_join(cols, ",", &csv_escape(Map.get(row, &1))) end))
    |> Enum.join("\n")
  end

  defp row_to_map(row, all_cols, visible_cols, col_meta) do
    all_cols
    |> Enum.zip(row)
    |> Enum.filter(fn {col, _value} -> col in visible_cols end)
    |> Map.new(fn {col, value} -> {col, export_value(value, col_meta[col])} end)
  end

  defp export_value(value, col_meta) do
    case Coercion.display(value, col_meta && col_meta[:type]) do
      :null -> nil
      string -> string
    end
  end

  defp csv_escape(nil), do: ""

  defp csv_escape(value) do
    value = to_string(value)
    value = if String.starts_with?(value, ["=", "+", "-", "@"]), do: "'" <> value, else: value

    if String.contains?(value, [",", "\"", "\n", "\r"]) do
      ~s("#{String.replace(value, "\"", "\"\"")}")
    else
      value
    end
  end

  defp table_context(%{schema: schema, name: name} = info) do
    columns =
      Enum.map_join(
        info.columns || [],
        "\n",
        &"- #{&1.name}: #{&1.type}#{if &1.nullable, do: "", else: " NOT NULL"}"
      )

    constraints = Enum.map_join(info.constraints || [], "\n", &"- #{&1.name}: #{&1.definition}")
    indexes = Enum.map_join(info.indexes || [], "\n", &"- #{&1.name}: #{&1.definition}")

    """
    # #{schema}.#{name}

    Rows estimate: #{Map.get(info, :estimated_rows, 0)}
    RLS: #{if Map.get(info, :row_level_security?), do: "enabled", else: "disabled"}

    ## Columns
    #{columns}

    ## Constraints
    #{constraints}

    ## Indexes
    #{indexes}
    """
  end

  defp table_context(_), do: ""

  defp empty_filter, do: %{column: nil, op: "contains", value: ""}

  defp parse_filter_params(%{"filters" => filters}) when is_map(filters) do
    filters
    |> Enum.flat_map(fn {idx, attrs} ->
      case parse_index(idx) do
        {:ok, idx} -> [{idx, attrs}]
        :error -> []
      end
    end)
    |> Enum.sort_by(fn {idx, _attrs} -> idx end)
    |> Enum.map(fn {_idx, attrs} ->
      %{
        column: Map.get(attrs, "column", ""),
        op: Map.get(attrs, "op", "contains"),
        value: Map.get(attrs, "value", "")
      }
    end)
    |> then(fn filters -> if filters == [], do: [empty_filter()], else: filters end)
  end

  defp parse_filter_params(_), do: [empty_filter()]

  defp safe_filters(filters) when is_list(filters) do
    Enum.flat_map(filters, fn
      %{column: column, value: value, op: op} when is_binary(column) and column != "" ->
        [%{column: column, op: op, value: value}]

      _ ->
        []
    end)
  end

  defp safe_filters(_), do: []

  defp visible_cells(row, columns, hidden) do
    columns
    |> Enum.zip(row)
    |> Enum.reject(fn {col, _cell} -> MapSet.member?(hidden, col) end)
  end

  defp table_visible?(_table, ""), do: true

  defp table_visible?(table, query),
    do: String.contains?(String.downcase(table), String.downcase(query))

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp parse_column_list(value) do
    value
    |> to_string()
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp clear_error(socket), do: assign(socket, :error, nil)

  defp stage_existing_row(socket, params, row, cols, pks, col_meta) do
    # Only send columns whose submitted value actually differs from the row's
    # current value, so untouched fields (e.g. a microsecond-precision
    # timestamptz the input rendered as ms) don't round-trip through
    # truncation.
    submitted = params |> Map.drop(["_index", "_target"]) |> Map.drop(pks)
    fks = socket.assigns.fk_options

    changes =
      submitted |> Enum.flat_map(&diff_field(&1, row, cols, col_meta, fks)) |> Map.new()

    case validate_json_changes(changes, col_meta) do
      :ok ->
        change = %{action: :update, changes: changes, key: pk_key(row, cols, pks, col_meta)}
        reverted = Map.keys(submitted) -- Map.keys(changes)
        pending = upsert_pending_change(socket.assigns.pending_changes, change, reverted)

        {:noreply,
         socket
         |> assign(
           editing: nil,
           pending_changes: pending,
           show_pending_sql: pending != [] and socket.assigns.show_pending_sql
         )
         |> clear_error()}

      {:error, reason} ->
        {:noreply, assign(socket, :error, reason)}
    end
  end

  defp validate_json_changes(changes, col_meta) do
    Enum.reduce_while(changes, :ok, fn {col, value}, :ok ->
      type = col_meta[col] && col_meta[col][:type]

      if type in ["json", "jsonb"] and not is_nil(value) do
        case Jason.decode(to_string(value)) do
          {:ok, _decoded} ->
            {:cont, :ok}

          {:error, error} ->
            {:halt, {:error, "Invalid JSON in #{col}: #{Exception.message(error)}"}}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  # Returns `[{col, value}]` (or `[]`) for a submitted form field, only when
  # the user actually changed it relative to the row's current display.
  defp diff_field({col, submitted}, row, columns, col_meta, fk_options) do
    meta = col_meta[col]
    type = meta && meta[:type]

    cell = value_at(row, columns, col)
    kind = if fk_options[col], do: :fk, else: field_kind(meta, cell)

    original =
      case kind do
        k when k in [:date, :datetime, :time, :integer, :decimal] ->
          Coercion.control_value(cell, k)

        _ ->
          Coercion.edit_value(cell, type)
      end

    submitted = submitted || ""

    if changed?(kind, original, submitted) do
      [{col, blank_to_nil(submitted)}]
    else
      []
    end
  end

  # Whitespace-and-key-order-insensitive equality for JSON; semantic numeric
  # equality for decimals (so `3.10` and `3.1` are the same); plain text
  # equality otherwise.
  defp changed?(:json, original, submitted) do
    case {Jason.decode(original), Jason.decode(submitted)} do
      {{:ok, a}, {:ok, b}} -> a != b
      _ -> original != submitted
    end
  end

  defp changed?(:decimal, original, submitted) do
    with true <- original != submitted,
         {a, ""} <- Decimal.parse(original),
         {b, ""} <- Decimal.parse(submitted) do
      not Decimal.equal?(a, b)
    else
      _ -> original != submitted
    end
  end

  # A textarea hands line breaks back as LF or CRLF whatever the cell held.
  defp changed?(_kind, original, submitted),
    do: String.replace(original, ~r/\r\n?/, "\n") != String.replace(submitted, ~r/\r\n?/, "\n")

  # The control a cell is edited with. field_input/1 and diff_field/5 share it,
  # so the diff compares against what the control really showed.
  defp field_kind(meta, value) do
    kind =
      cond do
        meta && meta[:enum_values] -> :enum
        meta -> Coercion.input_type(meta.type)
        true -> :text
      end

    # A number input blanks what it cannot parse (NaN, Infinity) and would
    # submit it as NULL, so those values get a text input.
    if kind in [:integer, :decimal] and
         not (Coercion.control_value(value, kind) =~ ~r/^(-?\d+(\.\d+)?([eE][-+]?\d+)?)?$/),
       do: :text,
       else: kind
  end

  defp pk_key(row, columns, primary_keys, col_meta) do
    Map.new(primary_keys, fn pk ->
      type = col_meta[pk] && col_meta[pk][:type]
      {pk, Coercion.edit_value(value_at(row, columns, pk), type)}
    end)
  end

  defp value_at(row, columns, col) do
    case Enum.find_index(columns, &(&1 == col)) do
      nil -> nil
      idx -> Enum.at(row, idx)
    end
  end

  defp total_pages(nil, _), do: nil
  defp total_pages(count, _) when count <= 0, do: 1
  defp total_pages(count, size), do: div(count - 1, size) + 1

  defp page_label(page, nil, _kind), do: "Page #{page + 1}"
  defp page_label(page, pages, _kind), do: "Page #{page + 1} of #{pages}"

  defp next_disabled?(_page, _pages, :none, rows, size), do: length(rows) < size
  defp next_disabled?(page, pages, _kind, _rows, _size), do: page + 1 >= pages

  defp humanize(reason) when is_binary(reason), do: reason
  defp humanize(:no_primary_key), do: "This table has no primary key, so rows cannot be edited."
  defp humanize(:key_mismatch), do: "Could not match the row's primary key."
  defp humanize(:no_fields), do: "Nothing to save."
  defp humanize(:no_key), do: "Cannot identify the row to update."
  defp humanize(:no_rows), do: "No rows selected."
  # Anything else (incl. a raw %DBConnection.ConnectionError{} reaching us from a
  # load path) goes through the shared humanizer — never inspect a struct.
  defp humanize(reason), do: Lantern.Errors.humanize(reason)

  # The first column of a brand-new table defaults to an auto-incrementing
  # primary key; subsequent rows start as plain nullable text.
  defp empty_column(:first),
    do: %{
      name: "id",
      type: "bigserial",
      nullable: false,
      primary_key: true,
      length: "",
      scale: ""
    }

  defp empty_column(:more),
    do: %{name: "", type: "text", nullable: true, primary_key: false, length: "", scale: ""}

  # Parses the nested `col[i][...]` params of the create-table form back into an
  # ordered list of column specs.
  defp parse_columns(%{"col" => cols}) when is_map(cols) do
    cols
    |> Enum.flat_map(fn {idx, attrs} ->
      case parse_index(idx) do
        {:ok, idx} -> [{idx, attrs}]
        :error -> []
      end
    end)
    |> Enum.sort_by(fn {idx, _attrs} -> idx end)
    |> Enum.map(fn {_idx, attrs} ->
      %{
        name: Map.get(attrs, "name", ""),
        type: ddl_type(attrs),
        nullable: Map.get(attrs, "nullable", "true") == "true",
        primary_key: Map.get(attrs, "primary_key", "false") == "true",
        length: Map.get(attrs, "length", ""),
        scale: Map.get(attrs, "scale", "")
      }
    end)
  end

  defp parse_columns(_), do: []

  defp base_type(type) when is_binary(type), do: type |> String.split("(", parts: 2) |> hd()
  defp base_type(_), do: "text"

  defp ddl_type(attrs) do
    base = Map.get(attrs, "type", "text")
    length = attrs |> Map.get("length", "") |> to_string() |> String.trim()
    scale = attrs |> Map.get("scale", "") |> to_string() |> String.trim()

    cond do
      length == "" -> base
      scale == "" -> "#{base}(#{length})"
      true -> "#{base}(#{length},#{scale})"
    end
  end

  # Curated type menu — every value passes Lantern.SQL.validate_type/1, so the
  # picker can't produce a rejected type. Listed explicitly (not ~w) so the
  # multi-word "double precision" stays a single option.
  defp type_options do
    [
      "text",
      "varchar",
      "character varying",
      "char",
      "integer",
      "bigint",
      "smallint",
      "serial",
      "bigserial",
      "numeric",
      "decimal",
      "real",
      "double precision",
      "boolean",
      "uuid",
      "json",
      "jsonb",
      "date",
      "time",
      "timestamp",
      "timestamptz",
      "bytea",
      "inet"
    ]
  end

  # Re-lists tables after a structural change and re-selects sensibly: the named
  # table if it still exists (create/rename), otherwise the first remaining one
  # (drop). Resets the per-table view so stale sort/filter/page state can't leak.
  defp reload_tables(socket, prefer) do
    case load_table_list(socket.assigns.source, socket.assigns.selected_schema) do
      {:ok, tables, table_stats, views, enums} ->
        selected = if prefer && prefer in tables, do: prefer, else: List.first(tables)

        socket =
          socket
          |> assign(
            tables: tables,
            table_stats: table_stats,
            views: views,
            enums: enums,
            selected_table: selected,
            dialog: nil,
            sort_by: nil,
            sort_dir: :asc,
            where_clause: "",
            page: 0,
            selected: MapSet.new(),
            editing: nil,
            inserting: false
          )
          |> clear_error()

        if selected do
          socket |> load_schema() |> load_rows()
        else
          assign(socket,
            columns: [],
            primary_keys: [],
            fk_options: %{},
            col_meta: %{},
            rows: [],
            count: 0,
            result_columns: []
          )
        end

      {:error, reason} ->
        assign(socket, :error, humanize(reason))
    end
  end

  defp table_size_title(nil), do: nil

  defp table_size_title(stat) do
    "Total #{stat.total_size} · Table #{stat.table_size} · Indexes #{stat.index_size}"
  end

  # ---------------------------------------------------------------------------
  # Render
  # ---------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    blocked? = write_blocked?(assigns)
    is_view? = assigns.selected_table in assigns.views
    filtered_tables = Enum.filter(assigns.tables, &table_visible?(&1, assigns.table_search))
    filtered_views = Enum.filter(assigns.views, &table_visible?(&1, assigns.table_search))

    assigns =
      assign(assigns,
        write_blocked?: blocked?,
        is_view?: is_view?,
        filtered_tables: filtered_tables,
        filtered_views: filtered_views,
        total_relation_count: length(assigns.tables) + length(assigns.views),
        visible_relation_count: length(filtered_tables) + length(filtered_views),
        editable: assigns.primary_keys != [] and not blocked? and not is_view?,
        insertable: assigns.result_columns != [] and not blocked? and not is_view?,
        sql_enabled?: assigns.allow_sql_workspace and assigns.sql_mode != :off,
        active_filters: safe_filters(assigns.safe_filters),
        pages: total_pages(assigns.count, assigns.page_size),
        visible_result_columns: visible_columns(assigns.result_columns, assigns.hidden_columns),
        sql_error_token: sql_error_token(assigns.sql_error)
      )

    ~H"""
    <div
      id={@dom_id}
      class={[
        "lantern",
        @class,
        @fullscreen && "lt-fullscreen",
        @lockable and not @locked and not @read_only && "lt-unlocked"
      ]}
      data-storage-key={@storage_key}
      data-theme={@theme}
      style={root_style(@editor_font_size, @style)}
      role="region"
      aria-label={@title}
      phx-hook="LanternGrid"
      data-table={@selected_table}
      phx-window-keydown={@fullscreen && "exit_fullscreen"}
      phx-key="Escape"
      phx-target={@myself}
    >
      <div class={["lt-ws", not @sidebar_open && "lt-noside"]}>
        <aside :if={@sidebar_open} class={["lt-sidebar", @mobile_nav_open && "lt-mobile-open"]}>
          <div class="lt-sidetop">
            <div class="lt-side-row">
              <form :if={@schemas != []} phx-change="select_schema" phx-target={@myself} class="lt-schema-form">
                <select
                  id={"#{@dom_id}-schema"}
                  name="schema"
                  class="lt-input lt-schema-select"
                  aria-label="Schema"
                >
                  <option :for={schema <- @schemas} value={schema} selected={schema == @selected_schema}>
                    {schema}
                  </option>
                </select>
              </form>
              <button
                :if={not @write_blocked?}
                type="button"
                class="lt-btn lt-btn-ic"
                phx-click="open_create_table"
                phx-target={@myself}
                title="New table"
                aria-label="New table"
              >
                <.icon name="hero-plus" class="lt-icon" />
              </button>
            </div>

            <form phx-change="search_tables" phx-target={@myself} class="lt-search-form lt-hide-s">
              <label class="lt-search">
                <.icon name="hero-magnifying-glass" class="lt-icon" />
                <input
                  type="search"
                  name="q"
                  value={@table_search}
                  placeholder="Search tables"
                  aria-label="Search tables"
                  class="lt-input"
                />
              </label>
            </form>

            <div class="lt-mobile-bar lt-only-s">
              <form phx-change="mobile_pick" phx-target={@myself} class="lt-mobile-pick-form">
                <select name="target" class="lt-input lt-mono" aria-label="Table or SQL">
                  <option :if={@sql_enabled?} value="sql" selected={@active_view == :sql}>SQL</option>
                  <option
                    :for={t <- @tables ++ @views}
                    value={t}
                    selected={@active_view != :sql and t == @selected_table}
                  >
                    {t}
                  </option>
                </select>
              </form>
              <button
                type="button"
                class={["lt-btn lt-btn-ic", @mobile_nav_open && "lt-btn-on"]}
                phx-click="toggle_mobile_nav"
                phx-target={@myself}
                aria-expanded={to_string(@mobile_nav_open)}
                aria-label="Browse tables, enums and queries"
                title="Browse tables, enums and queries"
              >
                <.icon name="hero-bars-3" class="lt-icon" />
              </button>
            </div>
          </div>

          <div class="lt-sidebar-list">
            <form phx-change="search_tables" phx-target={@myself} class="lt-search-form lt-only-s lt-mobile-search">
              <label class="lt-search">
                <.icon name="hero-magnifying-glass" class="lt-icon" />
                <input
                  type="search"
                  name="q"
                  value={@table_search}
                  placeholder="Search tables"
                  aria-label="Search tables"
                  class="lt-input"
                />
              </label>
            </form>

            <div class="lt-cap">
              <span>Tables</span>
              <span class="lt-sp"></span>
              <span :if={@total_relation_count > 0} class="lt-num">
                {@visible_relation_count} of {@total_relation_count}
              </span>
            </div>

            <button
              :for={t <- @filtered_tables}
              type="button"
              class={["lt-table-item", @active_view not in [:sql, :new_table] and t == @selected_table && "lt-active"]}
              aria-current={@active_view not in [:sql, :new_table] and t == @selected_table && "true"}
              phx-click="select_table"
              phx-value-table={t}
              phx-target={@myself}
              title={table_size_title(@table_stats[t])}
            >
              <.icon name="hero-table-cells" class="lt-icon" />
              <span class="lt-table-name lt-mono">{t}</span>
              <span :if={@table_stats[t]} class="lt-ct lt-num">
                {format_number(@table_stats[t].estimated_rows)}
              </span>
            </button>

            <button
              :for={v <- @filtered_views}
              type="button"
              class={["lt-table-item", @active_view not in [:sql, :new_table] and v == @selected_table && "lt-active"]}
              aria-current={@active_view not in [:sql, :new_table] and v == @selected_table && "true"}
              phx-click="select_table"
              phx-value-table={v}
              phx-target={@myself}
            >
              <.icon name="hero-eye" class="lt-icon" />
              <span class="lt-table-name lt-mono">{v}</span>
              <span class="lt-ct">View</span>
            </button>

            <div :if={@visible_relation_count == 0 and @total_relation_count > 0} class="lt-cap">
              No table has that name.
            </div>

            <button
              :if={@enums != []}
              type="button"
              class="lt-cap lt-fold"
              phx-click="toggle_enums"
              phx-target={@myself}
              aria-expanded={to_string(@enums_open)}
            >
              <.icon
                name={if @enums_open, do: "hero-chevron-down", else: "hero-chevron-right"}
                class="lt-icon lt-icon-xs"
              />
              <span>Enums</span>
              <span class="lt-sp"></span>
              <span class="lt-num">{length(@enums)}</span>
            </button>
            <div :if={@enums_open} :for={enum <- @enums} class="lt-enum">
              <span class="lt-mono">{enum.name}</span>
              <span class="lt-mu">{Enum.join(enum.values, ", ")}</span>
            </div>

            <div :if={@sql_enabled?} class="lt-cap lt-cap-gap">Queries</div>
            <button
              :if={@sql_enabled?}
              type="button"
              class={["lt-table-item", @active_view == :sql && "lt-active"]}
              aria-current={@active_view == :sql && "true"}
              phx-click="set_view"
              phx-value-view="sql"
              phx-target={@myself}
            >
              <.icon name="hero-command-line" class="lt-icon" />
              <span class="lt-table-name">SQL</span>
            </button>

            <div
              :if={@sql_enabled?}
              :for={{query, i} <- Enum.with_index(@saved_queries)}
              class="lt-saved-row"
            >
              <button
                type="button"
                class="lt-table-item lt-table-item-indent"
                phx-click="load_sql_query"
                phx-value-index={i}
                phx-target={@myself}
              >
                <span class="lt-table-name lt-mu">{query.name}</span>
              </button>
              <button
                type="button"
                class="lt-btn lt-btn-ghost lt-btn-ic"
                phx-click="delete_sql_query"
                phx-value-index={i}
                phx-target={@myself}
                aria-label={"Delete saved query #{query.name}"}
              >
                <.icon name="hero-x-mark" class="lt-icon" />
              </button>
            </div>

            <div :if={@sql_enabled? and @sql_history != []} class="lt-cap">History</div>
            <button
              :if={@sql_enabled?}
              :for={{sql, i} <- Enum.with_index(@sql_history)}
              type="button"
              class="lt-table-item lt-table-item-indent"
              phx-click="load_sql_history"
              phx-value-index={i}
              phx-target={@myself}
              title={sql}
            >
              <span class="lt-table-name lt-mono lt-mu">
                {sql |> String.replace(~r/\s+/, " ") |> String.slice(0, 80)}
              </span>
            </button>
          </div>
        </aside>

        <div class="lt-main">
          <div :if={@error} class="lt-error" role="alert">{@error}</div>

          <%= cond do %>
            <% @active_view == :sql and @sql_enabled? -> %>
              <.sql_view
                dom_id={@dom_id}
                sidebar_open={@sidebar_open}
                write_blocked?={@write_blocked?}
                sql_mode={@sql_mode}
                target_label={@target_label}
                lockable={@lockable}
                locked={@locked}
                can_unlock={@can_unlock}
                read_only={@read_only}
                show_row_count={@show_row_count}
                bytea_display={@bytea_display}
                editor_font_size={@editor_font_size}
                fullscreen={@fullscreen}
                sql_text={@sql_text}
                sql_error={@sql_error}
                sql_error_token={@sql_error_token}
                sql_columns={@sql_columns}
                sql_rows={@sql_rows}
                sql_truncated={@sql_truncated}
                sql_duration_ms={@sql_duration_ms}
                sql_query_name={@sql_query_name}
                sql_chart_open={@sql_chart_open}
                chart_kind={@chart_kind}
                editor_context={sql_editor_context(assigns)}
                myself={@myself}
              />
            <% @active_view == :new_table and not @write_blocked? -> %>
              <.new_table_view
                selected_schema={@selected_schema}
                new_table_name={@new_table_name}
                new_columns={@new_columns}
                lockable={@lockable}
                locked={@locked}
                can_unlock={@can_unlock}
                read_only={@read_only}
                target_label={@target_label}
                show_row_count={@show_row_count}
                bytea_display={@bytea_display}
                editor_font_size={@editor_font_size}
                fullscreen={@fullscreen}
                myself={@myself}
              />
            <% is_nil(@selected_table) -> %>
              <div class="lt-toolbar">
                <button
                  type="button"
                  class="lt-btn lt-btn-ghost lt-btn-ic lt-hide-s"
                  phx-click="toggle_sidebar"
                  phx-target={@myself}
                  aria-pressed={to_string(@sidebar_open)}
                  aria-label={if @sidebar_open, do: "Hide the tables", else: "Show the tables"}
                >
                  <.icon name="hero-bars-3" class="lt-icon" />
                </button>
                <h2 class="lt-tool-title">{@title}</h2>
                <span class="lt-sp"></span>
                <.lock_button
                  lockable={@lockable}
                  locked={@locked}
                  can_unlock={@can_unlock}
                  read_only={@read_only}
                  target_label={@target_label}
                  myself={@myself}
                />
                <.frame_controls
                  show_row_count={@show_row_count}
                  bytea_display={@bytea_display}
                  editor_font_size={@editor_font_size}
                  fullscreen={@fullscreen}
                  myself={@myself}
                />
              </div>
              <div class="lt-empty">
                <b>No table selected</b>
                <p>Select a table from the list to browse its rows.</p>
              </div>
            <% @active_view == :structure -> %>
              <.structure_view
                selected_schema={@selected_schema}
                selected_table={@selected_table}
                is_view?={@is_view?}
                renaming_table={@renaming_table}
                sidebar_open={@sidebar_open}
                write_blocked?={@write_blocked?}
                table_info={@table_info}
                columns={@columns}
                primary_keys={@primary_keys}
                count={@count}
                lockable={@lockable}
                locked={@locked}
                can_unlock={@can_unlock}
                read_only={@read_only}
                target_label={@target_label}
                show_row_count={@show_row_count}
                bytea_display={@bytea_display}
                editor_font_size={@editor_font_size}
                fullscreen={@fullscreen}
                myself={@myself}
              />
            <% true -> %>
              <div class="lt-toolbar">
                <button
                  type="button"
                  class="lt-btn lt-btn-ghost lt-btn-ic lt-hide-s"
                  phx-click="toggle_sidebar"
                  phx-target={@myself}
                  aria-pressed={to_string(@sidebar_open)}
                  aria-label={if @sidebar_open, do: "Hide the tables", else: "Show the tables"}
                  title={if @sidebar_open, do: "Hide the tables", else: "Show the tables"}
                >
                  <.icon name="hero-bars-3" class="lt-icon" />
                </button>

                <form
                  :if={@renaming_table}
                  phx-submit="rename_table"
                  phx-target={@myself}
                  class="lt-acts"
                >
                  <input
                    type="text"
                    name="name"
                    value={@selected_table}
                    aria-label="Table name"
                    autocomplete="off"
                    class="lt-input lt-mono lt-rename-input"
                  />
                  <button type="submit" class="lt-btn">Rename</button>
                  <button
                    type="button"
                    class="lt-btn lt-btn-ghost"
                    phx-click="cancel_rename_table"
                    phx-target={@myself}
                  >
                    Cancel
                  </button>
                </form>
                <h2 :if={not @renaming_table} class="lt-tool-title lt-mono">{@selected_table}</h2>

                <div class="lt-seg" role="group" aria-label="Rows or structure">
                  <button
                    type="button"
                    aria-pressed="true"
                    phx-click="set_view"
                    phx-value-view="data"
                    phx-target={@myself}
                  >
                    Rows
                  </button>
                  <button
                    type="button"
                    aria-pressed="false"
                    phx-click="set_view"
                    phx-value-view="structure"
                    phx-target={@myself}
                  >
                    Structure
                  </button>
                </div>

                <span
                  :for={{f, idx} <- Enum.with_index(@safe_filters)}
                  :if={is_binary(f.column) and f.column != ""}
                  class="lt-chip"
                >
                  <span>
                    {f.column} {filter_op_label(f.op)}{if f.op in ["is_null", "is_not_null"], do: "", else: " “#{f.value}”"}
                  </span>
                  <button
                    type="button"
                    phx-click="remove_safe_filter"
                    phx-value-index={idx}
                    phx-target={@myself}
                    aria-label={"Remove the filter on #{f.column}"}
                  >
                    <.icon name="hero-x-mark" class="lt-icon lt-icon-xs" />
                  </button>
                </span>

                <details :if={!@allow_raw_filter} class="lt-menu">
                  <summary class="lt-btn lt-btn-ghost">
                    <.icon name="hero-funnel" class="lt-icon" /> Filter
                  </summary>
                  <div class="lt-menu-panel lt-menu-panel-left lt-filter-pop">
                    <form phx-submit="add_filter_chip" phx-target={@myself} class="lt-filter-pop-form">
                      <select name="column" class="lt-input" aria-label="Filter column">
                        <option :for={col <- @result_columns} value={col}>{col}</option>
                      </select>
                      <select name="op" class="lt-input" aria-label="How to compare">
                        <option value="contains">contains</option>
                        <option value="eq">equals</option>
                        <option value="neq">not equals</option>
                        <option value="gt">greater than</option>
                        <option value="lt">less than</option>
                        <option value="is_null">is null</option>
                        <option value="is_not_null">is not null</option>
                      </select>
                      <input
                        type="text"
                        name="value"
                        placeholder="Value"
                        aria-label="Value"
                        class="lt-input"
                      />
                      <div class="lt-acts">
                        <button type="submit" class="lt-btn lt-btn-dark">Add filter</button>
                        <button
                          :if={@active_filters != []}
                          type="button"
                          class="lt-btn lt-btn-ghost"
                          phx-click="clear_safe_filters"
                          phx-target={@myself}
                        >
                          Clear {length(@active_filters)}
                        </button>
                      </div>
                    </form>
                  </div>
                </details>

                <form
                  :if={@allow_raw_filter}
                  phx-change="filter"
                  phx-submit="filter"
                  phx-target={@myself}
                  class="lt-raw-filter-form"
                >
                  <input
                    type="text"
                    name="where_clause"
                    value={@where_clause}
                    phx-debounce="400"
                    placeholder="WHERE condition, e.g. status = 'active'"
                    aria-label="SQL WHERE filter"
                    class="lt-input lt-mono lt-raw-filter-input"
                  />
                </form>

                <span class="lt-sp"></span>

                <details :if={MapSet.size(@selected) > 0} class="lt-menu">
                  <summary class="lt-btn">
                    Selected <span class="lt-ct">{MapSet.size(@selected)}</span>
                    <.icon name="hero-chevron-down" class="lt-icon lt-icon-xs" />
                  </summary>
                  <div class="lt-menu-panel">
                    <button type="button" class="lt-menu-item" phx-click="copy_selected_json" phx-target={@myself}>
                      Copy selected as JSON
                    </button>
                    <button type="button" class="lt-menu-item" phx-click="export_selected" phx-value-format="json" phx-target={@myself}>
                      Export selected as JSON
                    </button>
                    <button type="button" class="lt-menu-item" phx-click="export_selected" phx-value-format="csv" phx-target={@myself}>
                      Export selected as CSV
                    </button>
                    <hr :if={@editable} class="lt-menu-hr" />
                    <button
                      :if={@editable}
                      type="button"
                      class="lt-menu-item lt-menu-item-danger"
                      phx-click="delete_selected"
                      phx-target={@myself}
                    >
                      Delete {MapSet.size(@selected)} {if MapSet.size(@selected) == 1, do: "row", else: "rows"}
                    </button>
                  </div>
                </details>

                <button
                  :if={@insertable}
                  type="button"
                  class="lt-btn"
                  phx-click="new_row"
                  phx-target={@myself}
                >
                  <.icon name="hero-plus" class="lt-icon" /> New row
                </button>

                <details class="lt-menu">
                  <summary class="lt-btn lt-btn-ghost lt-btn-ic" title="Columns" aria-label="Columns">
                    <.icon name="hero-view-columns" class="lt-icon" />
                  </summary>
                  <div class="lt-menu-panel lt-columns-panel">
                    <button type="button" class="lt-menu-item" phx-click="show_all_columns" phx-target={@myself}>
                      Show all
                    </button>
                    <hr class="lt-menu-hr" />
                    <label :for={col <- @result_columns} class="lt-menu-check">
                      <input
                        type="checkbox"
                        class="lt-ck"
                        checked={not MapSet.member?(@hidden_columns, col)}
                        phx-click="toggle_column"
                        phx-value-column={col}
                        phx-target={@myself}
                      />
                      <span>{col}</span>
                    </label>
                  </div>
                </details>

                <.table_menu
                  write_blocked?={@write_blocked?}
                  is_view?={@is_view?}
                  myself={@myself}
                />

                <button
                  type="button"
                  class="lt-btn lt-btn-ghost lt-btn-ic"
                  phx-click="refresh"
                  phx-target={@myself}
                  title="Refresh"
                  aria-label="Refresh"
                >
                  <.icon name="hero-arrow-path" class="lt-icon" />
                </button>

                <.lock_button
                  lockable={@lockable}
                  locked={@locked}
                  can_unlock={@can_unlock}
                  read_only={@read_only}
                  target_label={@target_label}
                  myself={@myself}
                />

                <.frame_controls
                  show_row_count={@show_row_count}
                  bytea_display={@bytea_display}
                  editor_font_size={@editor_font_size}
                  fullscreen={@fullscreen}
                  myself={@myself}
                />
              </div>

              <div :if={@insertable and not @editable} class="lt-note-bar">
                This table has no primary key — you can add rows, but existing rows cannot be edited or deleted.
              </div>

              <% column_chart_points =
                if @chart_column,
                  do:
                    chart_points_from_column(
                      @chart_column,
                      @chart_label_column,
                      @result_columns,
                      @rows,
                      @primary_keys
                    ),
                  else: [] %>
              <.chart_render
                :if={column_chart_points != []}
                points={column_chart_points}
                kind={@chart_kind}
                title={"Rows shown, by #{@chart_column}"}
                label_options={Enum.reject(@result_columns, &(&1 == @chart_column))}
                label_column={@chart_label_column}
                on_label="set_chart_label"
                myself={@myself}
                on_close="chart_column"
                close_value={@chart_column}
              />

              <div class={["lt-split", @open_row != nil and Enum.at(@rows, @open_row) != nil && "lt-split-open"]}>
                <div id={"#{@dom_id}-grid"} class="lt-grid">
                  <table class="lt-table" aria-label={"#{@selected_table} rows"}>
                    <thead>
                      <tr>
                        <th class="lt-check">
                          <input
                            type="checkbox"
                            class="lt-ck"
                            phx-click="toggle_all"
                            phx-target={@myself}
                            checked={MapSet.size(@selected) == length(@rows) and @rows != []}
                            aria-label="Select every row shown"
                          />
                        </th>
                        <th
                          :for={col <- @visible_result_columns}
                          data-col={col}
                          aria-sort={@sort_by == col && if(@sort_dir == :asc, do: "ascending", else: "descending")}
                          class={["lt-th", numeric_col?(@col_meta[col]) && "lt-th-num"]}
                        >
                          <div class="lt-th-top">
                            <span
                              class="lt-sort"
                              phx-click="sort_column"
                              phx-value-column={col}
                              phx-target={@myself}
                            >
                              <span :if={col in @primary_keys} class="lt-pk-icon" title="Primary key">
                                <.icon name="hero-key" class="lt-icon lt-icon-xs" />
                              </span>
                              <span>{col}</span>
                              <span :if={@sort_by == col} class="lt-sort-dir">
                                {if @sort_dir == :asc, do: "↑", else: "↓"}
                              </span>
                            </span>
                            <button
                              :if={numeric_col?(@col_meta[col])}
                              type="button"
                              class={["lt-th-chart", @chart_column == col && "lt-th-chart-on"]}
                              phx-click="chart_column"
                              phx-value-column={col}
                              phx-target={@myself}
                              title={if @chart_column == col, do: "Hide chart", else: "Quick chart of #{col}"}
                              aria-label={if @chart_column == col, do: "Hide chart for #{col}", else: "Quick chart of #{col}"}
                              aria-pressed={to_string(@chart_column == col)}
                            >
                              <.icon name="hero-chart-bar" class="lt-icon lt-icon-xs" />
                            </button>
                          </div>
                          <small :if={@col_meta[col]} class="lt-th-type">
                            {@col_meta[col].type}{if @col_meta[col].fk, do: " → #{@col_meta[col].fk.table}", else: ""}
                          </small>
                          <span class="lt-resize" data-col={col} title="Drag to resize" />
                        </th>
                        <th class="lt-th-actions">
                          <span class="lt-sr-only">Row actions</span>
                        </th>
                      </tr>
                    </thead>
                    <tbody>
                      <tr :if={@inserting} class="lt-row lt-row-insert">
                        <td class="lt-check"></td>
                        <td :for={col <- @visible_result_columns} class="lt-td-edit">
                          <.field_input
                            form={"#{@dom_id}-insert"}
                            name={col}
                            col={@col_meta[col]}
                            fk={@fk_options[col]}
                            value={nil}
                          />
                        </td>
                        <td class="lt-td-actions lt-td-insert-actions">
                          <form
                            id={"#{@dom_id}-insert"}
                            phx-submit="save_insert"
                            phx-target={@myself}
                            class="lt-rowform"
                          >
                            <button
                              type="submit"
                              class="lt-btn lt-btn-ghost lt-btn-ic lt-iconbtn-save"
                              title="Save row"
                              aria-label="Save row"
                            >
                              <.icon name="hero-check" class="lt-icon" />
                            </button>
                            <button
                              type="button"
                              phx-click="cancel_insert"
                              phx-target={@myself}
                              class="lt-btn lt-btn-ghost lt-btn-ic"
                              title="Cancel new row"
                              aria-label="Cancel new row"
                            >
                              <.icon name="hero-x-mark" class="lt-icon" />
                            </button>
                          </form>
                        </td>
                      </tr>

                      <tr
                        :for={{row, index} <- Enum.with_index(@rows)}
                        class={[
                          "lt-row",
                          pending_deleted_row?(@pending_changes, row, @result_columns, @primary_keys, @col_meta) && "lt-row-deleted"
                        ]}
                        aria-selected={to_string(@open_row == index)}
                      >
                        <% row_edits = pending_update_for_row(@pending_changes, row, @result_columns, @primary_keys, @col_meta) %>
                        <td class="lt-check">
                          <input
                            type="checkbox"
                            class="lt-ck"
                            phx-click="toggle_row"
                            phx-value-index={index}
                            phx-target={@myself}
                            checked={MapSet.member?(@selected, index)}
                            aria-label={"Select row #{index + 1}"}
                          />
                        </td>

                        <td
                          :for={{col, cell} <- visible_cells(row, @result_columns, @hidden_columns)}
                          data-col={col}
                          data-fk={fk_clickable?(@col_meta[col], cell) && "1"}
                          data-fk-value={fk_clickable?(@col_meta[col], cell) && Coercion.edit_value(cell, @col_meta[col] && @col_meta[col].type)}
                          phx-click="open_row"
                          phx-value-index={index}
                          phx-target={@myself}
                          class={[
                            "lt-td",
                            cell_type_class(if(Map.has_key?(row_edits, col), do: row_edits[col], else: cell), @col_meta[col]),
                            Map.has_key?(row_edits, col) && "lt-cell-edited",
                            col in @primary_keys && "lt-cell-pk"
                          ]}
                        >
                          <% display_val = if Map.has_key?(row_edits, col), do: row_edits[col], else: cell %>
                          <button
                            :if={fk_clickable?(@col_meta[col], display_val) and not Map.has_key?(row_edits, col)}
                            type="button"
                            class="lt-fk-link"
                            phx-click="open_fk"
                            phx-value-column={col}
                            phx-value-value={Coercion.edit_value(display_val, @col_meta[col] && @col_meta[col].type)}
                            phx-target={@myself}
                            title="Open the row this points to"
                          >
                            {render_cell(display_val, @col_meta[col], @bytea_display)}
                          </button>
                          <span :if={not (fk_clickable?(@col_meta[col], display_val) and not Map.has_key?(row_edits, col))}>
                            {render_cell(display_val, @col_meta[col], @bytea_display)}
                          </span>
                        </td>

                        <td class="lt-td-actions">
                          <button
                            type="button"
                            phx-click="open_row"
                            phx-value-index={index}
                            phx-target={@myself}
                            class="lt-btn lt-btn-ghost lt-btn-ic"
                            aria-label={if @editable, do: "Open and edit row #{index + 1}", else: "Open row #{index + 1}"}
                            title={if @editable, do: "Open and edit", else: "Open row"}
                          >
                            <.icon
                              name={if @editable, do: "hero-pencil", else: "hero-chevron-right"}
                              class="lt-icon lt-icon-sm"
                            />
                          </button>
                        </td>
                      </tr>
                    </tbody>
                  </table>

                  <div :if={@rows == [] and not @inserting} class="lt-empty">
                    <b>{if @active_filters != [] or @where_clause != "", do: "No rows match", else: "No rows"}</b>
                    <p :if={@active_filters != [] or @where_clause != ""}>
                      {@selected_table} has no rows matching these filters.
                    </p>
                    <button
                      :if={@active_filters != []}
                      type="button"
                      class="lt-btn"
                      phx-click="clear_safe_filters"
                      phx-target={@myself}
                    >
                      Clear the filters
                    </button>
                  </div>
                </div>

                <.row_panel
                  :if={@open_row != nil and Enum.at(@rows, @open_row) != nil}
                  dom_id={@dom_id}
                  table={@selected_table}
                  row_index={@open_row}
                  row={Enum.at(@rows, @open_row)}
                  result_columns={@result_columns}
                  primary_keys={@primary_keys}
                  col_meta={@col_meta}
                  fk_options={@fk_options}
                  bytea_display={@bytea_display}
                  editable={@editable}
                  pending_edits={pending_update_for_row(@pending_changes, Enum.at(@rows, @open_row), @result_columns, @primary_keys, @col_meta)}
                  myself={@myself}
                />
              </div>

              <div :if={@pending_changes != [] and @show_pending_sql} class="lt-pending-list">
                <div :for={{change, i} <- Enum.with_index(@pending_changes)} class="lt-pending-sql-row">
                  <code>{pending_change_sql(change, @selected_schema, @selected_table)}</code>
                  <button
                    type="button"
                    class="lt-btn lt-btn-ghost lt-btn-ic"
                    phx-click="remove_pending"
                    phx-value-index={i}
                    phx-target={@myself}
                    aria-label="Remove this change"
                  >
                    <.icon name="hero-x-mark" class="lt-icon" />
                  </button>
                </div>
              </div>

              <div :if={@pending_changes != []} class="lt-pending-bar" role="status">
                <span>
                  <b>{length(@pending_changes)} {if length(@pending_changes) == 1, do: "change", else: "changes"}</b>{target_suffix(@target_label, "in")}, not written yet. They are written together or not at all.
                </span>
                <span class="lt-sp"></span>
                <button
                  type="button"
                  class="lt-btn lt-btn-ghost"
                  aria-pressed={to_string(@show_pending_sql)}
                  phx-click="toggle_pending_sql"
                  phx-target={@myself}
                >
                  Review the SQL
                </button>
                <button type="button" class="lt-btn" phx-click="discard_pending" phx-target={@myself}>
                  Discard
                </button>
                <button type="button" class="lt-btn lt-btn-go" phx-click="apply_pending" phx-target={@myself}>
                  Write {length(@pending_changes)} {if length(@pending_changes) == 1, do: "change", else: "changes"}{target_suffix(@target_label, "to")}
                </button>
              </div>

              <div class="lt-footer">
                <span class="lt-num">
                  {range_label(@page, @page_size, @rows, @count, @count_kind, @is_view?)}
                </span>
                <span :if={@notice} class="lt-hide-s">{@notice}</span>
                <span class="lt-sp"></span>
                <div class="lt-pager">
                  <button
                    type="button"
                    class="lt-btn lt-btn-ghost"
                    phx-click="page"
                    phx-value-dir="prev"
                    phx-target={@myself}
                    disabled={@page == 0}
                  >
                    <.icon name="hero-chevron-left" class="lt-icon lt-icon-xs" /> Previous
                  </button>
                  <span class="lt-num">{page_label(@page, @pages, @count_kind)}</span>
                  <button
                    type="button"
                    class="lt-btn lt-btn-ghost"
                    phx-click="page"
                    phx-value-dir="next"
                    phx-target={@myself}
                    disabled={next_disabled?(@page, @pages, @count_kind, @rows, @page_size)}
                  >
                    Next <.icon name="hero-chevron-right" class="lt-icon lt-icon-xs" />
                  </button>
                </div>
              </div>
          <% end %>
        </div>
      </div>

      <.portal :if={@dialog == :unlock} id={"#{@dom_id}-unlock-portal"} target="body">
        <div class={["lantern lt-dialog-portal", @class]} data-theme={@theme} style={root_style(@editor_font_size, @style)}>
          <div class="lt-modal" role="alertdialog" aria-modal="true" aria-labelledby={"#{@dom_id}-unlock-title"}>
            <button type="button" class="lt-modal-backdrop" phx-click="close_dialog" phx-target={@myself} aria-label="Close" />
            <form phx-submit="unlock" phx-target={@myself} class="lt-modal-card">
              <h2 id={"#{@dom_id}-unlock-title"} class="lt-modal-title">
                Edit data{target_suffix(@target_label, "in")}?
              </h2>
              <p class="lt-modal-copy">
                <%= if is_binary(@confirm_unlock_text) and @confirm_unlock_text != "" do %>
                  {@target_label || @confirm_unlock_text} is protected. Changes here reach production at once.
                <% else %>
                  You can change rows, columns and tables{target_suffix(@target_label, "in")}. Row changes are not written until you press Write.
                <% end %>
              </p>
              <label :if={is_binary(@confirm_unlock_text) and @confirm_unlock_text != ""} class="lt-form-label">
                Type {@confirm_unlock_text} to go on
                <input type="text" name="confirm" autocomplete="off" class="lt-input" autofocus />
              </label>
              <div :if={@unlock_error} class="lt-error">{@unlock_error}</div>
              <div class="lt-acts">
                <button type="submit" class="lt-btn lt-btn-go">Unlock editing</button>
                <button type="button" class="lt-btn lt-btn-ghost" phx-click="close_dialog" phx-target={@myself}>
                  Cancel
                </button>
              </div>
            </form>
          </div>
        </div>
      </.portal>

      <.portal :if={@dialog == :drop_table} id={"#{@dom_id}-drop-portal"} target="body">
        <div class={["lantern lt-dialog-portal", @class]} data-theme={@theme} style={root_style(@editor_font_size, @style)}>
          <div class="lt-modal" role="alertdialog" aria-modal="true" aria-labelledby={"#{@dom_id}-drop-title"}>
            <button type="button" class="lt-modal-backdrop" phx-click="close_dialog" phx-target={@myself} aria-label="Close" />
            <form phx-submit="drop_table" phx-target={@myself} class="lt-modal-card">
              <h2 id={"#{@dom_id}-drop-title"} class="lt-modal-title">
                Drop table {@selected_table}?
              </h2>
              <p class="lt-modal-copy">
                The table and all its rows{target_suffix(@target_label, "in")} are deleted for good.
              </p>
              <label class="lt-form-label">
                Type {@selected_table} to confirm
                <input type="text" name="confirm" autocomplete="off" class="lt-input lt-mono" autofocus />
              </label>
              <div :if={@drop_error} class="lt-error">{@drop_error}</div>
              <div class="lt-acts">
                <button type="submit" class="lt-btn lt-btn-danger">Drop table</button>
                <button type="button" class="lt-btn lt-btn-ghost" phx-click="close_dialog" phx-target={@myself}>
                  Cancel
                </button>
              </div>
            </form>
          </div>
        </div>
      </.portal>

      <.portal :if={@sql_pending} id={"#{@dom_id}-confirm-portal"} target="body">
        <div class={["lantern lt-dialog-portal", @class]} data-theme={@theme} style={root_style(@editor_font_size, @style)}>
          <div class="lt-modal" role="alertdialog" aria-modal="true" aria-labelledby={"#{@dom_id}-confirm-title"} aria-describedby={"#{@dom_id}-confirm-desc"}>
            <button type="button" class="lt-modal-backdrop" phx-click="cancel_sql" phx-target={@myself} aria-label="Close" />
            <div class="lt-modal-card">
              <h2 id={"#{@dom_id}-confirm-title"} class="lt-modal-title">
                Run this{target_suffix(@target_label, "on")}?
              </h2>
              <p id={"#{@dom_id}-confirm-desc"} class="lt-modal-copy">
                It removes or changes data for good and cannot be undone.
              </p>
              <pre class="lt-code-preview">{@sql_pending}</pre>
              <div class="lt-acts">
                <button type="button" class="lt-btn lt-btn-danger" phx-click="confirm_sql" phx-target={@myself}>
                  Run anyway
                </button>
                <button type="button" class="lt-btn lt-btn-ghost" phx-click="cancel_sql" phx-target={@myself}>
                  Cancel
                </button>
              </div>
            </div>
          </div>
        </div>
      </.portal>
    </div>
    """
  end

  defp lock_button(assigns) do
    ~H"""
    <%= if @lockable and not @read_only do %>
      <%= if @locked do %>
        <button
          type="button"
          class="lt-btn lt-lock"
          phx-click="ask_unlock"
          phx-target={@myself}
          disabled={not @can_unlock}
          title={if @can_unlock, do: "Unlock editing", else: "Only managers can unlock editing"}
        >
          <.icon name="hero-lock-closed" class="lt-icon" />
          <span class="lt-hide-s">Read only</span>
        </button>
      <% else %>
        <button
          type="button"
          class="lt-btn lt-lock lt-lock-open"
          phx-click="lock"
          phx-target={@myself}
          title="Lock editing"
        >
          <.icon name="hero-lock-open" class="lt-icon" />
          <span class="lt-hide-s">Editing{if @target_label, do: " #{@target_label}", else: ""}</span>
        </button>
      <% end %>
    <% end %>
    """
  end

  defp frame_controls(assigns) do
    ~H"""
    <details class="lt-menu lt-settings-menu">
      <summary class="lt-btn lt-btn-ghost lt-btn-ic" title="Display settings" aria-label="Display settings">
        <.icon name="hero-cog-6-tooth" class="lt-icon" />
      </summary>
      <form phx-change="settings" phx-target={@myself} class="lt-menu-panel lt-settings-panel">
        <div class="lt-cap">Display settings</div>
        <label class="lt-menu-check">
          <input type="hidden" name="show_row_count" value="false" />
          <input type="checkbox" class="lt-ck" name="show_row_count" value="true" checked={@show_row_count} />
          <span>Exact row count</span>
        </label>
        <label class="lt-settings-field">
          <span>Bytea display</span>
          <select name="bytea_display" class="lt-input">
            <option value="hex" selected={@bytea_display == :hex}>Hex</option>
            <option value="utf8" selected={@bytea_display == :utf8}>UTF-8</option>
          </select>
        </label>
        <label class="lt-settings-field">
          <span>Editor font size</span>
          <select name="editor_font_size" class="lt-input">
            <option value="12px" selected={@editor_font_size == "12px"}>12px</option>
            <option value="14px" selected={@editor_font_size == "14px"}>14px</option>
            <option value="16px" selected={@editor_font_size == "16px"}>16px</option>
          </select>
        </label>
      </form>
    </details>
    <button
      type="button"
      class={["lt-btn lt-btn-ghost lt-btn-ic", @fullscreen && "lt-btn-on"]}
      phx-click="toggle_fullscreen"
      phx-target={@myself}
      aria-pressed={to_string(@fullscreen)}
      title={if @fullscreen, do: "Leave full screen (Esc)", else: "Full screen"}
      aria-label={if @fullscreen, do: "Leave full screen", else: "Full screen"}
    >
      <.icon
        name={if @fullscreen, do: "hero-arrows-pointing-in", else: "hero-arrows-pointing-out"}
        class="lt-icon"
      />
    </button>
    """
  end

  defp table_menu(assigns) do
    ~H"""
    <details class="lt-menu">
      <summary class="lt-btn lt-btn-ghost lt-btn-ic" title="Table actions" aria-label="Table actions">
        <.icon name="hero-ellipsis-vertical" class="lt-icon" />
      </summary>
      <div class="lt-menu-panel">
        <button type="button" class="lt-menu-item" phx-click="export" phx-value-format="json" phx-target={@myself}>
          Export visible rows as JSON
        </button>
        <button type="button" class="lt-menu-item" phx-click="export" phx-value-format="csv" phx-target={@myself}>
          Export visible rows as CSV
        </button>
        <button type="button" class="lt-menu-item" phx-click="copy_context" phx-target={@myself}>
          Copy schema context
        </button>
        <hr :if={not @write_blocked? and not @is_view?} class="lt-menu-hr" />
        <button
          :if={not @write_blocked? and not @is_view?}
          type="button"
          class="lt-menu-item"
          phx-click="start_rename_table"
          phx-target={@myself}
        >
          Rename table…
        </button>
        <button
          :if={not @write_blocked? and not @is_view?}
          type="button"
          class="lt-menu-item lt-menu-item-danger"
          phx-click="open_drop_table"
          phx-target={@myself}
        >
          Drop table…
        </button>
      </div>
    </details>
    """
  end

  defp row_panel(assigns) do
    assigns =
      assign(assigns,
        pk_label:
          row_pk_display(
            assigns.row,
            assigns.result_columns,
            assigns.primary_keys,
            assigns.col_meta
          ),
        form_id: "#{assigns.dom_id}-row-panel-#{assigns.row_index}"
      )

    ~H"""
    <aside class="lt-row-panel" aria-label={"Row #{@pk_label}"}>
      <header class="lt-row-panel-head">
        <span class="lt-row-panel-title lt-mono">{@table} {@pk_label}</span>
        <button
          type="button"
          class="lt-btn lt-btn-ghost lt-btn-ic"
          phx-click="copy_row_json"
          phx-value-index={@row_index}
          phx-target={@myself}
          title="Copy the row as JSON"
          aria-label="Copy the row as JSON"
        >
          <.icon name="hero-clipboard" class="lt-icon" />
        </button>
        <button
          type="button"
          class="lt-btn lt-btn-ghost lt-btn-ic"
          phx-click="close_row"
          phx-target={@myself}
          title="Close the row"
          aria-label="Close the row"
        >
          <.icon name="hero-x-mark" class="lt-icon" />
        </button>
      </header>

      <form :if={@editable} id={@form_id} phx-submit="save_row" phx-target={@myself} class="lt-row-panel-form">
        <input type="hidden" name="_index" value={@row_index} />
        <dl class="lt-row-dl">
          <%= for {col, cell} <- Enum.zip(@result_columns, @row) do %>
            <% staged? = Map.has_key?(@pending_edits, col) %>
            <% val = if staged?, do: @pending_edits[col], else: cell %>
            <% meta = @col_meta[col] %>
            <dt>
              <span>{col}</span>
              <small :if={meta && meta.type}>{meta.type}</small>
              <small :if={staged?} class="lt-changed-tag">changed</small>
            </dt>
            <%= if col in @primary_keys do %>
              <dd class={[is_nil(val) && "lt-null-text"]}><span class="lt-row-val">{render_cell(val, meta, @bytea_display)}</span></dd>
            <% else %>
              <dd class="lt-row-dd-edit">
                <.field_input
                  form={@form_id}
                  name={col}
                  col={meta}
                  fk={@fk_options[col]}
                  value={val}
                  staged={staged?}
                  null_label="Set NULL"
                />
              </dd>
            <% end %>
          <% end %>
        </dl>
        <div class="lt-row-panel-foot">
          <button type="submit" class="lt-btn lt-btn-go">Stage changes</button>
          <button type="button" class="lt-btn lt-btn-ghost" phx-click="close_row" phx-target={@myself}>
            Close
          </button>
        </div>
      </form>

      <dl :if={not @editable} class="lt-row-dl">
        <%= for {col, cell} <- Enum.zip(@result_columns, @row) do %>
          <% meta = @col_meta[col] %>
          <dt>
            <span>{col}</span>
            <small :if={meta && meta.type}>{meta.type}</small>
          </dt>
          <dd class={[is_nil(cell) && "lt-null-text"]}>
            <%= cond do %>
              <% fk_clickable?(meta, cell) -> %>
                <button
                  type="button"
                  class="lt-fk-link"
                  phx-click="open_fk"
                  phx-value-column={col}
                  phx-value-value={Coercion.edit_value(cell, meta.type)}
                  phx-target={@myself}
                >
                  {render_cell(cell, meta, @bytea_display)} → {meta.fk.table}
                </button>
              <% meta && meta.type in ["json", "jsonb"] and not is_nil(cell) -> %>
                <pre class="lt-row-json"><code>{Phoenix.HTML.raw(highlight_json(pretty_json(cell)))}</code></pre>
              <% true -> %>
                <span class="lt-row-val">{render_cell(cell, meta, @bytea_display)}</span>
            <% end %>
          </dd>
        <% end %>
      </dl>
    </aside>
    """
  end

  defp structure_view(assigns) do
    assigns =
      assign(assigns,
        can_edit?: not assigns.write_blocked? and not assigns.is_view?,
        cols: (assigns.table_info && assigns.table_info.columns) || assigns.columns,
        pks: (assigns.table_info && assigns.table_info.primary_keys) || assigns.primary_keys
      )

    ~H"""
    <div class="lt-toolbar">
      <button
        type="button"
        class="lt-btn lt-btn-ghost lt-btn-ic lt-hide-s"
        phx-click="toggle_sidebar"
        phx-target={@myself}
        aria-pressed={to_string(@sidebar_open)}
        aria-label={if @sidebar_open, do: "Hide the tables", else: "Show the tables"}
      >
        <.icon name="hero-bars-3" class="lt-icon" />
      </button>

      <form :if={@renaming_table} phx-submit="rename_table" phx-target={@myself} class="lt-acts">
        <input
          type="text"
          name="name"
          value={@selected_table}
          aria-label="Table name"
          autocomplete="off"
          class="lt-input lt-mono lt-rename-input"
        />
        <button type="submit" class="lt-btn">Rename</button>
        <button type="button" class="lt-btn lt-btn-ghost" phx-click="cancel_rename_table" phx-target={@myself}>
          Cancel
        </button>
      </form>
      <h2 :if={not @renaming_table} class="lt-tool-title lt-mono">{@selected_table}</h2>

      <div class="lt-seg" role="group" aria-label="Rows or structure">
        <button type="button" aria-pressed="false" phx-click="set_view" phx-value-view="data" phx-target={@myself}>
          Rows
        </button>
        <button type="button" aria-pressed="true" phx-click="set_view" phx-value-view="structure" phx-target={@myself}>
          Structure
        </button>
      </div>

      <span class="lt-sp"></span>
      <.table_menu write_blocked?={@write_blocked?} is_view?={@is_view?} myself={@myself} />
      <.lock_button
        lockable={@lockable}
        locked={@locked}
        can_unlock={@can_unlock}
        read_only={@read_only}
        target_label={@target_label}
        myself={@myself}
      />
      <.frame_controls
        show_row_count={@show_row_count}
        bytea_display={@bytea_display}
        editor_font_size={@editor_font_size}
        fullscreen={@fullscreen}
        myself={@myself}
      />
    </div>

    <div class="lt-grid lt-structure">
      <dl class="lt-tfacts">
        <div>
          <dt>Table</dt>
          <dd class="lt-mono">{@selected_schema}.{@selected_table}</dd>
        </div>
        <div>
          <dt>Rows</dt>
          <dd class="lt-num">
            <%= cond do %>
              <% @is_view? -> %>A view
              <% is_integer(@count) -> %>{format_number(@count)}
              <% @table_info -> %>{format_number(@table_info.estimated_rows)}
              <% true -> %>—
            <% end %>
          </dd>
        </div>
        <div>
          <dt>Size</dt>
          <dd title={@table_info && table_size_title(@table_info.stats)}>
            {(@table_info && @table_info.stats && @table_info.stats.total_size) || "—"}
            <span :if={@table_info && @table_info.stats} class="lt-mu">
              with its indexes ({@table_info.stats.table_size} table · {@table_info.stats.index_size} indexes)
            </span>
          </dd>
        </div>
        <div>
          <dt>Row-level security</dt>
          <dd>{if @table_info && @table_info.row_level_security?, do: "On", else: "Off"}</dd>
        </div>
      </dl>

      <div class="lt-sub">
        <span class="lt-h2">Columns</span>
        <span class="lt-ct">{length(@cols)}</span>
      </div>

      <table class="lt-struct-table">
        <thead>
          <tr>
            <th>Column</th>
            <th>Type</th>
            <th :if={@can_edit?}>Length</th>
            <th :if={@can_edit?}>Scale</th>
            <th>Can be empty</th>
            <th>Points to</th>
            <th :if={@can_edit?}></th>
          </tr>
        </thead>
        <tbody>
          <%= for c <- @cols do %>
            <%= if @can_edit? do %>
              <% form_id = "lt-col-#{dom_suffix(c.name)}" %>
              <tr>
                <td>
                  <form id={form_id} phx-submit="update_column" phx-target={@myself}>
                    <input type="hidden" name="from" value={c.name} />
                  </form>
                  <input
                    type="text"
                    form={form_id}
                    name="name"
                    value={c.name}
                    aria-label={"Column name #{c.name}"}
                    autocomplete="off"
                    class="lt-input lt-mono lt-col-name-in"
                  />
                </td>
                <td>
                  <select form={form_id} name="type" aria-label={"Column type for #{c.name}"} class="lt-input lt-mono">
                    <option :for={t <- type_options()} value={t} selected={base_type(c.type) == t}>{t}</option>
                  </select>
                </td>
                <td>
                  <input
                    type="number"
                    min="1"
                    form={form_id}
                    name="length"
                    placeholder="—"
                    aria-label={"Length or precision for #{c.name}"}
                    class="lt-input lt-len-in"
                  />
                </td>
                <td>
                  <input
                    type="number"
                    min="0"
                    form={form_id}
                    name="scale"
                    placeholder="—"
                    aria-label={"Scale for #{c.name}"}
                    class="lt-input lt-scale-in"
                  />
                </td>
                <td>
                  <input type="hidden" form={form_id} name="nullable" value="false" />
                  <input
                    type="checkbox"
                    form={form_id}
                    name="nullable"
                    value="true"
                    checked={c.nullable}
                    class="lt-ck"
                    aria-label={"#{c.name} can be empty"}
                  />
                </td>
                <td class="lt-mono lt-mu">
                  {if c.fk, do: "#{c.fk.table}.#{c.fk.column}", else: "—"}
                </td>
                <td class="lt-td-r">
                  <button type="submit" form={form_id} class="lt-btn">Apply</button>
                  <button
                    type="button"
                    class="lt-btn lt-btn-ghost lt-btn-ic lt-btn-danger"
                    phx-click="drop_column"
                    phx-value-column={c.name}
                    phx-target={@myself}
                    data-confirm={"Drop column \"#{c.name}\"? This permanently deletes its data."}
                    aria-label={"Drop column #{c.name}"}
                    title="Drop column"
                  >
                    <.icon name="hero-trash" class="lt-icon" />
                  </button>
                </td>
              </tr>
            <% else %>
              <tr>
                <td class="lt-mono">
                  <span :if={c.name in @pks} class="lt-pk-icon" title="Primary key">
                    <.icon name="hero-key" class="lt-icon lt-icon-xs" />
                  </span>
                  {c.name}
                </td>
                <td class="lt-mono lt-mu">{c.type}</td>
                <td>{if c.nullable, do: "Yes", else: "No"}</td>
                <td>
                  <%= if c.fk do %>
                    <button
                      type="button"
                      class="lt-fk-link lt-mono"
                      phx-click="select_table"
                      phx-value-table={c.fk.table}
                      phx-target={@myself}
                    >
                      {c.fk.table}.{c.fk.column}
                    </button>
                  <% else %>
                    <span class="lt-mu">—</span>
                  <% end %>
                </td>
              </tr>
            <% end %>
          <% end %>

          <tr :if={@can_edit?}>
            <td>
              <form id="lt-add-column-form" phx-submit="add_column" phx-target={@myself}></form>
              <input
                type="text"
                form="lt-add-column-form"
                name="name"
                placeholder="new_column"
                aria-label="New column name"
                autocomplete="off"
                class="lt-input lt-mono lt-col-name-in"
              />
            </td>
            <td>
              <select form="lt-add-column-form" name="type" aria-label="New column type" class="lt-input lt-mono">
                <option :for={t <- type_options()} value={t} selected={t == "text"}>{t}</option>
              </select>
            </td>
            <td>
              <input
                type="number"
                min="1"
                form="lt-add-column-form"
                name="length"
                placeholder="—"
                aria-label="New column length or precision"
                class="lt-input lt-len-in"
              />
            </td>
            <td>
              <input
                type="number"
                min="0"
                form="lt-add-column-form"
                name="scale"
                placeholder="—"
                aria-label="New column scale"
                class="lt-input lt-scale-in"
              />
            </td>
            <td>
              <input type="hidden" form="lt-add-column-form" name="nullable" value="false" />
              <input
                type="checkbox"
                form="lt-add-column-form"
                name="nullable"
                value="true"
                checked
                class="lt-ck"
                aria-label="The new column can be empty"
              />
            </td>
            <td></td>
            <td class="lt-td-r">
              <button type="submit" form="lt-add-column-form" class="lt-btn">
                <.icon name="hero-plus" class="lt-icon" /> Add column
              </button>
            </td>
          </tr>
        </tbody>
      </table>

      <div class="lt-sub">
        <span class="lt-h2">Constraints</span>
      </div>
      <table class="lt-struct-table">
        <tbody>
          <tr :for={con <- (@table_info && @table_info.constraints) || []}>
            <td class="lt-mono">{con.name}</td>
            <td>{con.type}</td>
            <td class="lt-mono lt-mu">{con.definition}</td>
            <td :if={@can_edit?} class="lt-td-r">
              <button
                type="button"
                class="lt-btn lt-btn-danger"
                phx-click="drop_constraint"
                phx-value-constraint={con.name}
                phx-target={@myself}
                data-confirm={"Drop constraint #{con.name}?"}
              >
                Drop
              </button>
            </td>
          </tr>
          <tr :if={((@table_info && @table_info.constraints) || []) == []}>
            <td class="lt-mu">No constraints.</td>
          </tr>
        </tbody>
      </table>

      <div class="lt-sub">
        <span class="lt-h2">Indexes</span>
      </div>
      <table class="lt-struct-table">
        <tbody>
          <tr :for={idx <- (@table_info && @table_info.indexes) || []}>
            <td class="lt-mono">{idx.name}</td>
            <td class="lt-mono lt-mu">{idx.definition}</td>
            <td :if={@can_edit?} class="lt-td-r">
              <button
                type="button"
                class="lt-btn lt-btn-danger"
                phx-click="drop_index"
                phx-value-index={idx.name}
                phx-target={@myself}
                data-confirm={"Drop index #{idx.name}?"}
              >
                Drop
              </button>
            </td>
          </tr>
          <tr :if={((@table_info && @table_info.indexes) || []) == []}>
            <td class="lt-mu">No indexes.</td>
          </tr>
          <tr :if={@can_edit?}>
            <td>
              <form id="lt-create-index-form" phx-submit="create_index" phx-target={@myself}></form>
              <input
                type="text"
                form="lt-create-index-form"
                name="name"
                placeholder="index_name"
                aria-label="New index name"
                class="lt-input lt-mono"
              />
            </td>
            <td>
              <input
                type="text"
                form="lt-create-index-form"
                name="columns"
                placeholder="columns, comma-separated"
                aria-label="Index columns"
                class="lt-input lt-mono"
              />
            </td>
            <td class="lt-td-r">
              <button type="submit" form="lt-create-index-form" class="lt-btn">
                <.icon name="hero-plus" class="lt-icon" /> Create index
              </button>
            </td>
          </tr>
        </tbody>
      </table>
    </div>

    <div class="lt-footer">
      <span role="status">
        <%= if @can_edit? do %>
          Apply changes one column at once. Dropping asks first.
        <% else %>
          Unlock editing to change columns, constraints and indexes.
        <% end %>
      </span>
    </div>
    """
  end

  defp new_table_view(assigns) do
    ~H"""
    <div class="lt-toolbar">
      <h2 class="lt-tool-title">New table in {@selected_schema}</h2>
      <span class="lt-sp"></span>
      <.lock_button
        lockable={@lockable}
        locked={@locked}
        can_unlock={@can_unlock}
        read_only={@read_only}
        target_label={@target_label}
        myself={@myself}
      />
      <.frame_controls
        show_row_count={@show_row_count}
        bytea_display={@bytea_display}
        editor_font_size={@editor_font_size}
        fullscreen={@fullscreen}
        myself={@myself}
      />
    </div>

    <form
      phx-change="sync_new_table"
      phx-submit="create_table"
      phx-target={@myself}
      class="lt-grid lt-new-table-form"
    >
      <label class="lt-form-label">
        Table name
        <input
          type="text"
          name="table"
          value={@new_table_name}
          placeholder="my_table"
          autocomplete="off"
          class="lt-input lt-mono"
        />
      </label>

      <div>
        <div class="lt-h2 lt-mb-6">Columns</div>
        <table class="lt-struct-table lt-struct-table-auto">
          <thead>
            <tr>
              <th>Name</th>
              <th>Type</th>
              <th>Length</th>
              <th>Scale</th>
              <th>Can be empty</th>
              <th>Primary key</th>
              <th></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={{c, i} <- Enum.with_index(@new_columns)}>
              <td>
                <input
                  type="text"
                  name={"col[#{i}][name]"}
                  value={c.name}
                  placeholder="column"
                  aria-label="Column name"
                  autocomplete="off"
                  class="lt-input lt-mono lt-col-name-in"
                />
              </td>
              <td>
                <select name={"col[#{i}][type]"} aria-label="Column type" class="lt-input lt-mono">
                  <option :for={t <- type_options()} value={t} selected={base_type(c.type) == t}>{t}</option>
                </select>
              </td>
              <td>
                <input
                  type="number"
                  min="1"
                  name={"col[#{i}][length]"}
                  value={Map.get(c, :length, "")}
                  placeholder="—"
                  aria-label="Length or precision"
                  class="lt-input lt-len-in"
                />
              </td>
              <td>
                <input
                  type="number"
                  min="0"
                  name={"col[#{i}][scale]"}
                  value={Map.get(c, :scale, "")}
                  placeholder="—"
                  aria-label="Scale"
                  class="lt-input lt-scale-in"
                />
              </td>
              <td>
                <input type="hidden" name={"col[#{i}][nullable]"} value="false" />
                <input
                  type="checkbox"
                  name={"col[#{i}][nullable]"}
                  value="true"
                  checked={c.nullable}
                  class="lt-ck"
                  aria-label="Can be empty"
                />
              </td>
              <td>
                <input type="hidden" name={"col[#{i}][primary_key]"} value="false" />
                <input
                  type="checkbox"
                  name={"col[#{i}][primary_key]"}
                  value="true"
                  checked={c.primary_key}
                  class="lt-ck"
                  aria-label="Primary key"
                />
              </td>
              <td>
                <button
                  type="button"
                  class="lt-btn lt-btn-ghost lt-btn-ic"
                  phx-click="remove_column_row"
                  phx-value-index={i}
                  phx-target={@myself}
                  aria-label="Remove this column"
                >
                  <.icon name="hero-x-mark" class="lt-icon" />
                </button>
              </td>
            </tr>
          </tbody>
        </table>
        <button
          type="button"
          class="lt-btn lt-btn-ghost lt-mt-6"
          phx-click="add_column_row"
          phx-target={@myself}
        >
          <.icon name="hero-plus" class="lt-icon" /> Add column
        </button>
      </div>

      <div class="lt-acts">
        <button type="submit" class="lt-btn lt-btn-go">Create table</button>
        <button
          type="button"
          class="lt-btn lt-btn-ghost"
          phx-click="set_view"
          phx-value-view="data"
          phx-target={@myself}
        >
          Cancel
        </button>
      </div>
    </form>
    """
  end

  defp sql_view(assigns) do
    assigns =
      assign(assigns,
        sql_chart_points: chart_points(assigns.sql_columns, assigns.sql_rows)
      )

    ~H"""
    <div class="lt-toolbar">
      <button
        type="button"
        class="lt-btn lt-btn-ghost lt-btn-ic lt-hide-s"
        phx-click="toggle_sidebar"
        phx-target={@myself}
        aria-pressed={to_string(@sidebar_open)}
        aria-label={if @sidebar_open, do: "Hide the tables", else: "Show the tables"}
      >
        <.icon name="hero-bars-3" class="lt-icon" />
      </button>
      <h2 class="lt-tool-title">SQL</h2>
      <span class="lt-mu lt-hide-s">
        <%= cond do %>
          <% @write_blocked? or @sql_mode == :read_only -> %>
            Read-only transaction.
          <% @sql_mode == :guarded -> %>
            Writing is on{target_suffix(@target_label, "for")}. DROP, TRUNCATE, and DELETE or UPDATE without WHERE ask first.
          <% true -> %>
            Writing is on{target_suffix(@target_label, "for")}.
        <% end %>
      </span>
      <span class="lt-sp"></span>
      <.lock_button
        lockable={@lockable}
        locked={@locked}
        can_unlock={@can_unlock}
        read_only={@read_only}
        target_label={@target_label}
        myself={@myself}
      />
      <.frame_controls
        show_row_count={@show_row_count}
        bytea_display={@bytea_display}
        editor_font_size={@editor_font_size}
        fullscreen={@fullscreen}
        myself={@myself}
      />
    </div>

    <div class="lt-sql-wrap" data-sql-error-token={@sql_error_token}>
      <form phx-submit="run_sql" phx-change="sql_change" phx-target={@myself} class="lt-sql-form">
        <.editor
          id={"#{@dom_id}-sql-editor"}
          name="sql"
          rows={7}
          language={LiveCode.Languages.SQL}
          value={@sql_text}
          context={@editor_context}
          class="lt-sql-editor"
        />
        <%!-- LiveCode owns an ignored DOM subtree. Keep server errors outside it. --%>
        <div :if={@sql_error} class="lt-error" role="alert">{@sql_error}</div>
        <div class="lt-acts">
          <button
            id={"#{@dom_id}-run-sql"}
            type="submit"
            name="action"
            value="run"
            class="lt-btn lt-btn-dark"
            data-confirm={@sql_mode not in [:guarded] and not @write_blocked? and dangerous_sql?(@sql_text) && "Run potentially destructive SQL?"}
          >
            <.icon name="hero-play" class="lt-icon lt-icon-xs" />
            <span>Run</span>
            <span class="lt-kbd">⌘↵</span>
          </button>
          <button type="submit" name="action" value="explain" class="lt-btn">Explain</button>
          <button type="submit" name="action" value="analyze" class="lt-btn">Analyze</button>
          <span class="lt-sp"></span>
          <input
            type="text"
            form={"#{@dom_id}-save-sql"}
            name="name"
            value={@sql_query_name}
            placeholder="Name for this query"
            aria-label="Name for this query"
            class="lt-input lt-qname-in"
          />
          <button type="submit" form={"#{@dom_id}-save-sql"} class="lt-btn">Save query</button>
        </div>
      </form>
      <form id={"#{@dom_id}-save-sql"} phx-submit="save_sql_query" phx-target={@myself} hidden>
        <input type="hidden" name="sql" value={@sql_text} />
      </form>
    </div>

    <%= if @sql_columns != [] do %>
      <div class="lt-footer lt-sql-result-bar">
        <span class="lt-num">
          {if @sql_truncated, do: "Row limit reached · "}{if @sql_duration_ms, do: "#{@sql_duration_ms} ms · ", else: ""}{format_number(length(@sql_rows))} {if length(@sql_rows) == 1, do: "row", else: "rows"}
        </span>
        <span class="lt-sp"></span>
        <button type="button" class="lt-btn lt-btn-ghost" phx-click="copy_sql_json" phx-target={@myself}>
          <.icon name="hero-clipboard" class="lt-icon" /> Copy JSON
        </button>
        <button type="button" class="lt-btn lt-btn-ghost" phx-click="export_sql" phx-value-format="json" phx-target={@myself}>
          <.icon name="hero-arrow-down-tray" class="lt-icon" /> Export JSON
        </button>
        <button type="button" class="lt-btn lt-btn-ghost" phx-click="export_sql" phx-value-format="csv" phx-target={@myself}>
          <.icon name="hero-arrow-down-tray" class="lt-icon" /> Export CSV
        </button>
        <button
          :if={@sql_chart_points != []}
          type="button"
          class={["lt-btn lt-btn-ghost lt-btn-ic", @sql_chart_open && "lt-btn-on"]}
          phx-click="toggle_sql_chart"
          phx-target={@myself}
          aria-pressed={to_string(@sql_chart_open)}
          aria-label="Quick chart"
          title="Quick chart"
        >
          <.icon name="hero-chart-bar" class="lt-icon" />
        </button>
      </div>

      <.chart_render
        :if={@sql_chart_open and @sql_chart_points != []}
        points={@sql_chart_points}
        kind={@chart_kind}
        title="Quick chart"
        myself={@myself}
        on_close="toggle_sql_chart"
        close_value=""
      />

      <div class="lt-grid lt-sql-results">
        <table class="lt-table" aria-label="Query result">
          <thead>
            <tr>
              <th :for={col <- @sql_columns} class="lt-th">{col}</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @sql_rows} class="lt-row">
              <td :for={cell <- row} class="lt-td">{render_cell(cell, nil, @bytea_display)}</td>
            </tr>
            <tr :if={@sql_rows == []}>
              <td colspan={length(@sql_columns)} class="lt-empty-row">No rows returned.</td>
            </tr>
          </tbody>
        </table>
      </div>
    <% else %>
      <div class="lt-empty">
        <p>Run a statement to see its rows here.</p>
      </div>
    <% end %>
    """
  end

  defp pretty_json(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> Jason.encode!(decoded, pretty: true)
      _ -> value
    end
  end

  defp pretty_json(value), do: Jason.encode!(value, pretty: true)

  defp fk_clickable?(%{fk: fk}, value), do: not is_nil(fk) and not is_nil(value)
  defp fk_clickable?(_col_meta, _value), do: false

  @numeric_types ~w(
    int2 int4 int8 integer bigint smallint numeric decimal
    float4 float8 real double precision
  )

  # True when a column's declared type is numeric — used to right-align both the
  # header cell and (via lt-cell-number) its data cells.
  defp numeric_col?(%{type: type}), do: type in @numeric_types
  defp numeric_col?(_), do: false

  defp cell_type_class(nil, _col_meta), do: "lt-cell-null"

  defp cell_type_class(value, col_meta) do
    type = col_meta && col_meta[:type]

    cond do
      type in ["json", "jsonb"] ->
        "lt-cell-json"

      type in ["bool", "boolean"] ->
        "lt-cell-boolean"

      type in [
        "date",
        "time",
        "timestamp",
        "timestamptz",
        "timestamp without time zone",
        "timestamp with time zone"
      ] ->
        "lt-cell-temporal"

      type in [
        "int2",
        "int4",
        "int8",
        "integer",
        "bigint",
        "smallint",
        "numeric",
        "decimal",
        "float4",
        "float8",
        "real",
        "double precision"
      ] ->
        "lt-cell-number"

      value == "" ->
        "lt-cell-empty"

      true ->
        nil
    end
  end

  defp render_cell(value, col_meta, bytea_display) do
    type = col_meta && col_meta[:type]

    display =
      if type == "bytea" and bytea_display == :utf8 and is_binary(value) and String.valid?(value) do
        value
      else
        Coercion.display(value, type)
      end

    cond do
      display == :null ->
        Phoenix.HTML.raw(~s(<span class="lt-null-text">NULL</span>))

      value === true ->
        Phoenix.HTML.raw(~s(<span class="lt-bool-true">true</span>))

      value === false ->
        Phoenix.HTML.raw(~s(<span class="lt-bool-false">false</span>))

      type in ["json", "jsonb"] ->
        Phoenix.HTML.raw(~s(<code class="lt-json-display">#{highlight_json(display)}</code>))

      true ->
        display
    end
  end

  defp highlight_json(value) do
    LiveCode.Languages.JSON.tokenize(to_string(value))
    |> Enum.map_join(fn token ->
      text = token.text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
      ~s(<span class="lc-token lc-token-#{token.kind}">#{text}</span>)
    end)
  end

  defp dom_suffix(value) do
    value
    |> to_string()
    |> String.replace(~r/[^a-zA-Z0-9_-]/, "-")
  end

  # A type-aware editing control. Booleans and enums become dropdowns, dates and
  # timestamps use native pickers, numbers use number inputs, JSON gets a
  # textarea, and everything else falls back to text. Nullable columns get a
  # blank option so a value can be cleared back to SQL NULL.
  attr(:form, :string, required: true)
  attr(:name, :string, required: true)
  attr(:col, :map, default: nil)
  attr(:fk, :list, default: nil)
  attr(:value, :any, default: nil)
  attr(:null_label, :string, default: "∅")
  attr(:staged, :boolean, default: false, doc: "value is a staged string, already formatted")

  defp field_input(assigns) do
    meta = assigns.col

    kind = if assigns.fk, do: :fk, else: field_kind(meta, assigns.value)

    text =
      if assigns.staged,
        do: assigns.value || "",
        else: Coercion.edit_value(assigns.value, meta && meta[:type])

    # A select submits its first option when none is selected, so every select
    # carries the current value, and a blank option whenever there is none.
    assigns =
      assign(assigns,
        kind: kind,
        text: text,
        nullable: meta == nil or meta.nullable,
        blank: meta == nil or meta.nullable or is_nil(assigns.value)
      )

    ~H"""
    <div class="lt-field">
      <%= case @kind do %>
        <% :fk -> %>
          <select form={@form} name={@name} aria-label={@name} class="lt-input">
            <option :if={@blank} value="" selected={is_nil(@value)}>∅</option>
            <option :if={@value != nil and not List.keymember?(@fk, @text, 0)} value={@text} selected>
              {@text}
            </option>
            <option :for={{val, label} <- @fk} value={val} selected={@value != nil and @text == val}>
              {label}
            </option>
          </select>
        <% :boolean -> %>
          <select form={@form} name={@name} aria-label={@name} class="lt-input">
            <option :if={@blank} value="" selected={is_nil(@value)}>∅</option>
            <option value="true" selected={@text == "true"}>true</option>
            <option value="false" selected={@text == "false"}>false</option>
          </select>
        <% :enum -> %>
          <select form={@form} name={@name} aria-label={@name} class="lt-input">
            <option :if={@blank} value="" selected={is_nil(@value)}>∅</option>
            <option :if={@value != nil and @text not in @col.enum_values} value={@text} selected>
              {@text}
            </option>
            <option :for={opt <- @col.enum_values} value={opt} selected={@text == opt}>
              {opt}
            </option>
          </select>
        <% :json -> %>
          <.editor
            id={"#{dom_suffix(@form)}-#{dom_suffix(@name)}-json"}
            form={@form}
            name={@name}
            aria-label={@name}
            rows={4}
            language={LiveCode.Languages.JSON}
            value={Coercion.edit_value(@value, @col && @col[:type])}
            class="lt-json-editor"
          />
        <% :integer -> %>
          <input
            type="number"
            step="1"
            form={@form}
            name={@name} aria-label={@name}
            value={Coercion.control_value(@value, :integer)}
            class="lt-input"
          />
        <% :decimal -> %>
          <input
            type="number"
            step="any"
            form={@form}
            name={@name} aria-label={@name}
            value={Coercion.control_value(@value, :decimal)}
            class="lt-input"
          />
        <% :date -> %>
          <DatePicker.date_picker
            id={"#{dom_suffix(@form)}-#{dom_suffix(@name)}-date"}
            form={@form}
            name={@name}
            aria-label={@name}
            value={Coercion.control_value(@value, :date)}
            size="sm"
            class="lt-field-picker"
          />
        <% :datetime -> %>
          <DatePicker.date_time_picker
            id={"#{dom_suffix(@form)}-#{dom_suffix(@name)}-datetime"}
            form={@form}
            name={@name}
            aria-label={@name}
            value={Coercion.control_value(@value, :datetime)}
            precision={:millisecond}
            size="sm"
            class="lt-field-picker"
          />
        <% :time -> %>
          <DatePicker.time_picker
            id={"#{dom_suffix(@form)}-#{dom_suffix(@name)}-time"}
            form={@form}
            name={@name}
            aria-label={@name}
            value={Coercion.control_value(@value, :time)}
            precision={:millisecond}
            size="sm"
            class="lt-field-picker"
          />
        <% _ -> %>
          <%!-- A text input drops line breaks, so multi-line text gets a textarea. --%>
          <textarea
            :if={@text =~ ~r/[\r\n]/}
            form={@form}
            name={@name}
            aria-label={@name}
            rows="4"
            class="lt-input"
          >{Phoenix.HTML.Form.normalize_value("textarea", @text)}</textarea>
          <input
            :if={not (@text =~ ~r/[\r\n]/)}
            type="text"
            form={@form}
            name={@name}
            aria-label={@name}
            value={@text}
            class="lt-input"
          />
      <% end %>
      <button
        :if={@nullable}
        type="button"
        class={["lt-null", @null_label != "∅" && "lt-btn lt-btn-ghost lt-null-text-btn"]}
        title="Set NULL"
        aria-label={"Set #{@name} to NULL"}
      >
        {@null_label}
      </button>
    </div>
    """
  end

  # Reusable quick-chart panel: a Bar | Line | Pie segmented control plus the
  # selected rendering, all inline SVG/CSS (no chart library). Shared by the SQL
  # results panel and the data-grid "chart this column" panel. All reads — works
  # under :read_only.
  attr(:points, :list, required: true)
  attr(:kind, :atom, required: true)
  attr(:title, :string, required: true)
  attr(:myself, :any, required: true)
  attr(:on_close, :string, default: nil)
  attr(:close_value, :string, default: nil)
  attr(:label_options, :list, default: [])
  attr(:label_column, :any, default: nil)
  attr(:on_label, :string, default: nil)

  defp chart_render(assigns) do
    ~H"""
    <div class="lt-chart-panel">
      <div class="lt-chart-head">
        <span class="lt-chart-title">{@title}</span>
        <form
          :if={@on_label && @label_options != []}
          phx-change={@on_label}
          phx-target={@myself}
          class="lt-chart-by-form"
        >
          <select name="column" class="lt-input lt-chart-by" aria-label="Label column (x-axis)">
            <option value="">Auto label</option>
            <option :for={c <- @label_options} value={c} selected={@label_column == c}>by {c}</option>
          </select>
        </form>
        <div class="lt-chart-kinds lt-view-tabs" role="tablist" aria-label="Chart type">
          <button
            :for={{value, label} <- [{"bar", "Bar"}, {"line", "Line"}, {"pie", "Pie"}]}
            type="button"
            role="tab"
            aria-selected={to_string(@kind == String.to_existing_atom(value))}
            class={[@kind == String.to_existing_atom(value) && "lt-active"]}
            phx-click="set_chart_kind"
            phx-value-kind={value}
            phx-target={@myself}
          >
            {label}
          </button>
        </div>
        <button
          :if={@on_close}
          type="button"
          class="lt-iconbtn lt-chart-close"
          phx-click={@on_close}
          phx-value-column={@close_value}
          phx-target={@myself}
          title="Close chart"
          aria-label="Close chart"
        >
          <.icon name="hero-x-mark" class="lt-icon lt-icon-sm" />
        </button>
      </div>

      <div :if={@kind == :bar} class="lt-chart-bars">
        <div :for={point <- @points} class="lt-chart-row">
          <span class="lt-chart-label">{point.label}</span>
          <span class="lt-chart-track"><span class="lt-chart-bar" style={"width: #{point.width}%"}></span></span>
          <span class="lt-chart-value">{point.value}</span>
        </div>
      </div>

      <div :if={@kind == :line} class="lt-chart-line">
        <% geo = line_geometry(@points) %>
        <svg
          class="lt-chart-svg"
          viewBox={"0 0 #{geo.width} #{geo.height}"}
          preserveAspectRatio="none"
          role="img"
          aria-label={"#{@title} line chart"}
        >
          <line
            x1="0"
            x2={geo.width}
            y1={geo.baseline}
            y2={geo.baseline}
            class="lt-chart-axis"
          />
          <polyline :if={length(@points) > 1} points={geo.polyline} class="lt-chart-polyline" />
        </svg>
        <div class="lt-chart-xaxis">
          <span :for={d <- geo.dots} class="lt-chart-xlabel" title={d.label}>{d.label}</span>
        </div>
      </div>

      <div :if={@kind == :pie} class="lt-chart-pie">
        <% geo = pie_geometry(@points) %>
        <svg
          class="lt-chart-pie-svg"
          viewBox={"0 0 #{geo.size} #{geo.size}"}
          role="img"
          aria-label={"#{@title} pie chart"}
        >
          <circle
            :if={match?([%{full: true}], geo.slices)}
            cx={geo.size / 2}
            cy={geo.size / 2}
            r={geo.size / 2 - 2}
            fill={hd(geo.slices).color}
          />
          <path
            :for={slice <- geo.slices}
            :if={not slice.full}
            d={slice.d}
            fill={slice.color}
            class="lt-chart-slice"
          >
            <title>{slice.label}: {slice.value} ({slice.percent}%)</title>
          </path>
        </svg>
        <ul class="lt-chart-legend">
          <li :for={slice <- geo.slices} class="lt-chart-legend-item">
            <span class="lt-chart-swatch" style={"background: #{slice.color}"}></span>
            <span class="lt-chart-legend-label" title={slice.label}>{slice.label}</span>
            <span class="lt-chart-legend-value">{slice.value} · {slice.percent}%</span>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  # Self-contained icon component — inlines Heroicons (MIT) so Lantern needs no
  # icon library or CSS plugin in the host application.
  attr(:name, :string, required: true)
  attr(:class, :string, default: nil)

  defp icon(assigns) do
    ~H"""
    <svg
      class={["lt-icon", @class]}
      xmlns="http://www.w3.org/2000/svg"
      fill="none"
      viewBox="0 0 24 24"
      stroke-width="1.5"
      stroke="currentColor"
      aria-hidden="true"
    >
      {Phoenix.HTML.raw(icon_path(@name))}
    </svg>
    """
  end

  # The full Heroicons (MIT) OUTLINE set, read at COMPILE time from the heroicons
  # source dep — every `hero-*` name resolves, with no hand-maintained subset to
  # drift out of date. icon/1 wraps its own <svg stroke="currentColor">, so we
  # keep only each icon's inner <path> markup (the SVG body). Add the heroicons
  # build dep (see mix.exs) to change the set.
  #
  # Locate the dep via Mix.Project.deps_paths (absolute) so this resolves whether
  # Lantern is compiled standalone OR as a nested dep of a host app — a bare
  # "deps/heroicons" relative path only works standalone.
  @heroicons_glob Path.join(
                    Map.get(Mix.Project.deps_paths(), :heroicons, "deps/heroicons"),
                    "**/24/outline/*.svg"
                  )

  @icons (for p <- Path.wildcard(@heroicons_glob), into: %{} do
            inner =
              p
              |> File.read!()
              |> String.replace(~r/<svg[^>]*>/, "")
              |> String.replace("</svg>", "")
              |> String.trim()

            {"hero-" <> Path.basename(p, ".svg"), inner}
          end)

  # Fail the build loudly rather than silently render blank icons if the
  # heroicons source isn't where we expect (e.g. the dep didn't fetch).
  if map_size(@icons) < 100 do
    raise "lantern: heroicons not found at #{@heroicons_glob} " <>
            "(found #{map_size(@icons)}). Is the :heroicons build dep present?"
  end

  defp icon_path(name), do: Map.get(@icons, name, "")
end
