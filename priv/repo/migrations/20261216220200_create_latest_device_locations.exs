defmodule NervesHub.Repo.Migrations.CreateLatestDeviceLocations do
  @moduledoc """
  Gives each device's last reported location a row of its own,
  `latest_device_locations`, in place of the `location` key the geo extension
  merged into its connection's metadata. A device's connection row is replaced
  every time it connects, which emptied the location until the device sent it
  again.

  Web nodes still on the previous release go on merging `location` into
  connection metadata until the rolling deploy replaces them, and the devices
  proxy keeps devices connected across that deploy, so a location they take
  would not be sent again until the device next connects. A trigger moves a
  `location` merged into a connection's metadata into this table as it is
  written, through `latest_device_locations_record/4`, which
  `MoveDeviceLocationsOutOfConnectionMetadata` also copies the existing ones
  with. The trigger fires only on an update that sets `metadata`, so the
  heartbeats that set `last_seen_at` never run it, and only when the
  `location` it brings is new.

  Both stay. Dropping them later only matters to an install that skips
  straight past this release, where a device that sends its location to an
  old node during the deploy would lose it until it next connects.
  """
  use Ecto.Migration

  def up() do
    create table(:latest_device_locations, primary_key: false) do
      add(:device_id, references(:devices, on_delete: :delete_all), primary_key: true)

      # The last location the device reported. Kept when a later report is an
      # error, so a failed lookup doesn't take the device off the map.
      add(:latitude, :float)
      add(:longitude, :float)
      # Metres, when the device says.
      add(:accuracy, :float)
      add(:source, :text)
      # The `latest_device_connections` id the location came in on, and
      # `device_connection_history.ref` in ClickHouse. Not a foreign key: a
      # connection row takes a new id every time the device connects.
      add(:connection_ref, :uuid)
      add(:reported_at, :utc_datetime_usec)

      # Set when the latest report was an error, cleared by the next location.
      add(:error_code, :text)
      add(:error_description, :text)
      add(:error_at, :utc_datetime_usec)
    end

    # Reads a coordinate or an accuracy the way `NervesHub.Devices.DeviceLocation`
    # does: a JSON number, or a string holding a plain decimal. Anything else,
    # or anything outside `bound`, is NULL. Never raises, since a migration
    # copies with it and a raise would stop the copy.
    execute("""
    CREATE FUNCTION latest_device_locations_number(value jsonb, lower_bound numeric, upper_bound numeric)
    RETURNS double precision
    LANGUAGE sql
    IMMUTABLE
    AS $$
      SELECT CASE WHEN n BETWEEN lower_bound AND upper_bound THEN n::double precision END
      FROM (
        SELECT CASE
          WHEN jsonb_typeof(value) = 'number' THEN (value #>> '{}')::numeric
          WHEN jsonb_typeof(value) = 'string' AND (value #>> '{}') ~ '^[+-]?[0-9]{1,20}([.][0-9]{1,20})?$'
            THEN (value #>> '{}')::numeric
        END AS n
      ) AS parsed
    $$
    """)

    # Records one location report as `NervesHub.Devices.Locations.record/3`
    # does: an `error_code` is an error, usable coordinates are a location, and
    # anything else is an `INVALID_LOCATION` error. It writes only over a row
    # that isn't newer than `at`.
    execute("""
    CREATE FUNCTION latest_device_locations_record(
      p_device_id bigint,
      p_connection_ref uuid,
      p_location jsonb,
      p_at timestamp
    )
    RETURNS void
    LANGUAGE plpgsql
    AS $$
    DECLARE
      v_latitude double precision := latest_device_locations_number(p_location -> 'latitude', -90, 90);
      v_longitude double precision := latest_device_locations_number(p_location -> 'longitude', -180, 180);
      v_accuracy double precision := latest_device_locations_number(p_location -> 'accuracy', 0, 1000000000);
      v_source text;
      v_error_code text;
      v_error_description text;
    BEGIN
      IF jsonb_typeof(p_location -> 'error_code') = 'string' AND p_location ->> 'error_code' <> '' THEN
        v_error_code := left(p_location ->> 'error_code', 255);

        IF jsonb_typeof(p_location -> 'error_description') = 'string' AND p_location ->> 'error_description' <> '' THEN
          v_error_description := left(p_location ->> 'error_description', 1000);
        END IF;
      ELSIF v_latitude IS NULL OR v_longitude IS NULL THEN
        v_error_code := 'INVALID_LOCATION';
        v_error_description := 'The device sent a location without a usable latitude and longitude.';
      END IF;

      IF v_error_code IS NULL THEN
        IF jsonb_typeof(p_location -> 'source') = 'string' AND p_location ->> 'source' <> '' THEN
          v_source := left(p_location ->> 'source', 255);
        END IF;

        INSERT INTO latest_device_locations AS l
          (device_id, latitude, longitude, accuracy, source, connection_ref, reported_at)
        VALUES
          (p_device_id, v_latitude, v_longitude, v_accuracy, v_source, p_connection_ref, p_at)
        ON CONFLICT (device_id) DO UPDATE SET
          latitude = EXCLUDED.latitude,
          longitude = EXCLUDED.longitude,
          accuracy = EXCLUDED.accuracy,
          source = EXCLUDED.source,
          connection_ref = EXCLUDED.connection_ref,
          reported_at = EXCLUDED.reported_at,
          error_code = NULL,
          error_description = NULL,
          error_at = NULL
        WHERE coalesce(greatest(l.reported_at, l.error_at), '-infinity') <= p_at;
      ELSE
        INSERT INTO latest_device_locations AS l
          (device_id, error_code, error_description, error_at)
        VALUES
          (p_device_id, v_error_code, v_error_description, p_at)
        ON CONFLICT (device_id) DO UPDATE SET
          error_code = EXCLUDED.error_code,
          error_description = EXCLUDED.error_description,
          error_at = EXCLUDED.error_at
        WHERE coalesce(greatest(l.reported_at, l.error_at), '-infinity') <= p_at;
      END IF;
    END
    $$
    """)

    # A failure leaves the old node's update as it was, `location` and all,
    # rather than failing it: the node would crash the device's extension
    # channel on an error.
    execute("""
    CREATE FUNCTION latest_device_connections_move_location() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
    BEGIN
      BEGIN
        PERFORM latest_device_locations_record(
          NEW.device_id,
          NEW.id,
          NEW.metadata -> 'location',
          (now() AT TIME ZONE 'UTC')::timestamp
        );
      EXCEPTION WHEN others THEN
        RETURN NEW;
      END;

      NEW.metadata := NEW.metadata - 'location';
      RETURN NEW;
    END
    $$
    """)

    execute("""
    CREATE TRIGGER latest_device_connections_move_location
    BEFORE UPDATE OF metadata ON latest_device_connections
    FOR EACH ROW
    WHEN (
      jsonb_typeof(NEW.metadata -> 'location') = 'object'
      AND NEW.metadata -> 'location' IS DISTINCT FROM OLD.metadata -> 'location'
    )
    EXECUTE FUNCTION latest_device_connections_move_location()
    """)
  end

  def down() do
    execute("DROP TRIGGER latest_device_connections_move_location ON latest_device_connections")
    execute("DROP FUNCTION latest_device_connections_move_location()")
    execute("DROP FUNCTION latest_device_locations_record(bigint, uuid, jsonb, timestamp)")
    execute("DROP FUNCTION latest_device_locations_number(jsonb, numeric, numeric)")

    drop(table(:latest_device_locations))
  end
end
