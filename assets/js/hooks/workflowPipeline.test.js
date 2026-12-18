// Unit tests for where workflowPipeline.js drops a step. Runs on Node's
// built-in test runner:
//
//   node --test assets/js
import { describe, it } from "node:test"
import assert from "node:assert/strict"

import { dropEvent, nearestGap } from "./workflowPipeline.js"

describe("nearestGap", () => {
  const gaps = [
    { gap: 0, center: 100 },
    { gap: 1, center: 340 },
    { gap: 2, center: 580 },
  ]

  it("picks the gap nearest the pointer", () => {
    assert.equal(nearestGap(gaps, 300), 1)
    assert.equal(nearestGap(gaps, 470), 2)
  })

  it("picks the first or last gap past either end", () => {
    assert.equal(nearestGap(gaps, 0), 0)
    assert.equal(nearestGap(gaps, 2000), 2)
  })

  it("has nothing to pick without gaps", () => {
    assert.equal(nearestGap([], 300), null)
  })
})

describe("dropEvent", () => {
  it("adds a palette step at the gap", () => {
    assert.deepEqual(dropEvent({ kind: "monitor" }, 2), ["add", { kind: "monitor", at: 2 }])
  })

  it("moves a pipeline step to the gap", () => {
    assert.deepEqual(dropEvent({ from: 3 }, 0), ["move", { from: 3, to: 0 }])
  })

  it("sends a drop in the first gap, which is 0", () => {
    assert.deepEqual(dropEvent({ from: 1 }, 0), ["move", { from: 1, to: 0 }])
  })

  it("sends nothing without a drag or a gap", () => {
    assert.equal(dropEvent(null, 1), null)
    assert.equal(dropEvent({ kind: "update" }, null), null)
  })
})
