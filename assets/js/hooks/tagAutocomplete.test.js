// Unit tests for the TagAutocomplete hook's commit mode (`data-commit-event`),
// where Enter or a comma adds the typed tag instead of leaving it in the field.
// Runs on Node's built-in test runner, so the hook's methods are called on a
// stand-in for the element rather than on a real DOM.
import { describe, it } from "node:test"
import assert from "node:assert/strict"

import TagAutocomplete from "./tagAutocomplete.js"

function hook({ value = "", listHidden = true, activeIndex = -1 } = {}) {
  const pushed = []

  const instance = Object.assign(Object.create(TagAutocomplete), {
    commitEvent: "add-tag",
    single: true,
    input: { value, focus() {} },
    list: { hidden: listHidden, innerHTML: "" },
    activeIndex,
    el: {},
    pushEventTo: (_target, event, payload) => pushed.push([event, payload]),
  })

  return { instance, pushed }
}

function keydown(key) {
  return {
    key,
    defaultPrevented: false,
    propagationStopped: false,
    preventDefault() {
      this.defaultPrevented = true
    },
    stopPropagation() {
      this.propagationStopped = true
    },
  }
}

describe("commit mode", () => {
  it("adds the typed tag on Enter, without submitting the form", () => {
    const { instance, pushed } = hook({ value: " roof-2 " })
    const event = keydown("Enter")

    assert.equal(instance.commitKey(event), true)
    assert.equal(event.defaultPrevented, true)
    assert.deepEqual(pushed, [["add-tag", { tag: "roof-2" }]])
    assert.equal(instance.input.value, "")
  })

  it("adds the typed tag on a comma, and doesn't type the comma", () => {
    const { instance, pushed } = hook({ value: "roof-2" })
    const event = keydown(",")

    assert.equal(instance.commitKey(event), true)
    assert.equal(event.defaultPrevented, true)
    assert.deepEqual(pushed, [["add-tag", { tag: "roof-2" }]])
  })

  it("leaves Enter to submit the form when nothing is typed", () => {
    const { instance, pushed } = hook({ value: "  " })
    const event = keydown("Enter")

    assert.equal(instance.commitKey(event), false)
    assert.equal(event.defaultPrevented, false)
    assert.deepEqual(pushed, [])
  })

  it("swallows a comma when nothing is typed", () => {
    const { instance, pushed } = hook()
    const event = keydown(",")

    assert.equal(instance.commitKey(event), true)
    assert.equal(event.defaultPrevented, true)
    assert.deepEqual(pushed, [])
  })

  it("leaves Enter to the highlighted suggestion", () => {
    const { instance, pushed } = hook({ value: "ro", listHidden: false, activeIndex: 0 })

    assert.equal(instance.commitKey(keydown("Enter")), false)
    assert.deepEqual(pushed, [])
  })

  it("ignores other keys", () => {
    const { instance, pushed } = hook({ value: "roof" })

    assert.equal(instance.commitKey(keydown("a")), false)
    assert.deepEqual(pushed, [])
  })

  it("adds a picked suggestion straight away", () => {
    const { instance, pushed } = hook({ value: "ro", listHidden: false })

    instance.select("roof-2")

    assert.deepEqual(pushed, [["add-tag", { tag: "roof-2" }]])
    assert.equal(instance.input.value, "")
  })
})

describe("escape", () => {
  it("closes open suggestions without reaching what the field sits in", () => {
    const { instance } = hook({ value: "ro", listHidden: false })
    instance.commitEvent = undefined
    instance.list.children = [{}]
    const event = keydown("Escape")

    instance.handleKeydown(event)

    assert.equal(instance.list.hidden, true)
    assert.equal(event.propagationStopped, true)
  })

  it("lets escape through when no suggestions are showing", () => {
    const { instance } = hook({ value: "ro" })
    instance.commitEvent = undefined
    const event = keydown("Escape")

    instance.handleKeydown(event)

    assert.equal(event.propagationStopped, false)
  })
})

describe("server search", () => {
  // A search-mode hook whose `pushEvent` holds each reply callback until the
  // test answers it, and whose `render` records what would be shown.
  function searching(value) {
    const searches = []
    const rendered = []

    const instance = Object.assign(Object.create(TagAutocomplete), {
      searchEvent: "search-tags",
      single: true,
      input: { value },
      list: { hidden: true, innerHTML: "" },
      searchTimer: null,
      pendingToken: null,
      pushEvent: (_event, { query }, reply) => searches.push({ query, reply }),
      render: (tags) => rendered.push(tags),
      hide() {},
    })

    return { instance, searches, rendered }
  }

  function type(instance, value) {
    instance.input.value = value
    instance.searchOnServer()
  }

  it("ignores a reply for an earlier token while a newer one waits out the debounce", (t) => {
    t.mock.timers.enable({ apis: ["setTimeout"] })
    const { instance, searches, rendered } = searching("")

    type(instance, "pro")
    t.mock.timers.tick(150)
    type(instance, "prod")

    searches[0].reply({ tags: ["production"] })

    assert.deepEqual(rendered, [], "the reply for 'pro' arrived after 'prod' was typed")
  })

  it("shows the reply for the token still in the field", (t) => {
    t.mock.timers.enable({ apis: ["setTimeout"] })
    const { instance, searches, rendered } = searching("")

    type(instance, "prod")
    t.mock.timers.tick(150)
    searches[0].reply({ tags: ["production"] })

    assert.deepEqual(rendered, [["production"]])
  })

  it("ignores a reply that arrives after the field loses focus", (t) => {
    t.mock.timers.enable({ apis: ["setTimeout"] })
    const { instance, searches, rendered } = searching("")

    type(instance, "prod")
    t.mock.timers.tick(150)
    instance.cancelSearch()
    searches[0].reply({ tags: ["production"] })

    assert.deepEqual(rendered, [])
  })

  it("sends nothing if the field loses focus during the debounce", (t) => {
    t.mock.timers.enable({ apis: ["setTimeout"] })
    const { instance, searches } = searching("")

    type(instance, "prod")
    instance.cancelSearch()
    t.mock.timers.tick(150)

    assert.deepEqual(searches, [])
  })
})
