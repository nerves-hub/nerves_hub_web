defmodule NervesHub.Repo.Migrations.AddComponentsReportedAtToLatestDeviceConnections do
  use Ecto.Migration

  def change() do
    # When the device last sent its components. A snapshot the same as the one
    # before it changes no component, so nothing else says it came.
    #
    # Null until the device's next snapshot, and the device page goes by when
    # its components last changed until then.
    alter table(:latest_device_connections) do
      add(:components_reported_at, :utc_datetime_usec)
    end
  end
end
