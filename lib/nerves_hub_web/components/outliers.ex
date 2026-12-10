defmodule NervesHubWeb.Components.Outliers do
  @moduledoc """
  How a device that's unlike its peers (`NervesHub.Insights.Outliers`) is
  shown, wherever it is: a row of the devices list's Outliers tab and the
  peek it opens, a strip of a group's devices on the Insights page, and the
  comparison on a device's Health tab.

  Everything here is fuchsia (`outlier` in `app.css`): an outlier isn't
  unhealthy, so it stays out of the status colours.
  """
  use NervesHubWeb, :component

  import Number.Delimit, only: [number_to_delimited: 2]

  alias NervesHub.Insights.Outliers
  alias NervesHubWeb.Components.DeviceHealth.MetricLabels
  alias NervesHubWeb.Components.DeviceSleep
  alias NervesHubWeb.Components.FleetComposition
  alias Phoenix.LiveView.AsyncResult
  alias Phoenix.LiveView.JS

  @labels %{
    "mem_used_percent" => "Memory",
    "mem_used_mb" => "Memory used",
    "cpu_temp" => "Temperature",
    "cpu_usage_percent" => "CPU",
    "load_1min" => "Load, 1 min",
    "load_5min" => "Load, 5 min",
    "load_15min" => "Load, 15 min",
    "disk_used_percentage" => "Disk"
  }

  @units %{
    "mem_used_percent" => "%",
    "cpu_usage_percent" => "%",
    "disk_used_percentage" => "%",
    "cpu_temp" => "°C",
    "mem_used_mb" => "MB"
  }

  @family_labels %{
    "memory" => "Memory",
    "temperature" => "Temperature",
    "cpu" => "CPU",
    "load" => "Load",
    "disk" => "Disk",
    "other" => "Other"
  }

  # What a comparison shows when the device isn't out on them, in this order.
  @everyday_keys ~w(mem_used_percent cpu_temp cpu_usage_percent load_1min)

  # More dots than this on one strip are a smear, and a heavy page: a group
  # bigger than this is drawn from a sample. Outliers are always drawn.
  @strip_dots 300

  # The Insights section's strips, in this order, for a group that reports them.
  @strip_keys ~w(mem_used_percent cpu_temp cpu_usage_percent load_1min disk_used_percentage)

  # How many of the Insights section's groups are tabs before the rest go in
  # a menu.
  @shown_groups 5

  @doc ~s(What a metric is called here: "Memory", "Load, 1 min", or for one a device names itself, its label in `custom_labels`, else a title made from its key.)
  @spec label(String.t(), map() | nil) :: String.t()
  def label(key, custom_labels \\ %{}), do: Map.get(@labels, key) || MetricLabels.label(key, custom_labels)

  @doc ~s(A metric's unit: "%", "°C", "MB", or nil.)
  @spec unit(String.t()) :: String.t() | nil
  def unit(key), do: Map.get(@units, key)

  @doc "What the Outliers tab calls one of `Outliers.families/0`."
  @spec family_label(String.t()) :: String.t()
  def family_label(family), do: Map.fetch!(@family_labels, family)

  @doc """
  A reading without its unit: loads to two places, megabytes delimited,
  anything else whole from 10 up and to one place under it.
  """
  @spec number(String.t(), number()) :: String.t()
  def number(key, value) do
    cond do
      String.starts_with?(key, "load_") -> :erlang.float_to_binary(value / 1, decimals: 2)
      unit(key) == "MB" -> number_to_delimited(round(value), precision: 0)
      abs(value) >= 10 -> Integer.to_string(round(value))
      true -> value |> Float.round(1) |> trim()
    end
  end

  defp trim(value) when value == trunc(value), do: Integer.to_string(trunc(value))
  defp trim(value), do: Float.to_string(value)

  @doc ~s(A reading with its unit: "82%", "73 °C", "3.66".)
  @spec value(String.t(), number()) :: String.t()
  def value(key, value) do
    case unit(key) do
      nil -> number(key, value)
      "%" -> "#{number(key, value)}%"
      unit -> "#{number(key, value)} #{unit}"
    end
  end

  @doc """
  How far a metric is from its group's, short: "about twice" or "about
  half" when that's so, otherwise the difference, "51 points above".
  """
  @spec how_far(Outliers.metric()) :: String.t()
  def how_far(%{key: key, value: value, typical: typical}) do
    case ratio(value, typical) do
      nil -> "#{difference(key, abs(value - typical))} #{if value >= typical, do: "above", else: "below"}"
      ratio -> ratio
    end
  end

  @doc """
  How far a metric is from `whose`, as a phrase: "about twice the
  others'", "51 points above its peers".
  """
  @spec how_far(Outliers.metric(), String.t()) :: String.t()
  def how_far(%{value: value, typical: typical} = metric, whose) do
    if ratio(value, typical), do: "#{how_far(metric)} #{whose}'", else: "#{how_far(metric)} #{whose}"
  end

  # A multiple only when it's near a whole one: 2.1 times is "about twice",
  # 2.6 times is better said as the difference. Not for values so near 0
  # that dividing by them would overflow.
  defp ratio(value, typical) when typical > 1.0e-9 and value > 1.0e-9 do
    case value / typical do
      ratio when ratio >= 1.75 and abs(ratio - round(ratio)) <= 0.25 -> "about #{times(round(ratio))}"
      ratio when ratio <= 0.6 and abs(1 / ratio - round(1 / ratio)) <= 0.25 -> "about #{fraction(round(1 / ratio))}"
      _ratio -> nil
    end
  end

  defp ratio(_value, _typical), do: nil

  defp times(2), do: "twice"
  defp times(3), do: "three times"
  defp times(n), do: "#{n} times"

  defp fraction(2), do: "half"
  defp fraction(3), do: "a third"
  defp fraction(4), do: "a quarter"
  defp fraction(n), do: "1/#{n}"

  defp difference(key, delta) do
    case unit(key) do
      "%" -> "#{number(key, delta)} points"
      nil -> number(key, delta)
      unit -> "#{number(key, delta)} #{unit}"
    end
  end

  @doc """
  How much of the last day a metric was out: "all day", "in every hour
  it reported" for a device that reported in only some, or "in 18 of the
  24 hours it reported".
  """
  @spec how_long(Outliers.metric()) :: String.t()
  def how_long(%{share: share, hours: hours}) when share >= 0.95 and hours >= 20, do: "all day"
  def how_long(%{share: share}) when share >= 0.95, do: "in every hour it reported"
  def how_long(%{share: share, hours: hours}), do: "in #{round(share * hours)} of the #{hours} hours it reported"

  @doc "What sums up a device's furthest metric: \"Memory has run 51 points above the others all day\"."
  @spec headline(Outliers.metric()) :: String.t()
  def headline(%{key: key} = metric), do: "#{label(key)} has run #{how_far(metric, "the others")} #{how_long(metric)}"

  @doc "A group as people know it: \"2.4.0 · 2 GB\"."
  @spec group_label(%{
          :firmware => Outliers.firmware(),
          :firmware_uuid => String.t(),
          :ram_mb => non_neg_integer(),
          optional(atom()) => any()
        }) :: String.t()
  def group_label(%{firmware: firmware, firmware_uuid: uuid, ram_mb: ram_mb}),
    do: "#{firmware_label(firmware, uuid)} · #{memory(ram_mb)}"

  defp firmware_label(%{version: version}, _uuid), do: version
  defp firmware_label(_firmware, uuid), do: String.slice(uuid, 0, 8)

  @doc ~s(A memory size to the nearest gigabyte, as boards are sold: "2 GB", "512 MB" under one, or "memory unknown" for 0.)
  @spec memory(non_neg_integer()) :: String.t()
  def memory(0), do: "memory unknown"
  def memory(mb) when mb < 1000, do: "#{mb} MB"
  def memory(mb), do: "#{round(mb / 1024)} GB"

  @doc "A device identifier short enough to label a dot: its last eight characters."
  @spec short_identifier(String.t()) :: String.t()
  def short_identifier(identifier) when byte_size(identifier) > 9, do: "…" <> String.slice(identifier, -8, 8)
  def short_identifier(identifier), do: identifier

  @doc """
  A device's outlying metrics, one for each family: memory in percent and in
  megabytes, or the three load averages, say the same thing.

  Each family keeps its preferred metric (percent before megabytes, the
  shortest load average first, otherwise the furthest out), and the families
  come in the order they first appear in `metrics`.
  """
  @spec per_family([map()]) :: [map()]
  def per_family(metrics) do
    metrics
    |> Enum.group_by(&Outliers.family(&1.key))
    |> Enum.sort_by(fn {_family, [first | _]} -> Enum.find_index(metrics, &(&1 == first)) end)
    |> Enum.map(fn {_family, members} -> Enum.min_by(members, &preference(&1.key)) end)
  end

  @preferred ~w(mem_used_percent load_1min load_5min load_15min mem_used_mb)
  defp preference(key), do: Enum.find_index(@preferred, &(&1 == key)) || length(@preferred)

  attr(:metrics, :list, required: true, doc: "the device's outlying metrics, furthest out first")
  attr(:class, :any, default: nil)

  @doc "\"Memory 82% vs 31% typical · Temperature 73 °C vs 48 °C\": a row's second line, one metric a family."
  def metric_line(assigns) do
    assigns = assign(assigns, :metrics, per_family(assigns.metrics))

    ~H"""
    <span class={["truncate text-xs/4 text-content-muted", @class]}>
      <%= for {metric, index} <- Enum.with_index(@metrics) do %>
        <span :if={index > 0} aria-hidden="true"> · </span><span class="text-outlier-content">{label(metric.key)} {value(metric.key, metric.value)}</span>
        vs {value(metric.key, metric.typical)}<span :if={index == 0}> typical</span>
      <% end %>
    </span>
    """
  end

  attr(:device, :map, required: true, doc: "the listed `NervesHub.Devices.Device`")
  attr(:outlier, :map, required: true, doc: "its entry in `Outliers.find/3`")
  attr(:status, :string, default: nil)
  attr(:peeked, :boolean, default: false)
  attr(:path, :string, required: true, doc: "the device's page")

  @doc """
  A row of the Outliers tab: the device, what it's out on, and the group it
  was compared in. Clicking it opens the peek; the identifier links to the
  device.
  """
  def row(assigns) do
    ~H"""
    <li
      id={"device-row-#{@device.id}"}
      phx-click={JS.push("peek", value: %{id: @device.id})}
      data-peeked={@peeked}
      class={[
        "flex h-15 cursor-pointer scroll-mt-2 items-center gap-3 border-b border-line-subtle pr-5 last:border-b-0",
        "max-sm:h-auto max-sm:items-start max-sm:gap-2 max-sm:rounded-card max-sm:border max-sm:border-line-default max-sm:bg-surface-raised max-sm:p-3 max-sm:last:border-b",
        if(@peeked, do: "border-l-2 border-l-primary bg-primary/6 pl-3.5", else: "pl-4 hover:bg-primary/4")
      ]}
    >
      <DeviceSleep.status_mark status={@status} connection={@device.latest_connection} class="max-sm:mt-1.75" />
      <div class="flex min-w-0 grow flex-col gap-0.75 max-sm:gap-1.5">
        <.link
          navigate={@path}
          phx-click={%JS{}}
          class={[
            "w-fit max-w-full truncate font-mono text-ui/4 text-content-strong hover:text-primary hover:underline hover:decoration-primary/40",
            "max-sm:text-sm/4.5 max-sm:font-medium max-sm:underline max-sm:decoration-line-strong max-sm:underline-offset-3",
            @peeked && "font-semibold"
          ]}
        >
          {@device.identifier}
        </.link>
        <.metric_line metrics={@outlier.metrics} class="max-sm:text-ui/4 max-sm:whitespace-normal" />
        <p class="truncate font-mono text-xs/4 text-content-muted sm:hidden">{group_label(@outlier)}</p>
      </div>
      <span class="w-24 shrink-0 truncate text-right text-xs/4 text-content-faint max-sm:hidden">{group_label(@outlier)}</span>
    </li>
    """
  end

  attr(:groups, :list, required: true, doc: "`Outliers.find/3`'s groups")
  attr(:class, :any, default: nil)

  @doc "Under the Outliers tab's list: how devices were compared, and which groups weren't."
  def method(assigns) do
    assigns = assign(assigns, :skipped, Enum.reject(assigns.groups, & &1.compared?))

    ~H"""
    <div id="outliers-method" class={["flex flex-col gap-1 pt-5 pb-2 text-xs/4", @class]}>
      <p class="text-content-muted">
        Compared with others on the same firmware and memory size, hour by hour, over the last day. A device counts when it's far from them in at least half its hours.
      </p>
      <.not_compared groups={@skipped} />
    </div>
    """
  end

  attr(:groups, :list, required: true, doc: "groups too small to compare")

  @doc "\"Not compared: 2.3.1 · 4 GB has 7 devices, under the 10 a group needs.\""
  def not_compared(%{groups: []} = assigns), do: ~H""

  def not_compared(%{groups: [_one]} = assigns) do
    ~H"""
    <p class="text-content-faint">
      Not compared: <span class="font-mono text-content-muted">{group_label(hd(@groups))}</span>
      has {hd(@groups).devices} {if hd(@groups).devices == 1, do: "device", else: "devices"}, under the {Outliers.min_group()} a group needs.
    </p>
    """
  end

  def not_compared(assigns) do
    ~H"""
    <p class="text-content-faint">Not compared: {skipped_groups(@groups)}. A group needs {Outliers.min_group()}.</p>
    """
  end

  # "2.3.1 · 4 GB (7 devices), 2.2.0 · 2 GB (3 devices) and 2 more"
  defp skipped_groups(groups) do
    shown =
      groups
      |> Enum.take(3)
      |> Enum.map_join(", ", &"#{group_label(&1)} (#{&1.devices} #{if &1.devices == 1, do: "device", else: "devices"})")

    if length(groups) > 3, do: "#{shown} and #{length(groups) - 3} more", else: shown
  end

  attr(:outlier, :map, required: true, doc: "the device's entry in `Outliers.find/3`, with its `:group`")
  attr(:comparison, :any, required: true, doc: "an `AsyncResult` of `Outliers.compare/3`")

  @doc """
  The peek's section for a device on the Outliers tab: who it was compared
  with, its furthest metric over the day against the band most of its group
  sat in, and its everyday metrics beside the group's.
  """
  def peek_section(assigns) do
    top = hd(per_family(assigns.outlier.metrics))

    assigns =
      assigns
      |> assign(:top, top)
      |> assign(:others, assigns.outlier.group.devices - 1)

    ~H"""
    <section id="peek-why" class="flex flex-col gap-4 border-b border-line-default px-6 py-5 max-sm:px-4">
      <div class="flex flex-col gap-1">
        <p class="text-label font-medium tracking-[0.06em] text-outlier-content uppercase">
          Unlike its peers · {number_to_delimited(@others, precision: 0)} {if @others == 1, do: "other", else: "others"} on {group_label(@outlier)}
        </p>
        <p class="text-base/6 font-semibold text-content-strong">{headline(@top)}</p>
      </div>
      <div :if={@comparison.loading} class="h-31 animate-pulse rounded-card bg-surface-muted" aria-hidden="true"></div>
      <.band
        :if={@comparison.ok? && @comparison.result && @comparison.result.series[@top.key]}
        id="peek-band"
        key={@top.key}
        hours={@comparison.result.series[@top.key]}
        devices={@comparison.result.group.devices}
        since={DateTime.to_unix(DateTime.add(DateTime.utc_now(), -24, :hour))}
        until={DateTime.to_unix(DateTime.utc_now())}
        start_label="24 h ago"
      />
      <dl :if={@comparison.ok? && @comparison.result} id="peek-peer-metrics" class="grid grid-cols-4 gap-3 max-sm:grid-cols-2">
        <div :for={{key, metric} <- peek_metrics(@outlier, @comparison.result)} class="flex min-w-0 flex-col gap-0.5">
          <dt class="truncate text-xs/4 text-content-faint">{label(key)}</dt>
          <dd class={["text-xl/6.5", if(metric.outlier, do: "text-outlier-content", else: "text-content-strong")]}>
            {number(key, metric.value)}<span :if={unit(key)} class={["text-ui", !metric.outlier && "text-content-muted"]}>{"\u00a0" <> unit(key)}</span>
          </dd>
          <dd :if={metric.typical} class="text-xs/4 text-content-faint">typical {value(key, metric.typical)}</dd>
        </div>
      </dl>
    </section>
    """
  end

  # The device's outlying metrics first, then the everyday ones, four in all.
  defp peek_metrics(outlier, comparison) do
    keys = Enum.uniq(Enum.map(per_family(outlier.metrics), & &1.key) ++ @everyday_keys)

    keys
    |> Enum.flat_map(fn key ->
      case comparison.metrics[key] do
        nil -> []
        metric -> [{key, metric}]
      end
    end)
    |> Enum.take(4)
  end

  attr(:id, :string, required: true)
  attr(:key, :string, required: true)
  attr(:hours, :list, required: true, doc: "`Outliers.band/5`'s hours for the metric")
  attr(:devices, :integer, required: true, doc: "how many devices the group has")
  attr(:since, :integer, required: true, doc: "the window's start, in unix seconds")
  attr(:until, :integer, required: true, doc: "the window's end, in unix seconds")
  attr(:start_label, :string, required: true)

  @doc """
  One metric over a window: the device's line, its group's typical value
  dashed, and the band between the group's 10th and 90th percentiles, each
  hour at its middle. The plot stretches to its width; the labels and the
  last reading's dot are laid over it, so they keep their size.
  """
  def band(assigns) do
    {low, high} = domain(assigns.key, assigns.hours)
    span = max(assigns.until - assigns.since, 1)
    x = fn at -> Float.round((at + 1800 - assigns.since) / span * 504, 1) end
    y = fn value -> Float.round(88 - (value - low) / (high - low) * 88, 1) end

    device = Enum.reject(assigns.hours, &is_nil(&1.value))
    last = List.last(device)
    last_typical = List.last(assigns.hours)

    {device_label_y, typical_label_y} =
      apart(last && y.(last.value), last_typical && y.(last_typical.typical))

    assigns =
      assign(assigns,
        band_path: band_path(assigns.hours, x, y),
        typical_path: line_path(assigns.hours, x, y, & &1.typical),
        device_path: line_path(assigns.hours, x, y, & &1.value),
        grid_lines: Enum.map(1..5, &(&1 * 84)),
        last: last && %{x: x.(last.at), y: y.(last.value), value: last.value},
        last_typical: last_typical && last_typical.typical,
        device_label_y: device_label_y,
        typical_label_y: typical_label_y
      )

    ~H"""
    <figure id={@id} class="flex flex-col gap-1.5">
      <div class="flex">
        <div class="relative h-22 grow">
          <svg viewBox="0 0 504 88" preserveAspectRatio="none" class="absolute inset-0 size-full overflow-visible" aria-hidden="true">
            <line :for={at <- @grid_lines} x1={at} y1="0" x2={at} y2="88" class="stroke-surface-muted" vector-effect="non-scaling-stroke" />
            <line x1="0" y1="87.5" x2="504" y2="87.5" class="stroke-line-default" vector-effect="non-scaling-stroke" />
            <path d={@band_path} class="fill-line-default" />
            <path d={@typical_path} fill="none" class="stroke-base-500" stroke-width="1.25" stroke-dasharray="4 3" vector-effect="non-scaling-stroke" />
            <path d={@device_path} fill="none" class="stroke-outlier-mark" stroke-width="1.75" stroke-linejoin="round" vector-effect="non-scaling-stroke" />
          </svg>
          <span
            :if={@last}
            class="absolute size-1.5 -translate-1/2 rounded-full bg-outlier-mark"
            style={"left: #{@last.x / 504 * 100}%; top: #{@last.y / 88 * 100}%"}
          ></span>
        </div>
        <div class="relative w-12 shrink-0 text-right text-2xs">
          <span :if={@last} class="absolute right-0 -translate-y-1/2 text-outlier-content" style={"top: #{@device_label_y / 88 * 100}%"}>
            {value(@key, @last.value)}
          </span>
          <span :if={@last_typical} class="absolute right-0 -translate-y-1/2 text-content-muted" style={"top: #{@typical_label_y / 88 * 100}%"}>
            {value(@key, @last_typical)}
          </span>
        </div>
      </div>
      <figcaption class="flex items-center justify-between gap-3 pr-12 text-2xs text-content-faint">
        <span class="font-mono">{@start_label}</span>
        <span class="flex items-center gap-3.5 text-content-body max-sm:hidden">
          <span class="flex items-center gap-1.5"><span class="h-0.5 w-3.5 rounded-xs bg-outlier-mark" aria-hidden="true"></span>This device</span>
          <span class="flex items-center gap-1.5"><span class="w-3.5 border-t-[1.5px] border-dashed border-base-500" aria-hidden="true"></span>Typical</span>
          <span class="flex items-center gap-1.5"><span class="h-2 w-3.5 rounded-xs bg-line-default" aria-hidden="true"></span>Most of the {number_to_delimited(@devices, precision: 0)}</span>
        </span>
        <span class="font-mono">now</span>
      </figcaption>
    </figure>
    """
  end

  # The scale the band draws on: 0 to 100 for a percentage, and otherwise
  # from what it shows, with room above.
  defp domain(key, hours) do
    if unit(key) == "%" do
      {0.0, 100.0}
    else
      values = Enum.flat_map(hours, &[&1.low, &1.high, &1.value]) |> Enum.reject(&is_nil/1)
      bounds(values)
    end
  end

  defp bounds([]), do: {0.0, 1.0}

  defp bounds(values) do
    {min, max} = Enum.min_max(values)
    low = if min >= 0 and min <= (max - min) * 2, do: 0.0, else: min - (max - min) * 0.15
    high = max + (max - low) * 0.15

    if high == low, do: {low - 1, high + 1}, else: {low / 1, high / 1}
  end

  # The device's label and the typical one, at least 12 of 88 apart.
  defp apart(nil, typical), do: {nil, typical}
  defp apart(device, nil), do: {device, nil}

  defp apart(device, typical) when abs(device - typical) >= 12, do: {device, typical}

  defp apart(device, typical) do
    middle = (device + typical) / 2
    {first, second} = {max(middle - 6, 6), min(middle + 6, 82)}
    if device <= typical, do: {first, second}, else: {second, first}
  end

  defp band_path([], _x, _y), do: ""

  defp band_path(hours, x, y) do
    top = Enum.map(hours, &"#{x.(&1.at)} #{y.(&1.high)}")
    bottom = hours |> Enum.reverse() |> Enum.map(&"#{x.(&1.at)} #{y.(&1.low)}")
    "M" <> Enum.join(top ++ bottom, " L") <> " Z"
  end

  # A line through each hour that has a value, broken where one doesn't.
  defp line_path(hours, x, y, value) do
    hours
    |> Enum.chunk_by(&is_nil(value.(&1)))
    |> Enum.reject(&is_nil(value.(hd(&1))))
    |> Enum.map_join(" ", fn run ->
      "M" <> Enum.map_join(run, " L", &"#{x.(&1.at)} #{y.(value.(&1))}")
    end)
  end

  attr(:key, :string, required: true)
  attr(:values, :list, required: true, doc: "`Outliers.spread/5`'s `{device_id, value}` for the metric")
  attr(:outliers, :list, required: true, doc: "the group's devices out on this metric, as `{device_id, identifier}`")
  attr(:typical, :float, required: true, doc: "the group's median of `values`, which the row's label shows too")

  @doc """
  One metric across a group's devices: a dot for each at its median over
  the window, a tick at the group's typical value, and the outliers in
  fuchsia, named.

  A group of more than 300 devices is drawn from a sample, though outliers
  are always drawn. Each dot sits at a height inside the track hashed from
  its device ID, so a crowd reads as a crowd and stays put between renders.
  Drawn in percentages of the width, so it fills whatever room it gets.
  """
  def strip(assigns) do
    {low, high} = strip_domain(assigns.key, Enum.map(assigns.values, &elem(&1, 1)))
    x = fn value -> Float.round(min(max((value - low) / (high - low), 0.0), 1.0) * 100, 2) end
    outliers = Map.new(assigns.outliers)
    {marked, crowd} = Enum.split_with(assigns.values, fn {id, _value} -> Map.has_key?(outliers, id) end)

    assigns =
      assign(assigns,
        dots: Enum.map(sample(crowd), fn {id, value} -> %{x: x.(value), y: 24 + rem(:erlang.phash2(id), 16)} end),
        marked:
          marked
          |> Enum.map(fn {id, value} -> %{x: x.(value), identifier: outliers[id]} end)
          |> Enum.sort_by(& &1.x)
          |> label_room(),
        x: x,
        low: low,
        high: high
      )

    ~H"""
    <svg width="100%" height="62" class="block overflow-visible" role="img" aria-label={"#{label(@key)} across the group's devices"}>
      <line x1="0" y1="31.5" x2="100%" y2="31.5" class="stroke-surface-muted" stroke-width="20" />
      <circle :for={dot <- @dots} cx={"#{dot.x}%"} cy={dot.y} r="2.5" class="fill-base-500/40" />
      <line :if={@typical} x1={"#{@x.(@typical)}%"} y1="18" x2={"#{@x.(@typical)}%"} y2="45" class="stroke-content-body" stroke-width="1.5" />
      <g :for={mark <- @marked}>
        <circle cx={"#{mark.x}%"} cy="31.5" r="4.5" class="fill-outlier-mark stroke-surface-raised" stroke-width="1.5">
          <title>{mark.identifier}</title>
        </circle>
        <text :if={mark.label?} x={"#{mark.x}%"} y="9" text-anchor={anchor(mark.x)} class="fill-outlier-content font-mono text-[10px]">
          {short_identifier(mark.identifier)}
        </text>
      </g>
      <text x="0" y="58" class="fill-content-faint text-[10px]">{value(@key, @low)}</text>
      <text x="100%" y="58" text-anchor="end" class="fill-content-faint text-[10px]">{value(@key, @high)}</text>
    </svg>
    """
  end

  defp strip_domain(key, values) do
    if unit(key) == "%" do
      {0.0, 100.0}
    else
      nice(values)
    end
  end

  # Round ends either side of the values, starting at 0 for anything that
  # can't go below it.
  defp nice([]), do: {0.0, 1.0}

  defp nice(values) do
    {min, max} = Enum.min_max(values)
    step = step(max - min)
    low = if min >= 0 and min < max - min, do: 0.0, else: Float.floor(min / step) * step
    high = Float.ceil(max / step) * step
    if high == low, do: {low, low + step}, else: {low, high}
  end

  # A range too small to take a power of 10 of without it underflowing to 0
  # is drawn as none.
  defp step(range) when range <= 1.0e-9, do: 1.0

  defp step(range) do
    magnitude = :math.pow(10, Float.floor(:math.log10(range)))
    if range / magnitude > 5, do: magnitude, else: magnitude / 2
  end

  defp sample(values) when length(values) <= @strip_dots, do: values
  defp sample(values), do: values |> Enum.sort_by(&:erlang.phash2(elem(&1, 0))) |> Enum.take(@strip_dots)

  # A label near either end lines up with it rather than running past it.
  defp anchor(x) when x < 8, do: "start"
  defp anchor(x) when x > 92, do: "end"
  defp anchor(_x), do: "middle"

  # Names an outlier only where its label won't run into the one before.
  defp label_room(marks) do
    {marks, _last} =
      Enum.map_reduce(marks, nil, fn mark, last ->
        if is_nil(last) or mark.x - last >= 14 do
          {Map.put(mark, :label?, true), mark.x}
        else
          {Map.put(mark, :label?, false), last}
        end
      end)

    marks
  end

  attr(:found, AsyncResult, required: true, doc: "an `AsyncResult` of `Outliers.find/3`")
  attr(:period, :string, required: true, doc: "one of `Outliers.periods/0`")
  attr(:group, :any, required: true, doc: "the group picked, as `{firmware_uuid, ram_mb}`, or nil")
  attr(:spread, AsyncResult, required: true, doc: "an `AsyncResult` of `Outliers.spread/5` for the group picked")
  attr(:devices_path, :string, required: true)

  @doc """
  The Insights page's section: the groups compared as tabs, each with how
  many of its devices are outliers, and a strip for each metric of the group
  picked. Sends `set-outliers-period` (with `value`) and `pick-outlier-group`
  (with `firmware` and `ram`).
  """
  def insights_section(assigns) do
    assigns = assign(assigns, :result, assigns.found.result)

    ~H"""
    <section id="outliers" class="flex flex-col gap-3.5">
      <div class="flex flex-col gap-2.5 sm:flex-row sm:items-end sm:justify-between sm:gap-6 sm:pb-1">
        <div class="flex min-w-0 flex-col gap-1">
          <h2 class="text-card-title text-content-strong">Devices unlike the others on their firmware</h2>
          <p :if={@result} id="outliers-summary" class="text-xs text-content-muted">
            {summary(@result)} · a group is a firmware and a memory size
          </p>
          <p :if={!@result} class="text-xs text-content-muted">A group is a firmware and a memory size</p>
        </div>
        <div
          id="outliers-period"
          role="group"
          aria-label="Period"
          aria-busy={@found.loading && "true"}
          class={[
            "flex shrink-0 overflow-clip rounded-md border border-line-control max-sm:w-full",
            @found.loading && "pointer-events-none opacity-60"
          ]}
        >
          <FleetComposition.segment
            :for={period <- Outliers.periods()}
            phx-click="set-outliers-period"
            value={period}
            selected={@period == period}
            class="h-7 max-sm:flex-1"
          >
            {period_label(period)}
          </FleetComposition.segment>
        </div>
      </div>

      <div :if={@found.failed && !@result} id="outliers-failed" class="rounded-card border border-line-default bg-surface-raised px-5 py-6 text-xs text-content-muted">
        The devices couldn't be compared just now. Open the page again to try once more.
      </div>

      <div :if={!@result && !@found.failed} class="flex flex-col gap-3.5" aria-busy="true">
        <div class="flex h-8 items-end gap-6 border-b border-line-default">
          <span :for={_ <- 1..3} class="mb-3 h-2 w-24 animate-pulse rounded-full bg-surface-muted motion-reduce:animate-none"></span>
        </div>
        <.strips_skeleton />
      </div>

      <div :if={@result} class={["flex flex-col gap-3.5 transition-opacity", @found.loading && "opacity-60"]}>
        <%= if compared(@result) == [] do %>
          <div id="outliers-none-compared" class="rounded-card border border-line-default bg-surface-raised px-5 py-6 text-xs text-content-muted">
            No group has {Outliers.min_group()} devices reporting metrics {window(@period)}, so nothing was compared.
          </div>
        <% else %>
          <.group_tabs result={@result} group={@group} />

          <.strips_skeleton :if={!@spread.ok? && !@spread.failed} />
          <div :if={@spread.failed && !@spread.ok?} class="rounded-card border border-line-default bg-surface-raised px-5 py-6 text-xs text-content-muted">
            This group's devices couldn't be read just now. Open the page again to try once more.
          </div>
          <ul
            :if={@spread.ok?}
            id="outlier-strips"
            class={["rounded-card border border-line-default bg-surface-raised transition-opacity", @spread.loading && "opacity-60"]}
          >
            <li
              :for={strip <- strips(@result, @group, @spread.result)}
              id={"outlier-strip-#{strip.key}"}
              class="flex items-center gap-6 border-b border-line-subtle px-5 py-3 last:border-b-0 max-sm:grid max-sm:grid-cols-[minmax(0,1fr)_auto] max-sm:gap-x-3 max-sm:gap-y-1 max-sm:px-4"
            >
              <div class="flex w-42 shrink-0 flex-col gap-0.5 max-sm:w-auto">
                <span class="text-ui/4 font-medium text-content-strong">{label(strip.key)}</span>
                <span class="text-xs text-content-faint">typical {value(strip.key, strip.typical)}</span>
              </div>
              <%!-- On a phone the strip takes a line of its own, under its
                    name and count. --%>
              <div class="min-w-0 flex-1 max-sm:order-last max-sm:col-span-2">
                <.strip key={strip.key} values={strip.values} outliers={strip.outliers} typical={strip.typical} />
              </div>
              <div class="flex w-20 shrink-0 flex-col items-end gap-0.5 text-right max-sm:w-auto">
                <%= if strip.outliers == [] do %>
                  <span class="text-ui/4 text-content-faint">None</span>
                <% else %>
                  <span class="text-ui/4 text-outlier-content">
                    {length(strip.outliers)} {if length(strip.outliers) == 1, do: "device", else: "devices"}
                  </span>
                  <.link
                    :if={@period == Outliers.default_period()}
                    navigate={"#{@devices_path}?state=outliers&reason=#{Outliers.family(strip.key)}"}
                    class="text-xs text-primary hover:underline light:text-indigo-600"
                  >
                    View →
                  </.link>
                <% end %>
              </div>
            </li>
          </ul>
        <% end %>

        <div class="flex flex-col gap-1 px-1 text-xs sm:flex-row sm:items-baseline sm:justify-between sm:gap-6">
          <.not_compared groups={Enum.reject(@result.groups, & &1.compared?)} />
          <.link
            :if={@period == Outliers.default_period() and @result.devices != []}
            navigate={"#{@devices_path}?state=outliers"}
            class="ml-auto shrink-0 font-medium text-primary hover:underline light:text-indigo-600"
          >
            All {length(@result.devices)} in the Outliers tab →
          </.link>
        </div>
      </div>
    </section>
    """
  end

  attr(:result, :map, required: true)
  attr(:group, :any, required: true)

  # The groups compared, those with the most outliers first. Five fit beside
  # each other; the rest go in a menu, unless one of them is picked, which
  # takes the fifth place.
  defp group_tabs(assigns) do
    counts = Enum.frequencies_by(assigns.result.devices, &{&1.firmware_uuid, &1.ram_mb})
    groups = sorted_groups(assigns.result, counts)
    shown = Enum.take(groups, @shown_groups)

    shown =
      case Enum.find(groups, &(group_key(&1) == assigns.group)) do
        nil -> shown
        picked -> if picked in shown, do: shown, else: Enum.take(shown, @shown_groups - 1) ++ [picked]
      end

    assigns = assign(assigns, counts: counts, shown: shown, more: groups -- shown)

    ~H"""
    <div id="outlier-groups" role="tablist" aria-label="Groups" class="flex items-end gap-6 border-b border-line-default max-sm:scrollbar-none max-sm:overflow-x-auto">
      <button
        :for={group <- @shown}
        type="button"
        role="tab"
        aria-selected={to_string(group_key(group) == @group)}
        phx-click="pick-outlier-group"
        phx-value-firmware={group.firmware_uuid}
        phx-value-ram={group.ram_mb}
        class={[
          "-mb-px flex shrink-0 cursor-pointer items-center gap-2 border-b-2 pb-2.5 font-mono text-ui/4 whitespace-nowrap",
          if(group_key(group) == @group,
            do: "border-primary font-semibold text-content-strong light:border-indigo-600",
            else: "border-transparent text-content-body hover:text-content-strong"
          )
        ]}
      >
        {group_label(group)}
        <span class="font-sans text-xs font-normal text-content-faint">{number_to_delimited(group.devices, precision: 0)}</span>
        <.outlier_badge :if={counts_for(@counts, group) > 0} count={counts_for(@counts, group)} />
      </button>
      <div :if={@more != []} class="relative -mb-px shrink-0 pb-2.5">
        <button
          type="button"
          id="outlier-groups-more"
          phx-click={JS.toggle(to: "#outlier-groups-menu")}
          class="flex cursor-pointer items-center gap-1 text-ui/4 whitespace-nowrap text-content-muted hover:text-content-strong"
        >
          {length(@more)} more <span class="lucide-chevron-down size-3.5" aria-hidden="true"></span>
        </button>
        <div
          id="outlier-groups-menu"
          style="display: none"
          phx-click-away={JS.hide(to: "#outlier-groups-menu")}
          class="absolute top-full left-0 z-20 mt-1 flex min-w-56 flex-col rounded-md border border-line-default bg-surface-raised py-1 shadow-lg"
        >
          <button
            :for={group <- @more}
            type="button"
            phx-click={JS.push("pick-outlier-group", value: %{firmware: group.firmware_uuid, ram: group.ram_mb}) |> JS.hide(to: "#outlier-groups-menu")}
            class="flex cursor-pointer items-center gap-2 px-3 py-1.5 text-left font-mono text-ui/4 text-content-body hover:bg-surface-muted hover:text-content-strong"
          >
            <span class="flex-1">{group_label(group)}</span>
            <span class="font-sans text-xs text-content-faint">{number_to_delimited(group.devices, precision: 0)}</span>
            <.outlier_badge :if={counts_for(@counts, group) > 0} count={counts_for(@counts, group)} />
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr(:count, :integer, required: true)

  defp outlier_badge(assigns) do
    ~H"""
    <span class="inline-flex h-4.5 items-center rounded-full bg-outlier-soft px-1.5 font-mono text-2xs font-normal text-outlier-content">
      {@count}
    </span>
    """
  end

  defp strips_skeleton(assigns) do
    ~H"""
    <div class="rounded-card border border-line-default bg-surface-raised" aria-busy="true">
      <div :for={_ <- 1..5} class="flex h-21.5 items-center gap-6 border-b border-line-subtle px-5 last:border-b-0">
        <span class="h-2 w-24 animate-pulse rounded-full bg-surface-muted motion-reduce:animate-none"></span>
        <span class="h-5 flex-1 animate-pulse rounded-sm bg-surface-muted motion-reduce:animate-none"></span>
      </div>
    </div>
    """
  end

  @doc """
  The group the Insights section opens on: the compared group with the most
  outliers, the largest of those that tie. Nil when no group was compared.
  """
  @spec default_group(Outliers.t()) :: {String.t(), non_neg_integer()} | nil
  def default_group(result) do
    counts = Enum.frequencies_by(result.devices, &{&1.firmware_uuid, &1.ram_mb})

    case sorted_groups(result, counts) do
      [first | _] -> group_key(first)
      [] -> nil
    end
  end

  @doc "Whether `group` (`{firmware_uuid, ram_mb}`) is one of the groups compared in `result`."
  @spec compared?(Outliers.t(), term()) :: boolean()
  def compared?(result, group), do: Enum.any?(compared(result), &(group_key(&1) == group))

  defp compared(result), do: Enum.filter(result.groups, & &1.compared?)

  defp sorted_groups(result, counts) do
    result
    |> compared()
    |> Enum.with_index()
    |> Enum.sort_by(fn {group, index} -> {-counts_for(counts, group), index} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp group_key(group), do: {group.firmware_uuid, group.ram_mb}

  defp counts_for(counts, group), do: Map.get(counts, group_key(group), 0)

  # "6 outliers in 3 of the 7 groups compared"
  defp summary(result) do
    compared = length(compared(result))
    devices = length(result.devices)
    groups = result.devices |> Enum.map(&{&1.firmware_uuid, &1.ram_mb}) |> Enum.uniq() |> length()
    of_groups = if compared == 1, do: "the one group compared", else: "the #{compared} groups compared"

    outliers = if devices == 1, do: "1 outlier", else: "#{devices} outliers"

    cond do
      compared == 0 -> "No groups compared"
      devices == 0 -> "No outliers in #{of_groups}"
      groups == compared -> "#{outliers} in #{of_groups}"
      true -> "#{outliers} in #{groups} of #{of_groups}"
    end
  end

  defp window("24h"), do: "over the last day"
  defp window("7d"), do: "over the last week"

  defp period_label("24h"), do: "24 hours"
  defp period_label("7d"), do: "7 days"

  @doc """
  The metrics the Insights section can draw a strip for in `group`
  (`{firmware_uuid, ram_mb}`): memory, temperature, CPU, 1 minute load and
  disk, then each other metric one of its devices is out on. What it asks
  `Outliers.spread/5` for.
  """
  @spec strip_keys(Outliers.t(), {String.t(), non_neg_integer()}) :: [String.t()]
  def strip_keys(result, group) do
    extra =
      result
      |> marks(group)
      |> Map.keys()
      |> Enum.reject(&(&1 in @strip_keys))
      |> Enum.sort_by(&{family_index(&1), &1})

    @strip_keys ++ extra
  end

  # The group's outliers by metric. Each device is marked once for each
  # family it's out on (`per_family/1`), as the Outliers tab counts it.
  defp marks(result, group) do
    marks =
      for device <- result.devices,
          {device.firmware_uuid, device.ram_mb} == group,
          metric <- per_family(device.metrics),
          do: {metric.key, {device.id, device.identifier}}

    Enum.group_by(marks, &elem(&1, 0), &elem(&1, 1))
  end

  # A strip for each of `strip_keys/2` the group reports.
  defp strips(result, group, spread) do
    marks = marks(result, group)

    for key <- strip_keys(result, group), values = Map.get(spread, key, []), values != [] do
      %{
        key: key,
        values: values,
        outliers: Map.get(marks, key, []),
        typical: values |> Enum.map(&elem(&1, 1)) |> Outliers.median()
      }
    end
  end

  defp family_index(key), do: Enum.find_index(Outliers.families(), &(&1 == Outliers.family(key)))

  attr(:count, :integer, required: true, doc: "how many metrics the device is out on")
  attr(:class, :any, default: nil)

  @doc "\"Unlike its peers · 1 metric\": a chip beside a device's health."
  def chip(assigns) do
    ~H"""
    <span class={["inline-flex h-5 items-center gap-1.5 rounded-full bg-outlier-soft px-2 text-xs font-medium text-outlier-content", @class]}>
      <span class="size-1.5 rounded-full bg-outlier" aria-hidden="true"></span> Unlike its peers · {@count} {if @count == 1, do: "metric", else: "metrics"}
    </span>
    """
  end
end
