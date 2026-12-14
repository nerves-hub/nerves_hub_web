defmodule NervesHub.AnalyticsRepo.Migrations.AddDeviceComponentHistoryTable do
  use Ecto.Migration

  def change() do
    options = [
      partition_by: "toDate(timestamp)",
      # The read is one component's timeline, for the Recent list on its
      # panel, and the same prefix without the serial gives the device's.
      # Product leads because every read is product-scoped.
      order_by: "(product_id, device_id, namespace, serial, timestamp)",
      # As long as alarm history: only changes are written, and a gateway's
      # sensors change rarely.
      ttl: "toDateTime(timestamp) + toIntervalDay(90)"
    ]

    create table(:device_component_history,
             primary_key: false,
             engine: "MergeTree",
             options: options
           ) do
      add(:timestamp, :"DateTime64(6, 'UTC')")

      add(:org_id, :UInt64)
      add(:product_id, :UInt64)
      add(:device_id, :UInt64)

      add(:namespace, :"LowCardinality(String)")
      add(:serial, :String)

      # "appeared", "missing", "returned", "version_changed" or "forgotten".
      add(:event, :"LowCardinality(String)")

      # For "missing", "unreachable" or "unlisted". Empty otherwise.
      add(:detail, :String)

      # Every version the component reported at the time, keyed by what it
      # holds ("firmware", "keypad_config").
      add(:versions, :"Map(LowCardinality(String), String)")

      # For "version_changed", each of `versions` that moved and what it moved
      # from. One row per component however many moved in a snapshot. Empty
      # otherwise.
      add(:previous_versions, :"Map(LowCardinality(String), String)")
    end
  end
end
