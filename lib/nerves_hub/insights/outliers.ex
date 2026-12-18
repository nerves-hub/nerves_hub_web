defmodule NervesHub.Insights.Outliers do
  @moduledoc """
  Devices whose metrics sit far from those of the devices like them: what
  the peers detector (`NervesHub.Anomalies.PeersDetector`) keeps as episodes
  for the devices list's Needs attention tab, the Outliers tab of a
  product's Health signals page and the Device health signals card on its
  Insights page, and the comparison on a device's Health tab and in the
  devices list's peek.

  The platform and each product can switch all of it off, and pages ask
  `enabled?/1` before reading any of it.

  A device is compared with its **group**: the devices running the same
  firmware build (`device_metrics.firmware_uuid`, which also separates
  platforms, since each platform's build has its own UUID) with the same
  amount of memory (the device's latest `mem_size_mb`). Memory joins the
  firmware because the same build on a 2 GB and an 8 GB board reads very
  differently as a percentage. A group of fewer than 10 devices isn't
  compared at all: its median says too little.

  ## How a metric is judged

  Readings are reduced to one median per device, metric, firmware and hour,
  so a device reporting every minute while somebody watches it counts no
  more than one reporting every fifteen. Each hour, each reading is scored
  against its group's median that hour, so whatever moves the whole group
  together (the time of day, a fleet-wide load) cancels out:

      score = (reading - group median) / spread
      spread = max(1.4826 * group MAD, 10% of |group median|, resolution)

  1.4826 times the median absolute deviation is the standard deviation of
  normally spread readings. The other two terms are floors: devices that all
  report the same whole-number percentage have no spread at all, and without
  a floor a device one point off would score as infinitely far out. The
  resolution is the step a default metric moves in (`@resolution`); a
  metric a device names itself has none.

  An hour **counts** when the reading's score is 4 or more the way the
  product's settings for the metric say (`settings/1`: higher than its peers,
  lower, or either), and the reading is at least the metric's minimum
  difference from the group's median that way, in the metric's own unit. A
  device's metric is an **outlier** when at least half of the hours it
  reported count, and it reported in at least 6 of them: the same "at least
  half the window" rule health evaluation uses, so one strange hour is one
  vote, not a flag. The minimum keeps a group whose devices all read alike
  from making a small difference look far out: without one, a device a few
  points from peers that sit within a point of each other scores as far out
  as one tens of points away.

  Only the metrics the product compares are read (`metrics/1`): the
  defaults (`default_metrics/0`: CPU, memory and disk used, and the 5-minute
  load) until its members choose their own on the Health signals page, at
  most `max_metrics/0` of them. Metrics that
  describe a device's size rather than what it's doing (`size_metrics/0`:
  memory and disk size, free disk) are never compared. They differ between
  boards and cards, not between a well and an unwell device. Readings with
  no firmware recorded have no group and are left out too, as are readings
  of 10^15 or more either way (`@largest_reading`), which no metric takes
  and whose arithmetic would overflow a float.

  ## Cost

  `find/3` is three ClickHouse queries: two over the product's readings of
  the metrics it compares in the window, pruned by the table's
  `(product_id, ...)` sort key, and one
  over only the devices found, for the firmware each reported last, which is
  the one it's judged on. The hourly medians are built once and the group
  statistics come from window functions over them. A product's week is every
  reading it took that week, so this is for a page somebody opens, not for
  every device report, and the devices list runs it once when it opens
  rather than on every page. `compare/3`, `band/5`, `spread/5` and
  `lines/5` read one group's readings only.
  """

  import Ecto.Query

  alias NervesHub.AnalyticsRepo
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.Insights.OutlierMetric
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @periods %{"24h" => 24, "7d" => 7 * 24}
  @default_period "24h"

  @largest_reading 1.0e15

  @min_group 10
  @min_hours 6
  @threshold 4.0
  @sustained 0.5

  @mad_to_sigma 1.4826
  @floor_fraction 0.1

  @size_keys ~w(mem_size_mb disk_total_kb disk_available_kb)

  @max_metrics 10
  @last_week_hours 7 * 24

  @resolution %{
    "cpu_temp" => 1.0,
    "cpu_usage_percent" => 1.0,
    "disk_used_percentage" => 1.0,
    "load_1min" => 0.1,
    "load_5min" => 0.1,
    "load_15min" => 0.1,
    "mem_used_mb" => 25.0,
    "mem_used_percent" => 1.0
  }

  @type direction() :: :high | :low

  @type metric() :: %{
          key: String.t(),
          direction: direction(),
          share: float(),
          hours: pos_integer(),
          value: float(),
          typical: float(),
          score: float()
        }

  @type firmware() :: %{version: String.t(), platform: String.t() | nil} | nil

  @type device() :: %{
          id: pos_integer(),
          identifier: String.t(),
          firmware_uuid: String.t(),
          firmware: firmware(),
          ram_mb: non_neg_integer(),
          metrics: [metric(), ...]
        }

  @type group() :: %{
          firmware_uuid: String.t(),
          firmware: firmware(),
          ram_mb: non_neg_integer(),
          devices: pos_integer(),
          compared?: boolean()
        }

  @type t() :: %{
          period: String.t(),
          groups: [group()],
          devices: [device()],
          held_back: [{pos_integer(), String.t()}]
        }

  @typedoc "One hour of a metric: the device's median beside its group's median and 10th to 90th percentile."
  @type hour() :: %{
          at: non_neg_integer(),
          value: float() | nil,
          typical: float(),
          low: float(),
          high: float()
        }

  @type comparison() :: %{
          group: group(),
          metrics: %{String.t() => %{value: float(), typical: float() | nil, outlier: metric() | nil}},
          outlying: [metric()],
          series: %{String.t() => [hour()]}
        }

  # What the devices list's Outliers reason splits its devices by. Any other
  # metric is "other".
  @families [
    {"memory", ~w(mem_used_percent mem_used_mb)},
    {"temperature", ~w(cpu_temp)},
    {"cpu", ~w(cpu_usage_percent)},
    {"load", ~w(load_1min load_5min load_15min)},
    {"disk", ~w(disk_used_percentage)}
  ]

  @family_names Enum.map(@families, &elem(&1, 0)) ++ ["other"]

  # How each metric NervesHubLink reports is judged until a product's members
  # say otherwise: which way counts, and the least difference in its unit.
  # Starting guesses, to be checked against a week of readings. A metric a
  # device names itself has no minimum and counts either way.
  @built_in %{
    "cpu_usage_percent" => {:either, 10.0},
    "mem_used_percent" => {:either, 10.0},
    "mem_used_mb" => {:either, 100.0},
    "load_1min" => {:either, 0.5},
    "load_5min" => {:either, 0.5},
    "load_15min" => {:either, 0.5},
    "disk_used_percentage" => {:higher, 10.0},
    "cpu_temp" => {:higher, 15.0}
  }

  # What a product compares until its members choose their own, in the order
  # its settings list them.
  @default_metrics ~w(cpu_usage_percent mem_used_percent load_5min disk_used_percentage)

  @doc """
  Whether `product`'s devices are compared with their peers.

  True when analytics is on and neither the platform (`OUTLIERS_ENABLED`,
  `enabled_on_platform?/0`) nor the product (`outliers_enabled`, switched in
  the Health signals page's Outliers settings, `Components.OutlierSettings`,
  and saved by `Anomalies.save_outliers/3`) has switched it off; both
  default to on. Every page that
  shows outliers or peers asks this before calling `find/3`, `spread/5`,
  `compare/3` or `band/5`, so a product with it off shows none of them and
  reads nothing for them from ClickHouse.
  """
  @spec enabled?(Product.t()) :: boolean()
  def enabled?(%Product{outliers_enabled: enabled}), do: enabled and available?()

  @doc """
  Whether any product's devices can be compared with their peers: analytics
  is on and the platform hasn't switched it off.

  `enabled?/1` without the product's own switch, for a query that reads that
  switch from each product's row.
  """
  @spec available?() :: boolean()
  def available?(), do: enabled_on_platform?() and Application.get_env(:nerves_hub, :analytics_enabled, false)

  @doc """
  Whether the platform compares devices with their peers at all.

  Set by `OUTLIERS_ENABLED`, on unless set otherwise. A product's own
  `outliers_enabled` counts only while this is on.
  """
  @spec enabled_on_platform?() :: boolean()
  def enabled_on_platform?(), do: Application.get_env(:nerves_hub, :outliers_enabled, true)

  @doc "The windows a product's outliers can be found over, shortest first."
  @spec periods() :: [String.t()]
  def periods(), do: @periods |> Map.keys() |> Enum.sort_by(&Map.fetch!(@periods, &1))

  @spec default_period() :: String.t()
  def default_period(), do: @default_period

  @doc "How many hours one of `periods/0` covers."
  @spec period_hours(String.t()) :: pos_integer()
  def period_hours(period), do: Map.fetch!(@periods, period)

  @doc "The smallest group whose devices are compared."
  @spec min_group() :: 10
  def min_group(), do: @min_group

  @doc """
  The families the devices list's Outliers reason splits its devices into, in
  the order it shows them: memory, temperature, CPU, load, disk, then other
  for any metric a device names itself.
  """
  @spec families() :: [String.t(), ...]
  def families(), do: @family_names

  @doc """
  The metrics a product compares until its members choose their own: CPU,
  memory and disk used, and the 5-minute load.
  """
  @spec default_metrics() :: [String.t(), ...]
  def default_metrics(), do: @default_metrics

  @doc "How the default metrics are judged, in the order they're listed."
  @spec default_settings() :: [OutlierMetric.t(), ...]
  def default_settings(), do: Enum.map(@default_metrics, &default_setting/1)

  @doc """
  How `key` is judged until a product's members say otherwise: the built-in
  direction and minimum of a metric NervesHubLink reports, and no minimum,
  either way, for one a device names itself.
  """
  @spec default_setting(String.t()) :: OutlierMetric.t()
  def default_setting(key) do
    {direction, min_difference} = Map.get(@built_in, key, {:either, nil})
    %OutlierMetric{key: key, direction: direction, min_difference: min_difference}
  end

  @doc "Whether `key` is a metric NervesHubLink reports, with defaults of its own."
  @spec built_in?(String.t()) :: boolean()
  def built_in?(key), do: Map.has_key?(@built_in, key)

  @doc """
  How `product`'s devices are compared: each metric with which way counts
  and the least difference, in the order its members listed them.

  The defaults (`default_settings/0`) until its members choose their own.
  Its `outlier_metrics` say which metrics, since a node on the release
  before settings were kept writes only those, and a metric with no saved
  settings is judged by its defaults (`default_setting/1`): a built-in
  metric by its own, and one a device names itself with no minimum, either
  way, as every metric was judged before.
  """
  @spec settings(Product.t()) :: [OutlierMetric.t(), ...]
  def settings(%Product{outlier_metrics: []}), do: default_settings()

  def settings(%Product{outlier_metrics: keys} = product) do
    saved = Map.new(product.outlier_metric_settings || [], &{&1.key, &1})
    Enum.map(keys, &(Map.get(saved, &1) || default_setting(&1)))
  end

  @doc "The metrics `product`'s devices are compared on: its own list, or the defaults."
  @spec metrics(Product.t()) :: [String.t(), ...]
  def metrics(%Product{} = product), do: product |> settings() |> Enum.map(& &1.key)

  @doc "The most metrics a product can save."
  @spec max_metrics() :: 10
  def max_metrics(), do: @max_metrics

  @doc "The metrics that describe a device's size, which are never compared."
  @spec size_metrics() :: [String.t(), ...]
  def size_metrics(), do: @size_keys

  @doc """
  Whether `metrics` can be saved as what a product compares: at most
  `max_metrics/0`, each checked (`OutlierMetric.changeset/2`), no metric
  twice and no size metric (`size_metrics/0`). Empty is the defaults.

  A product can compare more than `max_metrics/0` from before a family
  counted as a metric each. They're all still compared, but none of its
  settings can be saved until the list is cut down.
  """
  @spec check_metrics([OutlierMetric.t()]) :: :ok | {:error, String.t()}
  def check_metrics([]), do: :ok

  def check_metrics(metrics) when is_list(metrics) do
    keys = Enum.map(metrics, &key_of/1)

    cond do
      not Enum.all?(metrics, &valid_setting?/1) ->
        {:error, "has a metric that isn't a name, or a minimum difference that isn't more than 0"}

      length(Enum.uniq(keys)) < length(keys) ->
        {:error, "has a metric more than once"}

      Enum.any?(keys, &(&1 in @size_keys)) ->
        {:error, "has a metric that describes a device's size"}

      length(keys) > @max_metrics ->
        {:error, "should have at most #{@max_metrics} metrics"}

      true ->
        :ok
    end
  end

  defp key_of(%OutlierMetric{key: key}), do: key
  defp key_of(_other), do: nil

  defp valid_setting?(%OutlierMetric{} = metric),
    do: OutlierMetric.changeset(%OutlierMetric{}, Map.from_struct(metric)).valid?

  defp valid_setting?(_other), do: false

  @doc """
  What's stored for `metrics`: nothing if they're the defaults in any order,
  each judged the default way, so the product follows the defaults if they
  change.
  """
  @spec stored_metrics([OutlierMetric.t()]) :: [OutlierMetric.t()]
  def stored_metrics(metrics) do
    if Enum.sort_by(metrics, & &1.key) == Enum.sort_by(default_settings(), & &1.key), do: [], else: metrics
  end

  @doc """
  The families of `families/0` `product` compares a metric of, in that
  order: what the devices list's Outliers reason and the Health signals
  page's outliers offer to narrow to, since a family with nothing compared
  has no outliers.
  """
  @spec compared_families(Product.t()) :: [String.t()]
  def compared_families(%Product{} = product) do
    compared = product |> metrics() |> MapSet.new(&family/1)
    Enum.filter(@family_names, &MapSet.member?(compared, &1))
  end

  @doc "Which of `families/0` a metric belongs to."
  @spec family(String.t()) :: String.t()
  for {family, keys} <- @families, key <- keys do
    def family(unquote(key)), do: unquote(family)
  end

  def family(_key), do: "other"

  @doc """
  The product's devices with at least one outlying metric over `period`
  (one of `periods/0`), and the groups they were compared in.

  Devices come with the metrics they're outliers on, furthest out first, and
  are ordered by how many metrics that is, then by how far out the furthest
  one is. Devices that have since been deleted are left out. Groups are
  largest first; those too small to compare are listed with `compared?:
  false`, so the page can say which devices nobody looked at.

  `held_back` is each device and metric 4 spreads or more from its peers the
  way its settings say in at least half of its hours, but not by the
  metric's minimum difference: the peers detector ends an outlier found that
  way as switched off rather than recovered when the minimum was raised.

  A product with fewer devices than a group needs has nothing to compare, so
  its metrics aren't read at all: it finds no devices and no groups.

  Callers check `enabled?/1` first, which covers analytics.
  """
  @spec find(Product.t(), String.t(), DateTime.t()) :: t()
  def find(%Product{} = product, period, now \\ DateTime.utc_now()) do
    hours = Map.fetch!(@periods, period)

    if enough_devices?(product) do
      find_since(product, period, DateTime.add(now, -hours, :hour))
    else
      %{period: period, groups: [], devices: [], held_back: []}
    end
  end

  # Reads at most `@min_group` rows, however large the product.
  defp enough_devices?(%Product{id: product_id}) do
    Device
    |> where([d], d.product_id == ^product_id and is_nil(d.deleted_at))
    |> select([d], d.id)
    |> limit(^@min_group)
    |> Repo.all()
    |> length() == @min_group
  end

  defp find_since(product, period, since) do
    groups = groups(product, since, [])
    rows = product |> outlying_metrics(since, []) |> on_latest_firmware(product, since)
    {found, held_back} = Enum.split_with(rows, & &1.found?)

    devices = devices(product, found |> Enum.map(& &1.device_id) |> Enum.uniq())

    uuids = Enum.uniq(Enum.map(groups, & &1.firmware_uuid) ++ Enum.map(found, & &1.firmware_uuid))
    firmware = firmware_labels(product, uuids)

    %{
      period: period,
      groups:
        groups
        |> Enum.map(&Map.merge(&1, %{firmware: firmware[&1.firmware_uuid], compared?: &1.devices >= @min_group}))
        |> Enum.sort_by(&{-&1.devices, &1.firmware_uuid, &1.ram_mb}),
      devices:
        found
        |> Enum.filter(&Map.has_key?(devices, &1.device_id))
        |> Enum.group_by(&{&1.device_id, &1.firmware_uuid, &1.ram_mb})
        |> Enum.map(fn {{device_id, firmware_uuid, ram_mb}, metrics} ->
          %{
            id: device_id,
            identifier: devices[device_id],
            firmware_uuid: firmware_uuid,
            firmware: firmware[firmware_uuid],
            ram_mb: ram_mb,
            metrics: metrics |> Enum.map(&metric/1) |> Enum.sort_by(&(-abs(&1.score)))
          }
        end)
        |> Enum.sort_by(&{-length(&1.metrics), -abs(hd(&1.metrics).score), &1.identifier}),
      held_back: Enum.map(held_back, &{&1.device_id, &1.key})
    }
  end

  @typedoc """
  How a metric compared a product's devices over the last week, whatever its
  settings, for `flagged_last_week/2` to count any of them from.
  """
  @type week() :: %{
          groups: non_neg_integer(),
          devices: non_neg_integer(),
          usual: float() | nil,
          outliers: [%{device_id: pos_integer(), high: float() | nil, low: float() | nil}]
        }

  @doc """
  How `key` compared `product`'s devices over the last week, before it's added or its settings change.

  `groups` is how many groups had at least `min_group/0` devices report it in
  the same hour, and `devices` how many devices those groups hold: a device
  that changed firmware in the week is in a group for each, as the Outliers
  tab counts its groups. `usual` is how far nine in ten of those devices read
  from their peers, the median of their hours, in the metric's unit (nil if
  none reported in 6 hours). `outliers` are the devices 4 spreads or more
  above (`high`) or below (`low`) their peers in at least half of their
  hours, each with the largest minimum difference that would still flag it
  that way, so `flagged_last_week/2` counts any setting without reading again.

  One read of the product's week of the metric. Callers check `available?/0`
  first, which covers analytics; the product's own switch needn't be on, so a
  metric can be checked before outliers are turned on.
  """
  @spec last_week(Product.t(), String.t(), DateTime.t()) :: week()
  def last_week(%Product{} = product, key, now \\ DateTime.utc_now()) when is_binary(key) do
    since = DateTime.add(now, -@last_week_hours, :hour)

    # For each device, the largest minimum that flags it each way: the
    # difference of its middle counting hour, once its hours past 4 spreads
    # that way are at least half of them. -1 where they aren't.
    per_device =
      from(s in subquery(scored(product, since, metrics: [key])),
        group_by: [s.device_id, s.firmware_uuid, s.ram_mb],
        select: %{
          device_id: s.device_id,
          firmware_uuid: s.firmware_uuid,
          ram_mb: s.ram_mb,
          hours: count(),
          high:
            fragment(
              "if(countIf(? >= ?) >= ceil(? * count()), arrayReverseSort(groupArrayIf(?, ? >= ?))[toUInt64(ceil(? * count()))], -1.)",
              s.score,
              ^@threshold,
              ^@sustained,
              s.diff,
              s.score,
              ^@threshold,
              ^@sustained
            ),
          low:
            fragment(
              "if(countIf(? <= ?) >= ceil(? * count()), arrayReverseSort(groupArrayIf(-?, ? <= ?))[toUInt64(ceil(? * count()))], -1.)",
              s.score,
              ^(-@threshold),
              ^@sustained,
              s.diff,
              s.score,
              ^(-@threshold),
              ^@sustained
            ),
          distance: fragment("median(abs(?))", s.diff)
        }
      )

    week =
      from(d in subquery(per_device),
        select: %{
          groups: fragment("toUInt32(uniqExact(?, ?))", d.firmware_uuid, d.ram_mb),
          devices: fragment("toUInt32(count())"),
          reported: fragment("toUInt32(countIf(? >= ?))", d.hours, ^@min_hours),
          usual:
            fragment(
              "if(countIf(? >= ?) = 0, 0., quantileExactIf(0.9)(?, ? >= ?))",
              d.hours,
              ^@min_hours,
              d.distance,
              d.hours,
              ^@min_hours
            ),
          ids:
            fragment("groupArrayIf(?, ? >= ? AND (? >= 0 OR ? >= 0))", d.device_id, d.hours, ^@min_hours, d.high, d.low),
          highs:
            fragment("groupArrayIf(?, ? >= ? AND (? >= 0 OR ? >= 0))", d.high, d.hours, ^@min_hours, d.high, d.low),
          lows: fragment("groupArrayIf(?, ? >= ? AND (? >= 0 OR ? >= 0))", d.low, d.hours, ^@min_hours, d.high, d.low)
        }
      )
      |> AnalyticsRepo.one()

    %{
      groups: week.groups,
      devices: week.devices,
      usual: if(week.reported > 0, do: week.usual),
      outliers:
        Enum.zip_with([week.ids, week.highs, week.lows], fn [id, high, low] ->
          %{device_id: id, high: reach(high), low: reach(low)}
        end)
    }
  end

  defp reach(difference) when difference < 0, do: nil
  defp reach(difference), do: difference

  @doc """
  How many devices `setting` would have flagged in `week`, from `last_week/3`.

  A device counts once, whichever way it's flagged.
  """
  @spec flagged_last_week(week(), OutlierMetric.t()) :: non_neg_integer()
  def flagged_last_week(%{outliers: outliers}, %OutlierMetric{} = setting) do
    least = setting.min_difference || 0.0

    outliers
    |> Enum.filter(&(flags_at?(&1.high, setting, :high, least) or flags_at?(&1.low, setting, :low, least)))
    |> Enum.uniq_by(& &1.device_id)
    |> length()
  end

  defp flags_at?(nil, _setting, _way, _least), do: false
  defp flags_at?(reach, setting, way, least), do: OutlierMetric.flags?(setting, way) and reach >= least

  @doc """
  How lately `product`'s devices reported each of `keys`: `{:devices, count}`
  for one reported in the last day, by how many devices, otherwise `{:last,
  at}` for when one was last reported, or `:none` for one not reported in
  the 30 days ClickHouse keeps.

  For the Health signals page's Outliers settings, to say which metrics it
  compares have gone quiet. The day is read for every key, and the 30 days
  before it only for the keys it hasn't any of, which are few.
  """
  @spec last_reported(Product.t(), [String.t()], DateTime.t()) :: %{
          String.t() => {:devices, pos_integer()} | {:last, DateTime.t()} | :none
        }
  def last_reported(product, keys, now \\ DateTime.utc_now())

  def last_reported(%Product{}, [], _now), do: %{}

  def last_reported(%Product{id: product_id}, keys, now) do
    day = DateTime.add(now, -24, :hour)

    recent =
      from(m in DeviceMetric,
        where: m.product_id == ^product_id and m.key in ^keys and m.timestamp >= ^day,
        group_by: m.key,
        select: {m.key, fragment("toUInt32(uniqExact(?))", m.device_id)}
      )
      |> AnalyticsRepo.all()
      |> Map.new()

    quiet = Enum.reject(keys, &Map.has_key?(recent, &1))

    last =
      if quiet == [] do
        %{}
      else
        from(m in DeviceMetric,
          where: m.product_id == ^product_id and m.key in ^quiet,
          where: m.timestamp >= ^DateTime.add(now, -30, :day) and m.timestamp < ^day,
          group_by: m.key,
          select: {m.key, max(m.timestamp)}
        )
        |> AnalyticsRepo.all()
        |> Map.new()
      end

    Map.new(keys, fn key ->
      cond do
        Map.has_key?(recent, key) -> {key, {:devices, recent[key]}}
        Map.has_key?(last, key) -> {key, {:last, to_datetime(last[key])}}
        true -> {key, :none}
      end
    end)
  end

  defp to_datetime(%DateTime{} = at), do: DateTime.truncate(at, :second)
  defp to_datetime(%NaiveDateTime{} = at), do: at |> DateTime.from_naive!("Etc/UTC") |> DateTime.truncate(:second)

  @doc """
  How one device compares with its group over the last 24 hours.

  The window is the one the peers detector judges over, so the two agree. Returns
  its group, each metric it reported with its median and the group's, the
  metrics it's an outlier on (as `find/3` gives them), and each metric hour
  by hour (`band/5`). Only hours when at least `min_group/0` of the group
  reported count, so a group too small to compare has no metrics or hours.
  The group is the one the device's latest reading puts it in: a device that
  changed firmware in the window is compared on the firmware it runs now.
  Nil when the device reported no metrics with a firmware in the window.

  Callers check `enabled?/1` first, which covers analytics.
  """
  @spec compare(Product.t(), pos_integer(), DateTime.t()) :: comparison() | nil
  def compare(%Product{} = product, device_id, now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -Map.fetch!(@periods, @default_period), :hour)

    case group_of(product, device_id, since) do
      nil ->
        nil

      {firmware_uuid, ram_mb} = group ->
        devices = group_size(product, since, group)
        series = band(product, device_id, group, since, now)

        outlying =
          product
          |> outlying_metrics(since, group: group, device_id: device_id)
          |> Enum.filter(& &1.found?)
          |> Enum.map(&metric/1)
          |> Enum.sort_by(&(-abs(&1.score)))

        %{
          group: %{
            firmware_uuid: firmware_uuid,
            firmware: firmware_labels(product, [firmware_uuid])[firmware_uuid],
            ram_mb: ram_mb,
            devices: devices,
            compared?: devices >= @min_group
          },
          metrics: summarize(series, outlying),
          outlying: outlying,
          series: series
        }
    end
  end

  @doc """
  Each of the device's metrics hour by hour from `since` to `until`: the
  median of its readings that hour (nil in an hour it didn't report) beside
  its group's median and the 10th and 90th percentile of the group's
  devices that hour, the band most of them fall in.

  Hours when fewer than `min_group/0` of the group reported are left out, as
  they are when devices are judged. `group` is `{firmware_uuid, ram_mb}`, as
  `compare/3` finds it. Hours are given as unix seconds, at the start of the
  hour.
  """
  @spec band(Product.t(), pos_integer(), {String.t(), non_neg_integer()}, DateTime.t(), DateTime.t()) ::
          %{String.t() => [hour()]}
  def band(%Product{} = product, device_id, group, since, until) do
    from(r in subquery(hourly_readings(product, since, group: group, until: until)),
      group_by: [r.key, r.hour],
      having: count() >= ^@min_group,
      order_by: [r.key, r.hour],
      select: %{
        key: r.key,
        at: fragment("toUnixTimestamp(?)", r.hour),
        reported: fragment("countIf(? = ?)", r.device_id, ^device_id),
        value: fragment("anyIf(?, ? = ?)", r.value, r.device_id, ^device_id),
        typical: fragment("medianExact(?)", r.value),
        low: fragment("quantileExact(0.1)(?)", r.value),
        high: fragment("quantileExact(0.9)(?)", r.value)
      }
    )
    |> AnalyticsRepo.all()
    |> Enum.group_by(& &1.key, fn row ->
      %{
        at: row.at,
        value: if(row.reported > 0, do: row.value),
        typical: row.typical,
        low: row.low,
        high: row.high
      }
    end)
  end

  @doc """
  Where each device in a group sits on each of `keys` over `period`.

  Each value is the median of the device's hourly readings, as
  `{device_id, value}` by metric. The Health signals page asks only for the metrics
  its strips draw, since a device names its own metrics and a group's could
  be any number. Of `keys`, only those the product compares are read.
  `group` is `{firmware_uuid, ram_mb}`, as a group from `find/3` has them.
  """
  @spec spread(Product.t(), {String.t(), non_neg_integer()}, String.t(), [String.t()], DateTime.t()) ::
          %{String.t() => [{pos_integer(), float()}]}
  def spread(%Product{} = product, group, period, keys, now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -Map.fetch!(@periods, period), :hour)

    if compared(product, keys) == [] do
      %{}
    else
      read_spread(product, group, keys, since)
    end
  end

  defp read_spread(product, group, keys, since) do
    from(r in subquery(hourly_readings(product, since, group: group, keys: keys)),
      group_by: [r.key, r.device_id],
      select: %{key: r.key, device_id: r.device_id, value: fragment("median(?)", r.value)}
    )
    |> AnalyticsRepo.all()
    |> Enum.group_by(& &1.key, &{&1.device_id, &1.value})
  end

  @doc """
  Each of `wanted` (`{device_id, key}` pairs, all in `group`) hour by hour
  over `period`, beside its group, as `band/5` gives one device's: what the
  Health signals page draws beside each outlier in a group.

  Two reads of the group's readings, whatever the number of pairs: the
  group's median and spread for each key and hour, and the devices' own
  hours. Only hours when at least `min_group/0` of the group reported are
  kept, as when devices are judged. A pair with no such hour, or on a
  metric the product doesn't compare, is left out.
  """
  @spec lines(Product.t(), {String.t(), non_neg_integer()}, [{pos_integer(), String.t()}], String.t(), DateTime.t()) ::
          %{{pos_integer(), String.t()} => [hour()]}
  def lines(product, group, wanted, period, now \\ DateTime.utc_now())

  def lines(%Product{}, _group, [], _period, _now), do: %{}

  def lines(%Product{} = product, group, wanted, period, now) do
    case Enum.filter(wanted, fn {_device_id, key} -> key in metrics(product) end) do
      [] -> %{}
      wanted -> read_lines(product, group, wanted, period, now)
    end
  end

  defp read_lines(product, group, wanted, period, now) do
    since = DateTime.add(now, -Map.fetch!(@periods, period), :hour)
    keys = wanted |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    device_ids = wanted |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    readings = hourly_readings(product, since, group: group, keys: keys)

    bands =
      from(r in subquery(readings),
        group_by: [r.key, r.hour],
        having: count() >= ^@min_group,
        order_by: [r.key, r.hour],
        select: %{
          key: r.key,
          at: fragment("toUnixTimestamp(?)", r.hour),
          typical: fragment("medianExact(?)", r.value),
          low: fragment("quantileExact(0.1)(?)", r.value),
          high: fragment("quantileExact(0.9)(?)", r.value)
        }
      )
      |> AnalyticsRepo.all()
      |> Enum.group_by(& &1.key)

    values =
      from(r in subquery(readings),
        where: r.device_id in ^device_ids,
        select: {{r.device_id, r.key, fragment("toUnixTimestamp(?)", r.hour)}, r.value}
      )
      |> AnalyticsRepo.all()
      |> Map.new()

    for {device_id, key} = pair <- Enum.uniq(wanted), hours = Map.get(bands, key, []), hours != [], into: %{} do
      {pair,
       Enum.map(hours, fn hour ->
         %{at: hour.at, value: values[{device_id, key, hour.at}], typical: hour.typical, low: hour.low, high: hour.high}
       end)}
    end
  end

  # Each device's outlying metrics in the group it reported in last, as
  # `compare/3` judges it: a device that changed firmware in the window has
  # rows for each build, and would otherwise be listed once for each, or for
  # a build it no longer runs. Its memory size is the latest in the window
  # whichever build it read on, so firmware is all that can differ.
  defp on_latest_firmware([], _product, _since), do: []

  defp on_latest_firmware(rows, %Product{id: product_id}, since) do
    device_ids = rows |> Enum.map(& &1.device_id) |> Enum.uniq()

    latest =
      from(m in DeviceMetric,
        where:
          m.product_id == ^product_id and m.device_id in ^device_ids and m.timestamp >= ^since and
            m.firmware_uuid != "",
        group_by: m.device_id,
        select: {m.device_id, fragment("argMax(?, ?)", m.firmware_uuid, m.timestamp)}
      )
      |> AnalyticsRepo.all()
      |> Map.new()

    Enum.filter(rows, &(&1.firmware_uuid == latest[&1.device_id]))
  end

  # The firmware and memory size the device's latest readings in the window
  # put it in, as `hourly_readings/3` would find them.
  defp group_of(%Product{id: product_id}, device_id, since) do
    from(m in DeviceMetric,
      where: m.product_id == ^product_id and m.device_id == ^device_id and m.timestamp >= ^since,
      select: %{
        firmware_uuid: fragment("argMaxIf(?, ?, ? != '')", m.firmware_uuid, m.timestamp, m.firmware_uuid),
        ram_mb:
          fragment(
            "toUInt32(round(argMaxIf(?, ?, ? = 'mem_size_mb' and abs(?) < ?)))",
            m.value,
            m.timestamp,
            m.key,
            m.value,
            ^@largest_reading
          )
      }
    )
    |> AnalyticsRepo.one()
    |> case do
      %{firmware_uuid: uuid, ram_mb: ram_mb} when uuid not in [nil, ""] -> {uuid, ram_mb}
      _none -> nil
    end
  end

  defp group_size(product, since, group) do
    from(r in subquery(hourly_readings(product, since, group: group)),
      select: fragment("toUInt32(uniqExact(?))", r.device_id)
    )
    |> AnalyticsRepo.one()
  end

  # Each metric's median over the hours the device reported, beside the
  # median of its group's medians those hours.
  defp summarize(series, outlying) do
    outliers = Map.new(outlying, &{&1.key, &1})

    Enum.reduce(series, %{}, fn {key, hours}, acc ->
      case Enum.reject(hours, &is_nil(&1.value)) do
        [] ->
          acc

        reported ->
          Map.put(acc, key, %{
            value: median(Enum.map(reported, & &1.value)),
            typical: median(Enum.map(reported, & &1.typical)),
            outlier: outliers[key]
          })
      end
    end)
  end

  @doc "The median of a list of numbers, or nil for none."
  @spec median([number()]) :: float() | nil
  def median([]), do: nil

  def median(values) do
    sorted = Enum.sort(values)
    count = length(sorted)
    middle = div(count, 2)

    if rem(count, 2) == 1 do
      Enum.at(sorted, middle) / 1
    else
      (Enum.at(sorted, middle - 1) + Enum.at(sorted, middle)) / 2
    end
  end

  # One row per device, firmware, metric and hour, with the device's memory
  # size alongside: the readings every later stage works from. Only the
  # metrics the product compares, or `:metrics` in their place, and of
  # those only `:keys` if given. `:group` keeps to one
  # `{firmware_uuid, ram_mb}`, and `:until` ends the window before now.
  # Callers give `:keys` some the product compares, so the list is never
  # empty.
  defp hourly_readings(%Product{id: product_id} = product, since, opts) do
    keys = opts[:metrics] || metrics(product)
    keys = if opts[:keys], do: Enum.filter(keys, &(&1 in opts[:keys])), else: keys

    memory =
      from(m in DeviceMetric,
        where: m.product_id == ^product_id and m.timestamp >= ^since and m.key == "mem_size_mb",
        where: fragment("abs(?) < ?", m.value, ^@largest_reading),
        group_by: m.device_id,
        select: %{device_id: m.device_id, ram_mb: fragment("toUInt32(round(argMax(?, ?)))", m.value, m.timestamp)}
      )
      |> maybe_until(opts[:until])

    hourly =
      from(m in DeviceMetric,
        where: m.product_id == ^product_id and m.timestamp >= ^since,
        where: m.key in ^keys and m.key not in ^@size_keys and m.firmware_uuid != "",
        where: fragment("abs(?) < ?", m.value, ^@largest_reading),
        group_by: [m.device_id, m.firmware_uuid, m.key, fragment("toStartOfHour(?)", m.timestamp)],
        select: %{
          device_id: m.device_id,
          firmware_uuid: m.firmware_uuid,
          key: m.key,
          hour: fragment("toStartOfHour(?)", m.timestamp),
          value: fragment("median(?)", m.value)
        }
      )
      |> maybe_until(opts[:until])
      |> maybe_firmware(opts[:group])

    # Without a memory reading a device is grouped with the others that have
    # none (ClickHouse fills an unmatched join with 0).
    from(h in subquery(hourly),
      left_join: r in subquery(memory),
      on: r.device_id == h.device_id,
      select: %{
        device_id: h.device_id,
        firmware_uuid: h.firmware_uuid,
        ram_mb: r.ram_mb,
        key: h.key,
        hour: h.hour,
        value: h.value
      }
    )
    |> maybe_memory(opts[:group])
  end

  defp compared(product, keys), do: Enum.filter(metrics(product), &(&1 in keys))

  defp maybe_until(query, nil), do: query
  defp maybe_until(query, until), do: where(query, [m], m.timestamp < ^until)

  defp maybe_firmware(query, nil), do: query
  defp maybe_firmware(query, {firmware_uuid, _ram_mb}), do: where(query, [m], m.firmware_uuid == ^firmware_uuid)

  defp maybe_memory(query, nil), do: query
  defp maybe_memory(query, {_firmware_uuid, ram_mb}), do: where(query, [_h, r], r.ram_mb == ^ram_mb)

  defp groups(product, since, opts) do
    from(r in subquery(hourly_readings(product, since, opts)),
      group_by: [r.firmware_uuid, r.ram_mb],
      select: %{
        firmware_uuid: r.firmware_uuid,
        ram_mb: r.ram_mb,
        devices: fragment("toUInt32(uniqExact(?))", r.device_id)
      }
    )
    |> AnalyticsRepo.all()
  end

  # Each device, firmware and metric 4 spreads or more from its peers, the
  # way its settings say, in at least half of its hours, with `found?` when
  # its hours past the metric's minimum difference too are at least half:
  # the others are held back by the minimum alone. `:settings` judges in
  # place of the product's own, `:group` keeps to one group, which every
  # statistic is taken within anyway, and `:device_id` to one of its devices
  # once they're scored.
  defp outlying_metrics(product, since, opts) do
    settings = opts[:settings] || settings(product)
    by_key = Map.new(settings, &{&1.key, &1})
    keys = Enum.map(settings, & &1.key)
    highs = Enum.map(settings, &if(OutlierMetric.flags?(&1, :high), do: 1.0, else: 0.0))
    lows = Enum.map(settings, &if(OutlierMetric.flags?(&1, :low), do: 1.0, else: 0.0))
    leasts = Enum.map(settings, &(&1.min_difference || 0.0))

    from(s in subquery(scored(product, since, metrics: keys, group: opts[:group])),
      group_by: [s.device_id, s.firmware_uuid, s.ram_mb, s.key],
      having: count() >= ^@min_hours,
      having:
        (fragment("transform(?, ?, ?, 0.) > 0.5", s.key, ^keys, ^highs) and
           fragment("countIf(? >= ?)", s.score, ^@threshold) >= ^@sustained * count()) or
          (fragment("transform(?, ?, ?, 0.) > 0.5", s.key, ^keys, ^lows) and
             fragment("countIf(? <= ?)", s.score, ^(-@threshold)) >= ^@sustained * count()),
      select: %{
        device_id: s.device_id,
        firmware_uuid: s.firmware_uuid,
        ram_mb: s.ram_mb,
        key: s.key,
        hours: fragment("toUInt32(count())"),
        high:
          fragment(
            "toUInt32(countIf(? >= ? AND ? >= transform(?, ?, ?, 0.)))",
            s.score,
            ^@threshold,
            s.diff,
            s.key,
            ^keys,
            ^leasts
          ),
        low:
          fragment(
            "toUInt32(countIf(? <= ? AND -? >= transform(?, ?, ?, 0.)))",
            s.score,
            ^(-@threshold),
            s.diff,
            s.key,
            ^keys,
            ^leasts
          ),
        value: fragment("median(?)", s.value),
        typical: fragment("median(?)", s.median),
        score: fragment("median(?)", s.score)
      }
    )
    |> maybe_device(opts[:device_id])
    |> AnalyticsRepo.all()
    |> Enum.map(&judged(&1, Map.fetch!(by_key, &1.key)))
  end

  # Which way a row counts and in how many hours, of the ways its settings
  # flag, and whether that's enough.
  defp judged(row, setting) do
    high = if OutlierMetric.flags?(setting, :high), do: row.high, else: 0
    low = if OutlierMetric.flags?(setting, :low), do: row.low, else: 0
    {direction, count} = if high >= low, do: {:high, high}, else: {:low, low}

    Map.merge(row, %{direction: direction, count: count, found?: count >= @sustained * row.hours})
  end

  # Each hour of each device's metrics when at least `min_group/0` of its
  # group reported, beside its group's median that hour: how far from it the
  # reading is (`diff`), and how many spreads that is (`score`). `:metrics`
  # and `:group` are as `hourly_readings/3` takes them.
  defp scored(product, since, opts) do
    keys = Map.keys(@resolution)
    resolutions = Enum.map(keys, &Map.fetch!(@resolution, &1))

    # Each reading next to its group's median that hour, and how many devices
    # that hour's median was taken over.
    with_median =
      from(r in subquery(hourly_readings(product, since, Keyword.take(opts, [:group, :metrics]))),
        select: %{
          device_id: r.device_id,
          firmware_uuid: r.firmware_uuid,
          ram_mb: r.ram_mb,
          key: r.key,
          value: r.value,
          median:
            fragment(
              "medianExact(?) OVER (PARTITION BY ?, ?, ?, ?)",
              r.value,
              r.firmware_uuid,
              r.ram_mb,
              r.key,
              r.hour
            ),
          group_size: fragment("count() OVER (PARTITION BY ?, ?, ?, ?)", r.firmware_uuid, r.ram_mb, r.key, r.hour),
          hour: r.hour
        }
      )

    # The group's median absolute deviation that hour, then the score.
    with_spread =
      from(r in subquery(with_median),
        where: r.group_size >= ^@min_group,
        select: %{
          device_id: r.device_id,
          firmware_uuid: r.firmware_uuid,
          ram_mb: r.ram_mb,
          key: r.key,
          value: r.value,
          median: r.median,
          mad:
            fragment(
              "medianExact(abs(? - ?)) OVER (PARTITION BY ?, ?, ?, ?)",
              r.value,
              r.median,
              r.firmware_uuid,
              r.ram_mb,
              r.key,
              r.hour
            )
        }
      )

    from(r in subquery(with_spread),
      select: %{
        device_id: r.device_id,
        firmware_uuid: r.firmware_uuid,
        ram_mb: r.ram_mb,
        key: r.key,
        value: r.value,
        median: r.median,
        diff: fragment("? - ?", r.value, r.median),
        score:
          fragment(
            "(? - ?) / greatest(? * ?, ? * abs(?), transform(?, ?, ?, 0.), 1e-9)",
            r.value,
            r.median,
            ^@mad_to_sigma,
            r.mad,
            ^@floor_fraction,
            r.median,
            r.key,
            ^keys,
            ^resolutions
          )
      }
    )
  end

  defp maybe_device(query, nil), do: query
  defp maybe_device(query, device_id), do: where(query, [s], s.device_id == ^device_id)

  defp metric(row) do
    %{
      key: row.key,
      direction: row.direction,
      share: row.count / row.hours,
      hours: row.hours,
      value: row.value,
      typical: row.typical,
      score: row.score
    }
  end

  defp devices(_product, []), do: %{}

  defp devices(%Product{id: product_id}, ids) do
    Device
    |> where([d], d.product_id == ^product_id and d.id in ^ids and is_nil(d.deleted_at))
    |> select([d], {d.id, d.identifier})
    |> Repo.all()
    |> Map.new()
  end

  defp firmware_labels(_product, []), do: %{}

  defp firmware_labels(%Product{id: product_id}, uuids) do
    Firmware
    |> where([f], f.product_id == ^product_id and f.uuid in ^uuids)
    |> select([f], {f.uuid, %{version: f.version, platform: f.platform}})
    |> Repo.all()
    |> Map.new()
  end
end
