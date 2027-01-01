// Toggles the collapsed/expanded sidebar state. Mirrors the theme switcher:
// the state lives in `data-sidebar` on <html> and is persisted to localStorage
// (restored before first paint by the inline script in root.html.heex).
export default {
  mounted() {
    this.el.addEventListener("click", () => {
      const root = document.documentElement
      const preference = root.getAttribute("data-sidebar")
      const collapsed = preference === null
        ? window.matchMedia("(40rem <= width < 80rem)").matches
        : preference === "collapsed"
      const next = collapsed ? "expanded" : "collapsed"

      root.setAttribute("data-sidebar", next)
      localStorage.sidebar = next
    })
  },
}
