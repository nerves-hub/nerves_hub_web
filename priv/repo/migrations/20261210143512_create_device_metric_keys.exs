defmodule NervesHub.Repo.Migrations.CreateDeviceMetricKeys do
  use Ecto.Migration

  def change() do
    # The metric names each device has reported in the last 30 days, besides
    # the default set, so `NervesHub.Devices.MetricKeys` can hold a device to a
    # limit on how many it has without asking ClickHouse.
    #
    # One row per device and name. A device that reports only the default
    # names has none, and one that reports a stable set has its rows written
    # once a day.
    #
    # No backfill. A device's names are counted from its first report after
    # this ships.
    create table(:device_metric_keys, primary_key: false) do
      # The primary key leads with the device, which is how every query reaches
      # this table, so it is also the foreign key's index.
      add(:device_id, references(:devices, on_delete: :delete_all), primary_key: true, null: false)
      add(:key, :text, primary_key: true, null: false)

      # The day the device last reported the name, by the server's clock. A
      # name holds its place for 30 days after this, as long as ClickHouse
      # keeps its readings.
      add(:last_reported_on, :date, null: false)
    end
  end
end
