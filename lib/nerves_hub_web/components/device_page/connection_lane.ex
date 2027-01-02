defmodule NervesHubWeb.Components.DevicePage.ConnectionLane do
  @moduledoc """
  The Connection row of the Health tab's History card, drawn from a
  `NervesHub.Devices.ConnectionTimeline` over the span the charts show, on
  the time axis the Health band and the detections table share
  (`NervesHubWeb.Components.DevicePage.HealthTimeline`).

  It shows when the device was online, asleep (offline because it said it
  was going to sleep) or offline and why, and where it reconnected without
  being gone long enough to count as offline, over the time frame or the
  zoom. Time connections as the device were being refused
  (`NervesHub.Devices.RefusedAttempts`) is filled in solid once it has gone on
  for 10 minutes: in the hatch while the device was offline, as a line along
  the bar while it was online, and on an empty track for a device that has
  never connected.

  On a pointer, hovering an offline span or a refused one shows what happened
  in a tooltip; a phone has no hover, so tapping one opens the same detail
  under the row. Either way the `ConnectionLane` hook darkens the charts'
  matching Offline bands while an offline one is open.
  """

  use NervesHubWeb, :component
  use Gettext, backend: NervesHubWeb.Gettext

  alias NervesHub.Devices.ConnectionTimeline
  alias NervesHub.Devices.DisconnectReason
  alias NervesHub.Devices.RefusedAttempts
  alias NervesHubWeb.Components.DateTimes
  alias NervesHubWeb.Components.DevicePage.RefusedConnections
  alias NervesHubWeb.Helpers.Timezone

  # The spacing between the labels on the time axis, in minutes. The first
  # that leaves room for every label is used: half-hours across three hours,
  # every four hours across a day, days across a week, as the charts' axes
  # have them.
  @label_steps [5, 10, 15, 30, 60, 120, 240, 360, 720, 1440, 2880]
  @most_labels 7

  # Where a tooltip would run off the row's right edge, it hangs left from
  # the end of its span instead.
  @tooltip_flip_percent 70

  @tooltip_class "pointer-events-none invisible absolute top-full z-10 mt-1 flex w-59 flex-col gap-0.5 rounded-sm border border-line-default bg-surface-overlay px-2.5 py-2 shadow-overlay group-focus-within/span:visible group-hover/span:visible max-sm:hidden"

  # The ring around a span that's hovered or tapped, clear of the bar.
  @ring_class "cursor-pointer hover:shadow-[0_0_0_1px_var(--color-surface-raised)] hover:outline-[1.5px] hover:outline-offset-1 hover:outline-content-strong aria-pressed:shadow-[0_0_0_1px_var(--color-surface-raised)] aria-pressed:outline-[1.5px] aria-pressed:outline-offset-1 aria-pressed:outline-content-strong"

  @doc """
  The columns every row of the History card's timeline shares from the
  `@4xl` container width up: what the row is, then the time axis.
  """
  @spec columns() :: String.t()
  def columns(), do: "@4xl:grid-cols-[minmax(0,55fr)_minmax(0,59fr)]"

  attr(:id, :string, required: true)
  attr(:timeline, ConnectionTimeline, required: true)
  attr(:from, DateTime, required: true)
  attr(:until, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:now, DateTime, default: nil, doc: "when the timeline was read, for how long an open span has lasted")
  attr(:refused, :list, default: [], doc: "connections refused as the device, from `RefusedAttempts.load/3`")

  attr(:never_connected?, :boolean,
    default: false,
    doc: "the device has never connected, so it wasn't offline either, only refused"
  )

  def lane(assigns) do
    %{timeline: timeline, from: from, until: until} = assigns
    now = assigns.now || until
    stretches = RefusedAttempts.stretches(assigns.refused)
    lasting = Enum.filter(stretches, & &1.lasting?)

    segments =
      if assigns.never_connected?,
        do: refused_segments([{nil, nil}], lasting, from, until, now),
        else: segments(timeline, stretches, from, until, now)

    assigns =
      assign(assigns,
        now: now,
        summary: ConnectionTimeline.summary(timeline, from, until),
        refused: RefusedAttempts.between(lasting, from, until),
        segments: segments,
        ticks: ticks(timeline.reconnects, from, until),
        zoom_in: "Zoom in on the charts to see each one",
        tooltip_class: @tooltip_class,
        ring_class: @ring_class
      )

    ~H"""
    <div id={@id} phx-hook="ConnectionLane" class={["relative grid grid-cols-1 gap-x-5 gap-y-1.5 @4xl:items-center", columns()]}>
      <div class="flex min-w-0 items-baseline gap-2.5">
        <h3 class="text-ui/5 font-medium text-content-strong max-sm:text-sm/4.5">Connection</h3>
        <%!-- What was refused comes early: the end is what's cut off where
              there's little room. --%>
        <p :if={@never_connected?} class="truncate text-xs text-content-muted max-sm:hidden">
          <span class="font-medium text-content-strong">Never connected</span>
          <RefusedConnections.summary stretches={@refused} />
        </p>
        <p :if={!@never_connected?} class="truncate text-xs text-content-muted max-sm:hidden">
          Online <span class="font-medium text-content-strong">{@summary.online_percent}%</span>
          <RefusedConnections.summary stretches={@refused} />
          <span :if={@summary.asleep_seconds > 0}>
            · asleep <span class="font-medium text-content-strong">{duration(@summary.asleep_seconds)}</span>
          </span>
          · <span class="font-medium text-content-strong">{@summary.disconnects}</span>
          {ngettext("disconnect", "disconnects", @summary.disconnects)} · <span class="font-medium text-content-strong">{@summary.reconnects}</span>
          {ngettext("reconnect", "reconnects", @summary.reconnects)}
        </p>
        <span class="ml-auto text-sm/4.5 font-medium text-content-strong sm:hidden">
          {if @never_connected?, do: "Never connected", else: "#{@summary.online_percent}% online"}
        </span>
      </div>

      <div class="relative h-5 shrink-0">
        <div class="absolute inset-x-0 top-1.25 h-2.5 max-sm:h-3">
          <div :if={@never_connected?} class="absolute inset-0 border border-offline-edge bg-surface-muted"></div>
          <%= for segment <- @segments do %>
            <div :if={segment.kind == :online} class="absolute inset-y-0 rounded-xs bg-status-online" style={span_style(segment)}></div>

            <div :if={segment.kind == :offline} class="group/span absolute inset-y-0 hover:z-1 has-aria-pressed:z-1" style={span_style(segment)}>
              <button
                type="button"
                data-lane-span={segment.key}
                data-offline-from={segment.from_ms}
                data-offline-until={segment.until_ms}
                aria-pressed="false"
                aria-label={offline_label(segment, @now, @time_zone)}
                class={[
                  "absolute inset-0 border",
                  @ring_class,
                  if(segment.asleep?, do: "border-status-asleep bg-success-soft", else: "border-offline-edge offline-hatch")
                ]}
              ></button>
              <.fill :for={part <- segment.fills} part={part} />
              <div role="tooltip" class={[@tooltip_class, tooltip_side(segment)]}>
                <span class="text-xs text-content-muted">{time_span(segment.span, @time_zone)}</span>
                <span class="text-ui/4.5 font-semibold text-content-strong">{headline(segment, @now)}</span>
                <span :if={segment.count == 1 && reason(segment.span.reason)} class="text-xs text-content-muted">{reason(segment.span.reason)}</span>
                <RefusedConnections.reasons
                  :if={segment.refused != []}
                  stretches={segment.refused}
                  since={segment.span.from}
                  time_zone={@time_zone}
                  class="my-1 border-y border-line-default py-1.5"
                />
                <span :if={segment.refused_briefly} class="text-xs text-content-faint">{segment.refused_briefly}</span>
                <span class="text-xs text-content-faint">{if segment.count == 1, do: came_back(segment.span), else: @zoom_in}</span>
              </div>
            </div>

            <div :if={segment.kind == :refused} class="group/span absolute inset-y-0 min-w-0.75 hover:z-1 has-aria-pressed:z-1" style={span_style(segment)}>
              <button
                type="button"
                data-lane-span={segment.key}
                aria-pressed="false"
                aria-label={"#{RefusedConnections.in_words([segment.stretch])}, #{time_span(segment.span, @time_zone)}"}
                class={["absolute inset-0", @ring_class]}
              ></button>
              <.fill :for={part <- segment.fills} part={part} class={if !@never_connected?, do: "top-1/2"} />
              <div role="tooltip" class={[@tooltip_class, tooltip_side(segment)]}>
                <span class="text-xs text-content-muted">{time_span(segment.span, @time_zone)}</span>
                <span class="text-ui/4.5 font-semibold text-content-strong">{RefusedConnections.headline([segment.stretch])}</span>
                <.refused_why stretch={segment.stretch} time_zone={@time_zone} />
                <span class="text-xs text-content-faint">
                  {if @never_connected?, do: "Has never connected", else: "While this device was connected"}
                </span>
              </div>
            </div>
          <% end %>
          <span
            :for={left <- @ticks}
            class="absolute -inset-y-0.5 w-px -translate-x-1/2 bg-reconnect-tick shadow-[0_0_0_1px_var(--color-surface-raised)]"
            style={"left: #{left}%"}
            aria-hidden="true"
          ></span>
        </div>
      </div>

      <div
        :for={segment <- @segments}
        :if={segment.kind != :online}
        data-lane-detail={segment.key}
        class="col-span-full flex flex-col gap-0.5 rounded-sm bg-surface-muted px-3 py-2.5 sm:hidden"
        style="display: none"
      >
        <div class="flex items-baseline justify-between gap-3">
          <span class="text-ui/4.5 font-semibold text-content-strong">
            {if segment.kind == :offline, do: headline(segment, @now), else: RefusedConnections.headline([segment.stretch])}
          </span>
          <span class="text-xs text-content-muted">{time_span(segment.span, @time_zone, :time)}</span>
        </div>
        <%= if segment.kind == :offline do %>
          <span class="text-xs text-content-muted">
            {if segment.count == 1, do: detail_line(segment.span), else: @zoom_in}
          </span>
          <RefusedConnections.reasons
            :if={segment.refused != []}
            stretches={segment.refused}
            since={segment.span.from}
            time_zone={@time_zone}
            class="mt-1 border-t border-line-default pt-1.5"
            beside?={true}
          />
          <span :if={segment.refused_briefly} class="text-xs text-content-faint">{segment.refused_briefly}</span>
        <% else %>
          <.refused_why stretch={segment.stretch} time_zone={@time_zone} />
          <span :if={!@never_connected?} class="text-xs text-content-faint">While this device was connected</span>
        <% end %>
      </div>
    </div>
    """
  end

  attr(:part, :map, required: true, doc: "where it sits in its span, and whether the reason changed as it began")
  attr(:class, :any, default: nil)

  # The bar while connections were refused. Not for the pointer: the span's
  # button is under it.
  defp fill(assigns) do
    ~H"""
    <span
      data-refused-fill
      class={[
        "pointer-events-none absolute inset-y-0 min-w-0.5 bg-reconnect-tick",
        @part.changed? && "border-l border-surface-raised",
        @class
      ]}
      style={span_style(@part)}
      aria-hidden="true"
    ></span>
    """
  end

  attr(:stretch, :map, required: true)
  attr(:time_zone, :string, required: true)

  # A stretch's one reason in words, or each with its own count.
  defp refused_why(assigns) do
    assigns = assign(assigns, :reasons, RefusedAttempts.reasons([assigns.stretch]))

    ~H"""
    <%= case @reasons do %>
      <% [only] -> %>
        <RefusedConnections.reason refused={only} class="text-xs text-content-muted" />
      <% _several -> %>
        <RefusedConnections.reasons
          stretches={[@stretch]}
          since={@stretch.from}
          time_zone={@time_zone}
          class="my-1 border-y border-line-default py-1.5"
        />
    <% end %>
    """
  end

  # Where the device came back: "Came back on Wi-Fi · 10.0.4.17". A phone has
  # room for the interface only.
  defp came_back(span, with_address? \\ true)

  defp came_back(%{until: nil}, _with_address?), do: "Hasn't come back yet"

  defp came_back(span, with_address?) do
    case {interface(span.interface), if(with_address?, do: span.ip_address)} do
      {nil, nil} -> "Came back"
      {interface, nil} -> "Came back on #{interface}"
      {nil, ip_address} -> "Came back from #{ip_address}"
      {interface, ip_address} -> "Came back on #{interface} · #{ip_address}"
    end
  end

  defp interface("wifi"), do: "Wi-Fi"
  defp interface("ethernet"), do: "Ethernet"
  defp interface("cellular"), do: "cellular"
  defp interface(_unknown), do: nil

  defp lowercase_first(<<first::utf8, rest::binary>>), do: String.downcase(<<first::utf8>>) <> rest
  defp uppercase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  # The phone's line under the tapped span: "Stopped sending heartbeats · came
  # back on Wi-Fi", or only where it came back when no reason is known.
  defp detail_line(span) do
    case reason(span.reason) do
      nil -> came_back(span, false)
      reason -> "#{reason} · #{lowercase_first(came_back(span, false))}"
    end
  end

  @doc """
  Why a connection ended, as `disconnected_reason` records it, in words.

  Nil when no connection is known before the time offline, so there's no reason
  to give. A reason it doesn't know comes back as stored.
  """
  @spec reason(String.t() | nil) :: String.t() | nil
  def reason(nil), do: nil
  def reason(stale) when stale in ["Stale connection", "stale_connection"], do: "Stopped sending heartbeats"

  def reason(duplicate) when duplicate in ["Reconnected", "duplicate_connection"],
    do: "Dropped without closing the connection"

  def reason(""), do: "Closed the connection"
  def reason("light_sleep"), do: "Said it was going into light sleep"
  def reason("deep_sleep"), do: "Said it was going into deep sleep"

  def reason(other) do
    case DisconnectReason.cast(other) do
      {:ok, reason} -> DisconnectReason.label(reason)
      :error -> other
    end
  end

  # The lane in order: online stretches between the offline spans, and where
  # connections were refused during them, each with where it sits as a
  # percentage of the span shown.
  defp segments(timeline, stretches, from, until, now) do
    offline =
      for span <- timeline.offline,
          {start, stop} <- [ConnectionTimeline.clip(span, from, until)],
          DateTime.before?(start, stop) do
        %{
          kind: :offline,
          key: "#{DateTime.to_unix(span.from, :millisecond)}",
          span: span,
          asleep?: ConnectionTimeline.asleep?(span),
          count: 1,
          start: start,
          stop: stop,
          from_ms: DateTime.to_unix(start, :millisecond),
          until_ms: DateTime.to_unix(stop, :millisecond)
        }
      end

    offline = merge_close(offline, from, until)

    {online, covered_to} =
      Enum.flat_map_reduce(offline, from, fn %{start: start, stop: stop}, covered_to ->
        {online(covered_to, start), stop}
      end)

    lasting = Enum.filter(stretches, & &1.lasting?)

    (Enum.map(offline, &put_refused(&1, stretches, now)) ++ online ++ online(covered_to, until))
    |> Enum.sort_by(& &1.start, DateTime)
    |> Enum.map(&place(&1, from, until))
    # Drawn over the online time they're in.
    |> Enum.concat(refused_segments(online_times(offline), lasting, from, until, now))
  end

  defp place(segment, from, until) do
    Map.merge(segment, %{
      left: position(segment.start, from, until),
      width: width(segment.start, segment.stop, from, until)
    })
  end

  # The time between the offline spans, open at either end while nothing
  # offline is known there.
  defp online_times([]), do: [{nil, nil}]

  defp online_times(offline) do
    Enum.zip([nil | Enum.map(offline, & &1.span.until)], Enum.map(offline, & &1.span.from)) ++
      case List.last(offline).span.until do
        nil -> []
        came_back_at -> [{came_back_at, nil}]
      end
  end

  # What was refused while the device was offline. With no connection known
  # before it, the span begins where the time shown does rather than when the
  # device went offline, so what was refused earlier belongs to it too.
  defp put_refused(%{span: span} = segment, stretches, now) do
    began_at = if span.reason, do: span.from
    {lasting, brief} = stretches |> RefusedAttempts.between(began_at, span.until) |> Enum.split_with(& &1.lasting?)

    Map.merge(segment, %{
      refused: lasting,
      refused_briefly:
        if(lasting == [] and brief != [], do: brief |> RefusedConnections.in_words() |> uppercase_first()),
      # A gap under 10 minutes isn't quiet, so the last attempt before the
      # device got in, or before now, is filled in up to then.
      fills: Enum.flat_map(lasting, &fills(&1, span.until || now, segment.start, segment.stop))
    })
  end

  # The stretches refused during each of `times`, which are times the device
  # was connected, or all of it for one that never has been.
  defp refused_segments(times, lasting, from, until, now) do
    for {began_at, ended_at} <- times,
        stretch <- RefusedAttempts.between(lasting, began_at, ended_at),
        segment = refused_segment(stretch, ended_at, from, until, now),
        not DateTime.after?(segment.start, segment.stop) do
      place(segment, from, until)
    end
  end

  # One still going on runs up to now.
  defp refused_segment(stretch, ended_at, from, until, now) do
    ongoing? = is_nil(ended_at) and RefusedAttempts.close?(stretch.until, now)
    last_at = if ongoing?, do: now, else: stretch.until
    start = latest(stretch.from, from)
    stop = earliest(last_at, until)

    %{
      kind: :refused,
      key: "refused-#{DateTime.to_unix(stretch.from, :millisecond)}",
      stretch: stretch,
      span: %{from: stretch.from, until: if(!ongoing?, do: stretch.until)},
      start: start,
      stop: stop,
      fills: fills(stretch, last_at, start, stop)
    }
  end

  # A stretch's parts, one for each change of reason, as percentages of the
  # span they're drawn in. The last runs up to `ended_at` when that's close.
  defp fills(stretch, ended_at, start, stop) do
    parts = RefusedAttempts.parts(stretch)
    last = length(parts) - 1

    for {{part_from, part_until}, index} <- Enum.with_index(parts),
        part_until = if(index == last and RefusedAttempts.close?(part_until, ended_at), do: ended_at, else: part_until),
        part_start = latest(part_from, start),
        part_stop = earliest(part_until, stop),
        not DateTime.after?(part_start, part_stop) do
      %{
        left: position(part_start, start, stop),
        width: width(part_start, part_stop, start, stop),
        changed?: index > 0 and part_start == part_from
      }
    end
  end

  # Offline spans less than a tenth of a percent of the lane apart are drawn as
  # one, which says how many it holds. The online time between them would be
  # thinner than a pixel, and a device that connects for a moment and drops
  # again, over and over, would otherwise put thousands of spans on the page.
  # The summary still counts each one, and zooming in tells them apart.
  defp merge_close(offline, from, until) do
    closest_ms = div(total(from, until), 1000)

    offline
    |> Enum.reduce([], fn
      %{from_ms: from_ms} = segment, [%{until_ms: until_ms} = last | merged] when from_ms - until_ms < closest_ms ->
        [merge(last, segment) | merged]

      segment, merged ->
        [segment | merged]
    end)
    |> Enum.reverse()
  end

  defp merge(first, next) do
    %{
      first
      | stop: next.stop,
        until_ms: next.until_ms,
        count: first.count + next.count,
        asleep?: first.asleep? and next.asleep?,
        span: %{first.span | until: next.span.until, interface: next.span.interface, ip_address: next.span.ip_address}
    }
  end

  defp headline(%{count: 1, asleep?: true, span: span}, now),
    do: "Asleep for #{duration(DateTime.diff(span.until || now, span.from))}"

  defp headline(%{count: 1, span: span}, now), do: offline_for(span, now)
  defp headline(%{count: count, asleep?: true}, _now), do: "Asleep #{count} times"
  defp headline(%{count: count}, _now), do: "Offline #{count} times"

  # What a screen reader hears for an offline span, refusals and all.
  defp offline_label(segment, now, time_zone) do
    refused = if segment.refused != [], do: ", #{RefusedConnections.in_words(segment.refused)}"
    "#{headline(segment, now)}, #{time_span(segment.span, time_zone)}#{refused}"
  end

  defp online(start, stop) do
    if DateTime.before?(start, stop), do: [%{kind: :online, start: start, stop: stop}], else: []
  end

  # Where each reconnect sits, one tick per tenth of a percent at most. A device
  # that reconnects every few seconds would otherwise put a tick on the page
  # for every one; the summary still counts them all. Reconnects come in time
  # order, so ticks that round to the same place are next to each other.
  defp ticks(reconnects, from, until) do
    reconnects
    |> Enum.filter(&inside?(&1, from, until))
    |> Enum.map(&position(&1, from, until))
    |> Enum.dedup_by(&Float.round(&1, 1))
  end

  defp position(at, from, until) do
    Float.round(DateTime.diff(at, from, :millisecond) * 100 / total(from, until), 3)
  end

  defp width(start, stop, from, until) do
    Float.round(DateTime.diff(stop, start, :millisecond) * 100 / total(from, until), 3)
  end

  defp total(from, until), do: max(DateTime.diff(until, from, :millisecond), 1)

  defp tooltip_side(%{left: left}) when left >= @tooltip_flip_percent, do: "right-0"
  defp tooltip_side(_segment), do: "left-0"

  defp span_style(segment), do: "left: #{segment.left}%; width: #{segment.width}%"

  defp latest(a, b), do: if(DateTime.after?(a, b), do: a, else: b)
  defp earliest(a, b), do: if(DateTime.before?(a, b), do: a, else: b)

  defp inside?(at, from, until), do: DateTime.after?(at, from) and DateTime.before?(at, until)

  # "Nov 6, 12:20 PM – 12:34 PM", or "Since Nov 6, 12:20 PM" for a span the
  # device hasn't come back from.
  defp time_span(span, time_zone, first_format \\ :short_datetime)

  defp time_span(%{from: from, until: nil}, time_zone, first_format) do
    "Since #{DateTimes.to_local_string(from, time_zone, first_format, false)}"
  end

  defp time_span(%{from: from, until: until}, time_zone, first_format) do
    until_format =
      if DateTimes.day_key(from, time_zone) == DateTimes.day_key(until, time_zone), do: :time, else: :short_datetime

    "#{DateTimes.to_local_string(from, time_zone, first_format, false)} – #{DateTimes.to_local_string(until, time_zone, until_format, false)}"
  end

  defp offline_for(%{from: from, until: until}, now) do
    "Offline for #{duration(DateTime.diff(until || now, from))}"
  end

  @doc """
  A length of time the way the lane says it: "14 min", "2 hr 5 min", "3 days 4 hr".
  """
  @spec duration(integer()) :: String.t()
  def duration(seconds) when seconds < 3600, do: "#{max(div(seconds, 60), 1)} min"

  def duration(seconds) when seconds < 86_400 do
    case {div(seconds, 3600), div(rem(seconds, 3600), 60)} do
      {hours, 0} -> "#{hours} hr"
      {hours, minutes} -> "#{hours} hr #{minutes} min"
    end
  end

  def duration(seconds) do
    days = ngettext("1 day", "%{count} days", div(seconds, 86_400))

    case div(rem(seconds, 86_400), 3600) do
      0 -> days
      hours -> "#{days} #{hours} hr"
    end
  end

  @doc """
  The times along the bottom of a lane, on round times in the viewer's zone:
  11:30 AM and 12:00 PM, rather than 11:17 AM and 11:47 AM.

  Each is its text and where it sits, as a percentage of the span from `from`
  to `until`.
  """
  @spec axis_labels(DateTime.t(), DateTime.t(), String.t()) :: [%{left: float(), text: String.t()}]
  def axis_labels(from, until, time_zone) do
    minutes = div(DateTime.diff(until, from), 60)
    step = Enum.find(@label_steps, List.last(@label_steps), &(div(minutes, &1) <= @most_labels))
    format = if step >= 1440, do: :short_date, else: :time
    zone = Timezone.resolve(time_zone)

    from
    |> first_label(step, zone)
    |> Stream.iterate(&next_label(&1, step, zone))
    |> Stream.take_while(&(not DateTime.after?(&1, until)))
    |> Stream.take(@most_labels + 1)
    |> Enum.map(fn at ->
      %{left: position(at, from, until), text: DateTimes.to_local_string(at, time_zone, format, false)}
    end)
    |> Enum.filter(&(&1.left >= 3 and &1.left <= 97))
  end

  # The first round time at or after `from`, counted on the local clock.
  defp first_label(from, step, zone) when step >= 1440 do
    local = DateTime.shift_zone!(from, zone)
    midnight(Date.add(DateTime.to_date(local), 1), zone)
  end

  defp first_label(from, step, zone) do
    local = DateTime.shift_zone!(from, zone)
    minute_of_day = local.hour * 60 + local.minute
    minutes_on = step - rem(minute_of_day, step)

    %{local | second: 0, microsecond: {0, 0}}
    |> DateTime.add(minutes_on, :minute)
    |> DateTime.shift_zone!("Etc/UTC")
  end

  defp next_label(at, step, zone) when step >= 1440 do
    local = DateTime.shift_zone!(at, zone)
    midnight(Date.add(DateTime.to_date(local), div(step, 1440)), zone)
  end

  defp next_label(at, step, _zone), do: DateTime.add(at, step, :minute)

  defp midnight(date, zone) do
    case DateTime.new(date, ~T[00:00:00], zone) do
      {:ok, at} -> DateTime.shift_zone!(at, "Etc/UTC")
      {:ambiguous, first, _second} -> DateTime.shift_zone!(first, "Etc/UTC")
      {:gap, _before, after_gap} -> DateTime.shift_zone!(after_gap, "Etc/UTC")
    end
  end
end
