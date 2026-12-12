defmodule NervesHub.Repo.Migrations.CreateDeviceAnomalies do
  use Ecto.Migration

  def change() do
    # One row per device, metric and episode: a metric leaving the device's
    # own usual range, from when it was raised until it ended
    # (`NervesHub.Anomalies.Anomaly`).
    create table(:device_anomalies) do
      add(:org_id, references(:orgs, on_delete: :delete_all), null: false)
      add(:product_id, references(:products, on_delete: :delete_all), null: false)
      add(:device_id, references(:devices, on_delete: :delete_all), null: false)

      add(:key, :text, null: false)
      add(:direction, :text, null: false, default: "up")
      add(:detector, :text, null: false)
      add(:detector_version, :text, null: false)

      add(:stage, :text, null: false, default: "suspected")
      add(:started_at, :utc_datetime, null: false)
      add(:detected_at, :utc_datetime, null: false)
      add(:confirmed_at, :utc_datetime)

      # The range the metric left, frozen when it was raised.
      add(:usual_low, :float, null: false)
      add(:typical, :float, null: false)
      add(:usual_high, :float, null: false)

      add(:latest, :float, null: false)
      add(:latest_at, :utc_datetime, null: false)
      add(:peak, :float, null: false)
      add(:last_outside_at, :utc_datetime, null: false)

      add(:firmware_uuid, :uuid)

      add(:ended_at, :utc_datetime)
      add(:end_reason, :text)

      add(:feedback, :text)
      add(:feedback_by_id, references(:users, on_delete: :nilify_all))
      add(:feedback_at, :utc_datetime)
      add(:note, :text)

      add(:metadata, :map, null: false, default: %{})

      timestamps()
    end

    # One open record per device, metric and detector, which is what lets a
    # repeated check insert with `ON CONFLICT DO NOTHING`.
    create(
      unique_index(:device_anomalies, [:device_id, :key, :detector],
        name: :device_anomalies_open_index,
        where: "ended_at IS NULL"
      )
    )

    create(index(:device_anomalies, [:device_id, :started_at]))
    create(index(:device_anomalies, [:product_id, :ended_at]))
    create(index(:device_anomalies, [:org_id]))
    create(index(:device_anomalies, [:feedback_by_id]))
  end
end
