defmodule NervesHub.Repo.Migrations.CreateAnomalyRangeRuns do
  use Ecto.Migration

  def change() do
    # When each detector last worked out a product's usual ranges, and with
    # which version of the product's metrics (`NervesHub.Anomalies.record_ranges/3`),
    # so a page can say when a save has taken effect. One row per product and
    # detector, never moved back to an older version.
    create table(:anomaly_range_runs) do
      add(:product_id, references(:products, on_delete: :delete_all), null: false)
      add(:detector, :text, null: false)
      add(:metrics_version, :integer, null: false)
      add(:ran_at, :utc_datetime, null: false)
    end

    create(unique_index(:anomaly_range_runs, [:product_id, :detector]))
  end
end
