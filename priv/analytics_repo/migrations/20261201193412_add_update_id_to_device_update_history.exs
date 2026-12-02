defmodule NervesHub.AnalyticsRepo.Migrations.AddUpdateIdToDeviceUpdateHistory do
  use Ecto.Migration

  def change() do
    # The attempt the row is the outcome of: `device_update_attempts.uuid`, the
    # ID the device and the `device.firmware_update.finished` webhook are given
    # too. An attempt reopened after its outcome was recorded, which then
    # succeeds, has a second row with the same ID.
    #
    # Empty when unknown, as the firmware uuids are: a success with no attempt
    # (firmware the device took without being sent it), and every row written
    # before this column existed or by a node still on the previous release.
    alter table(:device_update_history) do
      add(:update_id, :String)
    end
  end
end
