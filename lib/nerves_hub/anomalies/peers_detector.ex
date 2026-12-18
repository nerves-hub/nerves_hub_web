defmodule NervesHub.Anomalies.PeersDetector do
  @moduledoc """
  The peers detector: a device's metric far from those of the devices like
  it, kept as anomaly episodes so the devices list can count and filter them
  as it does every other reason a device needs attention.

  Who a device's peers are, and what counts as far from them, is
  `NervesHub.Insights.Outliers`: the devices on the same firmware build with
  the same amount of memory, compared hour by hour over the last day. This
  runs `Outliers.find/3` once an hour (`NervesHub.Workers.CheckPeers`) and
  turns what it finds into episodes:

    * a device and metric found, with nothing open, is **suspected**, from
      the hour it was first found;
    * found again a day after that, it's **confirmed**: it has been unlike
      its peers for a day, and the devices list no longer shows it under
      "Not confirmed yet";
    * found on other firmware than the episode's, it ends `:reset` and a new
      one is raised in its new group;
    * no longer found, it ends `:reset` when its readings are on other
      firmware, and `:recovered` otherwise;
    * on a metric the product no longer compares, or the other way from one
      it now flags only higher or only lower, it ends `:switched_off`;
    * no longer found only because the metric's minimum difference was
      raised above what its episode last passed, it ends `:switched_off`
      too: the device didn't move, the setting did. Still 4 spreads out
      under a minimum that wasn't raised, it moved closer, and ends
      `:recovered`;
    * found or not, it ends `:offline` once the device has sent no reading in
      2 hours, and nothing is raised for a device that quiet. `find/3` looks
      back a day, so it goes on finding a device for hours after it stops;
    * one a person dismissed raises nothing new for its device and metric
      until a check that doesn't find it while the device is reporting, or
      finds it on other firmware than it was dismissed on, since its peers
      are then other devices. The dismissal is cleared
      (`Anomalies.clear_outliers/2`), and a device found on other
      firmware is judged afresh in the same check.

  An episode's range is its group's: `typical` is the group's median and
  `usual_low` to `usual_high` how far from it a device can sit before it
  counts as far out (`Outliers`' threshold of 4 spreads either side). Its
  `latest` is the device's median over the day, and `direction` says whether
  it's above (`:up`) or below (`:down`) its peers. The metadata keeps what
  the devices list shows of it: the metric's family, the group's memory size,
  firmware and device count, the score, share and hours from
  `Outliers.find/3` (`as_outlier/1` puts them back together), and the
  metric's settings it last passed (`setting`: direction and minimum
  difference), which its row names.

  It writes through `NervesHub.Anomalies`, as the basic detector does, so a
  product whose anomalies are off is never judged. Unlike the basic
  detector's, its episodes write no Activity entries, and the Health tab
  leaves them out: it shows the device beside its peers itself
  (`Outliers.compare/3`).
  """

  import Ecto.Query

  alias NervesHub.AnalyticsRepo
  alias NervesHub.Anomalies
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Insights.OutlierMetric
  alias NervesHub.Insights.Outliers
  alias NervesHub.Products.Product

  require Logger

  @detector "peers"
  @version "1"

  # Checks run hourly, and the run a day later can start a few seconds before
  # the day is up, so it confirms within half an hour of it.
  @confirm_after_minutes 24 * 60 - 30
  @offline_after_hours 2

  # `Outliers`' threshold: how many spreads from its group's median a reading
  # has to be to count as far out.
  @threshold 4.0

  @doc "The detector's name, as each of its records gives it."
  @spec detector() :: String.t()
  def detector(), do: @detector

  @doc "The version of its rules, which goes up with any change to them."
  @spec version() :: String.t()
  def version(), do: @version

  @doc """
  Compares a product's devices with their peers as of `now`, and raises,
  confirms and ends its episodes to match.

  Returns how many it raised, confirmed, ended and checked, and how many
  dismissals it cleared. Returns
  `{:error, :not_found}` for a missing or deleted product, or else the error
  ClickHouse gave. Where outliers are off for the product or the platform,
  analytics included (`Outliers.enabled?/1`), it reads nothing and ends the
  product's open episodes `:switched_off`.
  """
  @spec check(pos_integer(), DateTime.t()) :: {:ok, map()} | {:error, term()}
  def check(product_id, now \\ DateTime.utc_now()) do
    now = DateTime.truncate(now, :second)

    with {:ok, product} <- Anomalies.get_product(product_id) do
      check_product(product, Outliers.enabled?(product), now)
    end
  end

  # With outliers switched off for the product or the platform, nothing is
  # compared, and the episodes still open end.
  defp check_product(product, false = _outliers?, _now) do
    with {:ok, ended} <- Anomalies.end_peers(product),
         do: {:ok, %{raised: 0, confirmed: 0, ended: ended, checked: 0, cleared: 0}}
  end

  # An episode on a metric the product no longer compares ends switched
  # off first: `find/3` reads only the metrics compared, so it would
  # otherwise end as recovered.
  defp check_product(product, true = _outliers?, now) do
    with {:ok, switched_off} <- Anomalies.end_peers_not_compared(product),
         {:ok, found, held_back} <- find(product, now),
         open = Anomalies.open_for_product(product.id, @detector),
         {:ok, counts} <- judge(product, {found, held_back}, open, Anomalies.dismissed_outliers(product.id), now) do
      {:ok, Map.update!(counts, :ended, &(&1 + switched_off))}
    end
  end

  defp judge(product, {found, held_back}, open, dismissed, now) do
    device_ids =
      Enum.uniq(
        Enum.map(open, & &1.device_id) ++ Enum.map(Map.keys(found), &elem(&1, 0)) ++ Enum.map(dismissed, & &1.device_id)
      )

    with {:ok, last} <- last_readings(product, device_ids, now) do
      {back, still_dismissed} = Enum.split_with(dismissed, &back_with_peers?(&1, found, last, now))
      cleared = back |> Enum.map(& &1.id) |> Anomalies.clear_outliers(now)
      counts = judge_all(product, {found, held_back}, open, still_dismissed, last, now)
      {:ok, Map.put(counts, :cleared, cleared)}
    end
  end

  # A dismissed outlier no longer found, on a device still reporting, is
  # back with its peers. One found on other firmware than it was dismissed
  # on has new peers, so the dismissal no longer stands, as an open
  # episode ends `:reset` there.
  defp back_with_peers?(dismissed, found, last, now) do
    case Map.get(found, {dismissed.device_id, dismissed.key}) do
      nil -> not silent?(Map.get(last, dismissed.device_id), now)
      entry -> entry.firmware_uuid != dismissed.firmware_uuid
    end
  end

  # Each device and metric `Outliers.find/3` finds, with what an episode
  # keeps of it, and each it holds back by the metric's minimum difference
  # alone, with the metric's settings.
  defp find(product, now) do
    found = Outliers.find(product, Outliers.default_period(), now)
    sizes = Map.new(found.groups, &{{&1.firmware_uuid, &1.ram_mb}, &1.devices})
    settings = Map.new(Outliers.settings(product), &{&1.key, &1})

    entries =
      Map.new(
        for device <- found.devices, metric <- device.metrics do
          {{device.id, metric.key},
           %{
             metric: metric,
             setting: Map.fetch!(settings, metric.key),
             firmware_uuid: device.firmware_uuid,
             firmware: device.firmware,
             ram_mb: device.ram_mb,
             group_devices: Map.get(sizes, {device.firmware_uuid, device.ram_mb}, 0)
           }}
        end
      )

    held_back = Map.new(found.held_back, fn {_device_id, key} = series -> {series, Map.fetch!(settings, key)} end)

    {:ok, entries, held_back}
  rescue
    error in [Ch.Error, DBConnection.ConnectionError] -> {:error, error}
  end

  # When each device with an episode, or found, last reported, and on what
  # firmware: one no longer found is told apart from one that recovered, and
  # one found from readings hours old has stopped reporting.
  defp last_readings(_product, [], _now), do: {:ok, %{}}

  defp last_readings(%Product{id: product_id}, device_ids, now) do
    since = DateTime.add(now, -Outliers.period_hours(Outliers.default_period()), :hour)

    from(m in DeviceMetric,
      where: m.product_id == ^product_id and m.device_id in ^device_ids and m.timestamp >= ^since,
      where: m.firmware_uuid != "",
      group_by: m.device_id,
      select:
        {m.device_id, %{at: max(m.timestamp), firmware_uuid: fragment("argMax(?, ?)", m.firmware_uuid, m.timestamp)}}
    )
    |> AnalyticsRepo.all()
    |> Map.new()
    |> then(&{:ok, &1})
  rescue
    error in [Ch.Error, DBConnection.ConnectionError] -> {:error, error}
  end

  defp judge_all(product, {found, held_back}, open, dismissed, last, now) do
    outcomes =
      open
      |> Enum.map(fn anomaly ->
        series = {anomaly.device_id, anomaly.key}

        entry =
          case Map.fetch(held_back, series) do
            {:ok, setting} -> {:held_back, setting}
            :error -> Map.get(found, series)
          end

        {anomaly, judge_open(anomaly, entry, Map.get(last, anomaly.device_id), now)}
      end)
      |> apply_all()

    counts =
      Enum.reduce(outcomes, %{raised: 0, confirmed: 0, ended: 0, checked: 0}, fn
        {_anomaly, :skipped}, counts -> counts
        {_anomaly, outcome}, counts -> Map.update!(counts, outcome, &(&1 + 1))
      end)

    # Every series whose episode didn't end, one that couldn't be updated
    # included, so nothing new is raised beside it, and every one a person
    # dismissed that hasn't been back with its peers since.
    still_open =
      for {anomaly, outcome} <- outcomes, outcome != :ended, into: MapSet.new(), do: {anomaly.device_id, anomaly.key}

    still_open = Enum.into(dismissed, still_open, &{&1.device_id, &1.key})

    raising =
      for {{device_id, key} = series, entry} <- found,
          not MapSet.member?(still_open, series),
          not silent?(Map.get(last, device_id), now),
          do: new_attrs(device_id, key, entry, now)

    raised =
      product.id
      |> Anomalies.suspect_all(raising)
      |> Enum.count(fn
        {:ok, _anomaly} ->
          true

        {:error, reason} when reason in [:already_open, :off, :not_found] ->
          false

        {:error, error} ->
          Logger.warning("[PeersDetector] couldn't raise an anomaly: #{inspect(error)}")
          false
      end)

    Map.put(counts, :raised, raised)
  end

  @doc """
  What to do with an open episode: `{:finish, reason, attrs}`, `{:confirm, attrs}` or `{:check, attrs}`.

  `entry` is what `Outliers.find/3` found of its device and metric now, nil
  if nothing, or `{:held_back, setting}` when it's still 4 spreads from its
  peers but not by the metric's minimum difference, `setting` being the
  metric's settings now. `last` is when the device last reported and on
  what firmware, nil if not in the last day. `:finish` ends the episode,
  `:confirm` confirms it, and `:check` records what was found. A device that
  has stopped reporting ends `:offline`, found or not, and one held back by
  a minimum raised since the episode last passed it ends `:switched_off`.
  """
  @spec judge_open(map(), map() | {:held_back, OutlierMetric.t()} | nil, map() | nil, DateTime.t()) ::
          {:finish, :offline | :reset | :recovered | :switched_off, map()} | {:confirm, map()} | {:check, map()}
  def judge_open(anomaly, {:held_back, %OutlierMetric{} = setting}, last, now) do
    if not silent?(last, now) and last.firmware_uuid == anomaly.firmware_uuid and raised?(anomaly, setting),
      do: {:finish, :switched_off, %{ended_at: now}},
      else: judge_open(anomaly, nil, last, now)
  end

  def judge_open(anomaly, %{firmware_uuid: firmware_uuid} = entry, last, now) do
    cond do
      silent?(last, now) ->
        {:finish, :offline, %{ended_at: offline_at(anomaly, last)}}

      firmware_uuid != anomaly.firmware_uuid ->
        {:finish, :reset, %{ended_at: now}}

      anomaly.stage == :suspected and DateTime.diff(now, anomaly.started_at, :minute) >= @confirm_after_minutes ->
        {:confirm, anomaly |> seen(entry, now) |> Map.put(:confirmed_at, now)}

      true ->
        {:check, seen(anomaly, entry, now)}
    end
  end

  def judge_open(anomaly, nil, last, now) do
    cond do
      silent?(last, now) ->
        {:finish, :offline, %{ended_at: offline_at(anomaly, last)}}

      last.firmware_uuid != anomaly.firmware_uuid ->
        {:finish, :reset, %{ended_at: now}}

      true ->
        {:finish, :recovered, %{ended_at: now}}
    end
  end

  # Whether the metric's minimum difference is now above the one the episode
  # last passed. An episode raised before settings were kept passed none.
  defp raised?(anomaly, %OutlierMetric{min_difference: least}) do
    passed = get_in(Map.get(anomaly, :metadata) || %{}, ["setting", "min_difference"]) || 0.0
    (least || 0.0) > passed
  end

  # Whether a device has sent no reading in `@offline_after_hours`: none in
  # the last day is nil.
  defp silent?(nil, _now), do: true
  defp silent?(%{at: at}, now), do: DateTime.diff(now, to_datetime(at), :hour) >= @offline_after_hours

  # When the device's last reading was, or when the episode began if that
  # was later: `Outliers.find/3` looks back a day, so an episode can be
  # raised hours after the device's last reading.
  defp offline_at(anomaly, nil), do: anomaly.latest_at
  defp offline_at(anomaly, last), do: Enum.max([to_datetime(last.at), anomaly.started_at], DateTime)

  # Each open episode with its outcome. A run's checks, confirmations and
  # endings are each written together (`Anomalies.record_checks/1`,
  # `confirm_all/1`, `finish_all/1`), so a run that changes many episodes
  # takes no more queries than one that changes a few.
  defp apply_all(judged) do
    checks = for {anomaly, {:check, attrs}} <- judged, do: {anomaly.id, attrs}
    confirmations = for {anomaly, {:confirm, attrs}} <- judged, do: {anomaly.id, attrs}
    endings = for {anomaly, {:finish, reason, attrs}} <- judged, do: {anomaly.id, reason, attrs}

    results =
      checks
      |> Anomalies.record_checks()
      |> Map.merge(Anomalies.confirm_all(confirmations))
      |> Map.merge(Anomalies.finish_all(endings))

    Enum.map(judged, fn {anomaly, judgement} ->
      {anomaly, outcome(Map.fetch!(results, anomaly.id), outcome_of(judgement))}
    end)
  end

  defp outcome_of({:check, _attrs}), do: :checked
  defp outcome_of({:confirm, _attrs}), do: :confirmed
  defp outcome_of({:finish, _reason, _attrs}), do: :ended

  # An episode that ended while the check ran is no longer open, which isn't
  # a failure.
  defp outcome({:ok, _anomaly}, outcome), do: outcome
  defp outcome({:error, :not_found}, _outcome), do: :skipped

  defp outcome({:error, error}, _outcome) do
    Logger.warning("[PeersDetector] couldn't update an anomaly: #{inspect(error)}")
    :skipped
  end

  # What a new episode records of a device and metric found far from its
  # peers.
  defp new_attrs(device_id, key, entry, now) do
    %{metric: metric} = entry
    {low, high} = range(metric)

    %{
      device_id: device_id,
      key: key,
      direction: direction(metric),
      detector: @detector,
      detector_version: @version,
      started_at: now,
      detected_at: now,
      usual_low: low,
      typical: metric.typical,
      usual_high: high,
      latest: metric.value,
      latest_at: now,
      peak: metric.value,
      last_outside_at: now,
      firmware_uuid: entry.firmware_uuid,
      metadata: metadata(entry)
    }
  end

  # What a check records of an episode found again: its latest median, the
  # furthest it has been from its peers, and what `Outliers` scored it.
  defp seen(anomaly, %{metric: metric} = entry, now) do
    peak =
      case anomaly.direction do
        :down -> min(anomaly.peak, metric.value)
        _up -> max(anomaly.peak, metric.value)
      end

    %{
      latest: metric.value,
      latest_at: now,
      peak: peak,
      last_outside_at: now,
      metadata: metadata(entry)
    }
  end

  defp metadata(%{metric: metric} = entry) do
    %{
      "family" => Outliers.family(metric.key),
      "score" => metric.score,
      "share" => metric.share,
      "hours" => metric.hours,
      "ram_mb" => entry.ram_mb,
      "group_devices" => entry.group_devices,
      "version" => entry.firmware && entry.firmware.version,
      "platform" => entry.firmware && entry.firmware.platform,
      "setting" => %{
        "direction" => Atom.to_string(entry.setting.direction),
        "min_difference" => entry.setting.min_difference
      }
    }
  end

  defp direction(%{direction: :low}), do: :down
  defp direction(_high), do: :up

  # How far from its group's median a reading can sit before it counts as far
  # out. The spread isn't kept by `Outliers.find/3`, but its score is the
  # distance in spreads.
  defp range(%{value: value, typical: typical, score: score}) do
    spread = if abs(score) > 0, do: abs(value - typical) / abs(score), else: 0.0
    {typical - @threshold * spread, typical + @threshold * spread}
  end

  @doc """
  A device's open peers episodes as `Outliers.find/3` gives a device, or nil for none.

  For the devices list's rows and peek: the metrics furthest out first, the
  firmware and memory size of the group, and the group's size in
  `group.devices`.
  """
  @spec as_outlier([map()]) :: map() | nil
  def as_outlier([]), do: nil

  def as_outlier([first | _rest] = anomalies) do
    metadata = first.metadata || %{}
    firmware = metadata_firmware(metadata)
    ram_mb = metadata["ram_mb"] || 0
    firmware_uuid = first.firmware_uuid || ""

    %{
      id: first.device_id,
      firmware_uuid: firmware_uuid,
      firmware: firmware,
      ram_mb: ram_mb,
      started_at: anomalies |> Enum.map(& &1.started_at) |> Enum.min(DateTime),
      confirmed?: Enum.any?(anomalies, &(&1.stage == :confirmed)),
      group: %{
        firmware_uuid: firmware_uuid,
        firmware: firmware,
        ram_mb: ram_mb,
        devices: metadata["group_devices"] || 0,
        compared?: true
      },
      metrics: anomalies |> Enum.map(&as_metric/1) |> Enum.sort_by(&(-abs(&1.score)))
    }
  end

  defp metadata_firmware(%{"version" => version} = metadata) when is_binary(version),
    do: %{version: version, platform: metadata["platform"]}

  defp metadata_firmware(_metadata), do: nil

  # An episode as one of `Outliers.find/3`'s metrics.
  defp as_metric(anomaly) do
    metadata = anomaly.metadata || %{}

    %{
      key: anomaly.key,
      direction: if(anomaly.direction == :down, do: :low, else: :high),
      share: metadata["share"] || 1.0,
      hours: metadata["hours"] || 0,
      value: anomaly.latest,
      typical: anomaly.typical,
      score: metadata["score"] || 0.0
    }
  end

  defp to_datetime(%DateTime{} = at), do: DateTime.truncate(at, :second)
  defp to_datetime(%NaiveDateTime{} = at), do: at |> DateTime.from_naive!("Etc/UTC") |> DateTime.truncate(:second)
end
