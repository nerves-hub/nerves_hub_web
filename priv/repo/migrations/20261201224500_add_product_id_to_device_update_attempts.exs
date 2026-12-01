defmodule NervesHub.Repo.Migrations.AddProductIdToDeviceUpdateAttempts do
  @moduledoc """
  Gives each update attempt the product it was made in, so a product's update
  history can be read from this table rather than from ClickHouse.

  It is the product at the time, as `device_update_history` keeps it: a device
  that moves to another product leaves its attempts with the one it was in.

  Nullable, because nodes still on the previous release insert attempts through
  the `inflight_updates` view, which has no such column.
  `NervesHub.Workers.BackfillUpdateAttempts` fills in what they leave empty.
  Its indexes are added concurrently by the next migration.
  """
  use Ecto.Migration

  def up() do
    alter table(:device_update_attempts) do
      add(:product_id, references(:products, on_delete: :delete_all))
    end

    execute("""
    UPDATE device_update_attempts a
    SET product_id = d.product_id
    FROM devices d
    WHERE d.id = a.device_id
    """)
  end

  def down() do
    alter table(:device_update_attempts) do
      remove(:product_id)
    end
  end
end
