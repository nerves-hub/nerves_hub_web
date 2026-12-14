defmodule NervesHubWeb.Components.HealthSignals do
  @moduledoc """
  What the Health signals page's Outliers tab draws, and the Device health
  signals card on the Insights page.

  The Outliers tab is a group's devices compared with each other: a banner
  of strips, one per metric, with a picker for the group, which sets the
  list under it too, then the group's outliers, each with what it's unlike
  its peers on, how many hours it was, and a line of its furthest metric
  over the group's band.

  The card is the devices to look at first
  (`NervesHub.HealthSignals.leading/4`): those with both signals, then the
  anomaly open longest, then the outliers.

  Anomalies are violet and outliers fuchsia: neither is a health status.
  """
  use NervesHubWeb, :component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Insights.Outliers
  alias NervesHubWeb.Components.DeviceSleep
  alias NervesHubWeb.Components.Outliers, as: OutliersView
  alias Phoenix.LiveView.AsyncResult
  alias Phoenix.LiveView.JS

  @period_labels %{"24h" => "Last 24 hours", "7d" => "Last 7 days"}
  @period_columns %{"24h" => "Last 24 h", "7d" => "Last 7 days"}

  attr(:signal, :atom, required: true, values: [:anomaly, :outlier])

  @doc ~s("Also an outlier", or "Also an anomaly": beside a device the other tab lists too.)
  def also_chip(%{signal: :outlier} = assigns) do
    ~H"""
    <span class="inline-flex h-4.5 shrink-0 items-center gap-1 rounded-sm bg-outlier-soft px-1.5 text-2xs font-medium text-outlier-content">
      <span class="size-1.25 rounded-full bg-outlier" aria-hidden="true"></span> Also an outlier
    </span>
    """
  end

  def also_chip(assigns) do
    ~H"""
    <span class="inline-flex h-4.5 shrink-0 items-center gap-1 rounded-sm bg-anomaly-soft px-1.5 text-2xs font-medium text-anomaly-content">
      <span class="size-1.25 rounded-full bg-anomaly" aria-hidden="true"></span> Also an anomaly
    </span>
    """
  end

  ## The Outliers tab

  @doc "What a period of `Outliers.periods/0` is called in the period select: \"Last 24 hours\"."
  @spec period_label(String.t()) :: String.t()
  def period_label(period), do: Map.fetch!(@period_labels, period)

  @doc """
  The devices of `group` (`{firmware_uuid, ram_mb}`) in `found`, with the
  metrics they're out on one per family (`OutliersView.per_family/1`), in
  the order `Outliers.find/3` gave them.
  """
  @spec group_outliers(Outliers.t() | nil, {String.t(), non_neg_integer()} | nil) :: [Outliers.device()]
  def group_outliers(%{devices: devices}, group) when not is_nil(group) do
    for device <- devices, OutliersView.group_key(device) == group do
      %{device | metrics: OutliersView.per_family(device.metrics)}
    end
  end

  def group_outliers(_found, _group), do: []

  @doc "How many of `outliers` are out on each family of `Outliers.families/0`."
  @spec family_counts([Outliers.device()]) :: %{String.t() => pos_integer()}
  def family_counts(outliers) do
    outliers
    |> Enum.flat_map(fn device -> device.metrics |> Enum.map(&Outliers.family(&1.key)) |> Enum.uniq() end)
    |> Enum.frequencies()
  end

  @doc "`outliers` narrowed to those out on `metric` (a family) whose identifier holds `search`."
  @spec filter_outliers([Outliers.device()], %{metric: String.t() | nil, search: String.t()}) :: [Outliers.device()]
  def filter_outliers(outliers, %{metric: family, search: search}) do
    needle = String.downcase(search)

    Enum.filter(outliers, fn device ->
      (is_nil(family) or Enum.any?(device.metrics, &(Outliers.family(&1.key) == family))) and
        (needle == "" or String.contains?(String.downcase(device.identifier), needle))
    end)
  end

  attr(:found, AsyncResult, required: true, doc: "an `AsyncResult` of `Outliers.find/3`")
  attr(:group, :any, required: true, doc: "the group picked, as `{firmware_uuid, ram_mb}`, or nil")
  attr(:reads, AsyncResult, required: true, doc: "an `AsyncResult` of the group's spread and lines")
  attr(:shown, :boolean, required: true, doc: "whether the strips are open")
  attr(:group_path, :any, required: true, doc: "a function from a group to the tab's URL with it picked")

  @doc """
  The banner over the Outliers tab's list: the group picked, how its
  outliers compare with the rest, and a strip of its devices for each
  metric.

  Hiding the strips keeps the header and the picker. Sends `toggle-peer-strips`.
  The caller leaves it out when outliers couldn't be found and none are left
  from before, since the list under it says so.
  """
  def peers_banner(assigns) do
    result = assigns.found.result
    ranked = if result, do: OutliersView.ranked_groups(result), else: []
    picked = Enum.find(ranked, fn {group, _count} -> OutliersView.group_key(group) == assigns.group end)
    reads = assigns.reads

    assigns =
      assign(assigns,
        result: result,
        ranked: ranked,
        picked: picked,
        total: if(result, do: length(result.devices), else: 0),
        # Strips kept from before a change of period aren't drawn under the
        # outliers found over the new one, as the rows' lines aren't.
        current_reads?: reads.ok? and not is_nil(result) and reads.result.period == result.period
      )

    ~H"""
    <section id="peers-banner" class="px-6 pt-4 pb-1 max-sm:px-4">
      <div class={[
        "flex flex-col gap-2.5 rounded-card border border-line-default bg-surface-raised px-5 pt-3 pb-3.5 transition-opacity max-sm:px-4",
        @found.loading && @result && "opacity-60"
      ]}>
        <div class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2">
          <div class="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-2">
            <h2 class="flex shrink-0 items-center gap-1.5 text-ui/4.5 font-semibold text-content-strong">
              <span class="size-1.5 rounded-full bg-outlier" aria-hidden="true"></span> Compared with peers
            </h2>
            <.group_picker :if={@picked} picked={@picked} ranked={@ranked} group_path={@group_path} />
            <p :if={@picked} id="peers-summary" class="text-xs text-content-muted">
              <.group_summary picked={@picked} ranked={@ranked} total={@total} group_path={@group_path} />
            </p>
          </div>
          <button
            :if={@picked}
            type="button"
            id="peer-strips-toggle"
            phx-click="toggle-peer-strips"
            aria-expanded={to_string(@shown)}
            aria-controls="peer-strips"
            class="flex h-6.5 shrink-0 cursor-pointer items-center gap-1 rounded px-1.5 text-xs text-content-body hover:bg-surface-muted hover:text-content-strong"
          >
            {if @shown, do: "Hide", else: "Show"}
            <span class={[if(@shown, do: "lucide-chevron-up", else: "lucide-chevron-down"), "size-3 text-content-muted"]} aria-hidden="true"></span>
          </button>
        </div>

        <.strips_skeleton :if={!@result} />

        <p :if={@result && @ranked == []} id="peers-none-compared" class="text-xs text-content-muted">
          No group has {Outliers.min_group()} devices reporting metrics {window(@result.period)}, so nothing was compared.
        </p>

        <%= if @picked && @shown do %>
          <.strips_skeleton :if={!@current_reads? && !@reads.failed} />
          <p :if={@reads.failed && !@current_reads?} id="peers-reads-failed" class="text-xs text-content-muted">
            This group’s devices couldn’t be read just now. Open the page again to try once more.
          </p>
          <.strips :if={@current_reads?} result={@result} group={@group} spread={@reads.result.spread} loading={@reads.loading} />
        <% end %>
      </div>
    </section>
    """
  end

  attr(:picked, :any, required: true)
  attr(:ranked, :list, required: true)
  attr(:group_path, :any, required: true)

  # The group picked, its size and its outliers, opening the other groups
  # compared, those with the most outliers first.
  defp group_picker(assigns) do
    {group, count} = assigns.picked
    assigns = assign(assigns, group: group, count: count)

    ~H"""
    <div class="relative shrink-0">
      <button
        type="button"
        id="peer-group-picker"
        phx-click={JS.toggle(to: "#peer-group-menu") |> JS.toggle_attribute({"aria-expanded", "true", "false"})}
        aria-haspopup="menu"
        aria-expanded="false"
        class="group flex h-6.5 cursor-pointer items-center gap-2 rounded border border-line-control bg-surface-raised pr-2 pl-2.5 hover:border-line-strong"
      >
        <span class="font-mono text-xs text-content-strong">{OutliersView.group_label(@group)}</span>
        <span class="text-xs text-content-muted">{count_noun(@group.devices, "device", "devices")}</span>
        <.count_badge :if={@count > 0} count={@count} />
        <span class="lucide-chevron-down size-3 text-content-muted group-aria-expanded:rotate-180" aria-hidden="true"></span>
      </button>
      <div
        id="peer-group-menu"
        style="display: none"
        phx-click-away={JS.hide(to: "#peer-group-menu") |> JS.set_attribute({"aria-expanded", "false"}, to: "#peer-group-picker")}
        phx-window-keydown={JS.hide(to: "#peer-group-menu") |> JS.set_attribute({"aria-expanded", "false"}, to: "#peer-group-picker")}
        phx-key="escape"
      >
        <div role="menu" class="absolute top-8 left-0 z-30 flex max-h-80 min-w-64 flex-col overflow-y-auto rounded-md border border-line-default bg-surface-overlay p-1 shadow-overlay">
          <.link
            :for={{group, count} <- @ranked}
            role="menuitemradio"
            aria-checked={to_string(group == @group)}
            patch={@group_path.(group)}
            class="flex h-8 shrink-0 items-center gap-2 rounded px-2 text-ui/4 text-content-body hover:bg-surface-muted aria-checked:bg-surface-muted aria-checked:text-content-strong"
          >
            <span class="flex-1 font-mono text-xs">{OutliersView.group_label(group)}</span>
            <span class="text-xs text-content-faint">{delimited(group.devices)}</span>
            <span class="flex w-6 justify-end"><.count_badge :if={count > 0} count={count} /></span>
          </.link>
        </div>
      </div>
    </div>
    """
  end

  attr(:picked, :any, required: true)
  attr(:ranked, :list, required: true)
  attr(:total, :integer, required: true)
  attr(:group_path, :any, required: true)

  # "4 of the 6 outliers. 2.4.0 · 4 GB and 2.4.1 · 4 GB have 1 each.", each
  # other group a link that picks it.
  defp group_summary(assigns) do
    {group, count} = assigns.picked
    others = Enum.filter(assigns.ranked, fn {other, other_count} -> other != group and other_count > 0 end)
    assigns = assign(assigns, :segments, summary_segments(count, assigns.total, others))

    ~H"""
    <.summary_segment :for={segment <- @segments} segment={segment} group_path={@group_path} />
    """
  end

  attr(:segment, :any, required: true)
  attr(:group_path, :any, required: true)

  defp summary_segment(%{segment: {:group, group}} = assigns) do
    assigns = assign(assigns, :group, group)

    ~H"""
    <.link patch={@group_path.(@group)} class="font-mono text-primary hover:underline light:text-indigo-600">{OutliersView.group_label(@group)}</.link>
    """
  end

  defp summary_segment(%{segment: {:text, text}} = assigns) do
    assigns = assign(assigns, :text, text)

    ~H"{@text}"
  end

  # The sentence as text and the groups it names, at most three of them.
  defp summary_segments(count, total, others) do
    shown = Enum.take(others, 3)
    more = length(others) - length(shown)
    counts = shown |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    groups =
      shown
      |> Enum.with_index()
      |> Enum.flat_map(fn {{group, n}, index} ->
        [{:text, separator(index, length(shown), more)}, {:group, group}] ++
          if(length(counts) > 1, do: [{:text, " has #{n}"}], else: [])
      end)

    [{:text, lead(count, total)} | groups] ++ ending(shown, counts, more)
  end

  defp lead(_count, 0), do: "No outliers in any group compared."
  defp lead(1, 1), do: "The only outlier."
  defp lead(count, count), do: "All #{count} outliers."
  defp lead(0, total), do: "None of the #{count_noun(total, "outlier", "outliers")}."
  defp lead(count, total), do: "#{count} of the #{total} outliers."

  defp separator(0, _shown, _more), do: " "
  defp separator(index, shown, 0) when index == shown - 1, do: " and "
  defp separator(_index, _shown, _more), do: ", "

  # With every group named the same, the count is said once at the end.
  defp ending([], _counts, _more), do: []
  defp ending([_one], [n], 0), do: [{:text, " has #{n}."}]
  defp ending(_shown, [n], 0), do: [{:text, " have #{n} each."}]
  defp ending(_shown, [n], more), do: [{:text, " have #{n} each, and #{others_have(more)} some."}]
  defp ending(_shown, _counts, 0), do: [{:text, "."}]
  defp ending(_shown, _counts, more), do: [{:text, ", and #{others_have(more)} some."}]

  defp others_have(1), do: "1 other group has"
  defp others_have(more), do: "#{more} other groups have"

  attr(:result, :map, required: true)
  attr(:group, :any, required: true)
  attr(:spread, :map, required: true)
  attr(:loading, :any, required: true)

  # The strips in two columns, the legend under the second.
  defp strips(assigns) do
    strips = OutliersView.strips(assigns.result, assigns.group, assigns.spread)
    {left, right} = Enum.split(strips, ceil(length(strips) / 2))
    assigns = assign(assigns, left: left, right: right)

    ~H"""
    <div id="peer-strips" class={["grid grid-cols-2 gap-x-10 transition-opacity @max-5xl:grid-cols-1", @loading && "opacity-60"]}>
      <div class="flex min-w-0 flex-col gap-1">
        <.strip_row :for={strip <- @left} strip={strip} />
      </div>
      <div class="flex min-w-0 flex-col gap-1">
        <.strip_row :for={strip <- @right} strip={strip} />
        <div class="flex h-7 shrink-0 items-center gap-4 pl-38 text-2xs text-content-muted max-sm:flex-wrap max-sm:pl-0">
          <span class="flex items-center gap-1.5"><span class="size-1.25 rounded-full bg-base-400" aria-hidden="true"></span> A device's median</span>
          <span class="flex items-center gap-1.5"><span class="h-3 w-0.5 bg-content-body" aria-hidden="true"></span> Typical</span>
          <span class="flex items-center gap-1.5"><span class="size-1.75 rounded-full bg-outlier-mark" aria-hidden="true"></span> Outlier, listed below</span>
        </div>
      </div>
    </div>
    """
  end

  attr(:strip, :map, required: true)

  defp strip_row(assigns) do
    ~H"""
    <div id={"peer-strip-#{@strip.key}"} class="flex h-7 shrink-0 items-center gap-3">
      <span class="w-35 shrink-0 truncate text-xs font-medium text-content-strong">
        {OutliersView.label(@strip.key)}<span :if={@strip.typical} class="font-normal text-content-muted"> · {OutliersView.value(@strip.key, @strip.typical)}</span>
      </span>
      <div class="min-w-0 flex-1">
        <OutliersView.strip key={@strip.key} values={@strip.values} outliers={@strip.outliers} typical={@strip.typical} />
      </div>
      <span :if={@strip.outliers == []} class="w-12 shrink-0 text-right text-xs text-content-faint">None</span>
      <span :if={@strip.outliers != []} class="w-12 shrink-0 text-right text-xs font-medium text-outlier-content">{length(@strip.outliers)}</span>
    </div>
    """
  end

  defp strips_skeleton(assigns) do
    ~H"""
    <div class="grid grid-cols-2 gap-x-10 @max-5xl:grid-cols-1" aria-busy="true">
      <div :for={_ <- 1..2} class="flex flex-col gap-1">
        <div :for={_ <- 1..3} class="flex h-7 items-center gap-3">
          <span class="h-2 w-24 animate-pulse rounded-full bg-surface-muted motion-reduce:animate-none"></span>
          <span class="h-3.5 flex-1 animate-pulse rounded-xs bg-surface-muted motion-reduce:animate-none"></span>
        </div>
      </div>
    </div>
    """
  end

  attr(:count, :integer, required: true)

  defp count_badge(assigns) do
    ~H"""
    <span class="inline-flex h-4.5 items-center rounded-full bg-outlier-soft px-1.5 text-2xs font-medium text-outlier-content">{@count}</span>
    """
  end

  defp window("24h"), do: "over the last day"
  defp window("7d"), do: "over the last week"

  @doc "What the Outliers tab's list calls its line column for `period`."
  @spec period_column(String.t()) :: String.t()
  def period_column(period), do: Map.fetch!(@period_columns, period)

  attr(:outlier, :map, required: true, doc: "the device's entry in `Outliers.find/3`, its metrics one per family")
  attr(:device, :any, required: true, doc: "the device, with its latest connection, or nil")
  attr(:anomaly, :boolean, required: true, doc: "whether the device has an anomaly open too")
  attr(:line, :any, required: true, doc: "its furthest metric's hours, `:loading` or `:failed`")
  attr(:period, :string, required: true)
  attr(:now, DateTime, required: true)
  attr(:health_path, :string, required: true)

  @doc """
  An outlier in the Outliers tab's list: what it's unlike its peers on, its
  value beside theirs, for how many of the hours it reported it was far
  off, and a line of its furthest metric over the group's band.
  """
  def outlier_row(assigns) do
    top = hd(assigns.outlier.metrics)
    assigns = assign(assigns, top: top)

    ~H"""
    <div
      id={"outlier-#{@outlier.id}"}
      role="row"
      class={[
        "relative flex h-14 items-center gap-4 border-b border-line-subtle px-6 hover:bg-surface-muted",
        "@max-4xl:mx-4 @max-4xl:mb-2 @max-4xl:h-auto @max-4xl:flex-wrap @max-4xl:gap-x-3 @max-4xl:gap-y-2 @max-4xl:rounded-card @max-4xl:border @max-4xl:border-line-default @max-4xl:bg-surface-raised @max-4xl:p-3"
      ]}
    >
      <div role="cell" class="flex w-49 shrink-0 items-center gap-1.25 @max-4xl:w-auto @max-4xl:min-w-0 @max-4xl:flex-1">
        <DeviceSleep.status_mark
          :if={@device}
          status={DeviceSleep.list_status(@device.latest_connection, @now)}
          connection={@device.latest_connection}
        />
        <.link navigate={@health_path} class="min-w-0 truncate font-mono text-ui/4 text-content-strong hover:underline">{@outlier.identifier}</.link>
      </div>

      <div role="cell" class="flex min-w-0 flex-1 flex-col gap-0.75 @max-4xl:order-1 @max-4xl:basis-full">
        <span class="flex min-w-0 items-center gap-2">
          <span class="truncate text-ui/4 font-medium text-content-strong">{Enum.map_join(@outlier.metrics, ", ", &OutliersView.label(&1.key))}</span>
          <.also_chip :if={@anomaly} signal={:anomaly} />
        </span>
        <span class="truncate text-xs text-content-body">
          <%= for {metric, index} <- Enum.with_index(@outlier.metrics) do %>
            {if index > 0, do: " · "}<span class="text-outlier-content">{OutliersView.label(metric.key)} {OutliersView.value(metric.key, metric.value)}</span>
            vs {OutliersView.value(metric.key, metric.typical)}{if index == 0, do: " typical"}
          <% end %>
        </span>
      </div>

      <div role="cell" class="w-25 shrink-0 text-xs text-content-body @max-4xl:order-2 @max-4xl:w-auto" title={OutliersView.how_long(@top)}>
        {far_off(@top)}
      </div>

      <div role="cell" class="w-30 shrink-0 @max-5xl:hidden">
        <%= case @line do %>
          <% :loading -> %>
            <span class="block h-1.5 w-28 animate-pulse rounded-full bg-line-subtle" aria-label="Loading"></span>
          <% :failed -> %>
            <span class="text-content-faint" title="Couldn’t load this right now">—</span>
          <% hours -> %>
            <.line hours={hours} period={@period} now={@now} />
        <% end %>
      </div>

      <.link navigate={@health_path} class="flex w-4 shrink-0 text-content-faint hover:text-content-strong @max-4xl:hidden" aria-label={"Open #{@outlier.identifier}'s health"}>
        <span class="lucide-chevron-right size-4" aria-hidden="true"></span>
      </.link>
    </div>
    """
  end

  # "24 of 24 h": how many of the hours it reported the furthest metric was out.
  defp far_off(%{share: share, hours: hours}), do: "#{round(share * hours)} of #{hours} h"

  attr(:hours, :list, required: true, doc: "`Outliers.lines/5`'s hours for the metric")
  attr(:period, :string, required: true)
  attr(:now, DateTime, required: true)

  # The metric over the period in fuchsia, over the band most of its group
  # sat in.
  defp line(%{hours: hours} = assigns) do
    reported = Enum.reject(hours, &is_nil(&1.value))

    if reported == [] do
      ~H"""
      <span class="text-xs text-content-faint" title="No readings in the period">—</span>
      """
    else
      span = Outliers.period_hours(assigns.period) * 3600
      from = DateTime.to_unix(assigns.now) - span
      values = Enum.flat_map(hours, &Enum.reject([&1.value, &1.low, &1.high], fn value -> is_nil(value) end))
      {low, high} = Enum.min_max(values)
      range = max(high - low, 1.0e-9)

      x = fn at -> Float.round(min(max((at + 1800 - from) / span, 0.0), 1.0) * 116 + 2, 1) end
      y = fn value -> Float.round(25 - (value - low) / range * 22, 1) end

      last_hour = List.last(reported)

      assigns =
        assign(assigns,
          band:
            "M" <>
              Enum.map_join(hours, " L", &"#{x.(&1.at)} #{y.(&1.high)}") <>
              " L" <> (hours |> Enum.reverse() |> Enum.map_join(" L", &"#{x.(&1.at)} #{y.(&1.low)}")) <> " Z",
          path: line_path(hours, x, y),
          end_x: x.(last_hour.at),
          end_y: y.(last_hour.value)
        )

      ~H"""
      <svg viewBox="0 0 120 28" width="120" height="28" aria-hidden="true" class="block">
        <path d={@band} class="fill-line-subtle" />
        <path d={@path} fill="none" stroke-width="1.5" stroke-linejoin="round" class="stroke-outlier-mark" />
        <circle cx={@end_x} cy={@end_y} r="2" class="fill-outlier-mark" />
      </svg>
      """
    end
  end

  # One stroke per run of hours it reported, so a gap stays a gap.
  defp line_path(hours, x, y) do
    hours
    |> Enum.chunk_by(&is_nil(&1.value))
    |> Enum.reject(&is_nil(hd(&1).value))
    |> Enum.map_join(" ", fn run -> "M" <> Enum.map_join(run, " L", &"#{x.(&1.at)} #{y.(&1.value)}") end)
  end

  ## The Insights page's card

  attr(:signals, :any, required: true, doc: "`HealthSignals.leading/4`, or nil while it's worked out")
  attr(:anomalies?, :boolean, required: true, doc: "whether the product's anomalies are visible to the member")
  attr(:outliers_failed, :boolean, default: false, doc: "whether the outliers couldn't be found")
  attr(:path, :string, required: true, doc: "the Health signals page")
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:health_path, :any, required: true, doc: "a function from a device to its Health tab")

  @doc """
  The devices to look at first: those with both signals, then the anomaly
  open longest, then the outliers, each with a chip for each signal and what
  it read.

  With none to list after outliers couldn't be found, it says the devices
  couldn't be compared rather than that none stands out.
  """
  def signals_card(assigns) do
    ~H"""
    <section id="health-signals" class="flex flex-col rounded-card border border-line-default bg-surface-raised">
      <div class="flex items-end justify-between gap-4 border-b border-line-subtle px-5 pt-4 pb-3.5 max-sm:px-4">
        <div class="flex min-w-0 flex-col gap-1">
          <h2 class="text-card-title text-content-strong">Device health signals</h2>
          <p class="text-xs text-content-body">Devices with both signals, then the anomaly open longest, then the outliers.</p>
        </div>
        <.link
          :if={@signals && @signals.total > 0}
          id="health-signals-all"
          navigate={@path}
          class="shrink-0 text-xs font-medium text-primary hover:underline light:text-indigo-600"
        >
          All {count_noun(@signals.total, "device", "devices")} →
        </.link>
      </div>

      <div :if={!@signals} aria-busy="true">
        <div :for={_ <- 1..3} class="flex min-h-16 items-center gap-4 border-b border-line-subtle px-5 last:border-b-0">
          <span class="h-2 w-32 animate-pulse rounded-full bg-surface-muted motion-reduce:animate-none"></span>
          <span class="h-2 flex-1 animate-pulse rounded-full bg-surface-muted motion-reduce:animate-none"></span>
        </div>
      </div>

      <p :if={@signals && @signals.entries == []} id="health-signals-none" class="px-5 py-6 text-xs text-content-muted max-sm:px-4">
        {none_text(@anomalies?, @outliers_failed)}
      </p>

      <.signal_row
        :for={entry <- (@signals && @signals.entries) || []}
        entry={entry}
        now={@now}
        time_zone={@time_zone}
        health_path={@health_path.(entry.device)}
      />
    </section>
    """
  end

  attr(:entry, :map, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:health_path, :string, required: true)

  defp signal_row(assigns) do
    assigns = assign(assigns, anomaly: List.first(assigns.entry.anomalies), outlier: assigns.entry.outlier)

    ~H"""
    <div
      id={"health-signal-#{@entry.device.id}"}
      class="flex min-h-16 items-center gap-4 border-b border-line-subtle px-5 py-3 last:border-b-0 max-sm:flex-wrap max-sm:gap-x-3 max-sm:gap-y-2 max-sm:px-4"
    >
      <div class="flex w-49 shrink-0 items-center gap-1.25 max-sm:w-auto max-sm:min-w-0 max-sm:flex-1">
        <DeviceSleep.status_mark status={DeviceSleep.list_status(@entry.device.latest_connection, @now)} connection={@entry.device.latest_connection} />
        <.link navigate={@health_path} class="min-w-0 truncate font-mono text-ui/4 text-content-strong hover:underline">{@entry.device.identifier}</.link>
      </div>

      <div class="flex min-w-0 flex-1 flex-col gap-1.5 max-sm:order-1 max-sm:basis-full">
        <div class="flex flex-wrap items-center gap-1.5">
          <span :if={@anomaly} class="inline-flex h-5 items-center gap-1.25 rounded-sm bg-anomaly-soft px-1.75 text-xs font-medium text-anomaly-content">
            <span class="size-1.5 rounded-full bg-anomaly" aria-hidden="true"></span> {anomaly_chip(@entry.anomalies)}
          </span>
          <span :if={@outlier} class="inline-flex h-5 items-center gap-1.25 rounded-sm bg-outlier-soft px-1.75 text-xs font-medium text-outlier-content">
            <span class="size-1.5 rounded-full bg-outlier" aria-hidden="true"></span> Outlier · {@outlier.metrics |> OutliersView.per_family() |> Enum.map_join(", ", &OutliersView.label(&1.key))}
          </span>
        </div>
        <p class="truncate text-xs text-content-body">{detail(@anomaly, @outlier)}</p>
      </div>

      <div class="flex w-28 shrink-0 flex-col gap-0.75 text-xs max-sm:order-2 max-sm:w-auto max-sm:flex-row max-sm:gap-1">
        <%= if @anomaly do %>
          <span class="text-content-body">{started(@anomaly.started_at, @time_zone)}</span>
          <span class="text-content-muted">{Anomalies.format_duration(DateTime.diff(@now, @anomaly.started_at))}</span>
        <% else %>
          <span class="text-content-body">{far_off(hd(OutliersView.per_family(@outlier.metrics)))}</span>
          <span class="text-content-muted">unlike its peers</span>
        <% end %>
      </div>

      <div class="w-14 shrink-0 truncate font-mono text-xs text-content-body max-sm:order-2 max-sm:w-auto">{@entry.firmware || "—"}</div>

      <.link navigate={@health_path} class="flex w-4 shrink-0 text-content-faint hover:text-content-strong max-sm:hidden" aria-label={"Open #{@entry.device.identifier}'s health"}>
        <span class="lucide-chevron-right size-4" aria-hidden="true"></span>
      </.link>
    </div>
    """
  end

  # The card with nothing to list. Outliers that couldn't be found say so,
  # since nothing standing out would be a guess.
  defp none_text(_anomalies?, false), do: "No device has an anomaly open or stands out from its peers."

  defp none_text(true, true),
    do:
      "No device has an anomaly open, and the devices couldn't be compared with their peers just now. Open the page again to try once more."

  defp none_text(false, true),
    do: "The devices couldn't be compared with their peers just now. Open the page again to try once more."

  # "Anomaly · Memory · confirmed", or with more than one open, "Anomaly ·
  # Memory, Disk · confirmed", confirmed while any of them is.
  defp anomaly_chip(anomalies) do
    names = anomalies |> Enum.map(&Anomalies.metric_name(&1.key)) |> Enum.uniq() |> Enum.join(", ")
    stage = if Enum.any?(anomalies, &(&1.stage == :confirmed)), do: "confirmed", else: "suspected"
    "Anomaly · #{names} · #{stage}"
  end

  # What it read: its anomaly's metric now beside its usual range, and its
  # furthest outlying metric beside its peers'.
  defp detail(%Anomaly{} = anomaly, nil), do: anomaly_text(anomaly)
  defp detail(nil, outlier), do: outlier_text(outlier, true)

  defp detail(%Anomaly{} = anomaly, outlier) do
    top = hd(OutliersView.per_family(outlier.metrics))
    named? = Outliers.family(top.key) != Outliers.family(anomaly.key)
    "#{anomaly_text(anomaly)}, and #{outlier_text(outlier, named?)}"
  end

  # "Memory 1,288 MB now, usually 1,150–1,210 MB", or for a share of
  # something used, "Disk 26% used, usually 9–11%".
  defp anomaly_text(%Anomaly{key: key, latest: latest, usual_low: low, usual_high: high}) do
    now = if key in ["disk_used_percentage", "mem_used_percent"], do: "used", else: "now"

    "#{Anomalies.metric_name(key)} #{Anomalies.format_value(key, latest)} #{now}, usually #{Anomalies.format_range(key, low, high)}"
  end

  # "Memory 82% where others on 2.4.0 · 2 GB read 31%", without the name
  # after an anomaly of the same family.
  defp outlier_text(outlier, named?) do
    top = hd(OutliersView.per_family(outlier.metrics))
    name = if named?, do: "#{OutliersView.label(top.key)} ", else: ""

    "#{name}#{OutliersView.value(top.key, top.value)} where others on #{OutliersView.group_label(outlier)} read #{OutliersView.value(top.key, top.typical)}"
  end

  # Today's start is a time; any other day's, its date and time.
  defp started(at, time_zone) do
    if day_label(at, time_zone) == "Today",
      do: to_local_string(at, time_zone, :time, false),
      else: to_local_string(at, time_zone, :short_datetime, false)
  end
end
