defmodule NervesHub.AnalyticsRepo.Migrations.AddAnomalyBandsTable do
  use Ecto.Migration

  def change() do
    # The basic anomaly detector's usual ranges, one per device and metric
    # (`NervesHub.Anomalies.BasicDetector`), worked out twice a day from the
    # last 7 days of `device_metrics` by a single `INSERT ... SELECT`.
    #
    # Each refresh writes a product's ranges with the same `computed_at`, and
    # a check reads only the newest refresh's, so a device that no longer has
    # a range (not enough readings on its new firmware) isn't judged against
    # an old one. Rows of the same device and metric collapse to the newest
    # on merge, and three days covers a refresh that fails a few times.
    options = [
      order_by: "(product_id, device_id, key)",
      ttl: "computed_at + toIntervalDay(3)"
    ]

    create table(:anomaly_bands,
             primary_key: false,
             engine: "ReplacingMergeTree(computed_at)",
             options: options
           ) do
      add(:computed_at, :"DateTime('UTC')")

      add(:product_id, :UInt64)
      add(:device_id, :UInt64)
      add(:key, :"LowCardinality(String)")

      # The firmware the range was worked out on: the device's newest.
      add(:firmware_uuid, :"LowCardinality(String)")

      # The 10th percentile, median and 90th percentile of the device's
      # 15-minute means.
      add(:low, :Float64)
      add(:typical, :Float64)
      add(:high, :Float64)

      # How many 15-minute means went in, and when the first one began.
      add(:means, :UInt32)
      add(:first_at, :"DateTime('UTC')")
    end
  end
end
