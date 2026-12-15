defmodule NervesHub.Repo.Migrations.AddOutlierMetricsToProducts do
  @moduledoc """
  Adds the metrics a product's devices are compared on with their peers.

  Empty means the defaults (`NervesHub.Insights.Outliers.default_metrics/0`),
  so every product starts on them, and a later change to the defaults reaches
  every product that never chose its own. Until now every metric a device
  reported was compared, so a product's own metrics stop being compared until
  its members add them.
  """
  use Ecto.Migration

  def change() do
    alter table(:products) do
      add(:outlier_metrics, {:array, :text}, null: false, default: [])
    end
  end
end
