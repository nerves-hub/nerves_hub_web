defmodule NervesHub.Repo.Migrations.AddFlappingConnections do
  @moduledoc """
  Adds each product's flapping connections settings, and when a dismissed detection's device settled.

  `products.flapping` holds the numbers the flapping detector judges a
  product's devices with (`NervesHub.HealthDetections.FlappingSettings`). It
  stays empty until the product's members change them, and an empty one
  reads as the defaults, so flapping is on for every product.

  `device_health_detections.cleared_at` is when the device of a dismissed
  detection settled again. Until then, the detector raises nothing new for
  it.
  """
  use Ecto.Migration

  def change() do
    alter table(:products) do
      add(:flapping, :map)
    end

    alter table(:device_health_detections) do
      add(:cleared_at, :utc_datetime)
    end
  end
end
