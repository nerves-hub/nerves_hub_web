import { autoUpdate, computePosition, offset, shift, arrow } from "@floating-ui/dom"

export default {
  mounted() {
    this.updated()
  },

  updateTooltip() {
    const arrowLen = this.arrow.offsetWidth

    let placement = this.placement

    autoUpdate(this.el, this.content, () => {
      const sideOffset = {
        top: 15,
        right: 10,
        bottom: 15,
        left: 10,
      }[this.placement]

      computePosition(this.el, this.content, {
        placement,
        strategy: this.strategy,
        // `shift` slides the tooltip back inside the viewport when it would
        // otherwise overflow — without it a wide tooltip near the right-hand
        // edge of the page runs off screen. It has to sit before `arrow` so
        // the arrow is positioned against the shifted box.
        middleware: [offset(sideOffset), shift({ padding: 8 }), arrow({ element: this.arrow })],
      }).then(({ x, y, middlewareData, placement }) => {
        Object.assign(this.content.style, {
          position: this.strategy,
          left: `${x}px`,
          top: `${y}px`,
        })

        const side = placement.split("-")[0]

        const staticSide = {
          top: "bottom",
          right: "left",
          bottom: "top",
          left: "right",
        }[side]

        if (middlewareData.arrow) {
          const { x, y } = middlewareData.arrow

          const border = {
            top: "0 1px 1px 0",
            right: "0 0 1px 1px",
            bottom: "1px 0 0 1px",
            left: "1px 1px 0 0",
          }[this.placement]

          Object.assign(this.arrow.style, {
            left: x != null ? `${x}px` : "",
            top: y != null ? `${y}px` : "",
            // Ensure the static side gets unset when
            // flipping to other placements' axes.
            right: "",
            bottom: "",
            [staticSide]: `${(-arrowLen - 1) / 2}px`,
            "border-width": border,
          })
        }
      })
    })
  },

  showTooltip() {
    this.content.style.display = "block"
    this.updateTooltip()
  },

  hideTooltip() {
    this.content.style.display = ""
  },

  updated() {
    this.content = this.el.getElementsByClassName("tooltip-content")[0]
    this.arrow = this.el.getElementsByClassName("tooltip-arrow")[0]
    this.placement = this.el.dataset.placement || "bottom"
    // "fixed" escapes an ancestor that clips its overflow.
    this.strategy = this.el.dataset.strategy || "absolute"

    this.el.addEventListener("mouseover", this.showTooltip.bind(this))
    this.el.addEventListener("mouseout", this.hideTooltip.bind(this))
  },
}
