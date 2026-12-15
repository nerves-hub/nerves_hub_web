defmodule NervesHub.Repo.Migrations.DropDeviceAnomaliesView do
  @moduledoc """
  Drops the `device_anomalies` view, and the trigger and function that made a
  peers episode raised through it an outlier.

  `RenameDeviceAnomaliesToDeviceHealthDetections` left them for nodes still on
  the release before it, which read and write `device_anomalies`. Those nodes
  lose them here, so anything they do with anomalies fails until they're
  replaced.

  The rename's backfill runs again, so no peers row is left an anomaly once
  the trigger is gone. Going back down puts the view and trigger back as the
  rename made them.
  """
  use Ecto.Migration

  # The columns the release before the rename reads, as it last saw them.
  @old_columns """
  id, org_id, product_id, device_id, key, direction, detector, detector_version,
  stage, started_at, detected_at, confirmed_at, usual_low, typical, usual_high,
  latest, latest_at, peak, last_outside_at, firmware_uuid, ended_at, end_reason,
  feedback, feedback_by_id, feedback_at, note, metadata, inserted_at, updated_at,
  rating, rated_by_id, rated_at
  """

  def up() do
    execute("DROP VIEW device_anomalies")
    execute("DROP TRIGGER device_health_detections_set_outlier_kind ON device_health_detections")
    execute("DROP FUNCTION device_health_detections_set_outlier_kind()")

    execute("UPDATE device_health_detections SET kind = 'outlier' WHERE detector = 'peers' AND kind <> 'outlier'")
  end

  def down() do
    execute("""
    CREATE FUNCTION device_health_detections_set_outlier_kind() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
    BEGIN
      NEW.kind := 'outlier';
      RETURN NEW;
    END
    $$
    """)

    execute("""
    CREATE TRIGGER device_health_detections_set_outlier_kind
    BEFORE INSERT ON device_health_detections
    FOR EACH ROW
    WHEN (NEW.detector = 'peers')
    EXECUTE FUNCTION device_health_detections_set_outlier_kind()
    """)

    execute("""
    CREATE VIEW device_anomalies AS
    SELECT #{@old_columns}
    FROM device_health_detections
    WHERE kind IN ('anomaly', 'outlier')
    """)
  end
end
