defmodule NervesHub.AnalyticsRepo.Migrations.AddDeviceLocationHistoryTable do
  use Ecto.Migration

  def change() do
    options = [
      partition_by: "toDate(timestamp)",
      # The read is one device's track, in order. Product leads because every
      # read is product-scoped.
      order_by: "(product_id, device_id, timestamp)",
      # Where a device carried by a person or a vehicle has been is personal
      # data, so it is kept no longer than alarm history is.
      ttl: "toDateTime(timestamp) + toIntervalDay(90)"
    ]

    create table(:device_location_history,
             primary_key: false,
             engine: "MergeTree",
             options: options
           ) do
      add(:timestamp, :"DateTime64(6, 'UTC')")

      add(:org_id, :UInt64)
      add(:product_id, :UInt64)
      add(:device_id, :UInt64)

      # The connection the report came in on: `device_connection_history.ref`,
      # which has the IP address a GeoIP location was looked up from.
      add(:connection_ref, :"Nullable(UUID)")

      # Null on an error. 0, 0 is a place, so it can't stand in for none.
      add(:latitude, :"Nullable(Float64)")
      add(:longitude, :"Nullable(Float64)")
      # Metres, when the device says.
      add(:accuracy, :"Nullable(Float64)")

      add(:source, :"LowCardinality(String)")

      # Empty unless the report was an error. Every report is written, errors
      # included, so a lookup that keeps failing shows as a run of them.
      add(:error_code, :"LowCardinality(String)")
      add(:error_description, :String)
    end
  end
end
