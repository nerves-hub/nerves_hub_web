defmodule NervesHub.AnalyticsRepo.Migrations.AddDeviceConnectionRefusalHistoryTable do
  use Ecto.Migration

  def change() do
    options = [
      partition_by: "toDate(timestamp)",
      # The read is one device's attempts over a span of time. Product leads
      # because every read is product-scoped.
      order_by: "(product_id, identifier, timestamp)",
      # As long as location and alarm history are kept.
      ttl: "toDateTime(timestamp) + toIntervalDay(90)"
    ]

    create table(:device_connection_refusal_history,
             primary_key: false,
             engine: "MergeTree",
             options: options
           ) do
      add(:timestamp, :"DateTime64(6, 'UTC')")

      add(:product_id, :UInt64)
      # Not the device's id: one refused before it first connects has no row in
      # `devices` yet.
      add(:identifier, :String)

      add(:kind, :"LowCardinality(String)")

      # What the kind has to say, each empty for a kind that doesn't have it:
      # how far off the clock is, negative when it's behind, the start of the
      # key used, and the device that key belongs to.
      add(:clock_offset_seconds, :"Nullable(Int64)")
      add(:key, :String)
      add(:key_identifier, :String)
    end
  end
end
