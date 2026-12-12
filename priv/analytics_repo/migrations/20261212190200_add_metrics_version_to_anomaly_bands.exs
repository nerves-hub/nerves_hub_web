defmodule NervesHub.AnalyticsRepo.Migrations.AddMetricsVersionToAnomalyBands do
  use Ecto.Migration

  # The version of the product's metrics a range was worked out with
  # (`products.anomaly_metrics_version`). A check judges only against ranges
  # of the product's current version, so nothing is raised under a list
  # that has been saved over.
  #
  # Added to the end of the sort key, so ranges of two versions of the same
  # device and metric never replace each other on merge: a refresh that
  # began before a save and wrote after it would otherwise leave the new
  # version with no ranges until the next one. ClickHouse only lets a new
  # column into the sort key without a DEFAULT clause; rows from before read
  # as 0, the version a product starts at.
  #
  # A column can't come out of the sort key again, so this has no down.
  def up() do
    execute("""
    ALTER TABLE anomaly_bands
      ADD COLUMN metrics_version UInt32,
      MODIFY ORDER BY (product_id, device_id, key, metrics_version)
    """)
  end
end
