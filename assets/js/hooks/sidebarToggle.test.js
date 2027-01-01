import { afterEach, test } from "node:test"
import assert from "node:assert/strict"
import sidebarToggle from "./sidebarToggle.js"

afterEach(() => {
  delete globalThis.document
  delete globalThis.window
  delete globalThis.localStorage
})

for (const [viewport, tablet, first, second] of [
  ["tablet", true, "expanded", "collapsed"],
  ["desktop", false, "collapsed", "expanded"],
]) {
  test(`toggles twice from the responsive default on ${viewport}`, () => {
    const attributes = new Map()
    globalThis.document = {
      documentElement: {
        getAttribute: (name) => attributes.get(name) ?? null,
        setAttribute: (name, value) => attributes.set(name, value),
        removeAttribute: (name) => attributes.delete(name),
      },
    }
    globalThis.window = {
      matchMedia(query) {
        assert.equal(query, "(40rem <= width < 80rem)")
        return { matches: tablet }
      },
    }
    globalThis.localStorage = {}
    const el = new EventTarget()
    sidebarToggle.mounted.call({ el })

    for (const expected of [first, second]) {
      el.dispatchEvent(new Event("click"))
      assert.equal(attributes.get("data-sidebar"), expected)
      assert.equal(localStorage.sidebar, expected)
    }
  })
}
