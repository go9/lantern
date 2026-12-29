# Lantern

An embeddable Postgres **table viewer and editor** for Phoenix LiveView. Hand
it a database connection and drop the component into any LiveView — you get a
schema selector, searchable table list with row counts, enums, saved queries and
SQL history, a dense sortable/filterable grid with blue foreign-key links, a
split row detail & editing panel beside the grid, a unified Structure view
(table size, columns, constraints, indexes), on-page New table creation, a
LiveCode-powered SQL workspace, quick charts, fullscreen mode, and a phone
layout that keeps the grid on the first screen.

**[Try the live demo →](https://lantern-demo.flickercloud.com)**

- **Drop-in** — one `live_component`, a stylesheet, and a JS hook. No Fluxon, no
  icon library, no design-system assumptions.
- **Connection-agnostic** — point it at any Postgres via a `postgres://` URL, a
  keyword list, a map, or a struct. It opens short-lived connections; there's
  no pool for you to supervise.
- **Safe writes** — every value is sent as a cast text parameter
  (`$1::text::int4`), never interpolated into SQL. Edits and deletes are scoped
  to the row's primary key; a table without one is insert-only (you can add
  rows, but not edit or delete existing ones).
- **Schema editing** — create and drop tables, add/rename/drop columns, and
  rename tables from the UI or the data API. Identifiers are always quoted and
  column types pass an allowlist, so DDL can't be used for injection.
- **Themeable** — all styling is semantic `lt-*` classes in a low-priority
  cascade layer, driven by `--lt-*` CSS variables. Override a handful of
  variables, or any class, with zero specificity fights.

> ⚠️ **Lantern exposes whatever database you connect it to, including every
> column.** It is meant for operators/admins. Always put it behind your own
> authentication and authorization — see [Security](#security). The raw SQL
> filter input is **disabled by default**; pass `allow_raw_filter: true` to
> enable it only in trusted operator contexts.

## Installation

Add Lantern to your deps. From Hex:

```elixir
def deps do
  [{:lantern, "~> 0.3.0"}]
end
```

Or straight from GitHub:

```elixir
def deps do
  [{:lantern, github: "go9/lantern"}]
end
```

Lantern needs `phoenix_live_view ~> 1.1`, `postgrex`, and `jason` (all pulled in
transitively). LiveView 1.1 is required because dialogs render through
`Phoenix.Component.portal/1`.

## Quick start

Render the component in any LiveView, passing a `:source`:

```elixir
def render(assigns) do
  ~H"""
  <.live_component
    module={Lantern.Explorer}
    id="db"
    source={"postgres://user:pass@localhost:5432/my_db"}
    title="My database"
  />
  """
end
```

Then wire up the [CSS](#styling) and the [JS hook](#javascript-hook). That's it.

## Connection sources

`:source` is anything `Lantern.Source.from/1` accepts:

```elixir
# URL string
"postgres://user:pass@host:5432/my_db?sslmode=require"

# keyword list / map
[hostname: "localhost", port: 5432, username: "postgres",
 password: "postgres", database: "my_db"]

# a struct/record exposing host(name)/port/username/password/database,
# e.g. one you already use to describe a tenant or branch database
%MyApp.Database{host: "...", port: 5432, username: "...", password: "...", database: "..."}
```

## Styling

Import the bundled stylesheet so the explorer looks good out of the box. With
esbuild/Tailwind, import it from the dep in your `app.css`:

```css
@import "../../deps/lantern_ui/priv/static/lantern_ui.css";
@import "../../deps/lantern/priv/static/lantern/lantern.css";
```

(`lantern_ui.css` carries the design tokens and the date/time picker styles —
Lantern's cell editors use the [lantern_ui](https://hex.pm/packages/lantern_ui)
component library. Skip it only if your app already imports lantern_ui itself.)

It's self-contained and lives in a low-priority `@layer lantern`, so any rule
you write outside that layer overrides it. Re-theme by setting `--lt-*`
variables on `.lantern` (or a parent):

```css
.lantern {
  --lt-accent: #e0552d;
  --lt-radius: 0.75rem;
  --lt-height: 720px;     /* fixed shell height */
  --lt-font: "Inter", sans-serif;
  --lt-mono: "JetBrains Mono", monospace;
}
```

You can also set styling hooks directly on the component:

```elixir
<.live_component
  module={Lantern.Explorer}
  id="db"
  source={...}
  class="my-admin-db"
  theme={:dark}
  style="--lt-accent: #e0552d; --lt-height: 720px;"
/>
```

Styling assigns:

| Assign | Values | Purpose |
| --- | --- | --- |
| `:class` | string/list | Extra classes appended to the root `.lantern` element. |
| `:theme` | `:system`, `:light`, `:dark` | Sets `data-theme`; `:system` follows `prefers-color-scheme`. |
| `:style` | string | Inline style for quick CSS-variable overrides. |

Theme variables:

| Variable | Purpose |
| --- | --- |
| `--lt-bg`, `--lt-bg-subtle`, `--lt-bg-hover` | Surfaces and hover states. |
| `--lt-fg`, `--lt-fg-muted` | Text colors. |
| `--lt-border`, `--lt-ring` | Borders and focus rings. |
| `--lt-accent`, `--lt-danger`, `--lt-success` | Action/status colors. |
| `--lt-font`, `--lt-mono` | UI and monospace fonts. |
| `--lt-text`, `--lt-text-sm` | Base and small text sizes. |
| `--lt-radius`, `--lt-radius-sm` | Corner radii. |
| `--lt-height` | Fixed explorer shell height. |

Force dark mode with `theme={:dark}` or `data-theme="dark"`; force light mode
with `theme={:light}` or `data-theme="light"`. Omit it to follow the OS setting.

**Using Tailwind?** Optionally import the preset to map Lantern's variables onto
your Tailwind color scale:

```css
@import "../../deps/lantern/priv/static/lantern/lantern.css";
@import "../../deps/lantern/priv/static/lantern/lantern.tailwind.css";
```

## JavaScript hook

Column resizing, the "set NULL" buttons, and live JSON validation use a
LiveView hook. Register it on your `LiveSocket`. With esbuild, point at the dep:

```js
import { LanternGrid } from "../deps/lantern/priv/static/lantern/hooks"
import LanternUIHooks from "../deps/lantern_ui/priv/static/lantern_ui_hooks"

const liveSocket = new LiveSocket("/live", Socket, {
  params: { _csrf_token: csrfToken },
  hooks: { ...LanternUIHooks, LanternGrid },
})
```

`LanternUIHooks` powers the date/time cell editors (segmented keyboard entry +
calendar popover). Browsing still works without the hooks — you lose resizing,
one-click NULL, the JSON syntax highlight, and picker interactivity (the
date/time fields then submit their last rendered value).

## Headless data API

The data layer is usable on its own, without the component:

```elixir
{:ok, schemas} = Lantern.list_schemas(source)
{:ok, tables}  = Lantern.list_tables(source)                # defaults to schema: "public"
{:ok, tables}  = Lantern.list_tables(source, schema: "ops")
{:ok, stats}   = Lantern.table_stats(source, schema: "ops") # total/table/index sizes
{:ok, columns} = Lantern.columns(source, "users")          # name, type, nullable, enum, fk
{:ok, page}    = Lantern.query(source, "users",
                   schema: "public",
                   filters: [%{column: "email", op: "contains", value: "@example.com"}],
                   sort_by: "inserted_at", sort_dir: :desc,
                   count: false,
                   limit: 50, offset: 0)

{:ok, row}     = Lantern.insert(source, "users", %{"email" => "a@b.co"})
{:ok, updated} = Lantern.update(source, "users", %{"name" => "Ada"}, %{"id" => "1"})
{:ok, count}   = Lantern.delete(source, "users", [%{"id" => "1"}, %{"id" => "2"}])
```

Write values are passed as strings (or `nil` for SQL `NULL`) and cast to each
column's type by Postgres.

Pass `schema: "..."` to reads, writes, and DDL calls to target non-`public`
Postgres schemas. Identifiers are schema-qualified and quoted safely.

Schema changes (DDL) are available too. Identifiers are quoted and types are
checked against an allowlist before anything touches the database:

```elixir
:ok = Lantern.create_table(source, "widgets", [
        %{name: "id", type: "bigserial", nullable: false, primary_key: true},
        %{name: "label", type: "text"}
      ])
:ok = Lantern.add_column(source, "widgets", %{name: "qty", type: "integer"})
:ok = Lantern.rename_column(source, "widgets", "label", "name")
:ok = Lantern.drop_column(source, "widgets", "qty")
:ok = Lantern.rename_table(source, "widgets", "gadgets")
:ok = Lantern.drop_table(source, "gadgets")
```

## Security

Lantern runs arbitrary reads and writes against the database you give it. By
default, **the raw SQL filter input is hidden** (`allow_raw_filter: false`),
because a literal SQL fragment appended after `WHERE` can call functions and
read other tables under the connection role's privileges.

For operator-facing pages where you trust the user, opt in:

```elixir
<.live_component module={Lantern.Explorer} id="db" source={...} allow_raw_filter={true} />
```

You are responsible for:

- Gating the page behind authentication/authorization (e.g. an admin pipeline).
- Only handing Lantern a `:source` you control. Never build a `:source` from
  untrusted user input — that turns your server into an open SQL proxy.
- Only enabling `allow_raw_filter: true` in trusted operator contexts.

### Read-only deployments

```elixir
<.live_component module={Lantern.Explorer} id="db" source={@reader_source} read_only={true} />
```

`read_only: true` hides write controls and refuses write events, even with
`lockable: true`. Table reads (including filters and exact counts) always use
read-only transactions. Workspace SQL uses the same protection when editing
is locked, the host sets `read_only: true`, or `sql_mode: :read_only` is set.
The latter affects only SQL. PostgreSQL enforces `SET LOCAL transaction_read_only = on`
before the operator statement. The extended protocol accepts a single statement.
The additional name filter rejects known side-effecting calls such as dblink,
backend cancellation and set_config. It can also match comments and literals.

Use a separate `:source` with a non-owner, non-superuser role granted only the
required reads whenever possible. Restrict access to unsafe functions, extensions
and external resources. A read-only transaction cannot prevent every external
effect of a user-defined function. Keep arbitrary SQL disabled for untrusted users.

### Query limits

`Lantern.Explorer`, `Lantern.query/3` and `Lantern.run_query/3` accept the same
positive integer options. For example, a direct read can use

```elixir
Lantern.run_query(source, "SELECT * FROM orders",
  read_only: true, max_rows: 500, max_bytes: 8_000_000, statement_timeout: 5_000)
```

- `:max_rows` defaults to 500. Both functions return `:truncated` when more
  rows were available. This limits returned rows, never the number of rows
  affected by a write. The table grid uses pages of up to 50 rows.
- `:max_bytes` defaults to 8,000,000. Lantern streams small batches and checks
  their Erlang external term size. Exceeding the retained row budget aborts the
  transaction. Postgrex must decode a batch before checking its size, so a
  single large value can still use more memory.
- `:statement_timeout` defaults to 5,000 milliseconds in PostgreSQL. The
  transaction also has a client deadline five seconds longer.

`run_query/3` allows writes by default for compatibility. Statements requiring
execution outside a transaction cannot run in this workspace.

### Lockable editing & audit logging

For host apps that want safe-by-default browsing with explicit unlock (for
example, managers only, locked until opened, typing the branch name on `main`)
and an audit trail of every committed change, pass the host hooks:

```elixir
<.live_component
  module={Lantern.Explorer}
  id="db"
  source={@source}
  allow_sql_workspace={true}
  sql_mode={:guarded}
  lockable={true}
  can_unlock={@is_manager}
  target_label={@branch.name}
  confirm_unlock_text={if @branch.primary?, do: @branch.name}
  notice={if @branch.masked?, do: "Addresses and names are made up in this branch"}
  storage_key={"#{@current_user.id}:#{@branch.id}"}
  authorize_unlock={fn typed -> MyApp.Access.unlock(@current_user, @branch, typed) end}
  on_lock={fn -> MyApp.Audit.lock(@current_user, @branch) end}
  authorize_change={fn action -> MyApp.Access.check_write(@current_user, @branch, action) end}
  on_query={fn query -> MyApp.Audit.query(@current_user, @branch, query) end}
  on_change={fn event -> MyApp.Audit.change(@current_user, @branch, event.action, event.table) end}
/>
```

| Assign | Default | Purpose |
| --- | --- | --- |
| `:lockable` | `false` | Starts editing locked (`Read only` toggle in the toolbar). While locked, every write affordance is hidden, all write events are refused server-side, and SQL runs in read-only transactions. |
| `:locked` | `true` (when `:lockable`) | Initial or host-controlled lock state. Re-locks automatically if `:source` changes or `:can_unlock` becomes `false`. |
| `:can_unlock` | `true` | When `false`, the lock button is disabled and server-side unlock is refused. |
| `:target_label` | `nil` | Label for the target database/branch (e.g. `"staging"` or `"main"`), shown on the lock button, pending-changes bar, and confirmation dialogs. |
| `:confirm_unlock_text` | `nil` | When set, the unlock dialog warns about production impact and requires typing this exact string before unlocking. |
| `:notice` | `nil` | Optional subtle footer text (e.g. masked-branch notice). |
| `:storage_key` | component id | String identifying user and branch for saved queries and SQL history. Rebuild the host JS bundle to use the updated hook. Browser storage persists after logout and remains accessible to same-origin scripts. |
| `:authorize_unlock` | `nil` | Receives the trimmed confirmation string after the local check, or `""` if omitted. |
| `:on_lock` | `nil` | Zero-argument callback when the user explicitly re-locks. The host handles navigation and implicit lock changes. |
| `:authorize_change` | `nil` | Receives an action atom from the list below before each write, including each staged action before the batch, each column step and every writable workspace statement (`:sql`). |
| `:on_query` | `nil` | Receives `%{sql: string, read_only: boolean, row_count: integer or nil}` for every authorized workspace attempt. Count is the number of returned rows, or nil on error. |
| `:on_change` | `nil` | Optional 1-arity callback invoked after every committed mutation with `%{action: atom(), schema: String.t(), table: String.t() \| nil, details: map()}`. Actions: `:insert`, `:update`, `:delete`, `:create_table`, `:drop_table`, `:rename_table`, `:add_column`, `:alter_column`, `:rename_column`, `:drop_column`, `:drop_constraint`, `:create_index`, `:drop_index`, `:sql`. |

Both authorization callbacks must return `:ok` or `{:error, message}` with a
string message. Recheck current permissions there. Notification return values
are ignored. Each committed column step fires separately. Every successful
writable SQL statement, including a SELECT, fires both notifications with
`on_change` details of `%{sql: sql, row_count: count}`. Avoid double-counting
these in audit logs. Redact SQL literals and omit raw row values, changes and
keys from persistent logs.

## Demo

A live demo is running at **[lantern-demo.flickercloud.com](https://lantern-demo.flickercloud.com)** — the shared database is read-only; request a sandbox to get a full read/write Postgres branch of your own.

To run the demo locally, see **[go9/lantern-demo](https://github.com/go9/lantern-demo)**.

## Development

```bash
mix deps.get
mix test                      # unit tests (no database needed)
node --test test/lantern/hooks_test.mjs  # browser storage hook
```

Integration tests run real Postgres round-trips and are excluded by default.
Point them at a database you can create/drop tables in:

```bash
LANTERN_TEST_DATABASE_URL=postgres://postgres:postgres@localhost:5432/lantern_test \
  mix test --include integration
```

## License

MIT © Giovanni Orlando. See [LICENSE](LICENSE).
