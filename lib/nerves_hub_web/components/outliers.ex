defmodule NervesHubWeb.Components.Outliers do
  @moduledoc """
  How a device that's unlike its peers (`NervesHub.Insights.Outliers`) is
  shown, wherever it is: the chip and peek of the devices list's Needs
  attention tab, the strips of a group's devices on the Outliers tab of the
  Health signals page, and the comparison on a device's Health tab.

  Everything here is fuchsia (`outlier` in `app.css`): an outlier isn't
  unhealthy, so it stays out of the status colours.
  """
  use NervesHubWeb, :component

  import Number.Delimit, only: [number_to_delimited: 2]

  alias NervesHub.Insights.Outliers
  alias NervesHubWeb.Components.DeviceHealth.MetricLabels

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

  # The Health signals page's strips, in this order, for a group that reports them.
  @strip_keys ~w(mem_used_percent cpu_temp cpu_usage_percent load_1min disk_used_percentage)

  @doc ~s(What a metric is called here: "Memory", "Load, 1 min", or for one a device names itself, its label in `custom_labels`, else a title made from its key.)
  @spec label(String.t(), map() | nil) :: String.t()
  def label(key, custom_labels \\ %{}), do: Map.get(@labels, key) || MetricLabels.label(key, custom_labels)

  @doc ~s(A metric's unit: "%", "°C", "MB", or nil.)
  @spec unit(String.t()) :: String.t() | nil
  def unit(key), do: Map.get(@units, key)

  @doc ~s(The unit a difference in a metric is given in: "points" for a percentage, else its unit, nil for none.)
  @spec difference_unit(String.t()) :: String.t() | nil
  def difference_unit(key), do: if(unit(key) == "%", do: "points", else: unit(key))

  @doc ~s(A minimum difference in a metric's unit, as it was typed: "15 points", "100 MB", "15 °C", "0.5".)
  @spec amount(String.t(), number()) :: String.t()
  def amount(key, value) do
    case difference_unit(key) do
      nil -> plain(value)
      unit -> "#{plain(value)} #{unit}"
    end
  end

  @doc "A number as a person would type it: 15 rather than 15.0, 1,500 rather than 1500."
  @spec plain(number()) :: String.t()
  def plain(value) when value == trunc(value), do: number_to_delimited(trunc(value), precision: 0)
  def plain(value), do: value |> Float.round(4) |> Float.to_string()

  @doc """
  The setting an outlier on `key` is flagged by, as its rows name it: "15
  points either way", "100 MB above", or "4 spreads below" with no minimum
  difference. `direction` is one of `NervesHub.Insights.OutlierMetric.directions/0`.
  """
  @spec setting(String.t(), atom(), number() | nil) :: String.t()
  def setting(key, direction, least) do
    way =
      case direction do
        :higher -> "above"
        :lower -> "below"
        _either -> "either way"
      end

    "#{if least, do: amount(key, least), else: "4 spreads"} #{way}"
  end

  @doc "What the Outliers reason calls one of `Outliers.families/0`."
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
  attr(:family, :string, default: "", doc: "the family of metrics the list is narrowed to, if any")

  @doc """
  The peek's section for an outlier: who it was compared with, its furthest
  metric over the day (in `family`, when the list is narrowed to one it's out
  on) against the band most of its group sat in, and its everyday metrics
  beside the group's.
  """
  def peek_section(assigns) do
    metrics = per_family(assigns.outlier.metrics)
    top = Enum.find(metrics, &(Outliers.family(&1.key) == assigns.family)) || hd(metrics)

    assigns =
      assigns
      |> assign(:top, top)
      |> assign(:others, assigns.outlier.group.devices - 1)

    ~H"""
    <section id="peek-why" class="flex flex-col gap-4 border-b border-line-default px-6 py-5 max-sm:px-4">
      <div class="flex flex-col gap-1">
        <p class="text-label font-medium tracking-[0.06em] text-outlier-content uppercase">
          Outlier · {number_to_delimited(@others, precision: 0)} {if @others == 1, do: "other", else: "others"} on {group_label(@outlier)}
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
  One metric across a group's devices, in a 28px strip: a dot for each at
  its median over the window, a tick at the group's typical value, and the
  outliers in fuchsia, each named in a tooltip.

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
        dots: Enum.map(sample(crowd), fn {id, value} -> %{x: x.(value), y: 9 + rem(:erlang.phash2(id), 11)} end),
        marked: Enum.map(marked, fn {id, value} -> %{x: x.(value), identifier: outliers[id]} end),
        x: x
      )

    ~H"""
    <svg width="100%" height="28" class="block overflow-visible" role="img" aria-label={"#{label(@key)} across the group's devices"}>
      <line x1="0" y1="14" x2="100%" y2="14" class="stroke-surface-muted" stroke-width="14" />
      <circle :for={dot <- @dots} cx={"#{dot.x}%"} cy={dot.y} r="2" class="fill-base-500/40" />
      <line :if={@typical} x1={"#{@x.(@typical)}%"} y1="4" x2={"#{@x.(@typical)}%"} y2="24" class="stroke-content-body" stroke-width="1.5" />
      <circle :for={mark <- @marked} cx={"#{mark.x}%"} cy="14" r="3.5" class="fill-outlier-mark">
        <title>{mark.identifier}</title>
      </circle>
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

  @doc """
  The group the Health signals page opens on: the compared group with the
  most outliers, the largest of those that tie. Nil when no group was
  compared.
  """
  @spec default_group(Outliers.t()) :: {String.t(), non_neg_integer()} | nil
  def default_group(result) do
    case ranked_groups(result) do
      [{first, _count} | _] -> group_key(first)
      [] -> nil
    end
  end

  @doc """
  The groups compared in `result`, each with how many of its devices are
  outliers, those with the most first, the largest of those that tie.
  """
  @spec ranked_groups(Outliers.t()) :: [{Outliers.group(), non_neg_integer()}]
  def ranked_groups(result) do
    counts = Enum.frequencies_by(result.devices, &{&1.firmware_uuid, &1.ram_mb})

    result
    |> compared()
    |> Enum.with_index()
    |> Enum.map(fn {group, index} -> {group, Map.get(counts, group_key(group), 0), index} end)
    |> Enum.sort_by(fn {_group, count, index} -> {-count, index} end)
    |> Enum.map(fn {group, count, _index} -> {group, count} end)
  end

  @doc "Whether `group` (`{firmware_uuid, ram_mb}`) is one of the groups compared in `result`."
  @spec compared?(Outliers.t(), term()) :: boolean()
  def compared?(result, group), do: Enum.any?(compared(result), &(group_key(&1) == group))

  defp compared(result), do: Enum.filter(result.groups, & &1.compared?)

  @doc "A group, or a device's entry in `Outliers.find/3`, as `{firmware_uuid, ram_mb}`."
  @spec group_key(%{:firmware_uuid => String.t(), :ram_mb => non_neg_integer(), optional(atom()) => any()}) ::
          {String.t(), non_neg_integer()}
  def group_key(group), do: {group.firmware_uuid, group.ram_mb}

  @doc """
  The metrics the Health signals page can draw a strip for in `group`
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
  # family it's out on (`per_family/1`), as the Outliers reason counts it.
  defp marks(result, group) do
    marks =
      for device <- result.devices,
          {device.firmware_uuid, device.ram_mb} == group,
          metric <- per_family(device.metrics),
          do: {metric.key, {device.id, device.identifier}}

    Enum.group_by(marks, &elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  A strip for each of `strip_keys/2` the group reports in `spread`
  (`Outliers.spread/5`): its key, each device's value, the group's outliers
  on it as `{device_id, identifier}`, and the group's typical value.
  """
  @spec strips(Outliers.t(), {String.t(), non_neg_integer()}, %{String.t() => [{pos_integer(), float()}]}) ::
          [%{key: String.t(), values: list(), outliers: list(), typical: float() | nil}]
  def strips(result, group, spread) do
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

  @doc "\"Outlier · 1 metric\": a chip beside a device's health."
  def chip(assigns) do
    ~H"""
    <span class={["inline-flex h-5 items-center gap-1.5 rounded-full bg-outlier-soft px-2 text-xs font-medium text-outlier-content", @class]}>
      <span class="size-1.5 rounded-full bg-outlier" aria-hidden="true"></span> Outlier · {@count} {if @count == 1, do: "metric", else: "metrics"}
    </span>
    """
  end
end
