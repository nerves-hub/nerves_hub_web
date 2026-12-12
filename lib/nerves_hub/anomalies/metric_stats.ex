defmodule NervesHub.Anomalies.MetricStats do
  @moduledoc """
  How a product's metrics moved over the last week, read from ClickHouse, for
  choosing the metrics anomalies watch on the Anomalies page's Settings tab.

    * `reported/2`: the names the product's devices reported, and how many
      devices sent each;
    * `widths/3`: how wide each device's usual range of a metric was, so a
      minimum change can be sized against it;
    * `check/3`: whether a metric has a usual range to watch at all, with a
      minimum change to start from.

  Each is drawn from all of the product's devices, so a page shows them only
  to a member who sees every device. Each is `{:error, reason}` where
  analytics is off or ClickHouse doesn't answer.
  """

  alias NervesHub.AnalyticsRepo
  alias NervesHub.Products.Product

  @history_days 7

  # A day of 15-minute means: a device with fewer has no usual range yet, as
  # the basic detector needs as many, so its width isn't counted.
  @min_means 96

  # Readings this large either way are left out, as the detectors leave them.
  @largest_reading 1.0e15

  # A device that went up and never down, or dropped to about zero once a
  # day, is counted as a total. A metric is refused when this share of the
  # devices it moved on were.
  @running_total_share 0.9
  @daily_count_share 0.6

  # A fall to under a tenth of the mean before it is a reset to about zero.
  @reset_fraction 0.1

  @query_timeout to_timeout(second: 30)

  @type check :: %{
          verdict: :moves | :steady | :running_total | :daily_count | :no_readings,
          every?: boolean(),
          devices: non_neg_integer(),
          median_width: float() | nil,
          widest: float() | nil,
          resolution: float(),
          min_change: float()
        }

  @doc """
  The metric names a product's devices reported in the `#{@history_days}` days before
  `now`, each with how many devices sent it, and how many devices sent any.
  """
  @spec reported(Product.t(), DateTime.t()) ::
          {:ok, %{total: non_neg_integer(), keys: %{optional(String.t()) => pos_integer()}}} | {:error, term()}
  def reported(%Product{id: product_id}, %DateTime{} = now) do
    since = DateTime.add(now, -@history_days, :day)

    keys_sql = """
    SELECT key, uniqExact(device_id)
    FROM device_metrics
    WHERE product_id = {$0:UInt64} AND timestamp >= {$1:DateTime64(6, 'UTC')}
    GROUP BY key
    """

    total_sql = """
    SELECT uniqExact(device_id)
    FROM device_metrics
    WHERE product_id = {$0:UInt64} AND timestamp >= {$1:DateTime64(6, 'UTC')}
    """

    with :ok <- analytics(),
         {:ok, %{rows: rows}} <- AnalyticsRepo.query(keys_sql, [product_id, since], timeout: @query_timeout),
         {:ok, %{rows: [[total]]}} <- AnalyticsRepo.query(total_sql, [product_id, since], timeout: @query_timeout) do
      {:ok, %{total: total, keys: Map.new(rows, fn [key, devices] -> {key, devices} end)}}
    end
  end

  @doc """
  How wide each device's usual range of each of `keys` was over the
  `#{@history_days}` days before `now`, as the gap between its 15-minute means' 90th
  and 10th percentiles: the median across devices, and the widest.

  A device needs a day of readings of a metric to count. A metric no device
  has a day of is left out.
  """
  @spec widths(Product.t(), [String.t()], DateTime.t()) ::
          {:ok, %{optional(String.t()) => %{median: float(), widest: float()}}} | {:error, term()}
  def widths(%Product{}, [], %DateTime{}), do: {:ok, %{}}

  def widths(%Product{id: product_id}, keys, %DateTime{} = now) when is_list(keys) do
    sql = """
    WITH
      quarters AS (
        SELECT device_id, key, toStartOfFifteenMinutes(timestamp) AS quarter, avg(value) AS mean
        FROM device_metrics
        WHERE product_id = {$0:UInt64}
          AND key IN {$1:Array(String)}
          AND timestamp >= {$2:DateTime64(6, 'UTC')}
          AND abs(value) < {$3:Float64}
        GROUP BY device_id, key, quarter
      ),
      devices AS (
        SELECT key, device_id, quantileExactInclusive(0.9)(mean) - quantileExactInclusive(0.1)(mean) AS width
        FROM quarters
        GROUP BY key, device_id
        HAVING count() >= #{@min_means}
      )
    SELECT key, quantileExactInclusive(0.5)(width), max(width)
    FROM devices
    GROUP BY key
    """

    params = [product_id, keys, DateTime.add(now, -@history_days, :day), @largest_reading]

    with :ok <- analytics(),
         {:ok, %{rows: rows}} <- AnalyticsRepo.query(sql, params, timeout: @query_timeout) do
      {:ok, Map.new(rows, fn [key, median, widest] -> {key, %{median: median / 1, widest: widest / 1}} end)}
    end
  end

  @doc """
  Whether a metric has a usual range to watch, judged from how it moved on
  each device over the `#{@history_days}` days before `now`, with what to start its
  settings from.

  The verdict is one of:

    * `:moves`: it went both up and down, so it can be watched;
    * `:steady`: it held steady on most devices, which can be watched too;
    * `:running_total`: it only went up on (nearly) every device it moved on,
      so it's a total with no usual range to leave;
    * `:daily_count`: it dropped to about zero once a day on most devices, so
      it's a count that starts again each day;
    * `:no_readings`: no device reported it.

  `every?` says whether a refused metric was a total on every device rather
  than nearly every one. `resolution` is the step it moves in, the median of
  each device's smallest, and `min_change` the median width of a device's
  usual range (`widths/3`), never under the resolution.
  """
  @spec check(Product.t(), String.t(), DateTime.t()) :: {:ok, check()} | {:error, term()}
  def check(%Product{id: product_id}, key, %DateTime{} = now) when is_binary(key) do
    sql = """
    WITH
      quarters AS (
        SELECT
          device_id,
          toStartOfFifteenMinutes(timestamp) AS quarter,
          avg(value) AS mean,
          arrayFilter(x -> x > 0, arrayDifference(arraySort(groupArray(value)))) AS steps,
          if(empty(steps), NULL, arrayMin(steps)) AS step
        FROM device_metrics
        WHERE product_id = {$0:UInt64}
          AND key = {$1:String}
          AND timestamp >= {$2:DateTime64(6, 'UTC')}
          AND abs(value) < {$3:Float64}
        GROUP BY device_id, quarter
      ),
      devices AS (
        SELECT
          count() AS means,
          quantileExactInclusive(0.9)(mean) - quantileExactInclusive(0.1)(mean) AS width,
          quantileExactInclusive(0.5)(abs(mean)) AS level,
          minOrNull(step) AS step,
          arrayMap(x -> x.2, arraySort(x -> x.1, groupArray((quarter, mean)))) AS series
        FROM quarters
        GROUP BY device_id
      )
    SELECT
      means,
      width,
      level,
      step,
      arrayCount(x -> x > 0, arrayDifference(series)),
      arrayCount(x -> x < 0, arrayDifference(series)),
      arrayCount((before, after) -> before > 0 AND after <= before * {$4:Float64}, arrayPopBack(series), arrayPopFront(series))
    FROM devices
    """

    params = [product_id, key, DateTime.add(now, -@history_days, :day), @largest_reading, @reset_fraction]

    with :ok <- analytics(),
         {:ok, %{rows: rows}} <- AnalyticsRepo.query(sql, params, timeout: @query_timeout) do
      devices =
        Enum.map(rows, fn [means, width, level, step, rises, falls, resets] ->
          %{means: means, width: width / 1, level: level / 1, step: step, rises: rises, falls: falls, resets: resets}
        end)

      {:ok, judge(devices)}
    end
  end

  @doc """
  The verdict and suggestions of `check/3`, from what each device did: its
  number of 15-minute `means`, its range's `width`, its median `level`, its
  smallest `step` (nil if it never changed), and how often its means `rises`,
  `falls` and `resets` to about zero.
  """
  @spec judge([map()]) :: check()
  def judge(devices) do
    moving = Enum.filter(devices, &(&1.rises + &1.falls > 0))
    ranged = Enum.filter(devices, &(&1.means >= @min_means))
    widths = Enum.map(if(ranged == [], do: devices, else: ranged), & &1.width)

    median_width = median(widths)
    resolution = resolution(devices)
    {verdict, every?} = verdict(devices, moving)

    %{
      verdict: verdict,
      every?: every?,
      devices: length(devices),
      median_width: median_width,
      widest: if(widths != [], do: Enum.max(widths)),
      resolution: resolution,
      min_change: figures(max(median_width || 0.0, resolution))
    }
  end

  defp verdict([], _moving), do: {:no_readings, false}
  defp verdict(_devices, []), do: {:steady, false}

  defp verdict(devices, moving) do
    totals = Enum.count(moving, &(&1.falls == 0))
    daily = Enum.count(moving, &daily_count?/1)

    cond do
      totals / length(moving) >= @running_total_share -> {:running_total, totals == length(moving)}
      daily / length(moving) >= @daily_count_share -> {:daily_count, false}
      length(moving) / length(devices) < 0.5 -> {:steady, false}
      true -> {:moves, false}
    end
  end

  # Its means fell to about zero between once every other day and twice a
  # day, and those were most of the times it fell at all.
  defp daily_count?(%{means: means, falls: falls, resets: resets}) do
    days = max(means / 96, 1.0)
    resets >= days / 2 and resets <= days * 2 and falls <= resets * 2
  end

  # The step a metric moves in: the median of each device's smallest, or for
  # one that never moved, a hundredth of where it sits, or 1.
  defp resolution(devices) do
    devices
    |> Enum.map(& &1.step)
    |> Enum.reject(&is_nil/1)
    |> median()
    |> case do
      nil ->
        level = devices |> Enum.map(& &1.level) |> median()
        if level && level > 0, do: figures(level / 100), else: 1.0

      step ->
        figures(step)
    end
  end

  defp median([]), do: nil

  defp median(values) do
    sorted = Enum.sort(values)
    count = length(sorted)
    middle = div(count, 2)

    if rem(count, 2) == 1,
      do: Enum.at(sorted, middle) / 1,
      else: (Enum.at(sorted, middle - 1) + Enum.at(sorted, middle)) / 2
  end

  # Two significant figures, so a suggestion reads as a person would type it.
  # `Float.round/2` takes no more than 15 decimals, so a width that is only
  # float noise rounds to 0.
  defp figures(value) when value <= 0, do: 0.0

  defp figures(value) do
    decimals = min(1 - floor(:math.log10(value)), 15)

    if decimals >= 0,
      do: Float.round(value / 1, decimals),
      else: round(value / 10 ** -decimals) * 10 ** -decimals / 1
  end

  defp analytics() do
    if Application.get_env(:nerves_hub, :analytics_enabled), do: :ok, else: {:error, :analytics_disabled}
  end
end
