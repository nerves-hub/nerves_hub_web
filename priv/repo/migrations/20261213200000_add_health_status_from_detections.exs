defmodule NervesHub.Repo.Migrations.AddHealthStatusFromDetections do
  @moduledoc """
  Works a device's health status out from its detections, and removes the
  Disconnects threshold.

  - `products.health_status` is what each kind of detection counts as in the
    product. It's `{}` until its members change it, which reads as the
    defaults.
  - `device_health.causes` are the detections that count toward the device's
    status, `status_since` is when the status began, and `metrics_judged`
    says whether the device's last evaluation judged any metric, which tells
    Healthy from Unknown when nothing counts. The status a device has now
    began no later than its row's last change, so that's when it's taken to
    have begun.
  - A dismissed threshold detection keeps its metric quiet until the metric
    is back within its warning threshold, so evaluations read them beside
    the open ones, through an index of their own.
  - Disconnects, the built-in threshold, is deleted from every health
    profile: flapping connections take its place. A device it holds changes
    status at its next evaluation.
  """
  use Ecto.Migration

  def up() do
    alter table(:products) do
      add(:health_status, :map, null: false, default: %{})
    end

    alter table(:device_health) do
      add(:causes, :map, null: false, default: fragment("'[]'::jsonb"))
      add(:status_since, :utc_datetime_usec)
      add(:metrics_judged, :boolean, null: false, default: false)
    end

    create(
      index(:device_health_detections, [:device_id],
        name: :device_health_detections_dismissed_uncleared_index,
        where: "end_reason = 'dismissed' AND cleared_at IS NULL"
      )
    )

    flush()

    execute("""
    UPDATE device_health
    SET status_since = updated_at, metrics_judged = status <> 'unknown'
    """)

    execute("DELETE FROM health_profile_metrics WHERE built_in AND key = 'disconnects'")
  end

  def down() do
    drop(index(:device_health_detections, [:device_id], name: :device_health_detections_dismissed_uncleared_index))

    alter table(:device_health) do
      remove(:causes)
      remove(:status_since)
      remove(:metrics_judged)
    end

    alter table(:products) do
      remove(:health_status)
    end
  end
end
