defmodule NervesHub.Anomalies.BasicDetector do
  @moduledoc """
  The basic anomaly detector: each device's usual range of each metric, from
  its own last 7 days, and a check of its 15-minute means against it.

  ## Ranges, twice a day

  `compute_bands/2` works out a product's ranges in one `INSERT ... SELECT`
  into ClickHouse's `anomaly_bands`, so no readings pass through Elixir. A
  range is the 10th to 90th percentile (and the median, as `typical`) of a
  device's 15-minute means of one metric over the 7 days before, counting
  only:

    * the metrics in `keys/0`: CPU, the three load averages, memory used and
      disk used;
    * readings on the firmware the device runs now (its newest reading's);
    * readings after its last gap of more than 2 hours, so a device that was
      off, or one that came back changed, learns its range again;
    * readings after the latest time a person dismissed an anomaly of that
      metric, as expected or not a problem, so the level they dismissed isn't
      raised again;
    * readings under 10^15 either way, which no metric takes, as Outliers
      leaves them out.

  A device needs a day of means (96) to have a range.

  ## Checks, every 15 minutes

  `check/3` reads the last 8 whole quarter-hours (2 hours) of the devices
  above their range and of those with an open anomaly, and judges them with
  the pure functions `judge_new/3` and `judge_open/3`.

  A metric is **suspected** when 3 reported means in a row are each at least
  one range-width above the top of its range, and at least the metric's
  minimum step above it (`@min_step`), and it is still above the range at
  the newest. The width is never less than the metric's resolution
  (`@resolution`), so a flat range isn't left with no width at all. The
  anomaly starts at the first of the run of means above the range, and
  keeps a copy of the range it left. Its metadata keeps the level it had to
  pass (`fire_at`), how many means the range was worked out from
  (`range_means`), and the mean it started at (`start_mean`), which the
  Health tab draws a rate of rise from.

  An open anomaly is judged against the range it kept:

    * no reading in 2 hours ends it `:offline`;
    * a newest reading on other firmware ends it `:reset`;
    * 4 reported means in a row (an hour) back inside ends it `:recovered`;
    * 12 hours since it started confirms it;
    * otherwise the check records its latest reading and peak.

  ## Where the constants came from

  K = 3 means in a row, U = 1 range-width and M = 1 minimum step were picked
  by replaying the rules over the stored metrics of three fleets, against a
  set of known changes (`docs/anomalies.md`). With 3 means in a row, an
  anomaly is raised 45 minutes after a metric leaves its range at the
  soonest. Each record names the detector and its version (`version/0`),
  which goes up with any change to the rules, so how often each version's
  anomalies were dismissed can be compared.

  Only memory, CPU, load and disk are judged, upwards only. Temperature is
  left out: it follows the weather.

  ## Where it raises them

  It raises anomalies in every product that's judged, on or in preview,
  unless the instance turns it off (`ANOMALIES_BASIC_DETECTOR`, read into
  `:basic_anomaly_detector`), as one that runs another detector in the
  cluster does. See `raises_in?/1`. With anomalies off for the instance
  (`NervesHub.Anomalies.enabled?/0`), no product is judged, so it neither
  raises anomalies nor checks the ones it has open.

  With anomalies on, wherever it can't raise, it works out no ranges, and a
  check only judges the anomalies it already has open, until they end. Left
  alone, they'd stay open with nothing to end them. Members of a product
  that's on keep seeing those until then, as they saw them raised.
  """

  alias NervesHub.AnalyticsRepo
  alias NervesHub.Anomalies

  require Logger

  @detector "basic"
  @version "1"

  @keys ~w(cpu_usage_percent load_1min load_5min load_15min mem_used_mb disk_used_percentage)

  # The step each metric moves in, the least a range can be wide.
  @resolution %{
    "cpu_usage_percent" => 1.0,
    "load_1min" => 0.1,
    "load_5min" => 0.1,
    "load_15min" => 0.1,
    "mem_used_mb" => 25.0,
    "disk_used_percentage" => 1.0
  }

  # The least a mean must be above the top of the range to count, so a
  # narrow range doesn't make a small move look like a change.
  @min_step %{
    "cpu_usage_percent" => 5.0,
    "load_1min" => 0.5,
    "load_5min" => 0.5,
    "load_15min" => 0.5,
    "mem_used_mb" => 50.0,
    "disk_used_percentage" => 2.0
  }

  # K, U and M.
  @run 3
  @widths 1.0
  @steps 1.0

  @recovery_run 4
  @confirm_after_hours 12

  @history_days 7
  @min_means 96
  @gap_minutes 120
  @window_quarters 8
  @largest_reading 1.0e15

  @query_timeout to_timeout(minute: 2)

  @doc "The detector's name, as each of its records gives it."
  @spec detector() :: String.t()
  def detector(), do: @detector

  @doc "The version of its rules, which goes up with any change to them."
  @spec version() :: String.t()
  def version(), do: @version

  @doc "The metrics it judges."
  @spec keys() :: [String.t()]
  def keys(), do: @keys

  @doc """
  Whether it raises anomalies in a product with this anomalies mode.

  Never in a product that's off, and in none where the instance has it off
  (`:basic_anomaly_detector`, true by default) or has anomalies off
  (`NervesHub.Anomalies.enabled?/0`).
  """
  @spec raises_in?(Anomalies.mode()) :: boolean()
  def raises_in?(:off), do: false

  def raises_in?(_mode) do
    Anomalies.enabled?() and Application.get_env(:nerves_hub, :basic_anomaly_detector, true)
  end

  ## Ranges

  @doc """
  Works out the usual range of every device and metric in a product from the
  7 days before `now`, into `anomaly_bands`.
  """
  @spec compute_bands(pos_integer(), DateTime.t()) :: :ok | {:error, term()}
  def compute_bands(product_id, now \\ DateTime.utc_now()) do
    until = quarter_floor(now)
    since = DateTime.add(until, -@history_days, :day)

    dismissals =
      product_id
      |> Anomalies.dismissed_since(since)
      |> Enum.filter(&(&1.detector == @detector))

    params = [
      product_id,
      @keys,
      since,
      until,
      Enum.map(dismissals, & &1.device_id),
      Enum.map(dismissals, & &1.key),
      Enum.map(dismissals, & &1.feedback_at),
      until,
      @largest_reading
    ]

    case AnalyticsRepo.query(bands_sql(), params, timeout: @query_timeout) do
      {:ok, _result} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  # The hours, in UTC, `Workers.ComputeAnomalyBands` runs at: its cron line in
  # `config/config.exs` says the same.
  @range_hours [3, 15]

  @doc """
  When a product's usual ranges were last worked out, or nil if they never
  have been, read from ClickHouse.
  """
  @spec ranges_worked_out_at(pos_integer()) :: {:ok, DateTime.t() | nil} | {:error, term()}
  def ranges_worked_out_at(product_id) do
    sql = "SELECT maxOrNull(computed_at) FROM anomaly_bands WHERE product_id = {$0:UInt64}"

    case AnalyticsRepo.query(sql, [product_id], timeout: to_timeout(second: 30)) do
      {:ok, %{rows: [[nil]]}} -> {:ok, nil}
      {:ok, %{rows: [[%NaiveDateTime{} = at]]}} -> {:ok, DateTime.from_naive!(at, "Etc/UTC")}
      {:ok, %{rows: [[%DateTime{} = at]]}} -> {:ok, at}
      {:ok, %{rows: _rows}} -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  When the usual ranges were last due to be worked out, at or before `now`: at 03:00 or 15:00 UTC.

  The run may not have finished yet.
  """
  @spec last_ranges_at(DateTime.t()) :: DateTime.t()
  def last_ranges_at(%DateTime{} = now) do
    today = DateTime.to_date(now)

    [Date.add(today, -1), today]
    |> Enum.flat_map(fn date -> Enum.map(@range_hours, &DateTime.new!(date, Time.new!(&1, 0, 0))) end)
    |> Enum.reject(&DateTime.after?(&1, now))
    |> List.last()
  end

  @doc "When the usual ranges are next worked out, after `now`: at 03:00 or 15:00 UTC."
  @spec next_ranges_at(DateTime.t()) :: DateTime.t()
  def next_ranges_at(%DateTime{} = now) do
    today = DateTime.to_date(now)

    [today, Date.add(today, 1)]
    |> Enum.flat_map(fn date -> Enum.map(@range_hours, &DateTime.new!(date, Time.new!(&1, 0, 0))) end)
    |> Enum.find(&DateTime.after?(&1, now))
  end

  @doc "How long a metric has to stay above its range before it's suspected: K quarter-hours."
  @spec suspect_after_minutes() :: 45
  def suspect_after_minutes(), do: @run * 15

  @doc "How long after it started a suspected anomaly is confirmed."
  @spec confirm_after_hours() :: 12
  def confirm_after_hours(), do: @confirm_after_hours

  @doc "How many days of a device's readings its usual ranges are worked out from."
  @spec history_days() :: 7
  def history_days(), do: @history_days

  defp bands_sql() do
    """
    INSERT INTO anomaly_bands (computed_at, product_id, device_id, key, firmware_uuid, low, typical, high, means, first_at)
    WITH
      quarters AS (
        SELECT
          device_id,
          key,
          toDateTime(toStartOfFifteenMinutes(timestamp), 'UTC') AS quarter,
          avg(value) AS mean,
          argMax(firmware_uuid, timestamp) AS firmware
        FROM device_metrics
        WHERE product_id = {$0:UInt64}
          AND key IN {$1:Array(String)}
          AND timestamp >= {$2:DateTime64(6, 'UTC')}
          AND timestamp < {$3:DateTime64(6, 'UTC')}
          AND abs(value) < {$8:Float64}
        GROUP BY device_id, key, quarter
      ),
      newest AS (
        SELECT device_id, argMax(firmware, quarter) AS firmware
        FROM quarters
        GROUP BY device_id
      ),
      dismissals AS (
        SELECT t.1 AS device_id, t.2 AS key, max(t.3) AS dismissed_at
        FROM (
          SELECT arrayJoin(arrayZip({$4:Array(UInt64)}, {$5:Array(String)}, {$6:Array(DateTime('UTC'))})) AS t
        )
        GROUP BY device_id, key
      ),
      current AS (
        SELECT
          q.device_id AS device_id,
          q.key AS key,
          q.quarter AS quarter,
          q.mean AS mean,
          q.firmware AS firmware,
          dateDiff('minute', lagInFrame(q.quarter, 1, q.quarter) OVER (PARTITION BY q.device_id, q.key ORDER BY q.quarter ASC), q.quarter) AS gap
        FROM quarters AS q
        INNER JOIN newest AS n ON n.device_id = q.device_id AND n.firmware = q.firmware
        LEFT JOIN dismissals AS dm ON dm.device_id = q.device_id AND dm.key = q.key
        WHERE q.quarter >= dm.dismissed_at
      ),
      starts AS (
        SELECT device_id, key, maxIf(quarter, gap > #{@gap_minutes}) AS since
        FROM current
        GROUP BY device_id, key
      )
    SELECT
      {$7:DateTime('UTC')},
      {$0:UInt64},
      c.device_id,
      c.key,
      any(c.firmware),
      quantileExactInclusive(0.1)(c.mean),
      quantileExactInclusive(0.5)(c.mean),
      quantileExactInclusive(0.9)(c.mean),
      count(),
      min(c.quarter)
    FROM current AS c
    INNER JOIN starts AS s ON s.device_id = c.device_id AND s.key = c.key
    WHERE c.quarter >= s.since
    GROUP BY c.device_id, c.key
    HAVING count() >= #{@min_means}
    SETTINGS join_use_nulls = 0
    """
  end

  ## Checks

  @doc """
  Checks a product's devices against their ranges, as of `now`: raises the
  new anomalies, and moves on or ends the open ones.

  With `raise: false` (the default is `true`), it raises none and only judges
  the anomalies it already has open. It doesn't read the instance's setting
  itself: `NervesHub.Workers.CheckAnomalies` passes `raise: false` where
  `raises_in?/1` is false. With none open, it reads nothing from ClickHouse.

  Returns how many it raised, confirmed, ended and checked.
  """
  @spec check(pos_integer(), DateTime.t(), raise: boolean()) :: {:ok, map()} | {:error, term()}
  def check(product_id, now \\ DateTime.utc_now(), opts \\ []) do
    raise? = Keyword.get(opts, :raise, true)
    open = Anomalies.open_for_product(product_id, @detector)

    if raise? or open != [] do
      check(product_id, DateTime.truncate(now, :second), open, raise?)
    else
      {:ok, %{raised: 0, confirmed: 0, ended: 0, checked: 0}}
    end
  end

  defp check(product_id, now, open, raise?) do
    until = quarter_floor(now)
    since = DateTime.add(until, -@window_quarters * 15, :minute)

    params = [
      product_id,
      @keys,
      since,
      until,
      Enum.map(open, & &1.device_id),
      Enum.map(open, & &1.key),
      @largest_reading
    ]

    case AnalyticsRepo.query(check_sql(), params, timeout: @query_timeout) do
      {:ok, %{rows: rows}} ->
        series = series(rows)
        counts = judge_open_all(series, open, now)
        raised = if raise?, do: raise_new(product_id, series, open, now), else: 0
        {:ok, Map.put(counts, :raised, raised)}

      {:error, error} ->
        {:error, error}
    end
  end

  defp check_sql() do
    """
    WITH
      bands AS (
        SELECT device_id, key, firmware_uuid, low, typical, high, means, computed_at
        FROM anomaly_bands FINAL
        WHERE product_id = {$0:UInt64}
          AND computed_at = (SELECT max(computed_at) FROM anomaly_bands WHERE product_id = {$0:UInt64})
      ),
      quarters AS (
        SELECT
          device_id,
          key,
          toDateTime(toStartOfFifteenMinutes(timestamp), 'UTC') AS quarter,
          avg(value) AS mean,
          argMax(firmware_uuid, timestamp) AS firmware
        FROM device_metrics
        WHERE product_id = {$0:UInt64}
          AND key IN {$1:Array(String)}
          AND timestamp >= {$2:DateTime64(6, 'UTC')}
          AND timestamp < {$3:DateTime64(6, 'UTC')}
          AND abs(value) < {$6:Float64}
        GROUP BY device_id, key, quarter
      ),
      wanted AS (
        SELECT q.device_id AS device_id, toString(q.key) AS key
        FROM quarters AS q
        INNER JOIN bands AS b ON b.device_id = q.device_id AND b.key = q.key
        WHERE q.firmware = b.firmware_uuid AND q.mean > b.high
        UNION DISTINCT
        SELECT t.1 AS device_id, t.2 AS key
        FROM (SELECT arrayJoin(arrayZip({$4:Array(UInt64)}, {$5:Array(String)})) AS t)
      )
    SELECT
      q.device_id,
      toString(q.key),
      q.quarter,
      q.mean,
      toString(q.firmware),
      b.low,
      b.typical,
      b.high,
      toString(b.firmware_uuid),
      b.means,
      b.computed_at
    FROM quarters AS q
    INNER JOIN wanted AS w ON w.device_id = q.device_id AND w.key = toString(q.key)
    LEFT JOIN bands AS b ON b.device_id = q.device_id AND b.key = q.key
    ORDER BY q.device_id, q.key, q.quarter
    SETTINGS join_use_nulls = 1
    """
  end

  # Each device and metric's means in the window, oldest first, with its
  # range if it has one.
  defp series(rows) do
    rows
    |> Enum.group_by(fn [device_id, key | _] -> {device_id, key} end)
    |> Map.new(fn {series, rows} ->
      [[_device_id, _key, _at, _mean, _firmware, low, typical, high, firmware, means, computed_at] | _] = rows

      band =
        if is_number(high) do
          %{
            low: low,
            typical: typical,
            high: high,
            firmware_uuid: firmware,
            means: means,
            computed_at: to_datetime(computed_at)
          }
        end

      quarters =
        Enum.map(rows, fn [_device_id, _key, at, mean, firmware | _band] ->
          %{at: to_datetime(at), mean: mean, firmware_uuid: firmware}
        end)

      {series, %{band: band, quarters: quarters}}
    end)
  end

  defp judge_open_all(series, open, now) do
    open
    |> Enum.map(fn anomaly ->
      quarters = get_in(series, [{anomaly.device_id, anomaly.key}, :quarters]) || []
      {anomaly, judge_open(anomaly, quarters, now)}
    end)
    |> apply_all()
    |> Enum.reduce(%{confirmed: 0, ended: 0, checked: 0}, fn
      :skipped, counts -> counts
      outcome, counts -> Map.update!(counts, outcome, &(&1 + 1))
    end)
  end

  # Raises the series above their range with nothing open, unless a person
  # dismissed the metric since its range was worked out.
  defp raise_new(product_id, series, open, now) do
    open_series = MapSet.new(open, &{&1.device_id, &1.key})
    dismissals = dismissals(product_id, now)

    Enum.count(series, fn {{device_id, key} = id, %{band: band, quarters: quarters}} ->
      dismissed_at = Map.get(dismissals, id)

      with false <- MapSet.member?(open_series, id),
           %{} <- band,
           false <- dismissed_after?(dismissed_at, band.computed_at),
           quarters = after_dismissal(quarters, dismissed_at),
           %{} = attrs <- judge_new(key, quarters, band),
           {:ok, _anomaly} <-
             Anomalies.suspect(product_id, Map.merge(attrs, %{device_id: device_id, key: key, detected_at: now})) do
        true
      else
        _no -> false
      end
    end)
  end

  # When a person last dismissed each device and metric's anomaly from this
  # detector, over the days a range is worked out from.
  defp dismissals(product_id, now) do
    product_id
    |> Anomalies.dismissed_since(DateTime.add(now, -@history_days, :day))
    |> Enum.filter(&(&1.detector == @detector))
    |> Enum.group_by(&{&1.device_id, &1.key}, & &1.feedback_at)
    |> Map.new(fn {series, times} -> {series, Enum.max(times, DateTime)} end)
  end

  # Each open anomaly's outcome. Checks, which most get every quarter-hour,
  # are written together (`Anomalies.record_checks/1`), and the few that
  # confirm or end one at a time.
  defp apply_all(judged) do
    {checks, others} = Enum.split_with(judged, &match?({_anomaly, {:check, _attrs}}, &1))
    checked = Anomalies.record_checks(Enum.map(checks, fn {anomaly, {:check, attrs}} -> {anomaly.id, attrs} end))

    Enum.map(checks, fn {anomaly, _check} -> log_error(Map.fetch!(checked, anomaly.id), :checked) end) ++
      Enum.map(others, fn {anomaly, judgement} -> apply_open(anomaly, judgement) end)
  end

  defp apply_open(anomaly, {:finish, reason, attrs}) do
    log_error(Anomalies.finish(anomaly.id, reason, attrs), :ended)
  end

  defp apply_open(anomaly, {:confirm, attrs}), do: log_error(Anomalies.confirm(anomaly.id, attrs), :confirmed)

  # An anomaly a person dismissed while the check ran is no longer open, which
  # isn't a failure.
  defp log_error({:ok, _anomaly}, outcome), do: outcome
  defp log_error({:error, :not_found}, _outcome), do: :skipped

  defp log_error({:error, error}, _outcome) do
    Logger.warning("[BasicDetector] couldn't update an anomaly: #{inspect(error)}")
    :skipped
  end

  # A range worked out before a dismissal still holds the level the person
  # dismissed, so the series isn't judged until the next one.
  defp dismissed_after?(nil, _computed_at), do: false
  defp dismissed_after?(dismissed_at, computed_at), do: DateTime.compare(dismissed_at, computed_at) != :lt

  defp after_dismissal(quarters, nil), do: quarters

  defp after_dismissal(quarters, dismissed_at),
    do: Enum.filter(quarters, &(DateTime.compare(&1.at, dismissed_at) != :lt))

  ## The rules

  @doc """
  The least a mean of `key` must be to count towards an anomaly, against
  `band`: a range-width above its top and the metric's minimum step above
  it, whichever is more.
  """
  @spec fire_at(String.t(), %{low: number(), high: number()}) :: float()
  def fire_at(key, %{low: low, high: high}) do
    width = max(high - low, Map.fetch!(@resolution, key))
    high + max(@widths * width, @steps * Map.fetch!(@min_step, key))
  end

  @doc """
  Whether a device and metric's recent means (oldest first, each
  `%{at, mean, firmware_uuid}`) leave its range `band`, and if so the
  attributes of a new anomaly, less the device, metric and `detected_at`.

  Only the means at the end that are all above the range count, so a run
  from before the metric came back inside doesn't raise a new one with the
  next mean above it. They must hold 3 in a row at or above `fire_at/2`, and
  be on the firmware the range was worked out on.
  """
  @spec judge_new(String.t(), [map()], map()) :: map() | nil
  def judge_new(key, quarters, band) do
    threshold = fire_at(key, band)

    above = trailing(quarters, &(&1.mean > band.high and &1.firmware_uuid == band.firmware_uuid))

    if longest_run(above, &(&1.mean >= threshold)) >= @run do
      newest = List.last(above)

      %{
        detector: @detector,
        detector_version: @version,
        started_at: hd(above).at,
        usual_low: band.low,
        typical: band.typical,
        usual_high: band.high,
        latest: newest.mean,
        latest_at: newest.at,
        peak: above |> Enum.map(& &1.mean) |> Enum.max(),
        last_outside_at: newest.at,
        firmware_uuid: blank_to_nil(band.firmware_uuid),
        metadata: %{"fire_at" => threshold, "range_means" => band.means, "start_mean" => hd(above).mean}
      }
    end
  end

  @doc """
  What to do with an open anomaly, from its device and metric's recent means
  (oldest first, each `%{at, mean, firmware_uuid}`), judged against the range
  it kept:

    * `{:finish, reason, attrs}` to end it;
    * `{:confirm, attrs}` to confirm it;
    * `{:check, attrs}` to record what the check saw.
  """
  @spec judge_open(map(), [map()], DateTime.t()) ::
          {:finish, :offline | :reset | :recovered, map()} | {:confirm, map()} | {:check, map()}
  def judge_open(anomaly, [], _now), do: {:finish, :offline, %{ended_at: anomaly.latest_at}}

  def judge_open(anomaly, quarters, now) do
    newest = List.last(quarters)
    firmware = anomaly.firmware_uuid || ""
    seen = seen(anomaly, quarters)
    inside = trailing(quarters, &(&1.mean <= anomaly.usual_high))

    cond do
      newest.firmware_uuid != firmware ->
        moved = quarters |> trailing(&(&1.firmware_uuid != firmware)) |> hd()
        {:finish, :reset, %{ended_at: moved.at}}

      length(inside) >= @recovery_run ->
        {:finish, :recovered, Map.put(seen, :ended_at, hd(inside).at)}

      anomaly.stage == :suspected and DateTime.diff(now, anomaly.started_at, :hour) >= @confirm_after_hours ->
        {:confirm, Map.put(seen, :confirmed_at, now)}

      true ->
        {:check, seen}
    end
  end

  # The latest mean, the peak since it started, and when it was last outside.
  defp seen(anomaly, quarters) do
    newest = List.last(quarters)
    since_start = Enum.filter(quarters, &(DateTime.compare(&1.at, anomaly.started_at) != :lt))
    outside = Enum.filter(since_start, &(&1.mean > anomaly.usual_high))

    %{
      latest: newest.mean,
      latest_at: newest.at,
      peak: Enum.max([anomaly.peak | Enum.map(since_start, & &1.mean)]),
      last_outside_at: if(outside == [], do: anomaly.last_outside_at, else: List.last(outside).at)
    }
  end

  defp trailing(quarters, fun), do: quarters |> Enum.reverse() |> Enum.take_while(fun) |> Enum.reverse()

  defp longest_run(quarters, fun) do
    quarters
    |> Enum.reduce({0, 0}, fn quarter, {current, longest} ->
      current = if fun.(quarter), do: current + 1, else: 0
      {current, max(current, longest)}
    end)
    |> elem(1)
  end

  defp quarter_floor(%DateTime{} = now) do
    seconds = DateTime.to_unix(now)
    DateTime.from_unix!(seconds - rem(seconds, 900))
  end

  defp to_datetime(%DateTime{} = at), do: DateTime.truncate(at, :second)
  defp to_datetime(%NaiveDateTime{} = at), do: at |> DateTime.from_naive!("Etc/UTC") |> DateTime.truncate(:second)

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
