defmodule NervesHub.Repo.Migrations.AddProductIdToDeviceUpdateAttempts do
  @moduledoc """
  Gives each update attempt the product it was made in, so a product's update
  history can be read from this table rather than from ClickHouse.

  It is the product at the time, as `device_update_history` keeps it: a device
  that moves to another product leaves its attempts with the one it was in.

  Nodes still on the previous release insert attempts through the
  `inflight_updates` view, which has no such column, so a trigger gives an
  attempt inserted without a product its device's. The column, the fill and
  the trigger commit together, and adding the column locks the table until
  then, so no attempt is left without one whichever release inserts it. The
  migration that drops the view must drop the trigger and its function too.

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

    execute("""
    CREATE FUNCTION device_update_attempts_set_product_id() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
    BEGIN
      SELECT d.product_id INTO NEW.product_id FROM devices d WHERE d.id = NEW.device_id;
      RETURN NEW;
    END
    $$
    """)

    execute("""
    CREATE TRIGGER device_update_attempts_set_product_id
    BEFORE INSERT ON device_update_attempts
    FOR EACH ROW
    WHEN (NEW.product_id IS NULL)
    EXECUTE FUNCTION device_update_attempts_set_product_id()
    """)
  end

  def down() do
    execute("DROP TRIGGER device_update_attempts_set_product_id ON device_update_attempts")
    execute("DROP FUNCTION device_update_attempts_set_product_id()")

    alter table(:device_update_attempts) do
      remove(:product_id)
    end
  end
end
