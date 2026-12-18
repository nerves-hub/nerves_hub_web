defmodule NervesHub.Repo.Migrations.AddOutlierMetricSettingsToProducts do
  @moduledoc """
  Adds how each metric a product compares with peers is judged, and the
  version every save of them moves on.

  `outlier_metric_settings` holds one entry per metric: which way counts and
  by at least how much. `outlier_metrics` stays the list of names, which a
  node on the release before this one still reads and writes, so a metric
  with no entry here is judged by its defaults (no minimum, either way, for a
  metric a device names itself). Nothing is copied in: every product starts
  on what those defaults say.
  """
  use Ecto.Migration

  def change() do
    alter table(:products) do
      add(:outlier_metric_settings, :jsonb, null: false, default: "[]")
      add(:outlier_metrics_version, :integer, null: false, default: 0)
    end
  end
end
