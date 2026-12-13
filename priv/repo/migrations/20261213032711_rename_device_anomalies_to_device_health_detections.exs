defmodule NervesHub.Repo.Migrations.RenameDeviceAnomaliesToDeviceHealthDetections do
  @moduledoc """
  `device_anomalies` becomes `device_health_detections`, and each row says
  what kind of detection it is (`kind`): an `anomaly`, or an `outlier` from
  the peers detector. Other kinds of detection are to be kept here too, so a
  device's can be read together.

  Nodes still on the previous release keep reading and writing
  `device_anomalies` until they are replaced, so it stays, as a view of the
  anomalies and outliers only, which is all those nodes know how to show. A
  row they insert through it gets the default kind, so a trigger makes the
  peers detector's an outlier. A later release drops the view, the trigger
  and its function.

  Only the indexes and foreign keys are renamed. PostgreSQL 18 also names
  each NOT NULL constraint after the table, but earlier versions have no such
  names to rename.
  """
  use Ecto.Migration

  # The columns the previous release reads, as it last saw them.
  @old_columns """
  id, org_id, product_id, device_id, key, direction, detector, detector_version,
  stage, started_at, detected_at, confirmed_at, usual_low, typical, usual_high,
  latest, latest_at, peak, last_outside_at, firmware_uuid, ended_at, end_reason,
  feedback, feedback_by_id, feedback_at, note, metadata, inserted_at, updated_at,
  rating, rated_by_id, rated_at
  """

  @indexes ~w(
    pkey
    open_index
    device_id_started_at_index
    product_id_ended_at_index
    org_id_index
    feedback_by_id_index
    rated_by_id_index
  )

  @foreign_keys ~w(org_id product_id device_id feedback_by_id rated_by_id)

  def up() do
    execute("ALTER TABLE device_anomalies RENAME TO device_health_detections")
    execute("ALTER SEQUENCE device_anomalies_id_seq RENAME TO device_health_detections_id_seq")

    for index <- @indexes do
      execute("ALTER INDEX device_anomalies_#{index} RENAME TO device_health_detections_#{index}")
    end

    for column <- @foreign_keys do
      execute(
        "ALTER TABLE device_health_detections RENAME CONSTRAINT device_anomalies_#{column}_fkey TO device_health_detections_#{column}_fkey"
      )
    end

    alter table(:device_health_detections) do
      add(:kind, :text, null: false, default: "anomaly")
    end

    execute("UPDATE device_health_detections SET kind = 'outlier' WHERE detector = 'peers'")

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

  def down() do
    execute("DROP VIEW device_anomalies")
    execute("DROP TRIGGER device_health_detections_set_outlier_kind ON device_health_detections")
    execute("DROP FUNCTION device_health_detections_set_outlier_kind()")

    # The previous release reads every row as an anomaly or an outlier.
    execute("DELETE FROM device_health_detections WHERE kind NOT IN ('anomaly', 'outlier')")

    alter table(:device_health_detections) do
      remove(:kind)
    end

    for column <- @foreign_keys do
      execute(
        "ALTER TABLE device_health_detections RENAME CONSTRAINT device_health_detections_#{column}_fkey TO device_anomalies_#{column}_fkey"
      )
    end

    for index <- @indexes do
      execute("ALTER INDEX device_health_detections_#{index} RENAME TO device_anomalies_#{index}")
    end

    execute("ALTER SEQUENCE device_health_detections_id_seq RENAME TO device_anomalies_id_seq")
    execute("ALTER TABLE device_health_detections RENAME TO device_anomalies")
  end
end
