defmodule NervesHub.Repo.Migrations.AddRatingToDeviceAnomalies do
  use Ecto.Migration

  def change() do
    # Whether a person found an ended anomaly useful, from the product's
    # Anomalies page (`NervesHub.Anomalies.rate/3`). Kept apart from
    # `feedback`, which says what a dismissed one was: a node on an earlier
    # release reads `feedback` as an enum it can't extend, and never selects
    # these columns.
    alter table(:device_anomalies) do
      add(:rating, :text)
      add(:rated_by_id, references(:users, on_delete: :nilify_all))
      add(:rated_at, :utc_datetime)
    end

    create(index(:device_anomalies, [:rated_by_id]))
  end
end
