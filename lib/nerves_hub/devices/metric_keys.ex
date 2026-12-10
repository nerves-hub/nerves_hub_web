defmodule NervesHub.Devices.MetricKeys do
  @moduledoc """
  The metric names each product's devices have reported lately, and the limit
  on how many.

  A device names its own metrics, and each name it uses is another value in
  ClickHouse's `LowCardinality` key column, another entry in the devices list's
  advanced-query autosuggest, and another group in any query that reads a
  product's history by name, such as the health profiles page's observed
  ranges. `NervesHub.Devices.Metrics` caps how many names one report may carry,
  but a device that puts a counter or a timestamp into its names stays under
  that cap on every report and still writes new names every time, and
  ClickHouse keeps 30 days of them.

  So a product's devices may hold at most `max_keys_per_product/0` names
  between them (50 by default, `DEVICE_METRICS_MAX_KEYS_PER_PRODUCT`), besides
  `NervesHub.Devices.Metrics.default_metrics/0`, which NervesHubLink sends and
  which are always stored. The limit is the product's rather than each
  device's because a product's firmware reports the same names on each of its
  devices, so the product's set is what those columns and lists grow with:

    * A name the product holds is stored, whichever of its devices reports it.
    * A new name is stored while the product has room for it, and holds its
      place until no device in the product has reported it for 30 days. By
      then ClickHouse has expired its readings, so it costs those queries
      nothing.
    * New names past the limit are dropped, in sorted order so a report over
      it keeps the same ones each time, and the rest of the report is stored.
      The product's operators get a notification, at most one a minute from
      each node.

  One device with a counter in its names can fill its product's room within a
  few reports, and the product's other devices then can't add a name either
  until the junk ones go 30 days unreported. The notification is how the
  operators find out.

  ## Where the names are kept

  In PostgreSQL, one `NervesHub.Devices.ProductMetricKey` row per product and
  name, with the day a device last reported it. A row is written when a name is
  first admitted and then about once a day while devices keep reporting it, so
  a product whose firmware reports a stable set costs a few writes a day, and
  one whose devices report only the default names costs nothing.

  Reads come from `NervesHub.Devices.MetricKeys.Cache` on the node handling the
  report, so a node reads a product's rows about once an hour rather than once
  per report. A product's devices are spread over every node, so a node's entry
  can lack names another node has admitted since. A name the entry doesn't
  hold is therefore settled in a transaction that locks the product's row and
  reads its names again, which also keeps nodes admitting names at the same
  moment from taking the product past its limit. That costs a query only when
  a name is new to the node: once the entry shows the product full, a new name
  is dropped without one, so a device sending junk names to a full product
  costs nothing per report.
  """

  import Ecto.Query

  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.MetricKeys.Cache
  alias NervesHub.Devices.Metrics
  alias NervesHub.Devices.ProductMetricKey
  alias NervesHub.ProductNotifications
  alias NervesHub.Products.Product
  alias NervesHub.RateLimit.Metrics, as: RateLimit
  alias NervesHub.Repo

  @default_max_keys_per_product 50

  # How long a name holds its place after its last report: as long as
  # ClickHouse keeps its readings (the `device_metrics` TTL).
  @retention_days 30

  # One notification a minute per product from each node. The bucket refills a
  # token a second and a notification takes a minute's worth, as
  # `NervesHub.Devices.Metrics` spaces its own.
  @notify_tokens_per_sec 1
  @notify_max_capacity 60
  @notify_token_cost 60

  @type reading() :: {String.t(), float()}

  @doc """
  How many names a product's devices may hold between them, besides the
  default ones.
  """
  @spec max_keys_per_product() :: pos_integer()
  def max_keys_per_product() do
    :nerves_hub
    |> Application.get_env(:device_metrics, [])
    |> Keyword.get(:max_keys_per_product, @default_max_keys_per_product)
  end

  @doc """
  How many days a name holds its place after a device last reported it.
  """
  def retention_days(), do: @retention_days

  @doc """
  The readings the device may store, in the order given.

  Gives each new name a place while the device's product has room, records the
  day for each name the product holds, and raises a notification for any new
  names it had no room for. Readings with only default names touch nothing.
  """
  @spec admit([reading()], DeviceInfo.t()) :: [reading()]
  def admit(readings, %DeviceInfo{} = device_info) do
    case counted_names(readings) do
      [] ->
        readings

      names ->
        dropped = settle(device_info.product_id, names, Date.utc_today())
        :ok = notify_dropped(device_info, dropped)

        Enum.reject(readings, fn {name, _value} -> name in dropped end)
    end
  end

  # The names in `readings` that count towards the limit.
  defp counted_names(readings) do
    defaults = Metrics.default_metrics()

    for {name, _value} <- readings, name not in defaults, uniq: true, do: name
  end

  # Which of `names` the product has no room for. Answered from the cache
  # whenever it can be.
  defp settle(product_id, names, today) do
    held = held_names(product_id, today)
    {holding, new} = Enum.split_with(names, &Map.has_key?(held, &1))

    cond do
      new == [] ->
        :ok = refresh(product_id, held, holding, today)
        []

      # The product was full when this node last read its names, and a name
      # gets a place only while there is room, so no node can have admitted
      # one since: what this node doesn't know is new to the product too.
      map_size(held) >= max_keys_per_product() ->
        :ok = refresh(product_id, held, holding, today)
        new

      true ->
        admit_new(product_id, names, today)
    end
  end

  # Under the product's row lock, so the names read here are every node's and
  # stay so until the new ones are written.
  defp admit_new(product_id, names, today) do
    {:ok, {held, dropped}} =
      Repo.transact(fn ->
        case lock_product(product_id) do
          nil ->
            # The product has gone, and its devices with it. Nothing to store
            # under it.
            {:ok, {%{}, names}}

          _product_id ->
            held = load(product_id, cutoff(today))
            {holding, new} = Enum.split_with(names, &Map.has_key?(held, &1))
            room = max(max_keys_per_product() - map_size(held), 0)
            {admitted, dropped} = new |> Enum.sort() |> Enum.split(room)
            written = admitted ++ stale(held, holding, today)

            :ok = write(product_id, written, today)

            {:ok, {Map.merge(held, Map.new(written, &{&1, today})), dropped}}
        end
      end)

    :ok = Cache.put(product_id, held)
    dropped
  end

  # `FOR NO KEY UPDATE` rather than `FOR UPDATE`: rows that reference the
  # product (a device being added, the names written here) take a key share
  # lock on it, which this doesn't block.
  defp lock_product(product_id) do
    Product
    |> where(id: ^product_id)
    |> select([p], p.id)
    |> lock("FOR NO KEY UPDATE")
    |> Repo.one()
  end

  # The names the product holds today, each with the day a device last
  # reported it. Cached entries are filtered again here because a name can
  # expire while its entry is cached.
  defp held_names(product_id, today) do
    cutoff = cutoff(today)

    product_id
    |> Cache.fetch(fn -> load(product_id, cutoff) end)
    |> Map.reject(fn {_name, last_reported_on} -> Date.before?(last_reported_on, cutoff) end)
  end

  defp cutoff(today), do: Date.add(today, -@retention_days)

  # The product's rows, less the ones that have expired, which are deleted
  # while we're here: a product whose names keep changing would otherwise keep
  # adding rows for as long as it exists.
  defp load(product_id, cutoff) do
    {held, expired} =
      ProductMetricKey
      |> where(product_id: ^product_id)
      |> select([k], {k.key, k.last_reported_on})
      |> Repo.all()
      |> Enum.split_with(fn {_name, last_reported_on} -> not Date.before?(last_reported_on, cutoff) end)

    _ =
      if expired != [] do
        ProductMetricKey
        |> where(product_id: ^product_id)
        |> where([k], k.last_reported_on < ^cutoff)
        |> Repo.delete_all()
      end

    Map.new(held)
  end

  # The names held whose day is not yet today. A name is written again only
  # on the first report of the day that carries it, by each node.
  defp stale(held, holding, today), do: Enum.filter(holding, &Date.before?(Map.fetch!(held, &1), today))

  # Moves the day on for names the product already holds. An update rather
  # than an upsert, so it never adds a row outside the lock `admit_new/3` takes.
  defp refresh(product_id, held, holding, today) do
    case stale(held, holding, today) do
      [] ->
        :ok

      names ->
        {_count, nil} =
          ProductMetricKey
          |> where(product_id: ^product_id)
          |> where([k], k.key in ^names)
          |> Repo.update_all(set: [last_reported_on: today])

        Cache.put(product_id, Map.merge(held, Map.new(names, &{&1, today})))
    end
  end

  defp write(_product_id, [] = _names, _today), do: :ok

  defp write(product_id, names, today) do
    rows = for name <- names, do: %{product_id: product_id, key: name, last_reported_on: today}

    {_count, nil} =
      Repo.insert_all(ProductMetricKey, rows,
        on_conflict: {:replace, [:last_reported_on]},
        conflict_target: [:product_id, :key]
      )

    :ok
  end

  defp notify_dropped(_device_info, []), do: :ok

  # The notification costs a PostgreSQL upsert, and a full product drops names
  # on every report from every device sending them.
  defp notify_dropped(device_info, [example | _rest]) do
    case RateLimit.hit(
           "metric_keys_product_#{device_info.product_id}",
           @notify_tokens_per_sec,
           @notify_max_capacity,
           @notify_token_cost
         ) do
      {:allow, _count} ->
        _ = ProductNotifications.create_metric_keys_limit_notification!(device_info, example, max_keys_per_product())
        :ok

      {:deny, _ms} ->
        :ok
    end
  end
end
