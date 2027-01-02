defmodule NervesHubWeb.Components.DevicePage.HealthTimeline do
  @moduledoc """
  The top of the Health tab's History card: the Health band, the Connection
  row (`ConnectionLane`), their key, and a table of the device's detections,
  all on one time axis over the span the charts show.

  The band is the device's status (`NervesHub.HealthDetections.Timeline.statuses/4`).
  The device keeps its last status while asleep or offline: time asleep is
  drawn as a pale tint of it, and other time offline as a neutral hatch,
  whose stretch still names the status it kept. It is left out without
  statuses, and the Connection row without a connection. Hovering a stretch
  says why it was that status,
  and the `HealthTimeline` hook lights the rows of the detections that made
  it so. On a phone, tapping it opens the same detail under the band. Each
  row says what its detection did toward the device's health
  (`Timeline.counted/3`) and where it is or how it ended, with Dismiss for
  one still open. Its bar shows when it was open: a threshold's coloured by
  the level it counted at, any other kind striped while suspected and solid
  once confirmed, and paler once ended.
  """

  use NervesHubWeb, :component

  import NervesHubWeb.Helpers.Authorization, only: [authorized?: 2]

  alias NervesHub.Accounts.Scope
  alias NervesHub.Devices.ConnectionTimeline
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.AlarmRule
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Names
  alias NervesHub.HealthDetections.Timeline
  alias NervesHubWeb.Components.DateTimes
  alias NervesHubWeb.Components.DevicePage.ConnectionLane

  # Stretches of the band narrower than this share of it are drawn together
  # as one at the worst status among them: a device whose status changes
  # every few minutes would otherwise put a button on the page for each.
  @narrowest_percent 0.15

  # Where a tooltip would run off the band's right edge, it hangs left from
  # the end of its stretch instead.
  @tooltip_flip_percent 70

  @rank %{unknown: 0, healthy: 1, warning: 2, unhealthy: 3}

  attr(:id, :string, required: true)

  attr(:statuses, :list,
    default: nil,
    doc: "from `Timeline.statuses/4`, or nil without analytics or when they couldn't be read"
  )

  attr(:connection, ConnectionTimeline,
    default: nil,
    doc: "nil without analytics or when it couldn't be read, which leaves out the Connection row"
  )

  attr(:refused, :list, default: [], doc: "connections refused as the device, from `RefusedAttempts.load/3`")
  attr(:detections, :list, required: true, doc: "from `Timeline.detections/4`")
  attr(:counting, :map, required: true, doc: "what each kind counts as in the product, `Status.counting/1`")
  attr(:from, DateTime, required: true)
  attr(:until, DateTime, required: true)
  attr(:now, DateTime, required: true, doc: "when it was all read, where an open detection's bar ends")
  attr(:time_zone, :string, required: true)
  attr(:labels, :map, default: %{}, doc: "the product's labels for its metrics")
  attr(:current_scope, Scope, required: true)

  def timeline(assigns) do
    %{detections: detections, counting: counting, now: now} = assigns
    counted = Map.new(detections, &{&1.id, Timeline.counted(&1, counting, now)})

    assigns =
      assigns
      |> assign(:band, band(assigns, counted))
      |> assign(:rows, Enum.map(detections, &row(&1, Map.fetch!(counted, &1.id), assigns)))
      |> assign(:axis, ConnectionLane.axis_labels(assigns.from, assigns.until, assigns.time_zone))

    ~H"""
    <div id={@id} phx-hook="HealthTimeline" class="@container">
      <div :if={@band || @connection} class="flex flex-col gap-3 border-t border-line-subtle px-4 pt-4 pb-3">
        <div :if={@band} id={"#{@id}-band"} class={["relative grid grid-cols-1 gap-x-5 gap-y-1.5 @4xl:items-center", ConnectionLane.columns()]}>
          <div class="flex min-w-0 items-baseline gap-2.5">
            <h3 class="text-ui/5 font-medium text-content-strong max-sm:text-sm/4.5">Health</h3>
            <p class="truncate text-xs text-content-muted">
              <%= for {{lead, value}, index} <- Enum.with_index(@band.summary) do %>
                {if index > 0, do: " · "}{lead}<span class="font-medium text-content-strong">{value}</span>
              <% end %>
            </p>
          </div>

          <div class="relative h-5 shrink-0">
            <div class="absolute inset-x-0 top-0.5 h-4">
              <div :for={segment <- @band.segments} class="group/band absolute inset-y-0" style={span_style(segment)}>
                <button
                  type="button"
                  data-band-span={segment.key}
                  data-causes={Enum.join(segment.causes, " ")}
                  data-level={segment.status}
                  aria-pressed="false"
                  aria-label={"#{headline(segment)}, #{span_text(segment.from, segment.until, @time_zone)}"}
                  class={[
                    "absolute inset-0 cursor-pointer rounded-[2px] hover:z-1 hover:outline-2 hover:outline-content-strong aria-pressed:z-1 aria-pressed:outline-2 aria-pressed:outline-content-strong",
                    status_class(segment.status)
                  ]}
                ></button>
                <div
                  role="tooltip"
                  class={[
                    "pointer-events-none invisible absolute top-full z-10 mt-1.5 flex w-59 flex-col gap-0.5 rounded-sm border border-line-default bg-surface-overlay px-2.5 py-2 shadow-overlay group-focus-within/band:visible group-hover/band:visible max-sm:hidden",
                    tooltip_side(segment)
                  ]}
                >
                  <span class="text-xs text-content-muted">{span_text(segment.from, segment.until, @time_zone)}</span>
                  <span class={["text-ui/4.5 font-semibold", status_text_class(segment.status)]}>{headline(segment)}</span>
                  <span :if={segment.because} class="text-xs text-content-muted">{segment.because}</span>
                </div>
              </div>
              <span
                :for={overlay <- @band.overlays}
                class="pointer-events-none absolute inset-y-0 overflow-hidden rounded-[2px] bg-surface-raised"
                style={span_style(overlay)}
                aria-hidden="true"
              >
                <span class={["absolute inset-0 flex items-center justify-center", overlay_class(overlay)]}>
                  <span :if={overlay.asleep? && overlay.width >= 2} class="text-2xs/none font-bold text-status-asleep">zz</span>
                </span>
              </span>
            </div>
          </div>

          <div
            :for={segment <- @band.segments}
            data-band-detail={segment.key}
            class="col-span-full flex flex-col gap-0.5 rounded-sm bg-surface-muted px-3 py-2.5 sm:hidden"
            style="display: none"
          >
            <div class="flex items-baseline justify-between gap-3">
              <span class={["text-ui/4.5 font-semibold", status_text_class(segment.status)]}>{headline(segment)}</span>
              <span class="text-xs text-content-muted">{span_text(segment.from, segment.until, @time_zone)}</span>
            </div>
            <span :if={segment.because} class="text-xs text-content-muted">{segment.because}</span>
          </div>
        </div>

        <ConnectionLane.lane :if={@connection} id={"#{@id}-connection"} timeline={@connection} refused={@refused} from={@from} until={@until} now={@now} time_zone={@time_zone} />

        <div class="flex flex-wrap items-center gap-x-3.5 gap-y-1 text-2xs/4 text-content-muted" aria-hidden="true">
          <span :for={{label, swatch} <- key()} class="flex items-center gap-1.5">
            <span class={["size-2.5 shrink-0 rounded-xs", swatch]}></span> {label}
          </span>
          <span class="text-content-faint">· both keep the last status</span>
        </div>
      </div>

      <div id={"#{@id}-detections"} class="flex flex-col border-t border-line-subtle">
        <div class={["grid min-h-8 grid-cols-1 items-center gap-x-5 bg-surface-muted px-4 py-1.5 @4xl:py-0", ConnectionLane.columns()]}>
          <div class="hidden grid-cols-[minmax(0,1fr)_10rem_8.5rem] gap-x-2.5 text-label tracking-wide text-content-faint uppercase @4xl:grid">
            <span>Detection</span>
            <span>Toward health</span>
            <span>Stage</span>
          </div>
          <.axis labels={@axis} />
        </div>

        <div
          :for={row <- @rows}
          id={"health-detection-#{row.id}"}
          data-detection-row={row.id}
          class={[
            "group/row grid grid-cols-1 gap-x-5 gap-y-2 border-t border-line-subtle px-4 py-2.5 @4xl:h-12 @4xl:items-center @4xl:py-0",
            "data-[lit=unhealthy]:bg-alert-soft data-[lit=unhealthy]:shadow-[inset_2px_0_0_var(--color-alert)] data-[lit=warning]:bg-warning-soft data-[lit=warning]:shadow-[inset_2px_0_0_var(--color-warning)]",
            ConnectionLane.columns()
          ]}
        >
          <div class="grid grid-cols-2 items-center gap-x-2.5 gap-y-1.5 @4xl:grid-cols-[minmax(0,1fr)_10rem_8.5rem]">
            <div class="col-span-2 flex min-w-0 items-start gap-2 @4xl:col-span-1">
              <span class={["mt-1.25 size-2 shrink-0 rounded-xs", mark_class(row.detection)]} aria-hidden="true"></span>
              <div class="flex min-w-0 flex-col">
                <span class={["truncate text-ui/4.5 font-medium text-content-strong", row.detection.kind == :alarm && "font-mono"]}>{row.title}</span>
                <span class="truncate text-2xs/4 text-content-faint" title={row.subtitle}>{row.subtitle}</span>
              </div>
            </div>
            <div class="flex min-w-0 flex-col">
              <span class={["truncate text-xs/4", toward_class(row.toward.tone)]} title={row.toward.full}>{row.toward.text}</span>
              <span :if={row.toward.sub} class={["truncate text-2xs/4", toward_sub_class(row.toward.tone)]}>{row.toward.sub}</span>
            </div>
            <div class="flex min-w-0 flex-col">
              <span class="truncate text-xs/4 font-medium text-content-strong">{row.stage.text}</span>
              <span class="truncate text-2xs/4 text-content-faint">
                {row.stage.sub}
                <%= if row.open? && authorized?(HealthDetections.dismiss_permission(row.detection), @current_scope) do %>
                  {if row.stage.sub, do: " · "}<button
                    type="button"
                    phx-click="health-detection-dismiss-open"
                    phx-value-id={row.id}
                    class="cursor-pointer font-medium text-primary hover:underline light:text-indigo-600"
                  >Dismiss</button>
                <% end %>
              </span>
            </div>
          </div>
          <div class="relative h-4 overflow-hidden rounded-xs bg-surface-muted group-data-lit/row:bg-surface-raised">
            <span
              :for={bar <- row.bars}
              class={["absolute inset-y-0 rounded-xs", bar.class]}
              style={"#{span_style(bar)}; min-width: 3px"}
            ></span>
            <span
              :for={left <- row.ticks}
              class="absolute inset-y-0.75 w-px -translate-x-1/2 bg-surface-raised"
              style={"left: #{left}%"}
            ></span>
          </div>
        </div>

        <p :if={@rows == []} class="border-t border-line-subtle px-4 py-3 text-xs text-content-faint">
          Nothing was detected over this period.
        </p>
      </div>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:connection, ConnectionTimeline, required: true)
  attr(:refused, :list, required: true, doc: "connections refused as the device, from `RefusedAttempts.load/3`")
  attr(:never_connected?, :boolean, required: true)
  attr(:from, DateTime, required: true)
  attr(:until, DateTime, required: true)
  attr(:now, DateTime, required: true, doc: "when it was read")
  attr(:time_zone, :string, required: true)

  @doc """
  The Connection row alone over its time axis, for a device that has sent no
  metrics, and so has no health or charts to show, but is being refused.
  """
  def connection(assigns) do
    ~H"""
    <div id={@id} class="@container flex flex-col gap-2 border-t border-line-subtle px-4 pt-4 pb-3">
      <ConnectionLane.lane
        id={"#{@id}-connection"}
        timeline={@connection}
        refused={@refused}
        never_connected?={@never_connected?}
        from={@from}
        until={@until}
        now={@now}
        time_zone={@time_zone}
      />
      <div class={["grid grid-cols-1 gap-x-5", ConnectionLane.columns()]}>
        <.axis labels={ConnectionLane.axis_labels(@from, @until, @time_zone)} class="@4xl:col-start-2" />
      </div>
    </div>
    """
  end

  attr(:labels, :list, required: true, doc: "from `ConnectionLane.axis_labels/3`")
  attr(:class, :any, default: nil)

  defp axis(assigns) do
    ~H"""
    <div class={["relative h-4", @class]} aria-hidden="true">
      <span
        :for={{label, index} <- Enum.with_index(@labels)}
        class={["absolute -translate-x-1/2 text-2xs/4 whitespace-nowrap text-content-faint", rem(index, 2) == 1 && "max-sm:hidden"]}
        style={"left: #{label.left}%"}
      >
        {label.text}
      </span>
    </div>
    """
  end

  attr(:detection, Detection, required: true)
  attr(:counting, :map, required: true, doc: "what each kind counts as in the product, `Status.counting/1`")
  attr(:from, DateTime, required: true)
  attr(:until, DateTime, required: true)
  attr(:now, DateTime, required: true, doc: "where an open detection's bar ends")
  attr(:class, :any, default: nil)

  @doc """
  One detection's bar from `from` to `until`, drawn as a row of the table
  draws it: a threshold's coloured by the level it counted at, any other
  kind striped while suspected and solid once confirmed, paler once ended,
  and failing updates with a tick for each failure.
  """
  def strip(assigns) do
    %{detection: detection, from: from, until: until, now: now} = assigns
    counted = Timeline.counted(detection, assigns.counting, now)

    assigns =
      assigns
      |> assign(:bars, bars(detection, counted, from, until, now))
      |> assign(:ticks, ticks(detection, from, until))

    ~H"""
    <div class={["relative h-4 overflow-hidden rounded-xs bg-surface-muted", @class]} aria-hidden="true">
      <span :for={bar <- @bars} class={["absolute inset-y-0 rounded-xs", bar.class]} style={"#{span_style(bar)}; min-width: 3px"}></span>
      <span :for={left <- @ticks} class="absolute inset-y-0.75 w-px -translate-x-1/2 bg-surface-raised" style={"left: #{left}%"}></span>
    </div>
    """
  end

  @doc """
  A detection as a dialog or a flash names it: "Memory over 85%", "Flapping
  connections", "Memory anomaly", "CPU outlier", or an alarm by its whole
  name, "SoilProbe.BatteryLow".
  """
  @spec name(Detection.t(), map()) :: String.t()
  def name(%Detection{kind: :threshold} = detection, labels), do: Names.detection(detection, labels)
  def name(%Detection{kind: :flapping}, _labels), do: "Flapping connections"
  def name(%Detection{kind: :update_failure} = detection, _labels), do: Names.update_failure(detection)
  def name(%Detection{kind: :anomaly, key: key}, labels), do: "#{Names.metric(key, labels)} anomaly"
  def name(%Detection{kind: :outlier, key: key}, labels), do: "#{Names.metric(key, labels)} outlier"
  def name(%Detection{kind: :alarm, key: key}, _labels), do: key

  ## The band

  defp band(%{statuses: nil}, _counted), do: nil

  defp band(assigns, counted) do
    %{statuses: statuses, from: from, until: until, detections: detections} = assigns
    stretches = Enum.flat_map(statuses, &clip(&1, from, until))

    segments =
      stretches
      |> Enum.map(&Map.merge(&1, %{count: 1, left: position(&1.from, from, until), width: width(&1, from, until)}))
      |> fold_narrow()
      |> Enum.map(fn segment ->
        causes = causes(segment, detections, counted)

        Map.merge(segment, %{
          key: "#{DateTime.to_unix(segment.from)}",
          causes: Enum.map(causes, & &1.id),
          because: because(causes, segment.status, assigns.labels)
        })
      end)

    %{
      segments: segments,
      overlays: overlays(assigns.connection, stretches, from, until),
      summary: summary(stretches, assigns)
    }
  end

  defp clip(%{from: start, until: stop} = stretch, from, until) do
    start = latest(start, from)
    stop = earliest(stop, until)
    if DateTime.before?(start, stop), do: [%{stretch | from: start, until: stop}], else: []
  end

  # Runs of narrow stretches become one segment at the worst status among
  # them, which says how many it holds.
  defp fold_narrow(segments) do
    segments
    |> Enum.reduce([], fn
      %{width: width} = segment, [%{width: last_width} = last | folded]
      when width < @narrowest_percent and (last_width < @narrowest_percent or last.count > 1) ->
        [
          %{
            last
            | until: segment.until,
              width: last.width + segment.width,
              count: last.count + 1,
              status: worse(last.status, segment.status)
          }
          | folded
        ]

      segment, folded ->
        [segment | folded]
    end)
    |> Enum.reverse()
  end

  defp worse(a, b), do: if(@rank[b] > @rank[a], do: b, else: a)

  # The detections that counted at the segment's level while it lasted, the
  # one that counted longest first.
  defp causes(%{status: status} = segment, detections, counted) when status in [:warning, :unhealthy] do
    detections
    |> Enum.map(fn detection ->
      overlap =
        counted
        |> Map.fetch!(detection.id)
        |> Enum.filter(&(&1.level == status))
        |> Enum.sum_by(&overlap(&1, segment))

      {detection, overlap}
    end)
    |> Enum.filter(fn {_detection, overlap} -> overlap > 0 end)
    |> Enum.sort_by(fn {_detection, overlap} -> overlap end, :desc)
    |> Enum.map(fn {detection, _overlap} -> detection end)
  end

  defp causes(_segment, _detections, _counted), do: []

  defp overlap(%{from: a_from, until: a_until}, %{from: b_from, until: b_until}),
    do: max(DateTime.diff(earliest(a_until, b_until), latest(a_from, b_from)), 0)

  # "Because memory was over its Alert threshold, 95%", and how many more.
  defp because([], _status, _labels), do: nil

  defp because([first | rest], status, labels) do
    more = if rest == [], do: "", else: ", and #{length(rest)} more"
    "Because #{reason(first, status, labels)}#{more}"
  end

  defp reason(%Detection{kind: :threshold} = detection, status, labels) do
    level = if status == :unhealthy, do: "alert", else: "warning"
    value = detection.metadata[level]
    way = if detection.direction == :down, do: "under", else: "over"
    named = "#{Names.in_sentence(detection.key, labels)} was #{way} its #{String.capitalize(level)} threshold"
    if is_number(value), do: "#{named}, #{Names.value(detection.key, value)}", else: named
  end

  defp reason(%Detection{kind: :flapping}, _status, _labels), do: "its connection was flapping"

  defp reason(%Detection{kind: :update_failure} = detection, _status, _labels),
    do: "it kept failing to take #{Names.firmware_name(Detection.update_failure(detection).target)}"

  defp reason(%Detection{kind: :anomaly, key: key}, _status, labels),
    do: "#{Names.in_sentence(key, labels)} left its usual range"

  defp reason(%Detection{kind: :outlier, key: key}, _status, labels),
    do: "it was unlike its peers on #{Names.in_sentence(key, labels)}"

  defp reason(%Detection{kind: :alarm, key: key}, _status, _labels), do: "the #{key} alarm was raised"

  # Time asleep or offline, drawn over the band, which keeps its status
  # through both. Spans too close together to tell apart are drawn as one,
  # asleep only if every one of them was.
  defp overlays(nil, _stretches, _from, _until), do: []

  defp overlays(%ConnectionTimeline{offline: offline}, stretches, from, until) do
    closest_ms = div(max(DateTime.diff(until, from, :millisecond), 1), 1000)

    offline
    |> Enum.flat_map(fn span ->
      {start, stop} = ConnectionTimeline.clip(span, from, until)

      if DateTime.before?(start, stop),
        do: [%{from: start, until: stop, asleep?: ConnectionTimeline.asleep?(span)}],
        else: []
    end)
    |> Enum.reduce([], fn
      overlay, [last | merged] = all ->
        if DateTime.diff(overlay.from, last.until, :millisecond) < closest_ms,
          do: [%{last | until: overlay.until, asleep?: last.asleep? and overlay.asleep?} | merged],
          else: [overlay | all]

      overlay, [] ->
        [overlay]
    end)
    |> Enum.reverse()
    |> Enum.map(fn overlay ->
      Map.merge(overlay, %{
        status: status_at(stretches, overlay.from),
        left: position(overlay.from, from, until),
        width: width(overlay, from, until)
      })
    end)
  end

  defp status_at(stretches, at) do
    Enum.find_value(stretches, :unknown, fn stretch ->
      if not DateTime.after?(stretch.from, at) and DateTime.after?(stretch.until, at), do: stretch.status
    end)
  end

  # "Warning now · Unhealthy for 5 hr · Warning for 1 day 4 hr", as `{lead, value}`
  # pairs, the value in bold.
  defp summary([], _assigns), do: [{"Nothing recorded over this period", ""}]

  defp summary(stretches, %{until: until, now: now}) do
    last = List.last(stretches)
    now? = DateTime.compare(last.until, until) == :eq and DateTime.diff(now, until) < 120

    totals =
      Enum.flat_map([:unhealthy, :warning], fn status ->
        seconds = stretches |> Enum.filter(&(&1.status == status)) |> Enum.sum_by(&DateTime.diff(&1.until, &1.from))
        if seconds > 0, do: [{"#{status_label(status)} for ", ConnectionLane.duration(seconds)}], else: []
      end)

    case {now?, totals} do
      {true, totals} -> [{"#{status_label(last.status)} ", "now"} | totals]
      {false, []} -> [{"#{status_label(last.status)} ", "throughout"}]
      {false, totals} -> totals
    end
  end

  defp tooltip_side(%{left: left}) when left >= @tooltip_flip_percent, do: "right-0"
  defp tooltip_side(_segment), do: "left-0"

  defp headline(%{count: 1, status: status}), do: status_label(status)
  defp headline(%{count: count, status: status}), do: "#{status_label(status)} at worst, changed #{count} times"

  defp status_label(:healthy), do: "Healthy"
  defp status_label(:warning), do: "Warning"
  defp status_label(:unhealthy), do: "Unhealthy"
  defp status_label(_unknown), do: "Unknown"

  defp status_class(:healthy), do: "bg-success"
  defp status_class(:warning), do: "bg-warning"
  defp status_class(:unhealthy), do: "bg-alert"
  defp status_class(_unknown), do: "bg-line-default"

  defp status_text_class(:healthy), do: "text-success-content"
  defp status_text_class(:warning), do: "text-warning-content"
  defp status_text_class(:unhealthy), do: "text-alert-content"
  defp status_text_class(_unknown), do: "text-content-muted"

  defp overlay_class(%{asleep?: false}), do: "inset-ring inset-ring-offline-edge offline-hatch"
  defp overlay_class(%{status: :healthy}), do: "inset-ring inset-ring-status-asleep bg-success-soft"
  defp overlay_class(%{status: :warning}), do: "inset-ring inset-ring-warning bg-warning-soft"
  defp overlay_class(%{status: :unhealthy}), do: "inset-ring inset-ring-alert bg-alert-soft"
  defp overlay_class(_unknown), do: "inset-ring inset-ring-line-strong bg-surface-muted"

  defp key() do
    [
      {"Healthy", "bg-success"},
      {"Warning", "bg-warning"},
      {"Unhealthy", "bg-alert"},
      {"Unknown", "bg-line-default"},
      {"Refused", "bg-reconnect-tick"},
      {"Offline", "inset-ring inset-ring-offline-edge offline-hatch"},
      {"Asleep", "inset-ring inset-ring-status-asleep bg-success-soft"}
    ]
  end

  ## The table

  defp row(%Detection{} = detection, counted, assigns) do
    %{time_zone: time_zone, labels: labels, now: now, from: from, until: until} = assigns

    %{
      id: detection.id,
      detection: detection,
      open?: is_nil(detection.ended_at),
      title: title(detection, labels),
      subtitle: subtitle(detection, time_zone),
      toward: detection |> toward(counted, now, time_zone) |> by_rule(detection, assigns.counting),
      stage: stage(detection, time_zone),
      bars: bars(detection, counted, from, until, now),
      ticks: ticks(detection, from, until)
    }
  end

  # "Alarm · battery at 3.41 V · raised 3 times · since Dec 9, 4:15 PM": an
  # alarm adds what the device said about it and how often it was raised.
  defp subtitle(%Detection{kind: :alarm} = detection, time_zone) do
    raises = round(detection.latest || 1)

    [
      kind_label(:alarm),
      Detection.description(detection),
      raises > 1 && "raised #{raises} times",
      when_text(detection, time_zone)
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  defp subtitle(detection, time_zone), do: "#{kind_label(detection.kind)} · #{when_text(detection, time_zone)}"

  # An alarm says which rule decided what it counts as.
  defp by_rule(toward, %Detection{kind: :alarm, key: key}, counting) do
    sub =
      case AlarmSettings.rule_for(counting.alarms, key) do
        %AlarmRule{pattern: ^key} -> "By its own rule"
        %AlarmRule{pattern: pattern} -> "By the #{pattern} rule"
        nil -> "As any other alarm"
      end

    %{toward | sub: sub}
  end

  defp by_rule(toward, _detection, _counting), do: toward

  defp title(%Detection{kind: :threshold} = detection, labels), do: Names.detection(detection, labels)
  defp title(%Detection{kind: :flapping} = detection, _labels), do: Names.flapping(detection)
  defp title(%Detection{kind: :update_failure} = detection, _labels), do: Names.update_failure(detection)

  defp title(%Detection{kind: :anomaly, key: key, direction: direction}, labels),
    do: "#{Names.metric(key, labels)} #{if direction == :down, do: "falling", else: "climbing"}"

  defp title(%Detection{kind: :outlier, key: key, latest: latest, typical: typical}, labels)
       when is_number(latest) and is_number(typical),
       do: "#{Names.metric(key, labels)} #{Names.value(key, latest)}, peers #{Names.value(key, typical)}"

  defp title(%Detection{kind: :outlier, key: key}, labels), do: "Unlike its peers on #{Names.metric(key, labels)}"
  defp title(%Detection{kind: :alarm, key: key}, _labels), do: key

  defp kind_label(:threshold), do: "Threshold"
  defp kind_label(:flapping), do: "Flapping connections"
  defp kind_label(:update_failure), do: "Failing updates"
  defp kind_label(:anomaly), do: "Anomaly"
  defp kind_label(:outlier), do: "Outlier"
  defp kind_label(:alarm), do: "Alarm"

  defp mark_class(%Detection{kind: :threshold}),
    do: "bg-[linear-gradient(90deg,var(--color-warning)_50%,var(--color-alert)_50%)]"

  defp mark_class(%Detection{kind: :flapping}), do: "bg-flapping"
  defp mark_class(%Detection{kind: :update_failure}), do: "bg-update-failure"
  defp mark_class(%Detection{kind: :anomaly}), do: "bg-anomaly"
  defp mark_class(%Detection{kind: :outlier}), do: "bg-outlier"
  defp mark_class(%Detection{kind: :alarm}), do: "bg-alarm"

  defp when_text(%Detection{ended_at: nil, started_at: started_at}, time_zone),
    do: "since #{short(started_at, time_zone)}"

  defp when_text(%Detection{started_at: started_at, ended_at: ended_at}, time_zone),
    do: span_text(started_at, ended_at, time_zone)

  # What it did toward the device's health: "Unhealthy 6–11 AM today" over
  # "Warning the rest", "Warning since 4 PM" over "While confirmed",
  # or "Doesn't count".
  defp toward(_detection, [], _now, _time_zone), do: %{text: "Doesn't count", full: nil, sub: nil, tone: :none}

  defp toward(detection, counted, now, time_zone) do
    case Enum.split_with(counted, &(&1.level == :unhealthy)) do
      {[], warning} ->
        sub = if detection.kind != :threshold, do: "While confirmed"

        %{
          text: "Warning " <> spans_text(warning, detection, now, time_zone),
          full: "Warning " <> full_spans_text(warning, now, time_zone),
          sub: sub,
          tone: :warning
        }

      {unhealthy, warning} ->
        sub = if warning != [], do: "Warning the rest"

        %{
          text: "Unhealthy " <> spans_text(unhealthy, detection, now, time_zone),
          full: "Unhealthy " <> full_spans_text(unhealthy, now, time_zone),
          sub: sub,
          tone: :unhealthy
        }
    end
  end

  defp spans_text([%{from: from, until: until}], detection, now, time_zone),
    do: range_text(from, until, DateTimes.day_label(detection.started_at, time_zone), now, time_zone)

  defp spans_text(spans, _detection, _now, _time_zone), do: "#{length(spans)} times"

  defp full_spans_text([%{from: from, until: until}], now, time_zone), do: full_range_text(from, until, now, time_zone)

  defp full_spans_text(spans, _now, _time_zone) do
    "#{length(spans)} times, #{ConnectionLane.duration(Enum.sum_by(spans, &DateTime.diff(&1.until, &1.from)))} in all"
  end

  # "6–11 AM today", "since 4 PM", "9:30 AM – 4 PM", "since Dec 6", or
  # across days "Dec 6 – yesterday". The row's subtitle names the day the
  # detection began, so a range on that day leaves it out, which keeps it to
  # the column's width; the tooltip has it whole.
  defp range_text(from, until, started_day, now, time_zone) do
    day = DateTimes.day_label(from, time_zone)
    open? = DateTime.diff(now, until) < 60

    cond do
      open? and day == started_day ->
        "since #{clock(from, time_zone)}"

      open? ->
        "since #{day_word(day)}"

      day != DateTimes.day_label(until, time_zone) ->
        "#{day_word(day)} – #{day_word(DateTimes.day_label(until, time_zone))}"

      day == started_day ->
        clocks(from, until, time_zone)

      true ->
        "#{clocks(from, until, time_zone)} #{on_day(day)}"
    end
  end

  defp day_word(day) when day in ["Today", "Yesterday"], do: String.downcase(day)
  defp day_word(day), do: day

  defp on_day(day) when day in ["Today", "Yesterday"], do: day_word(day)
  defp on_day(day), do: "on #{day}"

  # The same, with every day named, for its tooltip.
  defp full_range_text(from, until, now, time_zone) do
    if DateTime.diff(now, until) < 60,
      do: "since #{short(from, time_zone)}",
      else: span_text(from, until, time_zone)
  end

  # "6 AM" on the hour, else "9:30 AM".
  defp clock(at, time_zone), do: at |> DateTimes.to_local_string(time_zone, :time, false) |> String.replace(":00 ", " ")

  defp clocks(from, until, time_zone) do
    first = clock(from, time_zone)
    last = clock(until, time_zone)

    case {String.split(first, " "), String.split(last, " ")} do
      {[time, half], [_time, half]} -> "#{time}–#{last}"
      _different_halves -> "#{first} – #{last}"
    end
  end

  defp short(at, time_zone),
    do: at |> DateTimes.to_local_string(time_zone, :short_datetime, false) |> String.replace(":00 ", " ")

  defp toward_class(:unhealthy), do: "font-medium text-alert-content"
  defp toward_class(:warning), do: "font-medium text-warning-content"
  defp toward_class(:none), do: "text-content-muted"

  defp toward_sub_class(:unhealthy), do: "text-warning-content"
  defp toward_sub_class(_tone), do: "text-content-faint"

  # Where it is: open, suspected or confirmed, with its reading now or when
  # it was confirmed, or how it ended.
  defp stage(%Detection{ended_at: nil, kind: :threshold} = detection, _time_zone) do
    sub = if is_number(detection.latest), do: "#{Names.value(detection.key, detection.latest)} now"
    %{text: "Open", sub: sub}
  end

  defp stage(%Detection{ended_at: nil, kind: :update_failure, stage: stage} = detection, _time_zone),
    do: %{text: if(stage == :confirmed, do: "Confirmed", else: "Suspected"), sub: "#{in_a_row(detection)} in a row"}

  defp stage(%Detection{ended_at: nil, stage: :confirmed, confirmed_at: confirmed_at}, time_zone),
    do: %{text: "Confirmed", sub: confirmed_at && short(confirmed_at, time_zone)}

  defp stage(%Detection{ended_at: nil}, _time_zone), do: %{text: "Suspected", sub: nil}

  defp stage(%Detection{end_reason: :dismissed, feedback: feedback}, _time_zone),
    do: %{text: "Dismissed", sub: if(feedback == :not_a_problem, do: "Not a problem", else: "Expected change")}

  defp stage(%Detection{confirmed_at: confirmed_at} = detection, _time_zone),
    do: %{text: if(confirmed_at, do: "Ended", else: "Ended, suspected"), sub: ending(detection)}

  defp ending(%Detection{end_reason: :recovered, kind: :threshold}), do: "Back within its threshold"
  defp ending(%Detection{end_reason: :recovered, kind: :anomaly}), do: "Back in its usual range"
  defp ending(%Detection{end_reason: :recovered, kind: :outlier}), do: "Back with its peers"
  defp ending(%Detection{end_reason: :recovered, kind: :flapping}), do: "Held its connection"
  defp ending(%Detection{end_reason: :recovered, kind: :update_failure}), do: "Took firmware"
  defp ending(%Detection{end_reason: :reset, kind: :update_failure}), do: "Nothing left to take"
  defp ending(%Detection{end_reason: :recovered, kind: :alarm}), do: "Stayed clear"
  defp ending(%Detection{end_reason: :reset}), do: "Reset by an update"
  defp ending(%Detection{end_reason: :offline}), do: "Stopped reporting"
  defp ending(%Detection{end_reason: :switched_off}), do: "Switched off"
  defp ending(%Detection{end_reason: :moved}), do: "Moved to another product"
  defp ending(%Detection{}), do: nil

  # A threshold's bar is when it counted, at each level; any other's is
  # striped while suspected and solid once confirmed. Paler once ended.
  defp bars(%Detection{kind: :threshold} = detection, counted, from, until, _now) do
    ended? = not is_nil(detection.ended_at)

    for span <- counted, placed <- place(span.from, span.until, from, until) do
      Map.put(placed, :class, threshold_bar(span.level, ended?))
    end
  end

  defp bars(%Detection{} = detection, _counted, from, until, now) do
    ended? = not is_nil(detection.ended_at)
    stop = detection.ended_at || now
    confirmed_at = detection.confirmed_at

    parts =
      if confirmed_at && DateTime.before?(confirmed_at, stop),
        do: [{detection.started_at, confirmed_at, :suspected}, {confirmed_at, stop, :confirmed}],
        else: [{detection.started_at, stop, :suspected}]

    for {start, finish, part} <- parts, placed <- place(start, finish, from, until) do
      Map.put(placed, :class, bar(detection.kind, part, ended?))
    end
  end

  defp place(start, stop, from, until) do
    start = latest(start, from)
    stop = earliest(stop, until)

    if DateTime.before?(start, stop),
      do: [%{left: position(start, from, until), width: width(%{from: start, until: stop}, from, until)}],
      else: []
  end

  defp threshold_bar(:unhealthy, false), do: "bg-alert"
  defp threshold_bar(:unhealthy, true), do: "bg-alert/40"
  defp threshold_bar(_warning, false), do: "bg-warning"
  defp threshold_bar(_warning, true), do: "bg-warning/40"

  defp bar(:anomaly, :suspected, false), do: "anomaly-hatch inset-ring inset-ring-anomaly"
  defp bar(:anomaly, :confirmed, false), do: "bg-anomaly"
  defp bar(:anomaly, :suspected, true), do: "anomaly-ended-hatch inset-ring inset-ring-anomaly-ended-edge"
  defp bar(:anomaly, :confirmed, true), do: "bg-anomaly-ended inset-ring inset-ring-anomaly-ended-edge"
  defp bar(:outlier, :suspected, false), do: "outlier-hatch inset-ring inset-ring-outlier"
  defp bar(:outlier, :confirmed, false), do: "bg-outlier"
  defp bar(:outlier, :suspected, true), do: "outlier-ended-hatch inset-ring inset-ring-outlier-ended-edge"
  defp bar(:outlier, :confirmed, true), do: "bg-outlier-ended inset-ring inset-ring-outlier-ended-edge"
  defp bar(:flapping, :suspected, false), do: "flapping-hatch inset-ring inset-ring-flapping"
  defp bar(:flapping, :confirmed, false), do: "bg-flapping"
  defp bar(:flapping, :suspected, true), do: "flapping-ended-hatch inset-ring inset-ring-flapping-ended-edge"
  defp bar(:flapping, :confirmed, true), do: "bg-flapping-ended inset-ring inset-ring-flapping-ended-edge"
  defp bar(:update_failure, :suspected, false), do: "update-failure-hatch inset-ring inset-ring-update-failure"
  defp bar(:update_failure, :confirmed, false), do: "bg-update-failure"

  defp bar(:update_failure, :suspected, true),
    do: "update-failure-ended-hatch inset-ring inset-ring-update-failure-ended-edge"

  defp bar(:update_failure, :confirmed, true),
    do: "bg-update-failure-ended inset-ring inset-ring-update-failure-ended-edge"

  defp bar(:alarm, :suspected, false), do: "alarm-hatch inset-ring inset-ring-alarm"
  defp bar(:alarm, :confirmed, false), do: "bg-alarm"
  defp bar(:alarm, :suspected, true), do: "alarm-ended-hatch inset-ring inset-ring-alarm-ended-edge"
  defp bar(:alarm, :confirmed, true), do: "bg-alarm-ended inset-ring inset-ring-alarm-ended-edge"

  # A failing updates row marks each failure it kept on its bar.
  defp ticks(%Detection{kind: :update_failure} = detection, from, until) do
    for {at, _how} <- Detection.update_failures(detection),
        not DateTime.before?(at, from) and not DateTime.after?(at, until),
        do: position(at, from, until)
  end

  defp ticks(_detection, _from, _until), do: []

  # How many failures in a row an open failing updates detection has.
  defp in_a_row(%Detection{latest: latest}) when is_number(latest), do: trunc(latest)
  defp in_a_row(_detection), do: 0

  ## Shared

  # "Dec 10, 6:00 AM – 11:00 AM", or "Dec 9, 2:00 PM – Dec 10, 6:00 AM"
  # across days.
  defp span_text(from, until, time_zone) do
    until_format =
      if DateTimes.day_key(from, time_zone) == DateTimes.day_key(until, time_zone), do: :time, else: :short_datetime

    "#{DateTimes.to_local_string(from, time_zone, :short_datetime, false)} – #{DateTimes.to_local_string(until, time_zone, until_format, false)}"
  end

  defp position(at, from, until), do: Float.round(DateTime.diff(at, from, :millisecond) * 100 / total(from, until), 3)

  defp width(%{from: start, until: stop}, from, until),
    do: Float.round(DateTime.diff(stop, start, :millisecond) * 100 / total(from, until), 3)

  defp total(from, until), do: max(DateTime.diff(until, from, :millisecond), 1)

  defp span_style(%{left: left, width: width}), do: "left: #{left}%; width: #{width}%"

  defp latest(a, b), do: if(DateTime.after?(a, b), do: a, else: b)
  defp earliest(a, b), do: if(DateTime.before?(a, b), do: a, else: b)
end
