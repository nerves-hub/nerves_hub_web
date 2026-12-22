defmodule NervesHub.Repo.Migrations.AddTimesToDeviceComponentUpdateStatuses do
  use Ecto.Migration

  def change() do
    # When the device first did more about the update than wait, and when the
    # component got to the status it has now. `inserted_at` is when the device
    # first mentioned it, which is usually to say it's queued, and `updated_at`
    # moves each time the device sends its latest status again, as it does
    # when it reconnects.
    #
    # Null on rows written before this, or by a node on an earlier release,
    # and the device page leaves the time out for those.
    alter table(:device_component_update_statuses) do
      add(:started_at, :utc_datetime_usec)
      add(:status_since, :utc_datetime_usec)
    end
  end
end
