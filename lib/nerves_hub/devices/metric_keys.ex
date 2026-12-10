defmodule NervesHub.Devices.MetricKeys do
  @moduledoc """
  The metric names each device has reported lately, and the limit on how many.

  A device names its own metrics, and each name it uses is another value in
  ClickHouse's `LowCardinality` key column and another group in any query that
  reads a product's history by name, such as the health profiles page's
  observed ranges. `NervesHub.Devices.Metrics` caps how many names one report
  may carry, but a device that puts a counter or a timestamp into its names
  stays under that cap on every report and still writes new names every time,
  and ClickHouse keeps 30 days of them.

  So a device may hold at most `max_keys_per_device/0` names (50 by default,
  `DEVICE_METRICS_MAX_KEYS_PER_DEVICE`), besides
  `NervesHub.Devices.Metrics.default_metrics/0`, which NervesHubLink sends and
  which are always stored:

    * A name the device already holds is always stored.
    * A new name is stored while the device has room for it, and holds its
      place until the device has gone 30 days without reporting it. By then
      ClickHouse has expired its readings, so it costs those queries nothing.
    * New names past the limit are dropped, in sorted order so a device over
      it keeps the same ones every report, and the rest of the report is
      stored. The drop is logged, at most once an hour per device.

  ## Where the names are kept

  In PostgreSQL, one `NervesHub.Devices.DeviceMetricKey` row per device and
  name, with the day the device last reported it. A row is written when a
  device first reports a name and then on the first report of each day that
  carries it, so a device reporting a stable set costs one write a day, and one
  reporting only the default names costs nothing.

  Reads come from `NervesHub.Devices.MetricKeys.Cache` on the node handling the
  device, so the table is read about once an hour per device rather than once
  per report. An entry can fall behind only when a device's messages move to
  another node and back within its hour; the most that costs is a few names
  past the limit, held like any other until the device goes 30 days without
  reporting them.
  """

  import Ecto.Query

  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.DeviceMetricKey
  alias NervesHub.Devices.MetricKeys.Cache
  alias NervesHub.Devices.Metrics
  alias NervesHub.RateLimit.Metrics, as: RateLimit
  alias NervesHub.Repo

  require Logger

  @default_max_keys_per_device 50

  # How long a name holds its place after its last report: as long as
  # ClickHouse keeps its readings (the `device_metrics` TTL).
  @retention_days 30

  # One log line per device an hour. The bucket refills a token a second and a
  # line takes the whole of it, as `NervesHub.Devices.Metrics` spaces its
  # notifications.
  @log_tokens_per_sec 1
  @log_max_capacity 3600
  @log_token_cost 3600

  @type reading() :: {String.t(), float()}

  @doc """
  How many names a device may hold besides the default ones.
  """
  @spec max_keys_per_device() :: pos_integer()
  def max_keys_per_device() do
    :nerves_hub
    |> Application.get_env(:device_metrics, [])
    |> Keyword.get(:max_keys_per_device, @default_max_keys_per_device)
  end

  @doc """
  How many days a name holds its place after the device last reported it.
  """
  def retention_days(), do: @retention_days

  @doc """
  The readings the device may store, in the order given.

  Gives each new name a place while the device has room, records the day for
  each name it holds, and logs any new names it had no room for. Readings with
  only default names touch nothing.
  """
  @spec admit([reading()], DeviceInfo.t()) :: [reading()]
  def admit(readings, %DeviceInfo{} = device_info) do
    case counted_names(readings) do
      [] ->
        readings

      names ->
        today = Date.utc_today()
        held = held_names(device_info.device_id, today)

        {holding, new} = Enum.split_with(names, &Map.has_key?(held, &1))
        room = max(max_keys_per_device() - map_size(held), 0)
        {admitted, dropped} = new |> Enum.sort() |> Enum.split(room)

        # A name it holds is written again only on the first report of the day
        # that carries it.
        stale = Enum.filter(holding, &Date.before?(Map.fetch!(held, &1), today))

        :ok = touch(device_info.device_id, held, admitted ++ stale, today)
        :ok = log_dropped(device_info, dropped)

        Enum.reject(readings, fn {name, _value} -> name in dropped end)
    end
  end

  @doc """
  The readings whose names the device already holds, or that are default ones,
  in the order given.

  Records nothing. For saying what `admit/2` stored once it has: a webhook
  carries the readings as stored.
  """
  @spec held([reading()], DeviceInfo.t()) :: [reading()]
  def held(readings, %DeviceInfo{} = device_info) do
    case counted_names(readings) do
      [] ->
        readings

      _names ->
        held = held_names(device_info.device_id, Date.utc_today())
        defaults = Metrics.default_metrics()

        Enum.filter(readings, fn {name, _value} -> name in defaults or Map.has_key?(held, name) end)
    end
  end

  # The names in `readings` that count towards the limit.
  defp counted_names(readings) do
    defaults = Metrics.default_metrics()

    for {name, _value} <- readings, name not in defaults, uniq: true, do: name
  end

  # The names the device holds today, each with the day it last reported it.
  # Cached entries are filtered again here because a name can expire while its
  # entry is cached.
  defp held_names(device_id, today) do
    cutoff = Date.add(today, -@retention_days)

    device_id
    |> Cache.fetch(fn -> load(device_id, cutoff) end)
    |> Map.reject(fn {_name, last_reported_on} -> Date.before?(last_reported_on, cutoff) end)
  end

  # The device's rows, less the ones that have expired, which are deleted
  # while we're here: a device whose names keep changing would otherwise keep
  # adding rows for as long as it exists.
  defp load(device_id, cutoff) do
    {held, expired} =
      DeviceMetricKey
      |> where(device_id: ^device_id)
      |> select([k], {k.key, k.last_reported_on})
      |> Repo.all()
      |> Enum.split_with(fn {_name, last_reported_on} -> not Date.before?(last_reported_on, cutoff) end)

    _ =
      if expired != [] do
        DeviceMetricKey
        |> where(device_id: ^device_id)
        |> where([k], k.last_reported_on < ^cutoff)
        |> Repo.delete_all()
      end

    Map.new(held)
  end

  defp touch(_device_id, _held, [] = _names, _today), do: :ok

  # An upsert, so a node that is behind about the device, or a second
  # connection reporting at the same moment, writes the same rows rather than
  # failing.
  defp touch(device_id, held, names, today) do
    rows = for name <- names, do: %{device_id: device_id, key: name, last_reported_on: today}

    {_count, nil} =
      Repo.insert_all(DeviceMetricKey, rows,
        on_conflict: {:replace, [:last_reported_on]},
        conflict_target: [:device_id, :key]
      )

    Cache.put(device_id, Map.merge(held, Map.new(names, &{&1, today})))
  end

  defp log_dropped(_device_info, []), do: :ok

  defp log_dropped(device_info, [example | _rest] = dropped) do
    case RateLimit.hit(
           "metric_keys_device_#{device_info.device_id}",
           @log_tokens_per_sec,
           @log_max_capacity,
           @log_token_cost
         ) do
      {:allow, _count} ->
        Logger.warning(
          "device #{device_info.device_id} in product #{device_info.product_id} holds its limit of " <>
            "#{max_keys_per_device()} metric names, so #{length(dropped)} new ones were not stored, " <>
            "such as #{inspect(example)}"
        )

      {:deny, _ms} ->
        :ok
    end
  end
end
