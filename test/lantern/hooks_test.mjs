// Run with node --test test/lantern/hooks_test.mjs
import assert from "node:assert/strict"
import test from "node:test"
import { LanternGrid } from "../../priv/static/lantern/hooks.js"

test("SQL history follows the user and branch, including after a grid update", () => {
  const db = new Map()
  globalThis.window = globalThis.document = { addEventListener() {} }
  globalThis.localStorage = {
    getItem: key => db.get(key),
    setItem: (key, value) => db.set(key, value),
  }

  const listeners = []
  const restored = []
  function mount(storageKey) {
    const hook = {
      ...LanternGrid,
      el: { dataset: { storageKey }, id: "grid", querySelector() {}, addEventListener() {} },
      handleEvent(name, fn) {
        if (name === "lantern:persist-sql-state") listeners.push(fn)
      },
      pushEventTo(_, name, state) {
        if (name === "restore_sql_state") restored.push(state)
      },
    }
    hook.mounted()
    return hook
  }

  const grid = mount("a:main")
  mount("b:main")
  const persist = sql => listeners.forEach(fn =>
    fn({ storage_key: "a:main", sql_history: [sql], saved_queries: [] })
  )
  persist("SELECT 1")
  assert.deepEqual([...db.keys()], ["lantern:a:main:sql-state"])

  grid.el.dataset.storageKey = "a:masked"
  grid.updated()
  assert.deepEqual(restored.at(-1), { storage_key: "a:masked", saved_queries: [], sql_history: [] })
  persist("stale")
  grid.el.dataset.storageKey = "a:main"
  grid.updated()
  assert.deepEqual(restored.at(-1).sql_history, ["SELECT 1"])
})
