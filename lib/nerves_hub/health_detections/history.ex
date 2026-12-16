defmodule NervesHub.HealthDetections.History do
  @moduledoc """
  How a product's health went over a period, for the Health signals page's
  History tab, and what changed since yesterday on its Overview tab.

  Statuses come from ClickHouse's `device_health_history`, which keeps a row
  each time a device's `device_health` changes, for 90 days. A row's status
  holds until the device's next row, so a device's worst status on a day is
  the worst of the rows that held for any of it; a device that's Unhealthy
  or Warning with no row left is read from PostgreSQL's `device_health` and
  counted at that status over the whole period. Detections come from
  PostgreSQL's `device_health_detections`.

  Every figure here is drawn from all of a product's devices, so it's shown
  only to a member who sees every device. The figures that read ClickHouse
  need analytics on.
  """

  import Ecto.Query

  alias NervesHub.AnalyticsRepo
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Overview
  alias NervesHub.HealthDetections.Status
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @periods [7, 30, 90]
  @default_period 30
  @query_timeout to_timeout(second: 30)

  @type day() :: %{date: Date.t(), unhealthy: non_neg_integer(), warning: non_neg_integer()}

  @type statuses() :: %{
          days: [day()],
          unhealthy: non_neg_integer(),
          warning: non_neg_integer(),
          median_seconds: non_neg_integer() | nil
        }

  @type kind_stats() :: %{
          opened: non_neg_integer(),
          opened_before: non_neg_integer(),
          still_open: non_neg_integer(),
          ended: non_neg_integer(),
          dismissed: non_neg_integer(),
          expected: non_neg_integer(),
          useful: non_neg_integer(),
          made: %{unhealthy: non_neg_integer(), warning: non_neg_integer()},
          per_day: [non_neg_integer()],
          dismissed_per_day: [non_neg_integer()],
          top: String.t() | nil
        }

  @doc "The periods the History tab can show, in days."
  @spec periods() :: [7 | 30 | 90, ...]
  def periods(), do: @periods

  @doc "The period the History tab opens on, in days."
  @spec default_period() :: 30
  def default_period(), do: @default_period

  @doc """
  The days a period of `days` covers in `time_zone`, oldest first, ending
  today, and when the first of them began, in UTC.
  """
  @spec days(pos_integer(), String.t(), DateTime.t()) :: {[Date.t()], DateTime.t()}
  def days(days, time_zone, now) do
    today = now |> DateTime.shift_zone!(time_zone) |> DateTime.to_date()
    first = Date.add(today, 1 - days)
    {Date.range(first, today) |> Enum.to_list(), start_of(first, time_zone)}
  end

  defp start_of(date, time_zone) do
    case DateTime.new(date, ~T[00:00:00], time_zone) do
      {:ok, at} -> DateTime.shift_zone!(at, "Etc/UTC")
      {:gap, _before, at} -> DateTime.shift_zone!(at, "Etc/UTC")
      {:ambiguous, first, _second} -> DateTime.shift_zone!(first, "Etc/UTC")
      {:error, _reason} -> DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
    end
  end

  @doc """
  How many devices became Unhealthy and Warning, less those that stopped
  being, between `since` and `now`: what the Overview tab shows as the
  change since yesterday. `{:error, :analytics_off}` where analytics is off.
  """
  @spec changes(Product.t(), DateTime.t(), DateTime.t()) ::
          {:ok, %{unhealthy: integer(), warning: integer()}} | {:error, term()}
  def changes(%Product{id: product_id}, since, now) do
    with :ok <- analytics(),
         {:ok, %{rows: [[unhealthy, warning]]}} <-
           AnalyticsRepo.query(changes_sql(), [product_id, since, now], timeout: @query_timeout) do
      {:ok, %{unhealthy: unhealthy, warning: warning}}
    end
  end

  # Each row's status against the one before it: a device that became
  # Unhealthy adds one, and one that stopped being takes one away. A
  # device's first row has nothing before it.
  defp changes_sql() do
    """
    SELECT
      toInt64(countIf(status = 'unhealthy')) - toInt64(countIf(previous = 'unhealthy')),
      toInt64(countIf(status = 'warning')) - toInt64(countIf(previous = 'warning'))
    FROM (
      SELECT
        timestamp,
        status,
        lagInFrame(status, 1, '') OVER (
          PARTITION BY device_id ORDER BY timestamp ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ) AS previous
      FROM device_health_history
      WHERE product_id = {$0:UInt64} AND timestamp < {$2:DateTime64(6, 'UTC')}
    )
    WHERE timestamp >= {$1:DateTime64(6, 'UTC')}
    """
  end

  @doc """
  The product's devices' statuses over the `days` days ending today in
  `time_zone`: for each day, how many devices were Unhealthy and Warning at
  their worst that day; how many were each at their worst over the whole
  period; and the median time from a device's status leaving healthy to
  its coming back, of the returns in the period (nil with none).
  `{:error, :analytics_off}` where analytics is off.

  The history keeps 90 days, so a device whose status hasn't changed for
  longer has no row left. One that's Unhealthy or Warning now is counted
  at that status over the whole period.
  """
  @spec statuses(Product.t(), pos_integer(), String.t(), DateTime.t()) :: {:ok, statuses()} | {:error, term()}
  def statuses(%Product{id: product_id}, days, time_zone, now \\ DateTime.utc_now()) do
    {dates, since} = days(days, time_zone, now)
    params = [product_id, since, now]

    with :ok <- analytics(),
         {:ok, %{rows: day_rows}} <- AnalyticsRepo.query(days_sql(), params ++ [time_zone], timeout: @query_timeout),
         {:ok, %{rows: [[unhealthy, warning]]}} <- AnalyticsRepo.query(worst_sql(), params, timeout: @query_timeout),
         {:ok, %{rows: [[median, returns]]}} <- AnalyticsRepo.query(median_sql(), params, timeout: @query_timeout),
         {:ok, held} <- held(product_id, now) do
      by_day = Map.new(day_rows, fn [day, unhealthy, warning] -> {to_date(day), {unhealthy, warning}} end)

      {:ok,
       %{
         days:
           Enum.map(dates, fn date ->
             {unhealthy, warning} = Map.get(by_day, date, {0, 0})
             %{date: date, unhealthy: unhealthy + held.unhealthy, warning: warning + held.warning}
           end),
         unhealthy: unhealthy + held.unhealthy,
         warning: warning + held.warning,
         median_seconds: if(returns > 0, do: round(median))
       }}
    end
  end

  # How many of the product's devices are Unhealthy and Warning now with no
  # row in the history, whose status has held over the whole period. Which
  # devices have rows is read rather than the statuses sent: a product's ids
  # can outgrow what ClickHouse takes in a parameter.
  defp held(product_id, now) do
    statuses =
      DeviceHealth
      |> join(:inner, [h], d in Device, on: d.id == h.device_id)
      |> where([h, d], d.product_id == ^product_id and is_nil(d.deleted_at) and h.status in [:unhealthy, :warning])
      |> select([h], {h.device_id, h.status})
      |> Repo.all()

    with {:ok, recorded} <- recorded(product_id, now, statuses) do
      recorded = MapSet.new(recorded)

      counts =
        statuses
        |> Enum.reject(fn {device_id, _status} -> MapSet.member?(recorded, device_id) end)
        |> Enum.frequencies_by(fn {_device_id, status} -> status end)

      {:ok, %{unhealthy: Map.get(counts, :unhealthy, 0), warning: Map.get(counts, :warning, 0)}}
    end
  end

  # The devices with a row in the history before now.
  defp recorded(_product_id, _now, []), do: {:ok, []}

  defp recorded(product_id, now, _statuses) do
    sql = """
    SELECT DISTINCT device_id
    FROM device_health_history
    WHERE product_id = {$0:UInt64} AND timestamp < {$1:DateTime64(6, 'UTC')}
    """

    with {:ok, %{rows: rows}} <- AnalyticsRepo.query(sql, [product_id, now], timeout: @query_timeout) do
      {:ok, Enum.map(rows, fn [device_id] -> device_id end)}
    end
  end

  defp to_date(%Date{} = date), do: date
  defp to_date(days) when is_integer(days), do: Date.add(~D[1970-01-01], days)

  # Each row as a span: its status holds from its timestamp until the
  # device's next row, or until now. Only the spans that weren't healthy and
  # reach into the period matter.
  defp spans_sql() do
    """
    SELECT device_id, level, from_at, to_at
    FROM (
      SELECT
        device_id,
        multiIf(status = 'unhealthy', 2, status = 'warning', 1, 0) AS level,
        timestamp AS from_at,
        leadInFrame(timestamp, 1, {$2:DateTime64(6, 'UTC')}) OVER (
          PARTITION BY device_id ORDER BY timestamp ASC ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING
        ) AS to_at
      FROM device_health_history
      WHERE product_id = {$0:UInt64} AND timestamp < {$2:DateTime64(6, 'UTC')}
    )
    WHERE level > 0 AND to_at > {$1:DateTime64(6, 'UTC')}
    """
  end

  # Each day a span touches, in the member's time zone, as days since 1970.
  defp days_sql() do
    """
    SELECT day, countIf(worst = 2), countIf(worst = 1)
    FROM (
      SELECT device_id, day, max(level) AS worst
      FROM (#{spans_sql()})
      ARRAY JOIN range(
        toUInt32(toDate(greatest(from_at, {$1:DateTime64(6, 'UTC')}), {$3:String})),
        toUInt32(toDate(subtractMicroseconds(to_at, 1), {$3:String})) + 1
      ) AS day
      GROUP BY device_id, day
    )
    GROUP BY day
    ORDER BY day
    """
  end

  defp worst_sql() do
    """
    SELECT countIf(worst = 2), countIf(worst = 1)
    FROM (
      SELECT device_id, max(level) AS worst
      FROM (#{spans_sql()})
      GROUP BY device_id
    )
    """
  end

  # A return is a healthy row after one that wasn't; it took the time since
  # the device's last row that left healthy (or unknown). A device whose
  # status went to unknown on the way back isn't counted.
  defp median_sql() do
    """
    SELECT quantileExact(0.5)(dateDiff('second', last_start, timestamp)), count()
    FROM (
      SELECT
        timestamp,
        status,
        previous,
        maxIf(timestamp, status IN ('warning', 'unhealthy') AND previous NOT IN ('warning', 'unhealthy')) OVER (
          PARTITION BY device_id ORDER BY timestamp ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ) AS last_start
      FROM (
        SELECT
          device_id,
          timestamp,
          status,
          lagInFrame(status, 1, '') OVER (
            PARTITION BY device_id ORDER BY timestamp ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
          ) AS previous
        FROM device_health_history
        WHERE product_id = {$0:UInt64} AND timestamp < {$2:DateTime64(6, 'UTC')}
      )
    )
    WHERE status = 'healthy'
      AND previous IN ('warning', 'unhealthy')
      AND timestamp >= {$1:DateTime64(6, 'UTC')}
      AND last_start > toDateTime64(0, 6, 'UTC')
    """
  end

  defp analytics() do
    if HealthDetections.available?(), do: :ok, else: {:error, :analytics_off}
  end

  @doc """
  What each detector in `kinds` did over the `days` days ending today in
  `time_zone`, keyed by kind: how many detections it opened, and in the
  period of the same length before; how many it opened that are still open;
  how many ended, how many of those were dismissed and as an expected
  change, and for anomalies how many were rated useful; how many devices it
  counted toward as Unhealthy and as Warning at worst, by what it counts as
  in the product now; how many it opened and dismissed each day; and the
  network most of its flapping connections were on, or the platform most
  of its outliers ran.
  """
  @spec detections(Product.t(), [Overview.kind()], pos_integer(), String.t(), DateTime.t()) :: %{
          Overview.kind() => kind_stats()
        }
  def detections(%Product{} = product, kinds, days, time_zone, now \\ DateTime.utc_now()) do
    {dates, since} = days(days, time_zone, now)

    totals = totals(product, kinds, since, DateTime.add(since, -days, :day), now)
    opened_per_day = per_day(product, kinds, :started_at, since, time_zone)
    dismissed_per_day = per_day(product, kinds, :ended_at, since, time_zone)
    made = made(product, kinds, since, now)
    useful = if(:anomaly in kinds, do: useful(product, since), else: 0)
    tops = tops(product, kinds, since)

    empty = %{opened: 0, opened_before: 0, still_open: 0, ended: 0, dismissed: 0, expected: 0}

    Map.new(kinds, fn kind ->
      stats =
        totals
        |> Map.get(kind, empty)
        |> Map.merge(%{
          useful: if(kind == :anomaly, do: useful, else: 0),
          made: Map.get(made, kind, %{unhealthy: 0, warning: 0}),
          per_day: Enum.map(dates, &Map.get(opened_per_day, {kind, &1}, 0)),
          dismissed_per_day: Enum.map(dates, &Map.get(dismissed_per_day, {kind, &1}, 0)),
          top: Map.get(tops, kind)
        })

      {kind, stats}
    end)
  end

  # Each kind's counts over the period, and how many it opened in the period
  # of the same length before it.
  defp totals(product, kinds, since, before, now) do
    opened = opened_totals(product, kinds, since, before, now)
    ended = ended_totals(product, kinds, since)

    kinds
    |> Enum.filter(&(Map.has_key?(opened, &1) or Map.has_key?(ended, &1)))
    |> Map.new(fn kind ->
      {kind,
       Map.merge(
         Map.get(opened, kind, %{opened: 0, opened_before: 0, still_open: 0}),
         Map.get(ended, kind, %{ended: 0, dismissed: 0, expected: 0})
       )}
    end)
  end

  defp opened_totals(product, kinds, since, before, now) do
    Detection
    |> where([f], f.product_id == ^product.id and f.kind in ^kinds and f.started_at >= ^before)
    |> group_by([f], f.kind)
    |> select([f], {
      f.kind,
      %{
        opened: filter(count(f.id), f.started_at >= ^since and f.started_at < ^now),
        opened_before: filter(count(f.id), f.started_at < ^since),
        still_open: filter(count(f.id), f.started_at >= ^since and is_nil(f.ended_at))
      }
    })
    |> Repo.all()
    |> Map.new()
  end

  defp ended_totals(product, kinds, since) do
    Detection
    |> where([f], f.product_id == ^product.id and f.kind in ^kinds and f.ended_at >= ^since)
    |> group_by([f], f.kind)
    |> select([f], {
      f.kind,
      %{
        ended: count(f.id),
        dismissed: filter(count(f.id), f.end_reason == :dismissed),
        expected: filter(count(f.id), f.end_reason == :dismissed and f.feedback == :expected)
      }
    })
    |> Repo.all()
    |> Map.new()
  end

  # How many each kind opened (or had dismissed) on each local day.
  defp per_day(product, kinds, field, since, time_zone) do
    query =
      Detection
      |> where([f], f.product_id == ^product.id and f.kind in ^kinds)
      |> where([f], field(f, ^field) >= ^since)

    query = if field == :ended_at, do: where(query, [f], f.end_reason == :dismissed), else: query

    # The zone goes in once: PostgreSQL won't match a GROUP BY to a SELECT
    # that takes it as a parameter of its own.
    query
    |> select([f], %{
      kind: f.kind,
      day: selected_as(fragment("(? AT TIME ZONE 'UTC' AT TIME ZONE ?)::date", field(f, ^field), ^time_zone), :day),
      count: count(f.id)
    })
    |> group_by([f], [f.kind, selected_as(:day)])
    |> Repo.all()
    |> Map.new(&{{&1.kind, &1.day}, &1.count})
  end

  # The devices each kind counted toward over the period, at worst, by what
  # it counts as in the product now: a threshold by the highest level it
  # reached, the rest once confirmed. A level change is `[unix, level]`, and
  # jsonpath's lax mode unwraps an array before a filter sees it, so the
  # level is picked out before it's compared.
  defp made(product, kinds, since, now) do
    settings = Status.counting(product)

    Detection
    |> where([f], f.product_id == ^product.id and f.kind in ^kinds)
    |> where([f], f.started_at < ^now and (is_nil(f.ended_at) or f.ended_at >= ^since))
    |> where([f], f.kind == :threshold or not is_nil(f.confirmed_at))
    |> group_by([f], [f.kind, f.device_id])
    |> select([f], {
      f.kind,
      fragment(
        "bool_or(? = 'unhealthy' OR jsonb_path_exists(?, '$.levels[*][1] \\? (@ == \"unhealthy\")'))",
        f.level,
        f.metadata
      )
    })
    |> Repo.all()
    |> Enum.reduce(%{}, fn {kind, alert?}, made ->
      level =
        case kind do
          :threshold -> if(alert?, do: settings.threshold_alert, else: settings.threshold_warning)
          kind -> Map.fetch!(settings, kind)
        end

      if level in [:unhealthy, :warning] do
        made
        |> Map.put_new(kind, %{unhealthy: 0, warning: 0})
        |> update_in([kind, level], &(&1 + 1))
      else
        made
      end
    end)
  end

  # Anomalies that ended in the period that someone said were useful.
  defp useful(product, since) do
    Anomaly
    |> where([a], a.product_id == ^product.id and a.kind == :anomaly)
    |> where([a], a.ended_at >= ^since and a.rating == :useful)
    |> Repo.aggregate(:count)
  end

  # The network most flapping connections opened in the period were on, and
  # the platform most outliers ran.
  defp tops(product, kinds, since) do
    for {kind, key} <- [flapping: "interface", outlier: "platform"], kind in kinds, into: %{} do
      top =
        Detection
        |> where([f], f.product_id == ^product.id and f.kind == ^kind and f.started_at >= ^since)
        |> where([f], not is_nil(fragment("?->>?", f.metadata, ^key)))
        |> select([f], selected_as(fragment("?->>?", f.metadata, ^key), :top))
        |> group_by([f], selected_as(:top))
        |> order_by([f], desc: count(f.id), asc: selected_as(:top))
        |> limit(1)
        |> Repo.one()

      {kind, top}
    end
  end

  @doc """
  The firmware version first sent out in the period, by a deployment
  release, the most recent one if more than one was: the History tab marks
  its day on the chart. Nil when none was.
  """
  @spec release(Product.t(), DateTime.t()) :: %{version: String.t(), at: DateTime.t()} | nil
  def release(%Product{id: product_id}, since) do
    since = DateTime.to_naive(since)

    from(r in DeploymentRelease,
      join: f in assoc(r, :firmware),
      where: f.product_id == ^product_id,
      group_by: f.version,
      having: min(r.inserted_at) >= ^since,
      order_by: [desc: min(r.inserted_at)],
      limit: 1,
      select: {f.version, min(r.inserted_at)}
    )
    |> Repo.one()
    |> case do
      {version, at} -> %{version: version, at: DateTime.from_naive!(at, "Etc/UTC")}
      nil -> nil
    end
  end
end
