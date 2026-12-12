import Chart from "chart.js/auto"
import zoomPlugin from "chartjs-plugin-zoom"
import { format } from "date-fns"
import { whenFontsLoaded } from "../helpers/fonts.js"
import { overlaps } from "./connectionLane.js"

// A metric's history on the device Health tab: one line over the selected
// time frame, or separate readings if the user picked scatter, with the
// device's health profile thresholds drawn across it as dashed lines and the
// area past the warning threshold tinted. Spans when the device had no
// connection are shaded, and the line breaks across them; the connection lane
// above the charts darkens the one it's pointing at. Hovering puts a
// crosshair on the nearest reading; dragging across a chart zooms every chart
// on the tab to that span. Behind the line, the device's peers (the others on
// its firmware and memory size) are a grey band, hour by hour: their typical
// reading as a line, and the spread most of them fall in around it.
//
// The element carries:
//   data-key          the metric key, which server events are addressed by
//   data-metrics      the readings, as [{x: unix ms, y: value}]
//   data-thresholds   {operator, warning, alert}, or null without a profile
//   data-max          the top of the scale to start from, or empty
//   data-value-unit   "%", "°C", "MB" or empty, for the axis and tooltip
//   data-mintime / data-maxtime   the time frame's bounds
//   data-time-unit    "minute", "hour" or "day", for the axis ticks
//   data-offline      when the device had no connection, as [[from, until]] in unix ms
//   data-chart-style  "line" or "scatter"
//   data-peers        the peers' hours, as [{x: unix ms at the hour's start, typical, low, high}]

Chart.register(zoomPlugin)

// Inter is the app's sans (see app.css). chart.js draws on a canvas, so it is
// named here too, and the chart waits for it before drawing.
const FONT_FAMILY = "Inter, system-ui, sans-serif"
const FONT = `11px ${FONT_FAMILY}`

// The space between axis ticks for each time frame: half-hours across three
// hours, every four hours across a day, and days across a week.
const TICK_STEPS = { minute: 30, hour: 4, day: 1 }

const TICK_FORMATS = {
  millisecond: "h:mm:ss.SSS a",
  second: "h:mm:ss a",
  minute: "h:mm a",
  hour: "h:mm a",
  day: "MMM d",
}

// Replaces chart.js's ticks with ones on round times for the time frame, such
// as 9:00 and 9:30 rather than 9:03 and 9:33. Stepping with the Date setters
// keeps them on the wall clock across a daylight-saving change. A zoomed chart
// has no unit set and keeps chart.js's own.
function alignedTicks(scale) {
  const unit = scale.options.time.unit
  const step = TICK_STEPS[unit]
  if (!step) return

  const cursor = new Date(scale.min)
  cursor.setSeconds(0, 0)
  if (unit !== "minute") cursor.setMinutes(0)
  if (unit === "day") cursor.setHours(0)

  const advance = {
    minute: () => cursor.setMinutes(cursor.getMinutes() + 1),
    hour: () => cursor.setHours(cursor.getHours() + 1),
    day: () => cursor.setDate(cursor.getDate() + 1),
  }[unit]

  const position = {
    minute: () => cursor.getMinutes(),
    hour: () => cursor.getHours(),
    day: () => 0,
  }[unit]

  while (cursor.getTime() < scale.min || position() % step !== 0) advance()

  const ticks = []
  while (cursor.getTime() <= scale.max) {
    ticks.push({ value: cursor.getTime() })
    for (let i = 0; i < step; i++) advance()
  }

  scale.ticks = ticks
}

// The page's own tokens, read off the document root so the charts follow the
// light/dark swap.
function palette() {
  const styles = getComputedStyle(document.documentElement)
  const token = (name) => styles.getPropertyValue(name).trim()

  return {
    line: token("--color-chart-1"),
    grid: token("--color-line-subtle"),
    baseline: token("--color-line-strong"),
    tick: token("--color-content-faint"),
    crosshair: token("--color-content-muted"),
    surface: token("--color-surface-raised"),
    border: token("--color-line-default"),
    tooltipTitle: token("--color-content-muted"),
    tooltipBody: token("--color-content-strong"),
    warning: token("--color-warning"),
    warningContent: token("--color-warning-content"),
    alert: token("--color-alert"),
    alertContent: token("--color-alert-content"),
    offline: token("--color-content-muted"),
    peers: token("--color-content-faint"),
    anomaly: token("--color-anomaly"),
    anomalyMark: token("--color-anomaly-mark"),
    anomalyContent: token("--color-anomaly-content"),
  }
}

// "88%", but "46 °C" and "1612 MB".
function withUnit(value, unit) {
  const rounded = Math.round(value * 10) / 10
  if (!unit) return `${rounded}`
  return unit === "%" ? `${rounded}%` : `${rounded} ${unit}`
}

// The axis drops the C from °C to stay narrow.
function axisLabel(value, unit) {
  if (unit === "%") return `${value}%`
  if (unit === "°C") return `${value}°`
  return `${value}`
}

// Each chart's offline spans, by canvas. Kept out of chart.js's options, whose
// resolver can't iterate an array of arrays.
const offlinePeriods = new WeakMap()

const periodsFor = (chart) => offlinePeriods.get(chart.canvas) || []

// The offline span the connection lane has under the pointer or selected, as
// [from, until] in unix ms, whose bands every chart darkens. One lane per
// page, so one for all the charts.
let highlightedOffline = null

// Each chart's peers' band, by canvas, kept out of chart.js's options as the
// offline spans are.
const peerBands = new WeakMap()

const bandFor = (chart) => peerBands.get(chart.canvas) || []

const HOUR = 3_600_000

// Each chart's anomalies, by canvas, kept out of chart.js's options as the
// offline spans are: each one's usual range, from the week it was learned
// over to when the anomaly ended, and when the metric left it.
const anomalyBands = new WeakMap()

const anomaliesFor = (chart) => anomalyBands.get(chart.canvas) || []

// The peers' hour a reading falls in, if there is one.
function peerHour(chart, x) {
  return bandFor(chart).find((hour) => x >= hour.x && x < hour.x + HOUR)
}

// "Peers 30.4% (24–36)"
function peersText(hour, unit) {
  const round = (value) => Math.round(value * 10) / 10
  return `Peers ${withUnit(hour.typical, unit)} (${round(hour.low)}–${round(hour.high)})`
}

// Whether the device was offline at some point between two readings, so the
// line between them would draw over a time it reported nothing.
function offlineBetween(periods, from, to) {
  return periods.some(([start, stop]) => start < to && stop > from)
}

// Shades the spans when the device had no connection, under everything else,
// naming each one along the bottom where it's wide enough to fit.
const offlinePlugin = {
  id: "healthOffline",

  beforeDatasetsDraw(chart, _args, options) {
    const periods = periodsFor(chart)
    if (periods.length === 0) return

    const { colors } = options

    const { ctx, chartArea: area, scales } = chart
    const x = scales.x

    ctx.save()
    ctx.beginPath()
    ctx.rect(area.left, area.top, area.right - area.left, area.bottom - area.top)
    ctx.clip()

    for (const [from, until] of periods) {
      if (until < x.min || from > x.max) continue

      const left = Math.max(x.getPixelForValue(from), area.left)
      const right = Math.min(x.getPixelForValue(until), area.right)
      const width = right - left
      if (width <= 0) continue

      const highlighted = highlightedOffline && overlaps(highlightedOffline, [from, until])

      ctx.globalAlpha = highlighted ? 0.2 : 0.08
      ctx.fillStyle = colors.offline
      ctx.fillRect(left, area.top, width, area.bottom - area.top)
      ctx.globalAlpha = 1

      if (width >= 44) {
        ctx.font = `500 10px ${FONT_FAMILY}`
        ctx.fillStyle = colors.tick
        ctx.textAlign = "center"
        ctx.textBaseline = "alphabetic"
        ctx.fillText("Offline", left + width / 2, area.bottom - 6)
      }
    }

    ctx.restore()
  },
}

// The peers' band under the device's line: the spread most of them fall in,
// with their typical reading through it, each hour drawn at its middle. An
// hour too few of them reported in breaks the band. The scale stretches to
// take the band in, so a device far from its peers still shows them.
const peersPlugin = {
  id: "healthPeers",

  afterDataLimits(chart, { scale }) {
    if (scale.axis !== "y") return

    const band = bandFor(chart)
    if (band.length === 0) return

    scale.min = Math.min(scale.min, ...band.map((hour) => hour.low))
    scale.max = Math.max(scale.max, ...band.map((hour) => hour.high))
  },

  beforeDatasetsDraw(chart, _args, options) {
    const band = bandFor(chart)
    if (band.length === 0) return

    const { ctx, chartArea: area, scales } = chart
    const x = (hour) => scales.x.getPixelForValue(hour.x + HOUR / 2)
    const y = (value) => scales.y.getPixelForValue(value)

    // Runs of hours one after another.
    const runs = []
    for (const hour of band) {
      const run = runs[runs.length - 1]
      if (run && hour.x - run[run.length - 1].x <= HOUR) run.push(hour)
      else runs.push([hour])
    }

    ctx.save()
    ctx.beginPath()
    ctx.rect(area.left, area.top, area.right - area.left, area.bottom - area.top)
    ctx.clip()

    // Through each hour's value, from the first to the last.
    const trace = (points, value) =>
      points.forEach((hour, index) => {
        if (index === 0) ctx.moveTo(x(hour), y(value(hour)))
        else ctx.lineTo(x(hour), y(value(hour)))
      })

    for (const run of runs) {
      // One hour alone is a short bar, so it still shows.
      const [only] = run
      const points = run.length > 1 ? run : [{ ...only, x: only.x - HOUR / 4 }, { ...only, x: only.x + HOUR / 4 }]

      ctx.beginPath()
      trace(points, (hour) => hour.high)
      for (const hour of [...points].reverse()) ctx.lineTo(x(hour), y(hour.low))
      ctx.closePath()
      ctx.globalAlpha = 0.16
      ctx.fillStyle = options.color
      ctx.fill()

      ctx.beginPath()
      trace(points, (hour) => hour.typical)
      ctx.globalAlpha = 0.7
      ctx.lineWidth = 1.25
      ctx.strokeStyle = options.color
      ctx.stroke()
    }

    ctx.restore()
  },
}

// An anomaly's usual range behind the line, the time since the metric left
// it shaded, and a dashed line where it left, named above. The scale stretches
// to take the range in, so a metric far above it still shows where it was.
const anomaliesPlugin = {
  id: "healthAnomalies",

  afterDataLimits(chart, { scale }) {
    if (scale.axis !== "y") return

    const anomalies = anomaliesFor(chart)
    if (anomalies.length === 0) return

    scale.min = Math.min(scale.min, ...anomalies.map((anomaly) => anomaly.low))
    scale.max = Math.max(scale.max, ...anomalies.map((anomaly) => anomaly.high))
  },

  beforeDatasetsDraw(chart, _args, options) {
    const anomalies = anomaliesFor(chart)
    if (anomalies.length === 0) return

    const { colors } = options
    const { ctx, chartArea: area, scales } = chart
    const x = scales.x
    const y = scales.y
    const at = (time) => Math.min(Math.max(x.getPixelForValue(time), area.left), area.right)

    ctx.save()
    ctx.beginPath()
    ctx.rect(area.left, area.top, area.right - area.left, area.bottom - area.top)
    ctx.clip()

    for (const anomaly of anomalies) {
      if (anomaly.until < x.min || anomaly.learned > x.max) continue

      const left = at(anomaly.learned)
      const start = at(anomaly.from)
      const right = at(anomaly.until)

      ctx.fillStyle = colors.anomaly

      if (right > start) {
        ctx.globalAlpha = 0.07
        ctx.fillRect(start, area.top, right - start, area.bottom - area.top)
      }

      const top = y.getPixelForValue(anomaly.high)
      const bottom = y.getPixelForValue(anomaly.low)
      ctx.globalAlpha = 0.18
      ctx.fillRect(left, top, right - left, Math.max(bottom - top, 1))
      ctx.globalAlpha = 1

      if (anomaly.from < x.min || anomaly.from > x.max) continue

      const line = Math.round(start) + 0.5
      ctx.beginPath()
      ctx.setLineDash([3, 3])
      ctx.lineWidth = 1.25
      ctx.strokeStyle = colors.anomalyMark
      ctx.moveTo(line, area.top + 22)
      ctx.lineTo(line, area.bottom)
      ctx.stroke()
      ctx.setLineDash([])
    }

    ctx.restore()
  },

  // The label goes over the readings and the thresholds' names, on a backing
  // of the chart's own background, so it reads wherever the line runs.
  afterDatasetsDraw(chart, _args, options) {
    const anomalies = anomaliesFor(chart)
    if (anomalies.length === 0) return

    const { colors } = options
    const { ctx, chartArea: area, scales } = chart
    const x = scales.x

    ctx.save()
    ctx.font = `500 10px ${FONT_FAMILY}`
    ctx.textBaseline = "alphabetic"

    for (const anomaly of anomalies) {
      if (anomaly.from < x.min || anomaly.from > x.max) continue

      const line = Math.round(x.getPixelForValue(anomaly.from)) + 0.5
      const label = `Left its usual range ${format(new Date(anomaly.from), "MMM d, h:mm a")}`
      const width = ctx.measureText(label).width

      // Left of the line, unless there's no room there.
      const fitsLeft = width + 12 <= line - area.left
      const textX = fitsLeft ? line - 6 : line + 6
      const left = fitsLeft ? textX - width : textX

      ctx.fillStyle = colors.surface
      ctx.globalAlpha = 0.9
      ctx.fillRect(left - 3, area.top + 22, width + 6, 13)
      ctx.globalAlpha = 1

      ctx.fillStyle = colors.anomalyContent
      ctx.textAlign = fitsLeft ? "right" : "left"
      ctx.fillText(label, textX, area.top + 31)
    }

    ctx.restore()
  },
}

// Draws the thresholds behind the line: the tint past the warning threshold,
// then a dashed line at each threshold with its name above it, the warning's
// at the left and the alert's at the right. A threshold off the scale isn't
// drawn; the server says so beside the chart instead.
const thresholdsPlugin = {
  id: "healthThresholds",

  beforeDatasetsDraw(chart, _args, options) {
    const { thresholds, colors } = options
    if (!thresholds) return

    const { ctx, chartArea: area, scales } = chart
    const y = scales.y
    const onScale = (value) => typeof value === "number" && value >= y.min && value <= y.max

    ctx.save()

    if (onScale(thresholds.warning)) {
      const edge = y.getPixelForValue(thresholds.warning)
      const [top, bottom] = thresholds.operator === "lte" ? [edge, area.bottom] : [area.top, edge]

      ctx.globalAlpha = 0.07
      ctx.fillStyle = colors.warning
      ctx.fillRect(area.left, top, area.right - area.left, bottom - top)
      ctx.globalAlpha = 1
    }

    const line = (value, stroke, text, label, align) => {
      if (!onScale(value)) return

      const at = Math.round(y.getPixelForValue(value)) + 0.5

      ctx.beginPath()
      ctx.setLineDash([4, 3])
      ctx.lineWidth = 1.25
      ctx.strokeStyle = stroke
      ctx.moveTo(area.left, at)
      ctx.lineTo(area.right, at)
      ctx.stroke()

      ctx.setLineDash([])
      ctx.font = `500 10px ${FONT_FAMILY}`
      ctx.fillStyle = text
      ctx.textAlign = align
      ctx.textBaseline = "alphabetic"
      ctx.fillText(label, align === "left" ? area.left + 6 : area.right - 6, at - 4)
    }

    const unit = options.unit
    line(thresholds.warning, colors.warning, colors.warningContent, `Warning ${withUnit(thresholds.warning, unit)}`, "left")
    line(thresholds.alert, colors.alert, colors.alertContent, `Alert ${withUnit(thresholds.alert, unit)}`, "right")

    ctx.restore()
  },
}

// A vertical line through the reading the tooltip is showing. Drawn before
// the line, so the hovered point sits on top of it.
const crosshairPlugin = {
  id: "healthCrosshair",

  beforeDatasetsDraw(chart, _args, options) {
    const active = chart.tooltip?.getActiveElements() || []
    if (active.length === 0) return

    const { ctx, chartArea: area } = chart
    const x = Math.round(active[0].element.x) + 0.5

    ctx.save()
    ctx.beginPath()
    ctx.lineWidth = 1
    ctx.strokeStyle = options.color
    ctx.moveTo(x, area.top)
    ctx.lineTo(x, area.bottom)
    ctx.stroke()
    ctx.restore()
  },
}

// A line hides its points unless there are few enough to read as dots; a
// scatter is only its points.
function applyStyle(dataset, style) {
  const scatter = style === "scatter"

  dataset.showLine = !scatter
  dataset.pointRadius = scatter ? 2 : (ctx) => (ctx.dataset.data.length < 40 ? 2 : 0)
}

function config({ metrics, thresholds, max, unit, timeUnit, minTime, maxTime, style, colors }) {
  const dataset = {
    data: metrics,
    parsing: false,
    borderColor: colors.line,
    borderWidth: 2,
    borderCapStyle: "round",
    borderJoinStyle: "round",
    tension: 0,
    // A missed report or two is bridged; a time the device was offline isn't.
    spanGaps: true,
    segment: {
      borderColor: (ctx) =>
        offlineBetween(periodsFor(ctx.chart), ctx.p0.parsed.x, ctx.p1.parsed.x)
          ? "transparent"
          : undefined,
    },
    pointBackgroundColor: colors.line,
    pointBorderWidth: 0,
    pointHoverRadius: 4,
    pointHoverBorderWidth: 2,
    pointHoverBackgroundColor: colors.line,
    pointHoverBorderColor: colors.surface,
  }

  applyStyle(dataset, style)

  return {
    type: "line",
    data: { datasets: [dataset] },
    options: {
      responsive: true,
      maintainAspectRatio: false,
      animation: false,
      interaction: { mode: "nearest", axis: "x", intersect: false },
      layout: { padding: { top: 2 } },
      plugins: {
        title: { display: false },
        legend: { display: false },
        healthOffline: { colors },
        healthThresholds: { thresholds, colors, unit },
        healthCrosshair: { color: colors.crosshair },
        healthPeers: { color: colors.peers },
        healthAnomalies: { colors },
        tooltip: {
          displayColors: false,
          backgroundColor: colors.surface,
          borderColor: colors.border,
          borderWidth: 1,
          cornerRadius: 4,
          caretSize: 0,
          padding: { x: 10, y: 8 },
          titleColor: colors.tooltipTitle,
          titleFont: { family: FONT_FAMILY, size: 11, weight: "normal" },
          titleMarginBottom: 3,
          bodyColor: colors.tooltipBody,
          bodyFont: { family: FONT_FAMILY, size: 12, weight: "600" },
          footerColor: colors.tooltipTitle,
          footerFont: { family: FONT_FAMILY, size: 11, weight: "normal" },
          footerMarginTop: 3,
          callbacks: {
            title: (items) => format(new Date(items[0].parsed.x), "MMM d, h:mm a"),
            label: (item) => withUnit(item.parsed.y, unit),
            footer: (items) => {
              const hour = items.length > 0 && peerHour(items[0].chart, items[0].parsed.x)
              return hour ? peersText(hour, unit) : ""
            },
          },
        },
        zoom: {
          zoom: {
            drag: {
              enabled: true,
              backgroundColor: "rgba(113, 113, 122, 0.12)",
              borderWidth: 0,
            },
            // Pinching zooms on a touch screen, where a drag scrolls the page.
            pinch: { enabled: true },
            mode: "x",
            // Every chart on the tab follows the one that was zoomed.
            onZoomComplete: ({ chart }) => {
              const { min, max } = chart.scales.x
              window.dispatchEvent(new CustomEvent("chartZoomed", { detail: { min, max, source: chart.canvas.id } }))
            },
          },
        },
      },
      scales: {
        x: {
          type: "time",
          min: minTime,
          max: maxTime,
          time: {
            unit: timeUnit,
            stepSize: TICK_STEPS[timeUnit],
            displayFormats: TICK_FORMATS,
          },
          afterBuildTicks: alignedTicks,
          grid: { display: false },
          border: { display: true, color: colors.baseline },
          ticks: {
            color: colors.tick,
            font: { family: FONT_FAMILY, size: 11 },
            maxRotation: 0,
            autoSkip: true,
            autoSkipPadding: 16,
            padding: 4,
          },
        },
        y: {
          type: "linear",
          suggestedMin: 0,
          suggestedMax: max,
          // A metric with no natural scale, such as signal strength, gets room
          // around its readings so small wobbles don't fill the chart.
          grace: max === undefined ? "50%" : 0,
          grid: { color: colors.grid, drawTicks: false },
          border: { display: false },
          ticks: {
            color: colors.tick,
            font: { family: FONT_FAMILY, size: 11 },
            maxTicksLimit: 3,
            padding: 8,
            callback: (value) => axisLabel(value, unit),
          },
        },
      },
    },
  }
}

// Moves the chart to the time frame's bounds. The server sends none while the
// charts are zoomed, so a new reading doesn't undo the zoom.
function setTimeFrame(chart, { from, until, unit }) {
  if (from === undefined) return

  const x = chart.options.scales.x
  x.min = from
  x.max = until

  if (unit) {
    x.time.unit = unit
    x.time.stepSize = TICK_STEPS[unit]
  }
}

export default {
  mounted() {
    const key = this.el.dataset.key
    const thresholds = JSON.parse(this.el.dataset.thresholds || "null")
    const max = this.el.dataset.max ? Number(this.el.dataset.max) : undefined

    const options = {
      metrics: JSON.parse(this.el.dataset.metrics),
      thresholds,
      max,
      unit: this.el.dataset.valueUnit || "",
      timeUnit: this.el.dataset.timeUnit,
      minTime: JSON.parse(this.el.dataset.mintime),
      maxTime: JSON.parse(this.el.dataset.maxtime),
      style: this.el.dataset.chartStyle || "line",
    }

    offlinePeriods.set(this.el, JSON.parse(this.el.dataset.offline || "[]"))
    peerBands.set(this.el, JSON.parse(this.el.dataset.peers || "[]"))
    anomalyBands.set(this.el, JSON.parse(this.el.dataset.anomalies || "[]"))

    const build = (chartOptions) =>
      new Chart(this.el, {
        ...config({ ...chartOptions, colors: palette() }),
        plugins: [offlinePlugin, anomaliesPlugin, peersPlugin, thresholdsPlugin, crosshairPlugin],
      })

    whenFontsLoaded([FONT], () => {
      if (!this.el.isConnected) return

      this.chart = build(options)
    })

    this.handleEvent("update-charts", (payload) => {
      if (payload.key !== key || !this.chart) return

      setTimeFrame(this.chart, payload)
      this.chart.data.datasets[0].data = payload.data
      this.chart.update()
    })

    this.handleEvent("update-time-frame", (payload) => {
      if (!this.chart) return

      setTimeFrame(this.chart, payload)
      this.chart.update()
    })

    this.handleEvent("add-data-point", (payload) => {
      if (payload.key !== key || !this.chart) return

      setTimeFrame(this.chart, payload)
      this.chart.data.datasets[0].data.push(payload.data)
      this.chart.update()
    })

    this.handleEvent("offline-periods", ({ periods }) => {
      offlinePeriods.set(this.el, periods)
      this.chart?.update()
    })

    this.handleEvent("peer-bands", ({ bands }) => {
      peerBands.set(this.el, bands[key] || [])
      this.chart?.update()
    })

    this.handleEvent("anomaly-bands", ({ bands }) => {
      anomalyBands.set(this.el, bands[key] || [])
      this.chart?.update()
    })

    this.handleEvent("chart-style", ({ style }) => {
      options.style = style
      if (!this.chart) return

      applyStyle(this.chart.data.datasets[0], style)
      this.chart.update()
    })

    // Every colour comes from the theme, so a theme change draws the chart
    // afresh, keeping its readings and the span it shows.
    this.onThemeUpdated = () => {
      if (!this.chart) return

      const data = this.chart.data.datasets[0].data
      const { min, max, time } = this.chart.options.scales.x
      this.chart.destroy()
      this.chart = build({ ...options, metrics: data })

      Object.assign(this.chart.options.scales.x, { min, max })
      Object.assign(this.chart.options.scales.x.time, { unit: time.unit, stepSize: time.stepSize })
      this.chart.update()
    }

    // A zoom shows its span with ticks chart.js picks, rather than the time
    // frame's. The chart that was zoomed tells the server, which names the
    // span and offers to reset it.
    this.onZoomed = ({ detail }) => {
      if (detail.source === this.el.id) this.pushEvent("charts-zoomed", { from: detail.min, until: detail.max })
      if (!this.chart) return

      const x = this.chart.options.scales.x
      x.min = detail.min
      x.max = detail.max
      x.time.unit = false
      x.time.stepSize = undefined
      this.chart.update()
    }

    // The connection lane above the charts darkens the bands of the offline
    // span under the pointer or selected there.
    this.onOfflineHighlighted = ({ detail }) => {
      highlightedOffline = detail.period
      this.chart?.update("none")
    }

    window.addEventListener("themeUpdated", this.onThemeUpdated)
    window.addEventListener("chartZoomed", this.onZoomed)
    window.addEventListener("offlineHighlighted", this.onOfflineHighlighted)
  },

  destroyed() {
    window.removeEventListener("themeUpdated", this.onThemeUpdated)
    window.removeEventListener("chartZoomed", this.onZoomed)
    window.removeEventListener("offlineHighlighted", this.onOfflineHighlighted)
    this.chart?.destroy()
  },
}
