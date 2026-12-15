defmodule NervesHubWeb.Components.DevicePage.AnomalyLane do
  @moduledoc """
  The Anomalies lane on the Health tab's History card, under the connection
  lane: each anomaly open at some time over the span the charts show, as a
  bar from when it began to when it ended, violet while it's open and pale
  once it has ended.

  On a pointer, hovering a bar shows when it ran, what the metric read, how
  it ended and anything a person said about it. A phone has no hover, so
  tapping a bar opens the same detail under the lane.

  With nothing in the span the lane says "None in this period" rather than
  hiding.
  """

  use NervesHubWeb, :component

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHubWeb.Components.DateTimes
  alias NervesHubWeb.Components.DevicePage.ConnectionLane
  alias Phoenix.LiveView.JS

  # Where a tooltip would run off the lane's right edge, it hangs left from
  # the end of its bar instead.
  @tooltip_flip_percent 70

  # Narrower than this, an open bar has no room for its label.
  @label_min_percent 12

  attr(:id, :string, required: true)
  attr(:anomalies, :list, required: true, doc: "the device's anomalies over the span, oldest first")
  attr(:from, DateTime, required: true)
  attr(:until, DateTime, required: true)
  attr(:now, DateTime, required: true, doc: "where an open anomaly's bar ends")
  attr(:time_zone, :string, required: true)
  attr(:first, :boolean, default: false, doc: "whether it's the first lane, with no connection lane above it")

  def lane(assigns) do
    %{anomalies: anomalies, from: from, until: until, now: now} = assigns
    bars = bars(anomalies, from, until, now)

    assigns =
      assign(assigns,
        bars: bars,
        open: Enum.count(bars, & &1.open?),
        ended: Enum.count(bars, &(not &1.open?)),
        labels: ConnectionLane.axis_labels(from, until, assigns.time_zone)
      )

    ~H"""
    <div id={@id} class={["relative flex flex-col gap-2 px-4 pb-3 max-sm:gap-1.5", if(@first, do: "border-t border-line-subtle pt-3.5", else: "pt-1")]}>
      <div class="flex h-5 shrink-0 items-center justify-between gap-3">
        <div class="flex min-w-0 items-baseline gap-2.5">
          <h3 class="text-ui/5 font-medium text-content-strong max-sm:text-sm/4.5">Anomalies</h3>
          <p :if={@bars != []} class="truncate text-xs text-content-muted">
            <span class="font-medium text-content-strong">{@open}</span> open · <span class="font-medium text-content-strong">{@ended}</span> ended this period
          </p>
          <p :if={@bars == []} class="truncate text-xs text-content-muted">None in this period</p>
        </div>
        <div class="flex shrink-0 items-center gap-3.5 max-sm:hidden" aria-hidden="true">
          <span class="flex items-center gap-1.5 text-xs text-content-muted">
            <span class="size-2.5 shrink-0 rounded-xs bg-anomaly"></span> Open
          </span>
          <span class="flex items-center gap-1.5 text-xs text-content-muted">
            <span class="size-2.5 shrink-0 rounded-xs bg-anomaly-ended"></span> Ended
          </span>
        </div>
      </div>

      <div class="relative h-4.5 shrink-0 rounded-xs bg-surface-muted">
        <div :for={bar <- @bars} class="group/anomaly absolute inset-y-0" style={"left: #{bar.left}%; width: #{bar.width}%"}>
          <button
            type="button"
            data-anomaly-bar={bar.anomaly.id}
            phx-click={JS.toggle(to: "##{@id}-detail-#{bar.anomaly.id}", display: "flex")}
            aria-label={"#{headline(bar.anomaly)}, #{time_span(bar.anomaly, @time_zone)}"}
            class={[
              "absolute inset-0 flex cursor-pointer items-center overflow-hidden",
              if(bar.open?,
                do: ["bg-anomaly pl-2", if(bar.clipped_end?, do: "rounded-l-xs", else: "rounded-xs")],
                else: "rounded-xs border border-anomaly-ended-edge bg-anomaly-ended"
              )
            ]}
          >
            <span :if={bar.open? && bar.width >= label_min()} class="truncate text-2xs/3.5 font-medium text-white">
              {Anomalies.metric_name(bar.anomaly.key)} · {if bar.anomaly.direction == :down, do: "falling", else: "climbing"} since {DateTimes.to_local_string(
                bar.anomaly.started_at,
                @time_zone,
                :short_datetime,
                false
              )}
            </span>
          </button>
          <div
            role="tooltip"
            class={[
              "pointer-events-none invisible absolute top-full z-10 mt-1.5 flex w-59 flex-col gap-0.75 rounded-sm border border-line-default bg-surface-overlay px-2.75 py-2.25 shadow-overlay group-focus-within/anomaly:visible group-hover/anomaly:visible max-sm:hidden",
              if(bar.left >= tooltip_flip(), do: "right-0", else: "left-0")
            ]}
          >
            <span class="text-2xs/3.5 text-content-muted">{time_span(bar.anomaly, @time_zone)}</span>
            <span class="text-xs/4 font-semibold text-content-strong">{headline(bar.anomaly)}</span>
            <span class="text-2xs/3.5 text-content-muted">{how(bar.anomaly)}</span>
            <span :if={note(bar.anomaly)} class="text-2xs/3.5 text-content-muted">{note(bar.anomaly)}</span>
          </div>
        </div>
      </div>

      <div class="relative h-3.5 shrink-0" aria-hidden="true">
        <span
          :for={{label, index} <- Enum.with_index(@labels)}
          class={["absolute -translate-x-1/2 text-2xs/3.5 whitespace-nowrap text-content-faint", rem(index, 2) == 1 && "max-sm:hidden"]}
          style={"left: #{label.left}%"}
        >
          {label.text}
        </span>
      </div>

      <%!-- A phone has no hover: tapping a bar opens its detail here. Inside a
            wrapper hidden from `sm` up, so a click there opens nothing. --%>
      <div :if={@bars != []} class="flex flex-col gap-1.5 sm:hidden">
        <div
          :for={bar <- @bars}
          id={"#{@id}-detail-#{bar.anomaly.id}"}
          data-anomaly-detail={bar.anomaly.id}
          class="flex-col gap-0.5 rounded-sm bg-surface-muted px-3 py-2.5"
          style="display: none"
        >
          <div class="flex items-baseline justify-between gap-3">
            <span class="text-ui/4.5 font-semibold text-content-strong">{headline(bar.anomaly)}</span>
            <span class="shrink-0 text-xs text-content-muted">{time_span(bar.anomaly, @time_zone)}</span>
          </div>
          <span class="text-xs text-content-muted">{how(bar.anomaly)}</span>
          <span :if={note(bar.anomaly)} class="text-xs text-content-muted">{note(bar.anomaly)}</span>
        </div>
      </div>
    </div>
    """
  end

  defp label_min(), do: @label_min_percent
  defp tooltip_flip(), do: @tooltip_flip_percent

  # Each anomaly's bar, clipped to the span shown.
  defp bars(anomalies, from, until, now) do
    total = max(DateTime.diff(until, from, :millisecond), 1)

    for %Anomaly{} = anomaly <- anomalies,
        stop = anomaly.ended_at || now,
        start = latest(anomaly.started_at, from),
        stop = earliest(stop, until),
        DateTime.before?(start, stop) do
      %{
        anomaly: anomaly,
        open?: is_nil(anomaly.ended_at),
        clipped_end?: is_nil(anomaly.ended_at) or DateTime.after?(anomaly.ended_at, until),
        left: Float.round(DateTime.diff(start, from, :millisecond) * 100 / total, 3),
        width: max(Float.round(DateTime.diff(stop, start, :millisecond) * 100 / total, 3), 0.4)
      }
    end
  end

  # "Memory 1,412 MB, usually 1,180–1,240 MB": its latest reading while open,
  # the furthest it went once ended.
  defp headline(anomaly) do
    reading = if anomaly.ended_at, do: anomaly.peak, else: anomaly.latest

    "#{Anomalies.metric_name(anomaly.key)} #{Anomalies.format_value(anomaly.key, reading)}, usually #{Anomalies.format_range(anomaly.key, anomaly.usual_low, anomaly.usual_high)}"
  end

  defp how(%Anomaly{ended_at: nil, stage: :confirmed} = anomaly),
    do: "Confirmed, and still #{side(anomaly)} its usual range"

  defp how(%Anomaly{ended_at: nil} = anomaly), do: "Suspected, and still #{side(anomaly)} its usual range"
  defp how(%Anomaly{end_reason: :recovered}), do: "Back in its usual range"
  defp how(%Anomaly{end_reason: :reset}), do: "Ended when the device moved to other firmware"
  defp how(%Anomaly{end_reason: :offline}), do: "Ended when the device stopped reporting"
  defp how(%Anomaly{end_reason: :switched_off}), do: "Ended when anomalies were switched off"
  defp how(%Anomaly{end_reason: :moved}), do: "Ended when the device moved to another product"
  defp how(%Anomaly{end_reason: :dismissed, feedback: :expected}), do: "Dismissed as an expected change"
  defp how(%Anomaly{end_reason: :dismissed}), do: "Dismissed as not a problem"

  defp side(%Anomaly{direction: :down}), do: "below"
  defp side(%Anomaly{}), do: "above"

  defp note(%Anomaly{note: note}) when is_binary(note) and note != "", do: "“#{note}”"
  defp note(_anomaly), do: nil

  # "Dec 5, 3:00 – 9:30 AM", or "Since Dec 8, 9:40 PM" while it's open.
  defp time_span(%Anomaly{started_at: from, ended_at: nil}, time_zone) do
    "Since #{DateTimes.to_local_string(from, time_zone, :short_datetime, false)}"
  end

  defp time_span(%Anomaly{started_at: from, ended_at: until}, time_zone) do
    until_format =
      if DateTimes.day_key(from, time_zone) == DateTimes.day_key(until, time_zone), do: :time, else: :short_datetime

    "#{DateTimes.to_local_string(from, time_zone, :short_datetime, false)} – #{DateTimes.to_local_string(until, time_zone, until_format, false)}"
  end

  defp latest(a, b), do: if(DateTime.after?(a, b), do: a, else: b)
  defp earliest(a, b), do: if(DateTime.before?(a, b), do: a, else: b)
end
