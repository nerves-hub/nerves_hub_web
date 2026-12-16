// Unit tests for the Health band's selection and the rows it lights.
// Runs on Node's built-in test runner - no dependencies, no DOM:
//
//   node --test assets/js
import { describe, it } from "node:test"
import assert from "node:assert/strict"

import { causes, litKey, toggle } from "./healthTimeline.js"

describe("litKey", () => {
  it("prefers what's under the pointer to what's selected", () => {
    assert.equal(litKey("2", "1"), "2")
    assert.equal(litKey(null, "1"), "1")
    assert.equal(litKey(null, null), null)
  })
})

describe("toggle", () => {
  it("clears a selected stretch and moves to another", () => {
    assert.equal(toggle("1", "1"), null)
    assert.equal(toggle("1", "2"), "2")
    assert.equal(toggle(null, "2"), "2")
  })
})

describe("causes", () => {
  it("reads the ids a stretch names", () => {
    assert.deepEqual(causes("12 7"), ["12", "7"])
    assert.deepEqual(causes(""), [])
    assert.deepEqual(causes(undefined), [])
  })
})
