// Unit tests for how a deployment group's steps pick a mode and which popover
// a click opens. Runs on Node's built-in test runner - no dependencies, no DOM:
//
//   node --test assets/js
import { describe, it } from "node:test"
import assert from "node:assert/strict"

import { fittingMode, toggled } from "./stepFlow.js"

describe("fittingMode", () => {
  it("keeps the pills when they fit", () => {
    assert.equal(
      fittingMode(() => false),
      "pills",
    )
  })

  it("falls back to icons, then to a column", () => {
    assert.equal(
      fittingMode((mode) => mode === "pills"),
      "icons",
    )
    assert.equal(
      fittingMode(() => true),
      "stack",
    )
  })

  it("never measures the column", () => {
    const tried = []
    fittingMode((mode) => tried.push(mode) > 0)
    assert.deepEqual(tried, ["pills", "icons"])
  })
})

describe("toggled", () => {
  it("opens a step, moves to another, and closes on a second click", () => {
    assert.equal(toggled(null, 4), 4)
    assert.equal(toggled(4, 6), 6)
    assert.equal(toggled(6, 6), null)
  })
})
