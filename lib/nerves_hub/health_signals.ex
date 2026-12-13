defmodule NervesHub.HealthSignals do
  @moduledoc """
  What a product's devices signal about their health besides their health
  status, put together: anomalies, a device unlike its own usual range
  (`NervesHub.Anomalies`), and outliers, a device unlike the others on its
  firmware and memory size (`NervesHub.Insights.Outliers`).

  Neither makes a device unhealthy. A product's Health signals page lists
  each on its own tab; this is for the lists that rank devices by both, such
  as the Device health signals card on the Insights page.

  Anomalies come from PostgreSQL, through the scope, so a member sees only
  those on devices they can see, and only where the product's anomalies are
  visible to them. Outliers come from a result of `Outliers.find/3` the
  caller already has, since finding them reads ClickHouse; a caller with
  none, such as a member who sees only some devices, passes nil.
  """

  import Ecto.Query

  alias NervesHub.Accounts.Scope
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.Visibility
  alias NervesHub.Insights.Outliers
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @type entry() :: %{
          device: Device.t(),
          anomalies: [Anomaly.t()],
          outlier: Outliers.device() | nil,
          firmware: String.t() | nil
        }

  @doc """
  The devices with a signal to look at first, at most `limit`, and how
  many devices have one at all.

  Devices with both signals come first, then those with an anomaly, the one
  open longest first, then the outliers in the order `Outliers.find/3` gave
  them (most metrics out, then furthest out). Each entry has the device,
  with its latest connection, its open anomalies, the longest running first,
  its entry in `found` (nil for a device with no outlier), and the version
  of the firmware it was judged on.
  """
  @spec leading(Scope.t(), Product.t(), Outliers.t() | nil, pos_integer()) ::
          %{total: non_neg_integer(), entries: [entry()]}
  def leading(%Scope{} = scope, %Product{} = product, found, limit) do
    since = Anomalies.open_since_by_device(scope, product)
    outliers = if found, do: found.devices, else: []
    order = outliers |> Enum.with_index() |> Map.new(fn {outlier, index} -> {outlier.id, index} end)
    by_id = Map.new(outliers, &{&1.id, &1})

    ids =
      (Map.keys(since) ++ Map.keys(by_id))
      |> Enum.uniq()
      |> Enum.sort_by(&rank(&1, since, order))

    top = Enum.take(ids, limit)
    anomalies = Anomalies.open_on_devices(scope, product, top)
    devices = devices(scope, product, top -- Map.keys(anomalies))
    versions = Anomalies.firmware_versions(product, anomalies |> Map.values() |> List.flatten())

    entries =
      for id <- top,
          device = device(id, anomalies, devices),
          not is_nil(device),
          entry = entry(device, Map.get(anomalies, id, []), by_id[id], versions),
          not is_nil(entry),
          do: entry

    %{total: length(ids), entries: entries}
  end

  # Both signals, then an anomaly, the longest open first, then an outlier,
  # in the order they were found.
  defp rank(id, since, order) do
    case {since[id], order[id]} do
      {%DateTime{} = started, index} when not is_nil(index) -> {0, DateTime.to_unix(started), index}
      {%DateTime{} = started, nil} -> {1, DateTime.to_unix(started), 0}
      {nil, index} -> {2, 0, index}
    end
  end

  # A device whose only anomaly ended between the two reads in `leading/4`
  # has neither signal by now, so it gets no entry.
  defp entry(_device, [], nil, _versions), do: nil

  defp entry(device, open, outlier, versions) do
    %{device: device, anomalies: open, outlier: outlier, firmware: firmware(outlier, open, versions)}
  end

  defp device(id, anomalies, devices) do
    case anomalies do
      %{^id => [%Anomaly{device: device} | _]} -> device
      _none -> devices[id]
    end
  end

  @doc """
  `ids`' devices in `product` that `scope` can see, with their latest
  connection, by ID. Deleted devices are left out.
  """
  @spec devices(Scope.t(), Product.t(), [pos_integer()]) :: %{pos_integer() => Device.t()}
  def devices(_scope, _product, []), do: %{}

  def devices(scope, %Product{id: product_id}, ids) do
    Device
    |> where([d], d.product_id == ^product_id and d.id in ^ids and is_nil(d.deleted_at))
    |> Visibility.where_visible(scope)
    |> preload(:latest_connection)
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end

  # The firmware it's compared on now, else the one its anomaly was raised on.
  defp firmware(%{firmware: %{version: version}}, _anomalies, _versions), do: version
  defp firmware(_outlier, [%Anomaly{firmware_uuid: uuid} | _], versions), do: versions[uuid]
  defp firmware(_outlier, _anomalies, _versions), do: nil
end
