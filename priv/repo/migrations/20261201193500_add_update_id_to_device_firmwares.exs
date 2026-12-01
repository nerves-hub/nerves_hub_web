defmodule NervesHub.Repo.Migrations.AddUpdateIdToDeviceFirmwares do
  @moduledoc """
  Links a firmware a device installed to the update attempt that sent it,
  through the attempt's `uuid`, the ID devices and webhooks know it by.

  Null when NervesHub didn't send the install (a first connection, a local
  update or a revert), for every install recorded before this, and once
  `NervesHub.Workers.DeleteEndedUpdateAttempts` deletes the attempt. Its index
  is added concurrently by the next migration.
  """
  use Ecto.Migration

  def change() do
    alter table(:device_firmwares) do
      add(:update_id, references(:device_update_attempts, column: :uuid, type: :uuid, on_delete: :nilify_all))
    end
  end
end
