defmodule NervesHub.Devices.Health do
  @moduledoc """
  Context for querying a device's current health status.

  One `DeviceHealth` row per device, written by
  `NervesHub.HealthDetections.Status` and replaced in place. There is no
  report history to truncate and no `latest_health_id` to keep pointed at
  the newest row — see `NervesHub.Devices.DeviceHealth` for what moved where.
  """

  import Ecto.Query

  alias NervesHub.AnalyticsRepo
  alias NervesHub.Devices
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Devices.DeviceHealthHistory
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  # More than five moves into a warning or unhealthy verdict in an hour. Only
  # levels that engaged count: settling back to healthy is the recovery, not
  # the symptom.
  @flapping_threshold 5
  @flapping_statuses ["warning", "unhealthy"]

  @doc "The device's `device_health` row, or nil before it has one."
  @spec latest(pos_integer()) :: DeviceHealth.t() | nil
  def latest(device_id), do: Repo.get_by(DeviceHealth, device_id: device_id)

  @doc """
  The device's stored health status, or `nil` before its first verdict.
  """
  @spec current_status(pos_integer()) :: :unknown | :healthy | :warning | :unhealthy | nil
  def current_status(device_id) do
    DeviceHealth
    |> where(device_id: ^device_id)
    |> select([h], h.status)
    |> Repo.one()
  end

  @doc """
  The product's devices whose health has been flapping: those with more than
  `@flapping_threshold` moves into a warning or unhealthy verdict in the last
  hour, worst first, capped at ten.

  Only transitions are recorded, so a count here is that many genuine changes
  of mind about the device rather than that many reports. A device sitting
  steadily unhealthy contributes one; a device crossing its threshold back and
  forth contributes one each time, which is the behaviour worth surfacing.

  Reads ClickHouse (`NervesHub.Devices.DeviceHealthHistory`); callers are
  expected to check that analytics is enabled first.
  """
  @spec flapping_health(Product.t()) :: [{Device.t(), non_neg_integer()}]
  def flapping_health(%Product{} = product) do
    DeviceHealthHistory
    |> where([h], h.org_id == ^product.org_id and h.product_id == ^product.id)
    |> where([h], h.timestamp >= fragment("now() - INTERVAL 1 HOUR"))
    |> where([h], h.status in ^@flapping_statuses)
    |> group_by([h], h.device_id)
    |> having([h], fragment("count() > ?", ^@flapping_threshold))
    |> select([h], %{device_id: h.device_id, count: fragment("count()")})
    |> order_by([h], desc: fragment("count()"))
    |> limit(10)
    |> AnalyticsRepo.all()
    |> Devices.with_counts(product)
  end

  @doc """
  How many devices in each of the given products are `:healthy`, at
  `:warning` and `:unhealthy`, for a page that covers several products at
  once, such as the organizations home page.

  Devices that have reported no health are not counted, so a product whose
  devices have never reported reads as all zeroes rather than as healthy. A
  product with no device reporting at all is left out of the map.
  """
  @spec status_counts_by_product([pos_integer()]) :: %{
          pos_integer() => %{healthy: non_neg_integer(), warning: non_neg_integer(), unhealthy: non_neg_integer()}
        }
  def status_counts_by_product([]), do: %{}

  def status_counts_by_product(product_ids) when is_list(product_ids) do
    empty = %{healthy: 0, warning: 0, unhealthy: 0}

    Device
    |> join(:inner, [d], lh in assoc(d, :latest_health))
    |> where([d], d.product_id in ^product_ids)
    |> where([_, lh], lh.status in ^[:healthy, :warning, :unhealthy])
    |> Repo.exclude_deleted()
    |> group_by([d, lh], [d.product_id, lh.status])
    |> select([d, lh], {d.product_id, lh.status, count(d.id)})
    |> Repo.all()
    |> Enum.reduce(%{}, fn {product_id, status, count}, acc ->
      Map.update(acc, product_id, Map.put(empty, status, count), &Map.put(&1, status, count))
    end)
  end
end
