defmodule NervesHub.HealthDetections.AlarmList do
  @moduledoc """
  The open alarm detections a product's Health signals page groups by name
  on its Detections tab, with Alarms picked, and their counts, narrowed to
  one alarm name where one is given.

  Every read is for a person and goes through
  `NervesHub.Devices.Visibility.where_visible/2`, so a member who sees only
  some devices sees only theirs.
  """

  import Ecto.Query

  alias NervesHub.Accounts.Scope
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.Visibility
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.AlarmStats
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  # The most open ones `list_open/4` gives.
  @open_limit 500

  @doc """
  Counts the alarm detections of `product` that `scope` sees, named `name`
  where one is given, for the alarms grouped by name.

  `confirmed` and `suspected` count the open ones and `devices` the devices
  with one open. `unhealthy` and `warning` count the devices the confirmed
  ones leave worst at that level under `settings`. `ended_day` and
  `ended_month` count those that ended in the day and in the 30 days
  before `now`.
  """
  @spec counts(Scope.t(), Product.t(), String.t() | nil, AlarmSettings.t(), DateTime.t()) :: %{
          confirmed: non_neg_integer(),
          suspected: non_neg_integer(),
          devices: non_neg_integer(),
          unhealthy: non_neg_integer(),
          warning: non_neg_integer(),
          ended_day: non_neg_integer(),
          ended_month: non_neg_integer()
        }
  def counts(%Scope{} = scope, %Product{} = product, name, %AlarmSettings{} = settings, %DateTime{} = now) do
    day = DateTime.add(now, -1, :day)
    month = DateTime.add(now, -30, :day)
    query = scope |> product_query(product) |> where_name(name)

    totals =
      query
      |> where([alarm: f], is_nil(f.ended_at) or f.ended_at >= ^month)
      |> select([alarm: f], %{
        confirmed: filter(count(f.id), is_nil(f.ended_at) and f.stage == :confirmed),
        suspected: filter(count(f.id), is_nil(f.ended_at) and f.stage == :suspected),
        devices: filter(count(f.device_id, :distinct), is_nil(f.ended_at)),
        ended_day: filter(count(f.id), f.ended_at >= ^day),
        ended_month: filter(count(f.id), f.ended_at >= ^month)
      })
      |> Repo.one()

    levels =
      if totals.confirmed == 0,
        do: %{unhealthy: 0, warning: 0},
        else:
          query |> where([alarm: f], is_nil(f.ended_at) and f.stage == :confirmed) |> AlarmStats.worst_levels(settings)

    Map.merge(totals, levels)
  end

  @doc """
  The open alarm detections of `product` that `scope` sees, named `name`
  where one is given, each with its device.

  The confirmed come first, those that count for most under `settings` at
  the top and then the longest confirmed, then the suspected, the earliest
  raised at the top. At most #{@open_limit}.
  """
  @spec list_open(Scope.t(), Product.t(), String.t() | nil, AlarmSettings.t()) :: [Detection.t()]
  def list_open(%Scope{} = scope, %Product{} = product, name, %AlarmSettings{} = settings) do
    open =
      scope
      |> product_query(product)
      |> where_name(name)
      |> where([alarm: f], is_nil(f.ended_at))

    names = open |> distinct(true) |> select([alarm: f], f.key) |> Repo.all()
    ranks = Enum.map(names, &rank(AlarmSettings.counts_as(settings, &1)))

    open
    |> join(
      :left,
      [alarm: f],
      m in fragment("SELECT * FROM unnest(?::text[], ?::integer[]) AS m(name, rank)", ^names, ^ranks),
      as: :ranks,
      on: m.name == f.key
    )
    |> order_by([alarm: f, ranks: m],
      asc: fragment("CASE WHEN ? = 'suspected' THEN 3 ELSE coalesce(?, 2) END", f.stage, m.rank),
      asc: f.confirmed_at,
      asc: f.started_at,
      asc: f.id
    )
    |> limit(@open_limit)
    |> select([d, alarm: f], {f, d})
    |> Repo.all()
    |> Enum.map(fn {detection, device} -> %{detection | device: device} end)
  end

  # Where a confirmed one goes by what it counts as, worst first. The
  # suspected go after them all.
  defp rank(:unhealthy), do: 0
  defp rank(:warning), do: 1
  defp rank(:none), do: 2

  # The alarm detections of `product` on devices `scope` sees, raised in the
  # device's organization. `where_visible/2` needs the device as the first
  # binding.
  defp product_query(scope, %Product{id: product_id}) do
    Device
    |> where([d], is_nil(d.deleted_at))
    |> Visibility.where_visible(scope)
    |> join(:inner, [d], f in Detection,
      as: :alarm,
      on: f.device_id == d.id and f.org_id == d.org_id and f.product_id == ^product_id and f.kind == :alarm
    )
  end

  defp where_name(query, nil), do: query
  defp where_name(query, name), do: where(query, [alarm: f], f.key == ^name)
end
