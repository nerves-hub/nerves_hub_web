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

    * the metrics the product watches (`NervesHub.Anomalies.metrics/1`): CPU,
      the 5 and 15 minute load averages, memory used and disk used, unless
      its members chose others;
    * readings on the firmware the device runs now (its newest reading's);
    * readings after its last gap of more than 2 hours, so a device that was
      off, or one that came back changed, learns its range again;
    * readings after the latest time a person dismissed an anomaly of that
      metric, as expected or not a problem, so the level they dismissed isn't
      raised again;
    * readings under 10^15 either way, which no metric takes, as Outliers
      leaves them out.

  A device needs a day of means (96) to have a range. Each range is stamped
  with the version of the product's metrics it was worked out with
  (`anomaly_metrics_version`), and the run is recorded with
  `NervesHub.Anomalies.record_ranges/3`.

  ## Checks, every 15 minutes

  `check/3` reads the last 8 whole quarter-hours (2 hours) of the devices
  outside their range and of those with an open anomaly, and judges them
  with the pure functions `judge_new/3` and `judge_open/3`. It judges new
  ones only against ranges worked out with the product's current version of
  its metrics, so after a save nothing is raised until the new ranges are
  ready, a few seconds later.

  Each metric the product watches goes one way: a rise is the problem, or a
  fall. Below, "past" a range means above its top for a rise and below its
  bottom for a fall.

  A metric is **suspected** when 3 reported means in a row are each at least
  one range-width past its range, and at least the metric's minimum change
  past it (`min_change`), and it is still past the range at the newest. The
  width is never less than the metric's resolution (`resolution`), so a flat
  range isn't left with no width at all. The anomaly starts at the first of
  the run of means past the range, and keeps a copy of the range it left.
  Its metadata keeps the level it had to pass (`fire_at`), how many means
  the range was worked out from (`range_means`), and the mean it started at
  (`start_mean`), which the Health tab draws a rate of rise from.

  An open anomaly is judged against the range it kept and its direction,
  even once its metric's minimum change has moved:

    * no reading in 2 hours ends it `:offline`;
    * a newest reading on other firmware ends it `:reset`;
    * 4 reported means in a row (an hour) back inside ends it `:recovered`;
    * 12 hours since it started confirms it;
    * otherwise the check records its latest reading and its peak, the
      furthest past the range it has been.

  ## Where the constants came from

  K = 3 means in a row, U = 1 range-width and M = 1 minimum step were picked
  by replaying the rules over the stored metrics of three fleets, against a
  set of known changes (`docs/anomalies.md`). With 3 means in a row, an
  anomaly is raised 45 minutes after a metric leaves its range at the
  soonest. Each record names the detector and its version (`version/0`),
  which goes up with any change to the rules, so how often each version's
  anomalies were dismissed can be compared.

  Unless a product chooses otherwise, memory, CPU, load and disk are
  judged, upwards only. Temperature is left out: it follows the weather.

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
  alias NervesHub.Products.Product

  require Logger

  @detector "basic"
  @version "2"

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
  Works out the usual range of every device and each metric the product
  watches from the 7 days before `now`, into `anomaly_bands`, stamped with
  the product's `anomaly_metrics_version`, and records the run
  (`NervesHub.Anomalies.record_ranges/3`).
  """
  @spec compute_bands(Product.t(), DateTime.t()) :: :ok | {:error, term()}
  def compute_bands(%Product{} = product, now \\ DateTime.utc_now()) do
    until = quarter_floor(now)
    since = DateTime.add(until, -@history_days, :day)

    dismissals =
      product.id
      |> Anomalies.dismissed_since(since)
      |> Enum.filter(&(&1.detector == @detector))

    params = [
      product.id,
      product |> Anomalies.metrics() |> Enum.map(& &1.key),
      since,
      until,
      Enum.map(dismissals, & &1.device_id),
      Enum.map(dismissals, & &1.key),
      Enum.map(dismissals, & &1.feedback_at),
      until,
      @largest_reading,
      product.anomaly_metrics_version
    ]

    case AnalyticsRepo.query(bands_sql(), params, timeout: @query_timeout) do
      {:ok, _result} -> Anomalies.record_ranges(product.id, @detector, product.anomaly_metrics_version)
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
    INSERT INTO anomaly_bands (computed_at, product_id, device_id, key, firmware_uuid, low, typical, high, means, first_at, metrics_version)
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
      min(c.quarter),
      {$9:UInt32}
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

  New ones are raised only of the metrics the product watches, each its own
  way, against ranges worked out with its current `anomaly_metrics_version`.
  Open ones are judged whatever the product watches now: a save ends those of
  a metric it no longer watches that way (`NervesHub.Anomalies.save_metrics/3`).

  With `raise: false` (the default is `true`), it raises none and only judges
  the anomalies it already has open. It doesn't read the instance's setting
  itself: `NervesHub.Workers.CheckAnomalies` passes `raise: false` where
  `raises_in?/1` is false. With none open, it reads nothing from ClickHouse.

  Returns how many it raised, confirmed, ended and checked.
  """
  @spec check(Product.t(), DateTime.t(), raise: boolean()) :: {:ok, map()} | {:error, term()}
  def check(%Product{} = product, now \\ DateTime.utc_now(), opts \\ []) do
    raise? = Keyword.get(opts, :raise, true)
    open = Anomalies.open_for_product(product.id, @detector)

    if raise? or open != [] do
      check(product, DateTime.truncate(now, :second), open, raise?)
    else
      {:ok, %{raised: 0, confirmed: 0, ended: 0, checked: 0}}
    end
  end

  defp check(product, now, open, raise?) do
    until = quarter_floor(now)
    since = DateTime.add(until, -@window_quarters * 15, :minute)
    metrics = if raise?, do: Anomalies.metrics(product), else: []
    {up, down} = Enum.split_with(metrics, &(&1.direction == :up))

    params = [
      product.id,
      Enum.uniq(Enum.map(metrics, & &1.key) ++ Enum.map(open, & &1.key)),
      since,
      until,
      Enum.map(open, & &1.device_id),
      Enum.map(open, & &1.key),
      @largest_reading,
      product.anomaly_metrics_version,
      Enum.map(up, & &1.key),
      Enum.map(down, & &1.key)
    ]

    case AnalyticsRepo.query(check_sql(), params, timeout: @query_timeout) do
      {:ok, %{rows: rows}} ->
        series = series(rows)
        counts = judge_open_all(series, open, now)
        raised = if raise?, do: raise_new(product.id, metrics, series, open, now), else: 0
        {:ok, Map.put(counts, :raised, raised)}

      {:error, error} ->
        {:error, error}
    end
  end

  # Ranges of the product's current version only, so nothing is raised under
  # a list that has been saved over. Rows of two versions never replace each
  # other on merge: `metrics_version` is in `anomaly_bands`' sort key.
  defp check_sql() do
    """
    WITH
      bands AS (
        SELECT device_id, key, firmware_uuid, low, typical, high, means, computed_at
        FROM anomaly_bands FINAL
        WHERE product_id = {$0:UInt64}
          AND metrics_version = {$7:UInt32}
          AND computed_at = (
            SELECT max(computed_at) FROM anomaly_bands
            WHERE product_id = {$0:UInt64} AND metrics_version = {$7:UInt32}
          )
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
        WHERE q.firmware = b.firmware_uuid
          AND ((has({$8:Array(String)}, toString(q.key)) AND q.mean > b.high)
            OR (has({$9:Array(String)}, toString(q.key)) AND q.mean < b.low))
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

  # Raises the series past their range with nothing open, unless a person
  # dismissed the metric since its range was worked out. A series of a
  # metric the product no longer watches is there only for its open anomaly.
  defp raise_new(product_id, metrics, series, open, now) do
    watched = Map.new(metrics, &{&1.key, &1})
    open_series = MapSet.new(open, &{&1.device_id, &1.key})
    dismissals = dismissals(product_id, now)

    Enum.count(series, fn {{device_id, key} = id, %{band: band, quarters: quarters}} ->
      dismissed_at = Map.get(dismissals, id)

      with %{} = metric <- Map.get(watched, key),
           false <- MapSet.member?(open_series, id),
           %{} <- band,
           false <- dismissed_after?(dismissed_at, band.computed_at),
           quarters = after_dismissal(quarters, dismissed_at),
           %{} = attrs <- judge_new(metric, quarters, band),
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
  The level a mean of `metric` (a `NervesHub.Anomalies.Metric`, or a map
  with its `direction`, `resolution` and `min_change`) must reach to count
  towards an anomaly, against `band`: a range-width past its edge, or the
  metric's minimum change past it, whichever is further. Above the top for a
  metric that rises, below the bottom for one that falls.
  """
  @spec fire_at(map(), %{low: number(), high: number()}) :: float()
  def fire_at(%{direction: direction, resolution: resolution, min_change: min_change}, %{low: low, high: high}) do
    width = max(high - low, resolution)
    step = max(@widths * width, @steps * min_change)

    case direction do
      :up -> high + step
      :down -> low - step
    end
  end

  @doc """
  Whether a device and metric's recent means (oldest first, each
  `%{at, mean, firmware_uuid}`) leave its range `band` the way `metric`
  goes, and if so the attributes of a new anomaly, less the device, metric
  and `detected_at`.

  Only the means at the end that are all past the range count, so a run
  from before the metric came back inside doesn't raise a new one with the
  next mean past it. They must hold 3 in a row at or past `fire_at/2`, and
  be on the firmware the range was worked out on.
  """
  @spec judge_new(map(), [map()], map()) :: map() | nil
  def judge_new(%{direction: direction} = metric, quarters, band) do
    threshold = fire_at(metric, band)
    edge = if direction == :up, do: band.high, else: band.low

    outside = trailing(quarters, &(past?(direction, &1.mean, edge) and &1.firmware_uuid == band.firmware_uuid))

    if longest_run(outside, &reached?(direction, &1.mean, threshold)) >= @run do
      newest = List.last(outside)

      %{
        detector: @detector,
        detector_version: @version,
        direction: direction,
        started_at: hd(outside).at,
        usual_low: band.low,
        typical: band.typical,
        usual_high: band.high,
        latest: newest.mean,
        latest_at: newest.at,
        peak: furthest(direction, Enum.map(outside, & &1.mean)),
        last_outside_at: newest.at,
        firmware_uuid: blank_to_nil(band.firmware_uuid),
        metadata: %{"fire_at" => threshold, "range_means" => band.means, "start_mean" => hd(outside).mean}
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
    inside = trailing(quarters, &(not past?(anomaly.direction, &1.mean, edge(anomaly))))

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

  # The latest mean, the peak since it started (the furthest past the range),
  # and when it was last outside.
  defp seen(anomaly, quarters) do
    newest = List.last(quarters)
    since_start = Enum.filter(quarters, &(DateTime.compare(&1.at, anomaly.started_at) != :lt))
    outside = Enum.filter(since_start, &past?(anomaly.direction, &1.mean, edge(anomaly)))

    %{
      latest: newest.mean,
      latest_at: newest.at,
      peak: furthest(anomaly.direction, [anomaly.peak | Enum.map(since_start, & &1.mean)]),
      last_outside_at: if(outside == [], do: anomaly.last_outside_at, else: List.last(outside).at)
    }
  end

  # The edge of the range an open anomaly left, the way it went.
  defp edge(%{direction: :down, usual_low: low}), do: low
  defp edge(%{usual_high: high}), do: high

  # Whether a mean is outside the range past `edge`, the way it goes.
  defp past?(:up, mean, edge), do: mean > edge
  defp past?(:down, mean, edge), do: mean < edge

  # Whether a mean has reached the level it has to, the way it goes.
  defp reached?(:up, mean, threshold), do: mean >= threshold
  defp reached?(:down, mean, threshold), do: mean <= threshold

  defp furthest(:up, means), do: Enum.max(means)
  defp furthest(:down, means), do: Enum.min(means)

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
