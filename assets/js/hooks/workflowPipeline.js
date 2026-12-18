// Drag and drop for the workflow builder's pipeline.
//
// The hook sits on the canvas, around the palette and the pipeline. A step
// from the palette (`data-palette-kind`) or a step in the pipeline
// (`data-step-index`, when it's draggable) can be dropped anywhere along the
// pipeline: it lands in the gap between steps (`data-gap`) nearest the
// pointer, which is lit while it's over it. A palette step pushes `add` with
// its kind and the gap, a pipeline step pushes `move` with its index and the
// gap. The server keeps the last step last, whatever is sent.
//
// Every move also has a button (the palette's own, and Move earlier / Move
// later in the step's panel), so dragging is never the only way.

// The gap whose centre is nearest `x`, from `{gap, center}` pairs.
export function nearestGap(gaps, x) {
  let nearest = null

  for (const candidate of gaps) {
    if (nearest === null || Math.abs(candidate.center - x) < Math.abs(nearest.center - x)) {
      nearest = candidate
    }
  }

  return nearest && nearest.gap
}

// What a drop sends: `add` for a palette step, `move` for a pipeline step,
// or nothing when there's no gap to drop it in.
export function dropEvent(dragging, gap) {
  if (dragging === null || gap === null || gap === undefined) return null
  if (dragging.kind) return ["add", { kind: dragging.kind, at: gap }]

  return ["move", { from: dragging.from, to: gap }]
}

export default {
  mounted() {
    this.dragging = null

    this.onDragStart = (event) => {
      const chip = event.target.closest("[data-palette-kind]")
      const step = event.target.closest("[data-step-index]")

      if (chip && !chip.disabled) {
        this.dragging = { kind: chip.dataset.paletteKind }
      } else if (step && step.getAttribute("draggable") === "true") {
        this.dragging = { from: Number(step.dataset.stepIndex) }
      } else {
        return
      }

      event.dataTransfer.effectAllowed = this.dragging.kind ? "copy" : "move"
      event.dataTransfer.setData("text/plain", "")
    }

    this.onDragOver = (event) => {
      if (this.dragging === null) return

      const gap = this.gapAt(event)
      this.light(gap)

      if (gap !== null) {
        event.preventDefault()
        event.dataTransfer.dropEffect = this.dragging.kind ? "copy" : "move"
      }
    }

    this.onDrop = (event) => {
      const drop = dropEvent(this.dragging, this.gapAt(event))

      if (drop) {
        event.preventDefault()
        this.pushEvent(...drop)
      }

      this.reset()
    }

    this.onDragEnd = () => this.reset()

    this.el.addEventListener("dragstart", this.onDragStart)
    this.el.addEventListener("dragover", this.onDragOver)
    this.el.addEventListener("drop", this.onDrop)
    this.el.addEventListener("dragend", this.onDragEnd)
  },

  destroyed() {
    this.el.removeEventListener("dragstart", this.onDragStart)
    this.el.removeEventListener("dragover", this.onDragOver)
    this.el.removeEventListener("drop", this.onDrop)
    this.el.removeEventListener("dragend", this.onDragEnd)
  },

  // Only over the pipeline: dropping on the palette or the estimate does nothing.
  gapAt(event) {
    const pipeline = this.el.querySelector("#workflow-pipeline")
    if (!pipeline || !pipeline.contains(event.target)) return null

    const gaps = Array.from(pipeline.querySelectorAll("[data-gap]")).map((el) => {
      const rect = el.getBoundingClientRect()
      return { gap: Number(el.dataset.gap), center: rect.left + rect.width / 2 }
    })

    return nearestGap(gaps, event.clientX)
  },

  light(gap) {
    for (const el of this.el.querySelectorAll("[data-gap]")) {
      el.toggleAttribute("data-over", gap !== null && Number(el.dataset.gap) === gap)
    }
  },

  reset() {
    this.dragging = null
    this.light(null)
  },
}
