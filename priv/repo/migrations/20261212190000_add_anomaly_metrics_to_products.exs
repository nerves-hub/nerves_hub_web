defmodule NervesHub.Repo.Migrations.AddAnomalyMetricsToProducts do
  use Ecto.Migration

  def change() do
    # The metrics anomalies watch in the product, each with the direction
    # that's a problem and how far outside a device's usual range it has to
    # go (`NervesHub.Anomalies.Metric`). Empty or null means the defaults
    # (`NervesHub.Anomalies.default_metrics/0`), so a later change to the
    # defaults reaches every product that never chose its own.
    #
    # The version goes up with every save, and each detector judges only
    # against ranges it worked out with the product's current one.
    alter table(:products) do
      add(:anomaly_metrics, :jsonb)
      add(:anomaly_metrics_version, :integer, null: false, default: 0)
    end
  end
end
