defmodule NervesHub.Devices.HealthEvaluation do
  @moduledoc """
  Judges a device's health against its product's profile, as each metric
  report arrives — on the `metrics` extension or the `health` extension,
  both of which store through `NervesHub.Devices.Metrics.record/3` and
  judge through here. The judgement itself is stateless, and runs per
  report, but not in the call that delivered the report: that call is what
  the process holding the device's connection waits on, so the report queues
  its evaluation on `NervesHub.Devices.HealthEvaluation.Queue` and returns.

  ## The counting semantic

  Status never needs a median's value, only which side of a threshold it
  sits, and "median >= T" is "at least half the window's samples are at or
  over T". So a level engages when its window holds at least one sample and
  at least half of them breach the threshold in the metric's unhealthy
  direction — the discrete-median reading of "the median reaches the
  threshold", which keeps the median's robustness: one absurd glitch
  reading is one vote, not a value that can drag anything. Windows are
  judged on minute buckets (unix time div 60), the evaluation granularity;
  measurement periods round up to whole minutes.

  Counting is ClickHouse's home turf, so the store is never asked for raw
  readings: `Metrics.health_breach_counts/3` returns, per metric and level,
  how many samples the window holds and how many breach — one aggregate
  query per evaluation. The judgement over those counts is a handful of
  pure functions here.

  ## Readings in hand

  `record/3` buffers its ClickHouse write, so the freshest samples are the
  ones the store cannot serve yet. The report's own readings are therefore
  counted in hand (`count_samples/3`) and merged with the stored counts —
  do not reintroduce "write then read back". Batched readings carry device
  timestamps and are bucketed where they belong, so a device reporting late
  lands its catch-up data in the right minutes.

  Whether the buffer has flushed them by the time the store is asked is not
  something this module can know: evaluation is queued, and may run well
  after the report. So the stored count leaves out the in-hand readings'
  timestamps, and each reading counts exactly once, from the hand.

  Without ClickHouse there is no history to window, so evaluation falls
  back to the legacy instantaneous check against the report itself, in
  `NervesHub.Devices.HealthStatus` — as does a device whose product has no
  profile (backfill not run).

  ## Threshold detections

  Each metric over a threshold also has an open threshold detection, which
  `NervesHub.HealthDetections.ThresholdDetector` opens, moves between levels
  and ends as the verdicts change, written in the transaction that saves the
  verdict. Disconnects, the built-in, has none. They count toward nothing
  yet: the status stored here is still the one judged here.
  """

  alias NervesHub.Analytics.Buffer
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Devices.DeviceHealthHistory
  alias NervesHub.Devices.Health
  alias NervesHub.Devices.HealthStatus
  alias NervesHub.Devices.Metrics
  alias NervesHub.Extensions.PubSub, as: ExtensionsPubSub
  alias NervesHub.HealthDetections.ThresholdDetector
  alias NervesHub.Helpers.Logging
  alias NervesHub.Integrations
  alias NervesHub.Products.HealthProfile
  alias NervesHub.Products.HealthProfileMetric
  alias NervesHub.Products.HealthProfiles
  alias NervesHub.Repo
  alias NervesHub.Webhooks.Payloads

  require Logger

  @type status() :: :unknown | :healthy | :warning | :unhealthy
  @type reasons() :: %{warning: map(), unhealthy: map()} | nil

  @typedoc "A reading in hand: not yet readable from the store."
  @type sample() :: {key :: String.t(), DateTime.t(), value :: number()}

  @typedoc "Per metric key and level: samples in the window, samples breaching the threshold."
  @type counts() :: %{
          optional(String.t()) => %{
            warning: {non_neg_integer(), non_neg_integer()},
            alert: {non_neg_integer(), non_neg_integer()}
          }
        }

  @type judgement() :: :unknown | :healthy | {:warning | :unhealthy, key :: String.t(), reason :: map()}

  @doc """
  Health status and reasons for the device described by `device_info` (a
  `NervesHub.DeviceLink.DeviceInfo`), judging the stored history plus the
  `in_hand_samples` that just arrived and are still in the write buffer.
  """
  @spec evaluate(struct() | map(), [sample()]) :: {status(), reasons()}
  def evaluate(device_info, in_hand_samples) do
    {status, reasons, _thresholds} = judge(device_info, in_hand_samples)
    {status, reasons}
  end

  # The verdict, and how each metric of the profile was judged, for its
  # threshold detections. Built-ins have none.
  defp judge(device_info, in_hand_samples) do
    with true <- Application.get_env(:nerves_hub, :analytics_enabled, false),
         %HealthProfile{} = profile <- HealthProfiles.resolve(device_info) do
      now_minute = minute(DateTime.utc_now())
      regular = Enum.reject(profile.metrics, & &1.built_in)

      # The in-hand readings are left out of the stored count and counted from
      # the hand, so each one counts once whether or not it has been flushed.
      in_hand_timestamps = for {_key, timestamp, _value} <- in_hand_samples, uniq: true, do: timestamp

      counts =
        merge_counts(
          Metrics.health_breach_counts(device_info, regular, now_minute, in_hand_timestamps),
          count_samples(regular, in_hand_samples, now_minute)
        )

      judgements = judge_metrics(regular, counts)

      {status, reasons} =
        judgements
        |> Enum.concat(built_in_judgements(profile, device_info))
        |> summarize()

      {status, reasons, thresholds(regular, judgements)}
    else
      _no_clickhouse_or_no_profile -> legacy(in_hand_samples)
    end
  end

  @doc """
  Evaluate, then persist the verdict as the device's `device_health` row and
  broadcast it. The row is the current verdict alone — one per device,
  replaced in place; alarms and metadata went to their own homes, and the
  readings live in ClickHouse.

  The threshold detections the verdict opens, moves or ends are written in
  the same transaction. A verdict that has not moved since the last report
  writes nothing: the steady state, which is nearly every report, costs a
  read of the device's open threshold detections and one statement that
  touches no rows.
  """
  @spec evaluate_and_save(struct() | map(), [sample()]) :: :ok | :error
  def evaluate_and_save(device_info, in_hand_samples) do
    {status, reasons, thresholds} = judge(device_info, in_hand_samples)

    device_health = %{
      "device_id" => device_info.device_id,
      "status" => status,
      "status_reasons" => reasons
    }

    previous = previous_status_if_wanted(device_info)

    case save(device_info, device_health, thresholds) do
      {:ok, saved} ->
        # A row rather than `:unchanged` means the verdict actually moved, or
        # this is the device's first — which is exactly the edge the history
        # records.
        :ok = record_transition(device_info, saved)

        :ok = dispatch_status_change(device_info, previous, saved)

        # Broadcast either way: this says a report landed, not that the verdict
        # moved. It is what refreshes the readings, the charts and the metadata
        # on an open device page, and those change on every report even when
        # the status does not.
        :ok = ExtensionsPubSub.broadcast_report(device_info.device_id, "health_check_report", %{})

      {:error, error} ->
        Logger.warning("Failed to save health check data: #{inspect(error)}")
        Logging.log_to_sentry(device_info, "[HealthEvaluation] Failed to save health check data.")
        :error
    end
  end

  # A verdict that changes no threshold detection is saved alone, as it was
  # before detections, so the steady state opens no transaction.
  defp save(device_info, device_health, thresholds) do
    case ThresholdDetector.changes(device_info, thresholds) do
      [] ->
        Health.save_device_health(device_health)

      changes ->
        Repo.transact(fn ->
          with {:ok, saved} <- Health.save_device_health(device_health) do
            :ok = ThresholdDetector.write(device_info, changes, DateTime.utc_now(:second))
            {:ok, saved}
          end
        end)
    end
  end

  # Each regular metric by key: over a threshold, with its level, or
  # `:healthy` or `:unknown` as it was judged. `judge_metrics/2` judges them
  # in order.
  defp thresholds(metrics, judgements) do
    metrics
    |> Enum.zip(judgements)
    |> Map.new(fn
      {metric, {level, _key, _reason}} ->
        {metric.key, breach(level, direction(metric.operator), metric.warning_threshold, metric.alert_threshold)}

      {metric, healthy_or_unknown} ->
        {metric.key, healthy_or_unknown}
    end)
  end

  defp breach(level, direction, warning, alert),
    do: %{level: level, direction: direction, warning: warning, alert: alert}

  defp direction(:lte), do: :down
  defp direction(_gte_or_nil), do: :up

  @doc "The minute bucket for a point in time."
  @spec minute(DateTime.t()) :: integer()
  def minute(%DateTime{} = at), do: at |> DateTime.to_unix() |> div(60)

  @doc """
  Count in-hand samples into the same shape the store reports: per metric
  and level, samples in the window and samples breaching. Only the given
  (regular) metrics are counted — other keys carry no thresholds — and only
  samples whose minute bucket falls inside the level's window.
  """
  @spec count_samples([HealthProfileMetric.t()], [sample()], integer()) :: counts()
  def count_samples(metrics, samples, now_minute) do
    by_key = Map.new(metrics, &{&1.key, &1})

    Enum.reduce(samples, %{}, fn {key, at, value}, counts ->
      with %HealthProfileMetric{} = metric <- by_key[key],
           true <- is_number(value) do
        merge_counts(counts, %{key => sample_counts(metric, value, minute(at), now_minute)})
      else
        _unknown_key_or_not_a_number -> counts
      end
    end)
  end

  # One sample's contribution: a vote in each level whose window holds its
  # minute, breaching or not.
  defp sample_counts(metric, value, sample_minute, now_minute) do
    Map.new(
      [
        warning: {metric.warning_threshold, metric.warning_period_seconds},
        alert: {metric.alert_threshold, metric.alert_period_seconds}
      ],
      fn {level, {threshold, period_seconds}} ->
        if in_window?(sample_minute, now_minute, span(period_seconds)) do
          {level, {1, boolint(breaches?(value, threshold, metric.operator))}}
        else
          {level, {0, 0}}
        end
      end
    )
  end

  @doc "Merge two count maps by adding their per-level counts."
  @spec merge_counts(counts(), counts()) :: counts()
  def merge_counts(a, b) do
    Map.merge(a, b, fn _key, left, right ->
      Map.merge(left, right, fn _level, {n1, k1}, {n2, k2} -> {n1 + n2, k1 + k2} end)
    end)
  end

  @doc """
  Judge every metric against its counts: alert engages before warning, any
  observed sample beats no data. Returns judgements `summarize/1` folds, so
  callers can append built-in judgements before summarizing.
  """
  @spec judge_metrics([HealthProfileMetric.t()], counts()) :: [judgement()]
  def judge_metrics(metrics, counts) do
    Enum.map(metrics, fn metric ->
      %{warning: {n_warning, k_warning}, alert: {n_alert, k_alert}} =
        Map.get(counts, metric.key, %{warning: {0, 0}, alert: {0, 0}})

      cond do
        engaged?(n_alert, k_alert) ->
          {:unhealthy, metric.key,
           share_reason(k_alert, n_alert, metric, metric.alert_threshold, metric.alert_period_seconds)}

        engaged?(n_warning, k_warning) ->
          {:warning, metric.key,
           share_reason(k_warning, n_warning, metric, metric.warning_threshold, metric.warning_period_seconds)}

        n_warning > 0 or n_alert > 0 ->
          :healthy

        true ->
          :unknown
      end
    end)
  end

  @doc """
  Fold judgements into `{status, reasons}` in the shape `device_health`
  stores: alert (`:unhealthy`) wins over warning, any healthy metric beats
  no data, reasons name every engaged metric.
  """
  @spec summarize([judgement()]) :: {status(), reasons()}
  def summarize(judgements) do
    reasons =
      Enum.reduce(judgements, %{warning: %{}, unhealthy: %{}}, fn
        {level, key, reason}, acc -> put_in(acc, [level, key], reason)
        _healthy_or_unknown, acc -> acc
      end)

    cond do
      reasons.unhealthy != %{} -> {:unhealthy, reasons}
      reasons.warning != %{} -> {:warning, reasons}
      Enum.any?(judgements, &(&1 == :healthy)) -> {:healthy, nil}
      true -> {:unknown, nil}
    end
  end

  # At least one sample, and at least half of them breaching the threshold in
  # the metric's unhealthy direction: the counting form of "the (discrete)
  # median reaches the threshold".
  defp engaged?(n, k), do: n > 0 and 2 * k >= n

  # Which side of the threshold is unhealthy. `nil` (structs built before the
  # column existed) reads as :gte, the historical behavior.
  defp breaches?(value, threshold, :lte), do: value <= threshold
  defp breaches?(value, threshold, _gte_or_nil), do: value >= threshold

  defp share_reason(k, n, metric, threshold, period_seconds) do
    %{
      value: round(100 * k / n),
      threshold: threshold,
      operator: metric.operator || :gte,
      period_seconds: period_seconds,
      aggregation: :share
    }
  end

  # The window over the last `span` minutes is the buckets
  # (now - span, now] — the current, still-filling minute counts, and a
  # bucket exactly `span` minutes old has fallen out.
  defp in_window?(minute, now_minute, span), do: minute > now_minute - span

  # Periods are stored in seconds; evaluation granularity is a minute.
  defp span(period_seconds), do: div(period_seconds + 59, 60)

  defp boolint(true), do: 1
  defp boolint(false), do: 0

  # Gated explicitly rather than relying on a cast to a missing buffer quietly
  # succeeding, the same way `NervesHub.Devices.Alarms` gates its history: a
  # deployment without analytics is a decision this code made.
  defp record_transition(_device_info, :unchanged), do: :ok

  defp record_transition(device_info, %DeviceHealth{} = health) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      Buffer.insert(
        DeviceHealthHistory,
        DeviceHealthHistory.changeset(%{
          # The moment the verdict was recorded, taken from the row itself so
          # the two stores agree rather than nearly agree.
          timestamp: health.updated_at,
          org_id: device_info.org_id,
          product_id: device_info.product_id,
          device_id: device_info.device_id,
          status: to_string(health.status),
          status_reasons: encode_reasons(health.status_reasons)
        })
      )
    end

    :ok
  end

  # The save replaces the row and says only that it did, so the status it
  # replaced has to be read first. Only for a product with an integration
  # that wants to know: every other product would pay a query per report to
  # learn nothing. `:not_wanted` is distinct from `{:ok, nil}`, a device with no
  # verdict yet.
  defp previous_status_if_wanted(device_info) do
    if Integrations.subscribed?(device_info.product_id, "device.health_status_changed") do
      {:ok, Health.current_status(device_info.device_id)}
    else
      :not_wanted
    end
  end

  # The row is also rewritten when only the reasons move (warning on one
  # metric, then warning on another), which is not a change of status.
  defp dispatch_status_change(_device_info, :not_wanted, _saved), do: :ok
  defp dispatch_status_change(_device_info, _previous, :unchanged), do: :ok
  defp dispatch_status_change(_device_info, {:ok, status}, %DeviceHealth{status: status}), do: :ok

  defp dispatch_status_change(device_info, {:ok, previous}, %DeviceHealth{} = health) do
    Integrations.dispatch(device_info.product_id, "device.health_status_changed", fn ->
      Payloads.health_status_changed(device_info, previous, health)
    end)
  end

  defp encode_reasons(nil), do: ""
  defp encode_reasons(reasons), do: Jason.encode!(reasons)

  # Built-ins move independently of what the device reports — each has its
  # own query.
  defp built_in_judgements(%HealthProfile{} = profile, device_info) do
    for metric <- profile.metrics, metric.built_in do
      judge_built_in(metric, device_info)
    end
  end

  # Only reached with analytics enabled: `evaluate/2` gates on it before
  # anything is judged.
  defp judge_built_in(%{key: "disconnects"} = metric, device_info) do
    {warning_count, alert_count} =
      Connections.disconnection_counts(
        device_info.org_id,
        device_info.product_id,
        device_info.device_id,
        {metric.warning_period_seconds, metric.alert_period_seconds}
      )

    cond do
      alert_count >= metric.alert_threshold ->
        {:unhealthy, metric.key, count_reason(alert_count, metric.alert_threshold, metric.alert_period_seconds)}

      warning_count >= metric.warning_threshold ->
        {:warning, metric.key, count_reason(warning_count, metric.warning_threshold, metric.warning_period_seconds)}

      true ->
        :healthy
    end
  end

  # A built-in this release doesn't know how to evaluate: rows written by a
  # newer node during a rolling deploy. No opinion beats a wrong one.
  defp judge_built_in(_metric, _device_info), do: :unknown

  defp count_reason(count, threshold, period_seconds) do
    %{value: count, threshold: threshold, period_seconds: period_seconds, aggregation: :count}
  end

  # The latest in-hand value per key, judged instantaneously — all the
  # legacy check ever looked at.
  defp legacy(in_hand_samples) do
    metrics =
      in_hand_samples
      |> Enum.sort_by(fn {_key, timestamp, _value} -> timestamp end, DateTime)
      |> Map.new(fn {key, _timestamp, value} -> {key, value} end)

    {status, reasons} =
      case HealthStatus.calculate_metrics_status(metrics) do
        {status, reasons} -> {status, reasons}
        status -> {status, nil}
      end

    {status, reasons, legacy_thresholds(metrics, reasons)}
  end

  # The legacy check's own thresholds, judged from its reasons: a key it
  # names is over, a key it was given and doesn't name is under, and a key
  # it wasn't given has no reading.
  defp legacy_thresholds(metrics, reasons) do
    engaged = reasons || %{warning: %{}, unhealthy: %{}}

    Map.new(HealthStatus.default_thresholds(), fn {key, %{warning: warning, unhealthy: alert}} ->
      judgement =
        cond do
          Map.has_key?(engaged.unhealthy, key) -> breach(:unhealthy, :up, warning, alert)
          Map.has_key?(engaged.warning, key) -> breach(:warning, :up, warning, alert)
          Map.has_key?(metrics, key) -> :healthy
          true -> :unknown
        end

      {key, judgement}
    end)
  end
end
