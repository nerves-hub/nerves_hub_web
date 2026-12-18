defmodule NervesHub.HealthDetections.Overview do
  @moduledoc """
  A product's health now, for the Health signals page's Overview tab: how
  many devices are at each status, what drives the ones that aren't
  healthy, and the devices that have been unhealthy longest.

  Everything here comes from PostgreSQL, from each device's `device_health`
  row and its open detections, and every read takes the member's scope and
  goes through `NervesHub.Devices.Visibility.where_visible/2`, so a member
  who sees only some devices sees only theirs. What changed since
  yesterday is read from ClickHouse by `NervesHub.HealthDetections.History`,
  for a member who sees every device.

  A device counts once, under its status. One with no `device_health` row,
  or whose status is unknown, counts as unknown. A device that's offline
  keeps the status it last had.
  """

  import Ecto.Query

  alias NervesHub.Accounts.Scope
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.Visibility
  alias NervesHub.HealthDetections.AlarmRule
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.HealthStatusSettings
  alias NervesHub.HealthDetections.Status
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @type status() :: :unhealthy | :warning | :healthy | :unknown
  @type kind() :: :threshold | :flapping | :update_failure | :anomaly | :outlier | :alarm

  @type counts() :: %{
          total: non_neg_integer(),
          unhealthy: non_neg_integer(),
          warning: non_neg_integer(),
          healthy: non_neg_integer(),
          unknown: non_neg_integer(),
          registered: non_neg_integer(),
          drivers: %{(:unhealthy | :warning) => %{kind() => non_neg_integer()}},
          quiet: non_neg_integer()
        }

  @type driver() :: %{
          kind: kind(),
          key: String.t() | nil,
          names: [String.t()],
          rule: AlarmRule.t() | nil,
          direction: :up | :down,
          thresholds: {number() | nil, number() | nil} | :mixed | nil,
          unhealthy: non_neg_integer(),
          warning: non_neg_integer(),
          suspected: non_neg_integer(),
          not_counted: non_neg_integer()
        }

  # The kinds a device's open detection can be, in the order the page lists
  # them when their counts tie.
  @kinds [:threshold, :flapping, :update_failure, :anomaly, :outlier, :alarm]

  # How many devices the Longest-running problems list shows.
  @longest 5

  @doc """
  How many of `product`'s devices `scope` sees are at each status, and
  `total`, every one of them.

  For the statuses that aren't healthy, `drivers` counts the devices by the
  kind of each detection driving their status (one counting at that
  status's level), so a device driven by a threshold and a flapping
  connection counts under both. `registered` is how many of the unknown
  devices never connected, and `quiet` how many healthy devices have a
  detection open that doesn't count, of the kinds in `kinds` (the ones the
  member may see).
  """
  @spec counts(Scope.t(), Product.t(), [kind()]) :: counts()
  def counts(%Scope{} = scope, %Product{} = product, kinds) do
    by_status =
      scope
      |> devices(product)
      |> join(:left, [d], h in assoc(d, :latest_health))
      |> group_by([_d, h], h.status)
      |> select([d, h], {h.status, count(d.id), filter(count(d.id), d.status == :registered)})
      |> Repo.all()

    counts =
      Enum.reduce(by_status, %{unhealthy: 0, warning: 0, healthy: 0, unknown: 0, registered: 0}, fn
        {status, count, _registered}, counts when status in [:unhealthy, :warning, :healthy] ->
          Map.update!(counts, status, &(&1 + count))

        {_unknown_or_none, count, registered}, counts ->
          %{counts | unknown: counts.unknown + count, registered: counts.registered + registered}
      end)

    counts
    |> Map.put(:total, counts.unhealthy + counts.warning + counts.healthy + counts.unknown)
    |> Map.put(:drivers, drivers_by_status(scope, product))
    |> Map.put(:quiet, quiet_count(scope, product, kinds))
  end

  @doc """
  How many of `product`'s devices `scope` sees are Unhealthy and at Warning:
  the devices the page's summary says aren't healthy, for the sidebar's link
  to it. `counts/3` without the rest.
  """
  @spec not_healthy(Scope.t(), Product.t()) :: %{unhealthy: non_neg_integer(), warning: non_neg_integer()}
  def not_healthy(%Scope{} = scope, %Product{} = product) do
    scope
    |> devices(product)
    |> join(:inner, [d], h in assoc(d, :latest_health))
    |> where([_d, h], h.status in [:unhealthy, :warning])
    |> group_by([_d, h], h.status)
    |> select([d, h], {h.status, count(d.id)})
    |> Repo.all()
    |> Enum.into(%{unhealthy: 0, warning: 0})
  end

  # The devices of `product` that `scope` sees, with the device as the first
  # binding, as `where_visible/2` needs.
  defp devices(scope, %Product{id: product_id}) do
    from(d in Device, as: :device, where: d.product_id == ^product_id and is_nil(d.deleted_at))
    |> Visibility.where_visible(scope)
  end

  # Each cause of a device's status, one row each.
  defp with_causes(query) do
    query
    |> join(:inner, [d], h in assoc(d, :latest_health))
    |> join(:inner_lateral, [_d, h], c in fragment("SELECT value FROM jsonb_array_elements(?)", h.causes), on: true)
  end

  defp drivers_by_status(scope, product) do
    scope
    |> devices(product)
    |> with_causes()
    |> where([_d, h, c], h.status in [:warning, :unhealthy])
    |> where([_d, h, c], fragment("?->>'level' = ?", c.value, h.status))
    |> group_by([_d, h, c], [h.status, fragment("?->>'kind'", c.value)])
    |> select([d, h, c], {h.status, fragment("?->>'kind'", c.value), count(d.id, :distinct)})
    |> Repo.all()
    |> Enum.reduce(%{unhealthy: %{}, warning: %{}}, fn {status, kind, count}, drivers ->
      case kind(kind) do
        nil -> drivers
        kind -> put_in(drivers, [status, kind], count)
      end
    end)
  end

  # Healthy devices with an open detection of `kinds`: one that doesn't
  # count, or a flapping connection not confirmed yet.
  defp quiet_count(_scope, _product, []), do: 0

  defp quiet_count(scope, product, kinds) do
    scope
    |> devices(product)
    |> join(:inner, [d], h in assoc(d, :latest_health))
    |> where([_d, h], h.status == :healthy)
    |> where(
      [d],
      exists(
        from(f in Detection,
          where: f.device_id == parent_as(:device).id and f.org_id == parent_as(:device).org_id,
          where: is_nil(f.ended_at) and f.kind in ^kinds,
          select: 1
        )
      )
    )
    |> Repo.aggregate(:count)
  end

  @doc """
  What drives the product's statuses: each kind and metric with an
  open detection on a device `scope` sees, of `kinds` (the ones the member
  may see), with how many devices it counts toward as Unhealthy and as
  Warning (from the devices' `device_health` causes), and how many of its
  open detections don't count (`not_counted`), of which `suspected` are
  waiting to be confirmed for a kind that counts.

  A threshold carries its warning and alert thresholds as `thresholds`
  when every open one shares them, or `:mixed` when its devices' health
  profiles differ. An alarm is a row for each name the product counts, with
  the `rule` that decides it (nil for one that counts as any other alarm
  does), and the names that don't count are one row whose `key` is nil and
  whose `names` lists them, the most open first. Rows that count come
  first, the most devices first.
  """
  @spec drivers(Scope.t(), Product.t(), [kind()]) :: [driver()]
  def drivers(%Scope{} = scope, %Product{} = product, kinds) do
    settings = Status.counting(product)

    counted =
      scope
      |> devices(product)
      |> with_causes()
      |> group_by([_d, _h, c], [
        fragment("?->>'kind'", c.value),
        fragment("?->>'key'", c.value),
        fragment("?->>'level'", c.value)
      ])
      |> select(
        [d, _h, c],
        {fragment("?->>'kind'", c.value), fragment("?->>'key'", c.value), fragment("?->>'level'", c.value),
         count(d.id, :distinct)}
      )
      |> Repo.all()
      |> Enum.reduce(%{}, fn {kind, key, level, count}, counted ->
        case {kind(kind), level} do
          {nil, _level} -> counted
          {kind, level} when level in ["unhealthy", "warning"] -> Map.put(counted, {kind, key, level}, count)
          _other -> counted
        end
      end)

    open =
      scope
      |> devices(product)
      |> join(:inner, [d], f in Detection, on: f.device_id == d.id and f.org_id == d.org_id)
      |> where([_d, f], is_nil(f.ended_at) and f.kind in ^kinds)
      |> group_by([_d, f], [
        f.kind,
        f.key,
        f.direction,
        f.stage,
        fragment("?->>'warning'", f.metadata),
        fragment("?->>'alert'", f.metadata)
      ])
      |> select([_d, f], %{
        kind: f.kind,
        key: f.key,
        direction: f.direction,
        stage: f.stage,
        warning: fragment("?->>'warning'", f.metadata),
        alert: fragment("?->>'alert'", f.metadata),
        count: count(f.id)
      })
      |> Repo.all()

    open
    |> Enum.group_by(&{&1.kind, &1.key})
    |> Enum.map(fn {{kind, key}, rows} -> driver(kind, key, rows, counted, settings) end)
    |> roll_up_alarms(settings)
    |> Enum.sort_by(
      &{-(&1.unhealthy + &1.warning), -&1.not_counted, Enum.find_index(@kinds, fn kind -> kind == &1.kind end), &1.key}
    )
  end

  defp driver(kind, key, rows, counted, settings) do
    %{direction: direction} = hd(rows)
    open = Enum.sum_by(rows, & &1.count)
    suspected = rows |> Enum.filter(&(&1.stage == :suspected)) |> Enum.sum_by(& &1.count)

    # A threshold counts as soon as it opens. Any other kind counts only
    # where the product counts it, and then only once it's confirmed.
    counts_once_confirmed? = kind != :threshold and counts_as(settings, kind, key) != :none

    not_counted =
      cond do
        kind == :threshold -> 0
        counts_once_confirmed? -> suspected
        true -> open
      end

    %{
      kind: kind,
      key: key,
      names: if(kind == :alarm, do: [key], else: []),
      rule: if(kind == :alarm, do: AlarmSettings.rule_for(settings.alarms, key)),
      direction: direction,
      thresholds: if(kind == :threshold, do: thresholds(rows)),
      unhealthy: Map.get(counted, {kind, key, "unhealthy"}, 0),
      warning: Map.get(counted, {kind, key, "warning"}, 0),
      suspected: if(counts_once_confirmed?, do: suspected, else: 0),
      not_counted: not_counted
    }
  end

  # The alarm names that don't count, as one row: its names the most open
  # first, and its counts summed.
  defp roll_up_alarms(drivers, settings) do
    {quiet, rest} = Enum.split_with(drivers, &(&1.kind == :alarm and counts_as(settings, :alarm, &1.key) == :none))

    case quiet do
      [] ->
        rest

      [_one | _more] ->
        sorted = Enum.sort_by(quiet, &{-&1.not_counted, &1.key})

        rolled = %{
          hd(sorted)
          | key: nil,
            names: Enum.map(sorted, & &1.key),
            rule: nil,
            not_counted: Enum.sum_by(sorted, & &1.not_counted)
        }

        [rolled | rest]
    end
  end

  # The warning and alert thresholds every open threshold of a metric was
  # judged by, or `:mixed` when they differ.
  defp thresholds(rows) do
    rows
    |> Enum.map(&{&1.warning, &1.alert})
    |> Enum.uniq()
    |> case do
      [{warning, alert}] -> {number(warning), number(alert)}
      _differ -> :mixed
    end
  end

  defp number(nil), do: nil

  defp number(text) do
    case Float.parse(text) do
      {value, ""} -> if(value == trunc(value), do: trunc(value), else: value)
      _not_a_number -> nil
    end
  end

  @doc """
  The devices `scope` sees that aren't healthy, Unhealthy then Warning, each
  the longest at its status first, at most #{@longest}. Each comes with its
  `latest_health` and `latest_connection`, and `also_open`: its open
  detections of `kinds` that don't count toward its status, oldest first.
  """
  @spec longest(Scope.t(), Product.t(), [kind()]) :: [%{device: Device.t(), also_open: [Detection.t()]}]
  def longest(%Scope{} = scope, %Product{} = product, kinds) do
    devices =
      scope
      |> devices(product)
      |> join(:inner, [d], h in assoc(d, :latest_health))
      |> where([_d, h], h.status in [:unhealthy, :warning])
      |> order_by([d, h],
        desc: h.status == :unhealthy,
        asc_nulls_last: h.status_since,
        asc: d.id
      )
      |> limit(@longest)
      |> preload([_d, h], latest_health: h)
      |> preload(:latest_connection)
      |> Repo.all()

    open = also_open(devices, kinds)

    Enum.map(devices, fn device ->
      counting = MapSet.new(device.latest_health.causes, & &1["id"])
      also = open |> Map.get(device.id, []) |> Enum.reject(&MapSet.member?(counting, &1.id))
      %{device: device, also_open: also}
    end)
  end

  defp also_open([], _kinds), do: %{}
  defp also_open(_devices, []), do: %{}

  defp also_open(devices, kinds) do
    device_ids = Enum.map(devices, & &1.id)

    Detection
    |> where([f], f.device_id in ^device_ids and is_nil(f.ended_at) and f.kind in ^kinds)
    |> order_by([f], asc: f.started_at, asc: f.id)
    |> Repo.all()
    |> Enum.group_by(& &1.device_id)
  end

  @doc """
  The kinds of detection the Overview lists, as `Detection` names them:
  those `HealthStatusSettings` sets, then alarms, which their rules set.
  """
  @spec kinds() :: [kind(), ...]
  def kinds(), do: @kinds

  @doc """
  What `kind` counts as toward a device's status in `settings`: for a
  threshold, the levels its warning and alert count as, and for the rest,
  the level it counts as once confirmed, or `:none`.
  """
  @spec counts_as(HealthStatusSettings.t(), kind()) :: [:warning | :unhealthy] | :warning | :unhealthy | :none
  def counts_as(settings, :threshold), do: Enum.uniq([settings.threshold_warning, settings.threshold_alert])
  def counts_as(settings, kind), do: Map.fetch!(settings, kind)

  @doc """
  What a detection of `kind` with `key` counts as, as `counts_as/2` says: for
  an alarm, what its name's rule says (`AlarmSettings.counts_as/2`), and
  `:none` for the row of names that don't count (a nil `key`).
  """
  @spec counts_as(HealthStatusSettings.t(), kind(), String.t() | nil) ::
          [:warning | :unhealthy] | :warning | :unhealthy | :none
  def counts_as(settings, :alarm, key) when is_binary(key), do: AlarmSettings.counts_as(settings.alarms, key)
  def counts_as(_settings, :alarm, nil), do: :none
  def counts_as(settings, kind, _key), do: counts_as(settings, kind)

  defp kind("threshold"), do: :threshold
  defp kind("flapping"), do: :flapping
  defp kind("update_failure"), do: :update_failure
  defp kind("anomaly"), do: :anomaly
  defp kind("outlier"), do: :outlier
  defp kind("alarm"), do: :alarm
  defp kind(_other), do: nil
end
