defmodule NervesHub.Devices.Metrics do
  @moduledoc """
  Device metrics: what a device reports about itself, and what is kept of it.

  Readings are written to ClickHouse as `NervesHub.Devices.DeviceMetric`, via
  `NervesHub.Analytics.Buffer`, and read back for the health tab's charts. The
  latest set of each device is denormalised into PostgreSQL as
  `NervesHub.Devices.DeviceLatestMetrics`, because the devices list has to filter
  on it alongside the rest of a device's state in one query.

  ClickHouse rows carry the firmware the device was running, so a metric can be
  read per release. The PostgreSQL row does not: the latest set is always
  "now", and what the device is running now is on the device row, one join
  away in the same database.

  Every write goes through `record/3`, whichever extension it arrived on, so
  the caps below apply once rather than once per client.

  ## What a report may carry

  Metric names come from the device, and they land in three places that a
  confused client could widen permanently: a `LowCardinality` column in
  ClickHouse, JSONB keys in PostgreSQL, and the advanced-query autosuggest list
  a product's operators read. So a report is trimmed rather than trusted:

    * Names longer than 64 bytes are dropped.
    * At most `:max_keys_per_report` names are kept (20 by default, configurable
      — see `config/config.exs`), taken in sorted order so a device over the
      limit loses the same readings every report rather than an arbitrary
      subset that changes shape between them.
    * Values that are not numbers are dropped.
    * New names past the device's own limit are dropped. Besides
      `default_metrics/0`, a device may hold `:max_keys_per_device` names (50
      by default) at a time, each holding its place until the device has gone
      30 days without reporting it; see `NervesHub.Devices.MetricKeys`. The
      per-report cap bounds one report, and this bounds what a device adds up
      to over ClickHouse's 30 days, which a counter in its names would
      otherwise grow without end.

  In each case the rest of the report is stored — a device that gets one metric
  wrong should not lose the reading it got right. The operator is told about
  over-long names and too many in a report through
  `NervesHub.ProductNotifications`, throttled per device by
  `NervesHub.RateLimit.Metrics` so a permanently broken client costs one
  notification a minute rather than one per report. Names past a device's own
  limit are logged, at most once an hour per device.
  """

  import Ecto.Query

  alias NervesHub.Analytics.Buffer
  alias NervesHub.AnalyticsRepo
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceLatestMetrics
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Devices.MetricKeys
  alias NervesHub.ProductNotifications
  alias NervesHub.RateLimit.Metrics, as: RateLimit
  alias NervesHub.Repo

  @max_key_bytes 64
  @default_max_keys_per_report 20

  # One notification per device per minute, whatever the report. The budget is
  # per device rather than per product: a single broken device in a large fleet
  # should not stop its neighbours' problems being reported.
  #
  # Hammer's token bucket refills a whole number of tokens a second, so a minute
  # is a bucket that takes sixty seconds to fill and a notification that empties
  # it. That spaces notifications a minute after the last one raised, where a
  # fixed one-minute window would let one through either side of the minute
  # boundary, seconds apart.
  @rate_limit_tokens_per_sec 1
  @rate_limit_max_capacity 60
  @rate_limit_token_cost 60

  @default_metrics [
    "cpu_temp",
    "cpu_usage_percent",
    "disk_available_kb",
    "disk_total_kb",
    "disk_used_percentage",
    "load_15min",
    "load_1min",
    "load_5min",
    "mem_size_mb",
    "mem_used_mb",
    "mem_used_percent"
  ]

  def default_metrics(), do: @default_metrics

  @doc """
  A device's readings of one metric over `time_frame`, oldest first.

  `time_frame` is a `{unit, amount}` pair, e.g. `{"hour", 3}`.

  Takes the device rather than its id because the ClickHouse table is sorted
  `(product_id, device_id, key, timestamp)` -- without the product this would
  read every part in every partition instead of one range of one.

  An empty list where the deployment has no ClickHouse. Metric *history* is the
  one thing that needs one; the latest set is in PostgreSQL, so the device page
  still has numbers to show.
  """
  @spec get_device_metrics_by_key(Device.t(), String.t(), {String.t(), pos_integer()}) :: [DeviceMetric.t()]
  def get_device_metrics_by_key(%Device{} = device, key, {time_unit, amount}) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      since = DateTime.add(DateTime.utc_now(), -amount, String.to_existing_atom(time_unit))

      DeviceMetric
      |> where(product_id: ^device.product_id)
      |> where(device_id: ^device.id)
      |> where(key: ^key)
      |> where([m], m.timestamp > ^since)
      |> order_by(asc: :timestamp)
      |> AnalyticsRepo.all()
    else
      []
    end
  end

  @default_report_limit 100

  @typedoc """
  How to narrow a device's metric history in `reports_for_device/2`.

  - `:keys` — only these metric names. Matched as given; a name the device has
    never reported matches nothing.
  - `:since` — reports taken at or after this time (inclusive).
  - `:before` — reports taken strictly before this time (exclusive), so the
    timestamp of the oldest report in a page can be passed straight back as the
    next page's `:before` without repeating it.
  - `:limit` — how many reports to return. Defaults to #{@default_report_limit}.
  - `:order` — `:desc` (newest first, the default) or `:asc`.
  """
  @type report_opt ::
          {:keys, [String.t()] | nil}
          | {:since, DateTime.t() | nil}
          | {:before, DateTime.t() | nil}
          | {:limit, pos_integer()}
          | {:order, :asc | :desc}

  @typedoc """
  One stored report: its readings keyed by name, when the device took them, and
  the firmware it was running (`nil` if the device had reported none).
  """
  @type report :: %{
          timestamp: DateTime.t(),
          firmware_uuid: String.t() | nil,
          metrics: %{String.t() => float()}
        }

  @doc """
  A device's stored metric history as reports, newest first, narrowed by `opts`
  (see `t:report_opt/0`).

  History is a row per reading, but the readings of one report share a
  timestamp, so they are put back together here: a report comes back in the
  shape the device sent it. `:limit` counts reports, not readings, which is
  what lets a caller page by timestamp without a page ever ending partway
  through a report. With `:keys`, each report carries only those readings, and
  a report that carried none of them is left out.

  Reads ClickHouse unconditionally; a caller on a deployment without one should
  check `:analytics_enabled` first, as the API does.
  """
  @spec reports_for_device(Device.t(), [report_opt()]) :: [report()]
  def reports_for_device(%Device{} = device, opts \\ []) do
    order = Keyword.get(opts, :order, :desc)
    limit = Keyword.get(opts, :limit, @default_report_limit)

    readings =
      DeviceMetric
      |> where(product_id: ^device.product_id)
      |> where(device_id: ^device.id)
      |> filter_keys(Keyword.get(opts, :keys))
      |> filter_since(Keyword.get(opts, :since))
      |> filter_before(Keyword.get(opts, :before))

    # Two reads: which reports are in the page, then their readings. Limiting
    # the readings directly would cut the last report short.
    timestamps =
      readings
      |> group_by([m], m.timestamp)
      |> select([m], m.timestamp)
      |> order_by([m], [{^order, m.timestamp}])
      |> limit(^limit)
      |> AnalyticsRepo.all()

    case timestamps do
      [] ->
        []

      [first | _] ->
        last = List.last(timestamps)
        {oldest, newest} = if order == :asc, do: {first, last}, else: {last, first}

        readings
        |> where([m], m.timestamp >= ^oldest and m.timestamp <= ^newest)
        |> order_by([m], [{^order, m.timestamp}, asc: m.key])
        |> select([m], %{timestamp: m.timestamp, key: m.key, value: m.value, firmware_uuid: m.firmware_uuid})
        |> AnalyticsRepo.all()
        |> Enum.chunk_by(& &1.timestamp)
        |> Enum.map(&to_report/1)
    end
  end

  defp filter_keys(query, nil), do: query
  defp filter_keys(query, []), do: query
  defp filter_keys(query, keys), do: where(query, [m], m.key in ^keys)

  defp filter_since(query, nil), do: query
  defp filter_since(query, %DateTime{} = since), do: where(query, [m], m.timestamp >= ^since)

  defp filter_before(query, nil), do: query
  defp filter_before(query, %DateTime{} = before), do: where(query, [m], m.timestamp < ^before)

  defp to_report([%{timestamp: timestamp, firmware_uuid: firmware_uuid} | _] = readings) do
    %{
      timestamp: timestamp,
      firmware_uuid: if(firmware_uuid != "", do: firmware_uuid),
      metrics: Map.new(readings, &{&1.key, &1.value})
    }
  end

  @doc """
  Distinct metric keys reported by devices in the product, sorted.

  Taken from the latest row per device rather than from the history: it feeds
  the advanced-query autosuggest list, which wants the names a product currently
  reports, and one row per device is a small fraction of one row per reading.
  """
  @spec distinct_keys(pos_integer()) :: [String.t()]
  def distinct_keys(product_id) do
    DeviceLatestMetrics
    |> where(product_id: ^product_id)
    |> select([m], fragment("jsonb_object_keys(?)", m.metrics))
    |> distinct(true)
    |> Repo.all()
    |> Enum.sort()
  end

  @doc """
  The device's most recent readings, keyed by metric name, plus a `"timestamp"`.

  Reads the denormalised `device_latest_metrics` row rather than the history, so
  it costs one primary-key lookup and works whether or not this deployment has a
  ClickHouse. An empty map when the device has never reported.
  """
  @spec get_latest_metric_set(pos_integer()) :: map()
  def get_latest_metric_set(device_id) do
    case Repo.get(DeviceLatestMetrics, device_id) do
      nil -> %{}
      %DeviceLatestMetrics{metrics: metrics, reported_at: reported_at} -> Map.put(metrics, "timestamp", reported_at)
    end
  end

  @doc """
  What the fleet's history says about each metric key, across the product's
  devices and ClickHouse's retention (30 days), as

      %{key => %{min: _, max: _, q1: _, median: _, q3: _, p95: _, samples: _, oldest: _}}

  One grouped query; the quantiles are computed by ClickHouse alongside the
  range. The health profiles page shows each metric's median and 95th
  percentile so thresholds get picked against real units rather than
  guesses, and feeds the quartiles to
  `NervesHub.Products.HealthProfiles.suggested_thresholds/1`, which gates on
  `samples` and `oldest`. Callers are expected to check that analytics is
  enabled first.
  """
  def observed_stats(product_id) do
    DeviceMetric
    |> where([dm], dm.product_id == ^product_id)
    |> group_by([dm], dm.key)
    |> select(
      [dm],
      {dm.key,
       %{
         min: min(dm.value),
         max: max(dm.value),
         q1: fragment("quantile(0.25)(?)", dm.value),
         median: fragment("quantile(0.5)(?)", dm.value),
         q3: fragment("quantile(0.75)(?)", dm.value),
         p95: fragment("quantile(0.95)(?)", dm.value),
         samples: count(dm.value),
         oldest: min(dm.timestamp)
       }}
    )
    |> AnalyticsRepo.all()
    |> Map.new()
  end

  @doc """
  How many stored readings each health-profile metric has in its measurement
  windows, and how many of those breach its thresholds — counted by
  ClickHouse, so no raw readings cross the wire. What health evaluation
  judges; the counting semantics are documented on
  `NervesHub.Devices.HealthEvaluation`.

  Takes the profile's regular (non-built-in) metrics and returns
  `%{key => %{warning: {samples, breaching}, alert: {samples, breaching}}}`,
  one map entry per metric, `{0, 0}` where the store holds nothing. Window
  membership is judged on minute buckets (`unix time div 60`), matching the
  evaluation granularity, with `now_minute` the current bucket.

  One query per evaluation, over one scan of the device's rows in the
  longest window, pruned by the table's `(product_id, device_id, key,
  timestamp)` sort key. It runs once per device report, so it is built for
  low fixed cost rather than for scanning:

    * One row per key, `GROUP BY key`, with four `countIf`s however many
      metrics the profile has. Each row's cutoffs, thresholds and direction
      are looked up from parameter arrays with `transform`, so the query
      text is the same size for every profile.
    * `max_threads: 1`. The scan is a few granules, and the thread per core
      ClickHouse would otherwise start for it cost more CPU than the
      counting.

  Together those measured at about half the CPU of the earlier shape (a pair
  of `countIf`s per metric level) on the same data. ClickHouse: callers are
  expected to check that analytics is enabled first.

  `excluded_timestamps` are left out of the count. They are the readings the
  caller holds in hand and counts itself: they may or may not have been
  flushed by the time this runs, and leaving them out here is what makes each
  one count exactly once either way. A report is stored as one row per key at
  one shared timestamp, so its timestamp leaves out exactly that report.
  """
  @spec health_breach_counts(DeviceInfo.t() | map(), [struct()], integer(), [DateTime.t()]) ::
          %{
            optional(String.t()) => %{
              warning: {non_neg_integer(), non_neg_integer()},
              alert: {non_neg_integer(), non_neg_integer()}
            }
          }
  def health_breach_counts(device_info, metrics, now_minute, excluded_timestamps \\ [])

  def health_breach_counts(_device_info, [] = _metrics, _now_minute, _excluded_timestamps), do: %{}

  def health_breach_counts(device_info, metrics, now_minute, excluded_timestamps) do
    params = breach_params(metrics, now_minute)

    counts =
      DeviceMetric
      |> where([dm], dm.product_id == ^device_info.product_id and dm.device_id == ^device_info.device_id)
      |> where([dm], dm.key in ^params.keys)
      |> where([dm], dm.timestamp >= ^params.oldest)
      |> excluding_timestamps(excluded_timestamps)
      |> group_by([dm], dm.key)
      |> select([dm], %{key: dm.key})
      |> select_breach_counts(params)
      |> AnalyticsRepo.all(settings: [max_threads: 1])
      |> Map.new(fn row ->
        {row.key, %{warning: {row.warning_n, row.warning_k}, alert: {row.alert_n, row.alert_k}}}
      end)

    Map.new(params.keys, &{&1, Map.get(counts, &1, %{warning: {0, 0}, alert: {0, 0}})})
  end

  @doc """
  The health level each of a product's devices would have under `metrics`,
  as `%{device_id => level}`: 0 healthy, 1 warning, 2 unhealthy.

  Each metric is judged as `health_breach_counts/4` and
  `NervesHub.Devices.HealthEvaluation` judge one device, and a device takes
  the worst level among its metrics. A device with no readings in any of the
  metrics' windows has no level and is left out. For previewing an unsaved
  health profile, so readings still in the write buffer aren't counted. One
  query; callers are expected to check that analytics is enabled first.
  """
  @spec fleet_health_levels(pos_integer(), [struct()], integer()) :: %{optional(pos_integer()) => 0 | 1 | 2}
  def fleet_health_levels(_product_id, [] = _metrics, _now_minute), do: %{}

  def fleet_health_levels(product_id, metrics, now_minute) do
    params = breach_params(metrics, now_minute)

    counts =
      DeviceMetric
      |> where([dm], dm.product_id == ^product_id)
      |> where([dm], dm.key in ^params.keys)
      |> where([dm], dm.timestamp >= ^params.oldest)
      |> group_by([dm], [dm.device_id, dm.key])
      |> select([dm], %{device_id: dm.device_id})
      |> select_breach_counts(params)

    # A level engages when its window holds a reading and at least half of
    # them breach (`HealthEvaluation`'s counting form of the median).
    from(c in subquery(counts),
      where: c.warning_n > 0 or c.alert_n > 0,
      group_by: c.device_id,
      select: {
        c.device_id,
        fragment(
          "max(multiIf(? > 0 AND 2 * ? >= ?, 2, ? > 0 AND 2 * ? >= ?, 1, 0))",
          c.alert_n,
          c.alert_k,
          c.alert_n,
          c.warning_n,
          c.warning_k,
          c.warning_n
        )
      }
    )
    |> AnalyticsRepo.all()
    |> Map.new()
  end

  # What the breach counting looks each row's key up in: parallel arrays,
  # one entry per metric in the same order (a profile holds a key at most
  # once), and the oldest instant any window reaches.
  defp breach_params(metrics, now_minute) do
    longest_period = metrics |> Enum.flat_map(&[&1.warning_period_seconds, &1.alert_period_seconds]) |> Enum.max()

    %{
      keys: Enum.map(metrics, & &1.key),
      warning_cutoffs: Enum.map(metrics, &(now_minute - minute_span(&1.warning_period_seconds))),
      alert_cutoffs: Enum.map(metrics, &(now_minute - minute_span(&1.alert_period_seconds))),
      # Floats throughout: the adapter types an array parameter from its first
      # element, so one integer threshold leading would make it Array(Int64).
      warning_thresholds: Enum.map(metrics, &:erlang.float(&1.warning_threshold)),
      alert_thresholds: Enum.map(metrics, &:erlang.float(&1.alert_threshold)),
      # 1 where a low reading is the unhealthy one. `nil` (rows from before the
      # operator column existed) reads as :gte, the historical behavior.
      at_or_below: Enum.map(metrics, &if(&1.operator == :lte, do: 1, else: 0)),
      # Scan pruning only; each key's own cutoffs decide membership. The oldest
      # reachable bucket starts at this instant.
      oldest: DateTime.from_unix!((now_minute - minute_span(longest_period)) * 60)
    }
  end

  # How many of a group's readings fall in each level's window, and how many
  # of those breach its threshold: `warning_n`, `warning_k`, `alert_n` and
  # `alert_k`, merged into the query's map select.
  defp select_breach_counts(query, params) do
    %{
      keys: keys,
      warning_cutoffs: warning_cutoffs,
      alert_cutoffs: alert_cutoffs,
      warning_thresholds: warning_thresholds,
      alert_thresholds: alert_thresholds,
      at_or_below: at_or_below
    } = params

    select_merge(query, [dm], %{
      warning_n:
        fragment(
          "countIf(intDiv(toUnixTimestamp(?), 60) > transform(?, ?, ?, 0))",
          dm.timestamp,
          dm.key,
          ^keys,
          ^warning_cutoffs
        ),
      warning_k:
        fragment(
          "countIf(intDiv(toUnixTimestamp(?), 60) > transform(?, ?, ?, 0) AND if(transform(?, ?, ?, 0) = 1, ? <= transform(?, ?, ?, 0.), ? >= transform(?, ?, ?, 0.)))",
          dm.timestamp,
          dm.key,
          ^keys,
          ^warning_cutoffs,
          dm.key,
          ^keys,
          ^at_or_below,
          dm.value,
          dm.key,
          ^keys,
          ^warning_thresholds,
          dm.value,
          dm.key,
          ^keys,
          ^warning_thresholds
        ),
      alert_n:
        fragment(
          "countIf(intDiv(toUnixTimestamp(?), 60) > transform(?, ?, ?, 0))",
          dm.timestamp,
          dm.key,
          ^keys,
          ^alert_cutoffs
        ),
      alert_k:
        fragment(
          "countIf(intDiv(toUnixTimestamp(?), 60) > transform(?, ?, ?, 0) AND if(transform(?, ?, ?, 0) = 1, ? <= transform(?, ?, ?, 0.), ? >= transform(?, ?, ?, 0.)))",
          dm.timestamp,
          dm.key,
          ^keys,
          ^alert_cutoffs,
          dm.key,
          ^keys,
          ^at_or_below,
          dm.value,
          dm.key,
          ^keys,
          ^alert_thresholds,
          dm.value,
          dm.key,
          ^keys,
          ^alert_thresholds
        )
    })
  end

  defp excluding_timestamps(query, []), do: query

  # Padded the way `record/3` pads what it stores, so each one names the
  # stored instant exactly. That also keeps the array parameter a single type:
  # the adapter types the array from its first element.
  defp excluding_timestamps(query, timestamps) do
    timestamps = timestamps |> Enum.map(&with_microsecond_precision/1) |> Enum.uniq()

    where(query, [dm], dm.timestamp not in ^timestamps)
  end

  # Periods are stored in seconds; evaluation granularity is a minute.
  defp minute_span(period_seconds), do: div(period_seconds + 59, 60)

  @doc """
  The longest metric name that will be stored, in bytes.
  """
  def max_key_bytes(), do: @max_key_bytes

  @doc """
  How many metrics one report may carry.
  """
  @spec max_keys_per_report() :: pos_integer()
  def max_keys_per_report() do
    :nerves_hub
    |> Application.get_env(:device_metrics, [])
    |> Keyword.get(:max_keys_per_report, @default_max_keys_per_report)
  end

  @doc """
  Records one report of metrics from one device.

  `timestamp` is when the device took the readings. It defaults to now, which is
  what `NervesHub.Extensions.Health` wants: a 0.0.1 report carries no timestamp
  of its own, so the only one available is the moment it arrived.

  Returns how many readings were stored, which is not necessarily how many were
  sent — see the module documentation for what gets trimmed and why.
  """
  @spec record(DeviceInfo.t(), map(), DateTime.t()) :: {:ok, non_neg_integer()}
  def record(device_info, metrics, timestamp \\ DateTime.utc_now())

  def record(%DeviceInfo{}, metrics, _timestamp) when map_size(metrics) == 0, do: {:ok, 0}

  def record(%DeviceInfo{} = device_info, metrics, %DateTime{} = timestamp) do
    timestamp = with_microsecond_precision(timestamp)

    readings =
      metrics
      |> Enum.flat_map(&normalize/1)
      |> reject_oversized_keys(device_info)
      |> cap_key_count(device_info)
      |> MetricKeys.admit(device_info)

    :ok = write_analytics(device_info, readings, timestamp)
    :ok = write_latest(device_info, readings, timestamp)

    {:ok, length(readings)}
  end

  @doc """
  The readings `record/3` kept from `metrics`, as `%{name => float}`.

  Records nothing and raises none of the notifications `record/3` raises for
  what it drops: this is for passing a report on (to a webhook) as it was
  stored. Call it after `record/3`: a new name is kept if `record/3` gave it a
  place, so asking first would leave it out.
  """
  @spec storable(DeviceInfo.t(), term()) :: %{optional(String.t()) => float()}
  def storable(%DeviceInfo{} = device_info, metrics) when is_map(metrics) do
    metrics
    |> Enum.flat_map(&normalize/1)
    |> Enum.filter(fn {key, _value} -> byte_size(key) <= @max_key_bytes end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.take(max_keys_per_report())
    |> MetricKeys.held(device_info)
    |> Map.new()
  end

  def storable(%DeviceInfo{}, _not_a_map), do: %{}

  # Both PostgreSQL columns are `:utc_datetime_usec`, and the rows are written
  # with `insert_all`/`insert!`, which dump straight to the database rather than
  # casting -- so a `DateTime` carrying anything less than microsecond precision
  # is rejected. Devices and callers hand over whatever precision they happen to
  # have, so it is padded here, once, and the same value goes to all three
  # stores.
  defp with_microsecond_precision(%DateTime{microsecond: {value, _precision}} = timestamp) do
    %{timestamp | microsecond: {value, 6}}
  end

  # `{key, value}` as the device sent it, into `{key, float}` or nothing.
  #
  # Spaces are stripped rather than rejected, which is what the PostgreSQL
  # schema did before this and what devices in the field are written against.
  # A non-numeric value is dropped silently: unlike an over-long name it is a
  # single bad reading rather than a client that will keep doing it, and the
  # health tab has always simply not drawn it.
  defp normalize({key, value}) when is_binary(key) do
    case to_float(value) do
      {:ok, float} -> [{String.replace(key, " ", ""), float}]
      :error -> []
    end
  end

  defp normalize(_pair), do: []

  defp to_float(value) when is_float(value), do: {:ok, value}
  defp to_float(value) when is_integer(value), do: {:ok, value * 1.0}
  defp to_float(_value), do: :error

  defp reject_oversized_keys(readings, device_info) do
    {kept, oversized} = Enum.split_with(readings, fn {key, _value} -> byte_size(key) <= @max_key_bytes end)

    _ =
      case oversized do
        [] ->
          :ok

        [{example, _value} | _rest] ->
          notify(device_info, fn ->
            ProductNotifications.create_oversized_metric_keys_notification!(
              device_info,
              example,
              length(oversized),
              @max_key_bytes
            )
          end)
      end

    kept
  end

  defp cap_key_count(readings, device_info) do
    max_keys = max_keys_per_report()

    if length(readings) <= max_keys do
      readings
    else
      _ =
        notify(device_info, fn ->
          ProductNotifications.create_too_many_metrics_notification!(device_info, length(readings), max_keys)
        end)

      # Sorted before the cap, so the same readings survive every report. Taking
      # whatever the map happened to enumerate first would give a chart that
      # stops and starts for no reason the operator can see.
      readings
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.take(max_keys)
    end
  end

  # Both notifications cost a PostgreSQL upsert and a broadcast, and a client
  # that gets this wrong gets it wrong on every report forever. The dedup on
  # `{product_id, event_key}` keeps the table from growing; this keeps the
  # writes off the metrics path.
  defp notify(device_info, build) do
    case RateLimit.hit(
           "device_#{device_info.device_id}",
           @rate_limit_tokens_per_sec,
           @rate_limit_max_capacity,
           @rate_limit_token_cost
         ) do
      {:allow, _count} ->
        _ = build.()
        :ok

      {:deny, _ms} ->
        :ok
    end
  end

  defp write_analytics(_device_info, [], _timestamp), do: :ok

  # `Buffer.insert/2` is a cast to a named process, and the buffers are only
  # started where there is a ClickHouse to write to. Gated explicitly rather
  # than relying on a cast to a missing name quietly succeeding, so that a
  # deployment without analytics is a decision this code made.
  defp write_analytics(device_info, readings, timestamp) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      firmware_uuid = firmware_uuid(device_info)

      Enum.each(readings, fn {key, value} ->
        Buffer.insert(
          DeviceMetric,
          DeviceMetric.changeset(%{
            timestamp: timestamp,
            org_id: device_info.org_id,
            product_id: device_info.product_id,
            device_id: device_info.device_id,
            key: key,
            value: value,
            firmware_uuid: firmware_uuid
          })
        )
      end)
    end

    :ok
  end

  # Read from the connection rather than asked for, because the device does not
  # send it and does not need to: `DeviceInfo` carries the firmware the device
  # reported on join, and it is refreshed when the device reports new metadata,
  # so it is right for as long as the connection lives. A firmware update
  # reboots the device, which is a new connection.
  #
  # Empty string for a device that has not reported firmware metadata, matching
  # `NervesHub.ErrorReports`. `LowCardinality` has no null to speak of, and an
  # empty string groups as its own bucket rather than pretending to be a
  # release.
  defp firmware_uuid(%DeviceInfo{firmware_metadata: %{uuid: uuid}}) when is_binary(uuid), do: uuid
  defp firmware_uuid(_device_info), do: ""

  defp write_latest(_device_info, [], _timestamp), do: :ok

  # Replaces the device's row outright rather than merging into it: the latest
  # set is what one report said, and a key the device has stopped reporting
  # should stop being shown rather than linger at whatever it last was.
  #
  # The `WHERE` on the upsert is what makes an out-of-order report harmless. A
  # batched report can carry readings older than ones already stored -- a device
  # that buffered across a disconnect sends them on reconnect -- and without
  # this the last message to arrive would win rather than the latest reading.
  defp write_latest(device_info, readings, timestamp) do
    row = %{
      device_id: device_info.device_id,
      product_id: device_info.product_id,
      metrics: Map.new(readings),
      reported_at: timestamp
    }

    on_conflict =
      DeviceLatestMetrics
      |> update([m],
        set: [metrics: fragment("EXCLUDED.metrics"), reported_at: fragment("EXCLUDED.reported_at")]
      )
      |> where([m], fragment("EXCLUDED.reported_at") >= m.reported_at)

    # `insert_all` rather than `insert!`: the `WHERE` above means the upsert
    # writes no row when the report is older than what is stored, and `insert!`
    # reads that as an `Ecto.StaleEntryError`. Declining the write is the whole
    # point of the clause, so it has to be an ordinary outcome -- which for
    # `insert_all` is a count of zero.
    {_written, nil} = Repo.insert_all(DeviceLatestMetrics, [row], on_conflict: on_conflict, conflict_target: :device_id)

    :ok
  end
end
