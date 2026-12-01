defmodule NervesHub.Repo.Migrations.AddUpdateIdIndexToDeviceFirmwares do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change() do
    # Deleting an ended attempt nulls the installs that point at it, which
    # needs this to find them.
    create(index(:device_firmwares, [:update_id], concurrently: true))
  end
end
