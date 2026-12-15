defmodule NervesHub.HealthDetections.AlarmList do
  @moduledoc """
  The alarm detections a product's Health signals page lists on its Alarms
  tab: the open ones, confirmed then suspected, and the ones that ended,
  narrowed to one alarm name where one is given.

  Every read is for a person and goes through
  `NervesHub.Devices.Visibility.where_visible/2`, so a member who sees only
  some devices sees only theirs. The open ones are read through the index on
  each product's open alarm detections.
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

  # The most open ones `list_open/4` gives, and names `names/3` gives.
  @open_limit 500
  @names_limit 200

  @doc "How many alarm detections are open in `product` on devices `scope` sees, for the tab's count."
  @spec open_count(Scope.t(), Product.t()) :: non_neg_integer()
  def open_count(%Scope{} = scope, %Product{} = product) do
    scope
    |> product_query(product)
    |> where([alarm: f], is_nil(f.ended_at))
    |> Repo.aggregate(:count)
  end

  @doc """
  The alarm detections of `product` that `scope` sees, named `name` where
  one is given, counted for the tab's header: the open ones confirmed and
  suspected, how many devices have one open, how many devices the confirmed
  ones make Unhealthy and how many no worse than Warning under `settings`,
  and how many ended in the day and in the 30 days before `now`.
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
  The alarm names of `product` that `scope` sees open, or ended since
  `since`, each with how many are open, the most open first, for the tab's
  filter. At most #{@names_limit}.
  """
  @spec names(Scope.t(), Product.t(), DateTime.t()) :: [{String.t(), non_neg_integer()}]
  def names(%Scope{} = scope, %Product{} = product, %DateTime{} = since) do
    scope
    |> product_query(product)
    |> where([alarm: f], is_nil(f.ended_at) or f.ended_at >= ^since)
    |> group_by([alarm: f], f.key)
    |> order_by([alarm: f], desc: filter(count(f.id), is_nil(f.ended_at)), asc: f.key)
    |> limit(@names_limit)
    |> select([alarm: f], {f.key, filter(count(f.id), is_nil(f.ended_at))})
    |> Repo.all()
  end

  @doc """
  The open alarm detections of `product` that `scope` sees, named `name`
  where one is given, each with its device: the confirmed first, those that
  count for most under `settings` at the top and then the longest
  confirmed, then the suspected, the earliest raised at the top. At most
  #{@open_limit}.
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

  @doc """
  A page of the alarm detections of `product` that `scope` sees that ended
  since `since`, named `name` where one is given, newest first, each with
  its device and who dismissed it. `counts/5` gives how many there are.
  """
  @spec list_ended(Scope.t(), Product.t(), String.t() | nil, DateTime.t(), pos_integer(), pos_integer()) ::
          [Detection.t()]
  def list_ended(%Scope{} = scope, %Product{} = product, name, %DateTime{} = since, page_number, page_size) do
    scope
    |> product_query(product)
    |> where_name(name)
    |> where([alarm: f], f.ended_at >= ^since)
    |> join(:left, [alarm: f], u in assoc(f, :feedback_by), as: :user)
    |> order_by([alarm: f], desc: f.ended_at, desc: f.id)
    |> offset(^((page_number - 1) * page_size))
    |> limit(^page_size)
    |> select([d, alarm: f, user: u], {f, d, u})
    |> Repo.all()
    |> Enum.map(fn {detection, device, user} -> %{detection | device: device, feedback_by: user} end)
  end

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
