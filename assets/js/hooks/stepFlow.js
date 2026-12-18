// The steps of a deployment group's release on its Overview
// (NervesHubWeb.Components.DeploymentGroupPage.StepFlow): titled pills when
// every one fits on one line, icons when they don't, and a column when even
// the icons don't. The server guesses from the titles' length; this measures
// and settles it, and again whenever the flow changes width.
//
// It also opens each step's popover, which the server renders hidden, one at
// a time: a click on a step opens or closes it, its arrows move to the step
// before or after, and Escape or a click elsewhere closes it. Every change
// goes through `this.js()`, so the page's refresh keeps it.

// The ways to draw the steps, roomiest first.
export const MODES = ["pills", "icons", "stack"]

// The first mode that fits, given a function that says whether a mode
// overflows. A column always fits.
export function fittingMode(overflows) {
  return MODES.find((mode) => mode === "stack" || !overflows(mode))
}

// Which step's popover is open after a click on step `number`: a second click
// on the open one closes it.
export function toggled(open, number) {
  return open === number ? null : number
}

// Whether a row's last item, the done mark, is pushed past its right edge.
// Items never shrink, so a row that doesn't fit pushes it out; the popovers
// hang below and don't count.
function overflows(row) {
  const last = row.lastElementChild
  return last !== null && last.getBoundingClientRect().right > row.getBoundingClientRect().right + 0.5
}

export default {
  mounted() {
    this.open = null
    this.width = null

    this.onClick = (event) => {
      const go = event.target.closest("[data-step-go]")
      const toggle = event.target.closest("[data-step-toggle]")

      if (go) {
        if (!go.disabled) this.show(Number(go.dataset.stepGo))
      } else if (toggle) {
        this.show(toggled(this.open, Number(toggle.dataset.stepToggle)))
      } else if (!event.target.closest("[data-step-popover]")) {
        this.show(null)
      }
    }

    this.onDocumentClick = (event) => {
      if (this.open !== null && !this.el.contains(event.target)) this.show(null)
    }

    this.onKeydown = (event) => {
      if (event.key !== "Escape" || this.open === null) return

      const number = this.open
      this.show(null)
      this.visibleToggle(number)?.focus()
    }

    // `this.js().show` shows the popover on the next frame, before the browser
    // paints it, so it can only be measured then. The event doesn't bubble,
    // so this listens as it comes down.
    this.onShown = (event) => {
      if (event.target.matches("[data-step-popover]")) this.place()
    }

    this.el.addEventListener("click", this.onClick)
    this.el.addEventListener("phx:show-end", this.onShown, true)
    document.addEventListener("click", this.onDocumentClick)
    window.addEventListener("keydown", this.onKeydown)

    // A zero-height line across the flow, so the mode changing the flow's
    // height never sets the observer off again.
    this.observer = new ResizeObserver(([entry]) => {
      if (entry.contentRect.width === this.width) return

      this.width = entry.contentRect.width
      this.fit()
    })
    this.observer.observe(this.el.querySelector("[data-flow-width]"))

    this.fit()
  },

  updated() {
    this.fit()
  },

  destroyed() {
    this.observer.disconnect()
    this.el.removeEventListener("click", this.onClick)
    this.el.removeEventListener("phx:show-end", this.onShown, true)
    document.removeEventListener("click", this.onDocumentClick)
    window.removeEventListener("keydown", this.onKeydown)
  },

  // Tries each mode in turn, all before the browser paints, and keeps the
  // first that fits.
  fit() {
    const row = this.el.querySelector("[data-flow-row]")
    if (!row) return

    const mode = fittingMode((mode) => {
      this.el.dataset.flow = mode
      return overflows(row)
    })

    this.js().setAttribute(this.el, "data-flow", mode)
    this.place()
  },

  show(number) {
    for (const popover of this.el.querySelectorAll("[data-step-popover]")) {
      if (Number(popover.dataset.stepPopover) === number) {
        this.js().show(popover)
      } else {
        this.js().hide(popover)
      }
    }

    for (const toggle of this.el.querySelectorAll("[data-step-toggle]")) {
      this.js().setAttribute(toggle, "aria-expanded", String(Number(toggle.dataset.stepToggle) === number))
    }

    this.open = number
  },

  // Hangs the open popover from its step's left edge, or from its right edge
  // when it would otherwise run past the flow's.
  place() {
    if (this.open === null) return

    const popover = this.el.querySelector(`[data-step-popover="${this.open}"]`)
    if (!popover || popover.style.display === "none") return

    popover.removeAttribute("data-align")
    const end = popover.getBoundingClientRect().right > this.el.getBoundingClientRect().right

    if (end) {
      this.js().setAttribute(popover, "data-align", "end")
    } else {
      this.js().removeAttribute(popover, "data-align")
    }
  },

  // The step's button that's drawn in the current mode: the step under way
  // has one for its pill and one for its card.
  visibleToggle(number) {
    return Array.from(this.el.querySelectorAll(`[data-step-toggle="${number}"]`)).find(
      (toggle) => toggle.offsetParent !== null,
    )
  },
}
