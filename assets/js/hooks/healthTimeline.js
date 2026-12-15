// The Health band and the detections table on the device Health tab. Hovering
// a stretch of the band (or focusing it) lights the rows of the detections
// that made it that status while the CSS tooltip shows; tapping one selects
// it, which on a phone opens its detail under the band, and keeps the rows
// lit until it's tapped again.
//
// Each stretch is a button carrying:
//   data-band-span   a key that stays the same across updates
//   data-causes      the ids of the detections behind it, space separated
//   data-level       its status, which a lit row takes the colour of
// and its detail is the element with the same key in `data-band-detail`. Each
// row of the table carries its detection's id in `data-detection-row`, and is
// lit by setting its `data-lit` to the level.

// What to light: what's under the pointer, else what's selected, else nothing.
export function litKey(hovered, selected) {
  return hovered ?? selected ?? null
}

// Tapping a selected stretch clears it; tapping another moves to it.
export function toggle(selected, key) {
  return selected === key ? null : key
}

// The detection ids a stretch names, from its `data-causes`.
export function causes(value) {
  return (value ?? "").split(" ").filter((id) => id !== "")
}

export default {
  mounted() {
    this.hovered = null
    this.selected = null

    this.onOver = (event) => {
      const span = event.target.closest("[data-band-span]")
      if (!span || event.pointerType === "touch") return

      this.hovered = span.dataset.bandSpan
      this.apply()
    }

    // Focus counts as hovering only from the keyboard, so a tap that focuses
    // the button doesn't keep the rows lit after a second tap clears it.
    this.onFocus = (event) => {
      if (event.target.matches?.(":focus-visible")) this.onOver(event)
    }

    this.onOut = (event) => {
      const span = event.target.closest("[data-band-span]")
      if (!span || span.contains(event.relatedTarget)) return

      this.hovered = null
      this.apply()
    }

    this.onClick = (event) => {
      const span = event.target.closest("[data-band-span]")
      if (!span) return

      this.selected = toggle(this.selected, span.dataset.bandSpan)
      this.apply()
    }

    this.el.addEventListener("pointerover", this.onOver)
    this.el.addEventListener("pointerout", this.onOut)
    this.el.addEventListener("focusin", this.onFocus)
    this.el.addEventListener("focusout", this.onOut)
    this.el.addEventListener("click", this.onClick)
  },

  // The server redraws the card every minute and on every zoom, which drops
  // what this set, so it's put back. A stretch that has gone can't stay
  // selected.
  updated() {
    if (this.selected && !this.span(this.selected)) this.selected = null
    if (this.hovered && !this.span(this.hovered)) this.hovered = null
    this.apply()
  },

  span(key) {
    return this.el.querySelector(`[data-band-span="${CSS.escape(key)}"]`)
  },

  apply() {
    for (const button of this.el.querySelectorAll("[data-band-span]")) {
      button.setAttribute("aria-pressed", String(button.dataset.bandSpan === this.selected))
    }

    for (const detail of this.el.querySelectorAll("[data-band-detail]")) {
      detail.style.display = detail.dataset.bandDetail === this.selected ? "" : "none"
    }

    const key = litKey(this.hovered, this.selected)
    const span = key && this.span(key)
    const lit = span ? causes(span.dataset.causes) : []

    for (const row of this.el.querySelectorAll("[data-detection-row]")) {
      if (lit.includes(row.dataset.detectionRow)) {
        row.dataset.lit = span.dataset.level
      } else {
        delete row.dataset.lit
      }
    }
  },
}
