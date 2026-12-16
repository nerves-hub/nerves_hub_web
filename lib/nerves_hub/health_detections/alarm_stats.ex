defmodule NervesHub.HealthDetections.AlarmStats do
  @moduledoc """
  What a product's devices' alarms have done lately, for the Health signals
  page's Alarms settings: the names raised, how many devices raised the
  names each rule covers, and what last week's alarms would have counted as
  under other settings. The Alarms tab's header uses `worst_levels/2` too.

  Read from the product's alarm detections in PostgreSQL, so it goes back
  only as far as they do. The settings' figures are drawn from every device
  in the product, so the page shows them only to a member who sees every
  device. `worst_levels/2` counts only the devices its query reads, which
  the Alarms tab has already narrowed to those the member sees.
  Which rule covers a name is worked out here, with
  `NervesHub.HealthDetections.AlarmSettings.rule_for/2`, and only the names
  go to the database.
  """

  import Ecto.Query

  alias NervesHub.Devices.Device
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  # The most names `raised/2` gives, the most devices first.
  @most_names 500

  @doc """
  The alarm names raised on `product`'s devices since `since`, each with
  how many devices raised it, the most devices first. At most
  #{@most_names}.
  """
  @spec raised(Product.t(), DateTime.t()) :: [{String.t(), pos_integer()}]
  def raised(%Product{} = product, %DateTime{} = since) do
    product
    |> open_since(since)
    |> group_by([f], f.key)
    |> order_by([f], desc: count(f.device_id, :distinct), asc: f.key)
    |> limit(@most_names)
    |> select([f], {f.key, count(f.device_id, :distinct)})
    |> Repo.all()
  end

  @doc """
  How many of `product`'s devices raised an alarm since `since` with a name
  in each of `groups`, by group. A device that raised two names of a group
  counts once in it. A group with no names counts none.
  """
  @spec devices(Product.t(), DateTime.t(), %{term() => [String.t()]}) :: %{term() => non_neg_integer()}
  def devices(%Product{} = product, %DateTime{} = since, groups) when is_map(groups) do
    indexed = groups |> Map.keys() |> Enum.with_index()
    {names, indexes} = names_and_indexes(groups, indexed)

    counts =
      if names == [] do
        %{}
      else
        product
        |> open_since(since)
        |> join(
          :inner,
          [f],
          m in fragment("SELECT * FROM unnest(?::text[], ?::integer[]) AS m(name, grp)", ^names, ^indexes),
          as: :names,
          on: m.name == f.key
        )
        |> group_by([names: m], m.grp)
        |> select([f, names: m], {m.grp, count(f.device_id, :distinct)})
        |> Repo.all()
        |> Map.new()
      end

    Map.new(indexed, fn {group, index} -> {group, Map.get(counts, index, 0)} end)
  end

  defp names_and_indexes(groups, indexed) do
    Enum.unzip(for {group, index} <- indexed, name <- Map.fetch!(groups, group), do: {name, index})
  end

  @doc """
  What last week's alarms would have done under each of `settings`.

  `confirmed` is how many devices had an alarm confirmed in the 7 days to
  `now`, the same for every one; of those, `unhealthy` is how many would have
  had an alarm counting as Unhealthy and `warning` how many whose worst
  counted as Warning. The minutes in `settings` don't enter it: the alarms
  are the ones confirmed under the product's own.
  """
  @spec last_week(Product.t(), [AlarmSettings.t()], DateTime.t()) :: [
          %{confirmed: non_neg_integer(), warning: non_neg_integer(), unhealthy: non_neg_integer()}
        ]
  def last_week(%Product{} = product, settings, %DateTime{} = now) when is_list(settings) do
    confirmed = confirmed_in_week(product, now)

    names =
      confirmed
      |> distinct([f], f.key)
      |> select([f], f.key)
      |> Repo.all()

    devices = if names == [], do: 0, else: distinct_devices(confirmed)

    for %AlarmSettings{} = one <- settings do
      levels = Map.new(names, &{&1, AlarmSettings.counts_as(one, &1)})

      %{unhealthy: unhealthy, warning: warning} = worst_by_device(confirmed, names, levels)

      %{confirmed: devices, warning: warning, unhealthy: unhealthy}
    end
  end

  defp distinct_devices(query) do
    query
    |> select([f], count(f.device_id, :distinct))
    |> Repo.one()
  end

  @doc """
  How many devices among the alarm detections `query` reads are worst at
  each level under `settings`: `unhealthy`, and `warning` for no worse than
  Warning. A device whose alarms count for nothing is in neither. `query`
  names its detections' binding `:alarm`.
  """
  @spec worst_levels(Ecto.Queryable.t(), AlarmSettings.t()) :: %{
          unhealthy: non_neg_integer(),
          warning: non_neg_integer()
        }
  def worst_levels(query, %AlarmSettings{} = settings) do
    names =
      query
      |> distinct([alarm: f], f.key)
      |> select([alarm: f], f.key)
      |> Repo.all()

    worst_by_device(query, names, Map.new(names, &{&1, AlarmSettings.counts_as(settings, &1)}))
  end

  # How many devices are worst at each level, among the names that count.
  defp worst_by_device(query, names, levels) do
    case Enum.filter(names, &(levels[&1] != :none)) do
      [] -> %{unhealthy: 0, warning: 0}
      counting -> count_worst(query, counting, levels)
    end
  end

  defp count_worst(query, names, levels) do
    ranks = Enum.map(names, &if(levels[&1] == :unhealthy, do: 2, else: 1))

    by_device =
      query
      |> join(
        :inner,
        [alarm: f],
        m in fragment("SELECT * FROM unnest(?::text[], ?::integer[]) AS m(name, rank)", ^names, ^ranks),
        as: :names,
        on: m.name == f.key
      )
      |> group_by([alarm: f], f.device_id)
      |> select([names: m], %{rank: max(m.rank)})

    counts =
      from(w in subquery(by_device), group_by: w.rank, select: {w.rank, count()})
      |> Repo.all()
      |> Map.new()

    %{unhealthy: Map.get(counts, 2, 0), warning: Map.get(counts, 1, 0)}
  end

  # The product's alarm detections confirmed by `now` and open at some time
  # in the 7 days before it, on devices not deleted.
  defp confirmed_in_week(product, now) do
    week_ago = DateTime.add(now, -7, :day)

    product
    |> open_since(week_ago)
    |> where([f], not is_nil(f.confirmed_at) and f.confirmed_at <= ^now)
  end

  # The product's alarm detections open at some time since `since`, on
  # devices not deleted.
  defp open_since(%Product{id: product_id}, since) do
    from(f in Detection,
      as: :alarm,
      join: d in Device,
      on: d.id == f.device_id and d.product_id == f.product_id and is_nil(d.deleted_at),
      where: f.product_id == ^product_id and f.kind == :alarm,
      where: is_nil(f.ended_at) or f.ended_at >= ^since
    )
  end
end
