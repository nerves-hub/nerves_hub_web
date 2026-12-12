defmodule NervesHub.Repo.Migrations.AddOutliersEnabledToProducts do
  use Ecto.Migration

  def change() do
    # Whether the product's devices are compared with their peers
    # (`NervesHub.Insights.Outliers`). On for every product, existing ones
    # included, since they've had it on since it shipped.
    alter table(:products) do
      add(:outliers_enabled, :boolean, null: false, default: true)
    end
  end
end
