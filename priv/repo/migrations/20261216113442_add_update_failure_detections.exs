defmodule NervesHub.Repo.Migrations.AddUpdateFailureDetections do
  @moduledoc """
  Adds each product's failing updates settings, and opens a failing updates
  detection for each device failing to update now.

  `products.update_failures` is how the product's devices are judged for
  failing updates (`NervesHub.HealthDetections.UpdateFailureSettings`). It's
  `{}` until its members change it, which reads as the defaults, so failing
  updates are on for every product, confirmed at 3 failures in a row. It
  can't be NULL: Ecto loads a NULL embed as nil, not as its defaults.

  From now on each detection moves as an update's outcome is recorded. A
  device failing now gets one from its attempts: those in its current run
  (since its failure counter last went back to zero, and after its last
  success) that failed, timed out or that it came back from still on other
  firmware, whose outcome has been recorded, the latest within 30 days. It's
  confirmed at its 3rd, as every product's default has it, and the device's
  health status counts it as Warning, the default, there too. That status
  isn't written to the health history, so the History tab shows it from
  the device's next change.
  """
  use Ecto.Migration

  def up() do
    alter table(:products) do
      add(:update_failures, :map, null: false, default: %{})
    end

    flush()

    open_detections()
    count_them()
  end

  def down() do
    execute("""
    UPDATE device_health
    SET causes = coalesce(
      (SELECT jsonb_agg(c) FROM jsonb_array_elements(causes) AS c WHERE c->>'kind' <> 'update_failure'),
      '[]'::jsonb
    )
    WHERE causes @> '[{"kind": "update_failure"}]'::jsonb
    """)

    execute("DELETE FROM device_health_detections WHERE kind = 'update_failure'")

    alter table(:products) do
      remove(:update_failures)
    end
  end

  defp open_detections() do
    execute("""
    WITH run AS (
      SELECT a.*
      FROM device_update_attempts AS a
      JOIN devices AS d ON d.id = a.device_id AND d.deleted_at IS NULL AND d.product_id = a.product_id
      WHERE a.status IN ('failed', 'expired', 'abandoned')
        AND a.ended_at IS NOT NULL
        AND a.pause_ends_at IS NULL
        AND d.consecutive_failed_updates > 0
        AND d.first_update_failure_at IS NOT NULL
        AND a.ended_at >= d.first_update_failure_at - interval '1 minute'
        AND NOT EXISTS (
          SELECT 1
          FROM device_update_attempts AS s
          WHERE s.device_id = a.device_id AND s.status = 'succeeded' AND s.ended_at >= a.ended_at
        )
    ),
    runs AS (
      SELECT
        device_id,
        count(*) AS failures,
        min(ended_at) AS first_at,
        max(ended_at) AS last_at,
        (array_agg(ended_at ORDER BY ended_at, id))[3] AS third_at,
        count(*) FILTER (WHERE status = 'failed') AS failed,
        count(*) FILTER (WHERE status = 'expired') AS expired,
        count(*) FILTER (WHERE status = 'abandoned') AS abandoned,
        (array_agg(firmware_uuid ORDER BY ended_at DESC, id DESC))[1] AS target_uuid,
        (array_agg(source_firmware_uuid ORDER BY ended_at DESC, id DESC))[1] AS source_uuid,
        (array_agg(status ORDER BY ended_at DESC, id DESC))[1] AS how,
        (array_agg(reason ORDER BY ended_at DESC, id DESC))[1] AS reason,
        (array_agg(progress ORDER BY ended_at DESC, id DESC))[1] AS progress,
        (array_agg(deployment_id ORDER BY ended_at DESC, id DESC))[1] AS deployment_id,
        (array_agg(
          jsonb_build_array(floor(extract(epoch FROM ended_at))::bigint, status)
          ORDER BY ended_at DESC, id DESC
        ))[1:50] AS newest_failures
      FROM run
      GROUP BY device_id
      HAVING max(ended_at) >= timezone('UTC', now()) - interval '30 days'
    ),
    targets AS (
      SELECT device_id, firmware_uuid, count(*) AS failures, max(ended_at) AS last_at
      FROM run
      WHERE firmware_uuid IS NOT NULL
      GROUP BY device_id, firmware_uuid
    )
    INSERT INTO device_health_detections
      (org_id, product_id, device_id, kind, key, direction, detector, detector_version, stage,
       started_at, detected_at, confirmed_at, latest, latest_at, last_outside_at, metadata,
       inserted_at, updated_at)
    SELECT
      d.org_id, d.product_id, d.id, 'update_failure', 'firmware_update', 'up', 'update_failure', '1',
      CASE WHEN r.failures >= 3 THEN 'confirmed' ELSE 'suspected' END,
      r.first_at, r.first_at,
      CASE WHEN r.failures >= 3 THEN r.third_at END,
      r.failures, r.last_at, r.last_at,
      jsonb_build_object(
        'failures', (SELECT jsonb_agg(f ORDER BY n DESC) FROM unnest(r.newest_failures) WITH ORDINALITY AS u(f, n)),
        'counts', jsonb_build_object('failed', r.failed, 'expired', r.expired, 'abandoned', r.abandoned),
        'target', CASE WHEN r.target_uuid IS NOT NULL THEN
          jsonb_build_object('uuid', r.target_uuid::text, 'version', (
            SELECT f.version FROM firmwares AS f
            WHERE f.product_id = d.product_id AND f.uuid = r.target_uuid::text
            LIMIT 1
          ))
        END,
        'targets', coalesce((
          SELECT jsonb_agg(
            jsonb_build_object(
              'uuid', t.firmware_uuid::text,
              'failures', t.failures,
              'version', (
                SELECT f.version FROM firmwares AS f
                WHERE f.product_id = d.product_id AND f.uuid = t.firmware_uuid::text
                LIMIT 1
              )
            )
            ORDER BY t.last_at
          )
          FROM (
            SELECT * FROM targets AS t WHERE t.device_id = r.device_id ORDER BY t.last_at DESC LIMIT 10
          ) AS t
        ), '[]'::jsonb),
        'source', CASE WHEN r.source_uuid IS NOT NULL THEN
          jsonb_build_object('uuid', r.source_uuid::text, 'version', (
            SELECT f.version FROM firmwares AS f
            WHERE f.product_id = d.product_id AND f.uuid = r.source_uuid::text
            LIMIT 1
          ))
        END,
        'deployment_id', r.deployment_id,
        'how', r.how,
        'reason', left(r.reason, 200),
        'progress', CASE WHEN r.how = 'expired' THEN r.progress END
      ),
      date_trunc('second', timezone('UTC', now())),
      date_trunc('second', timezone('UTC', now()))
    FROM runs AS r
    JOIN devices AS d ON d.id = r.device_id
    JOIN products AS p ON p.id = d.product_id AND p.deleted_at IS NULL
    ON CONFLICT (device_id, key, detector) WHERE ended_at IS NULL DO NOTHING
    """)
  end

  # Each confirmed one counts toward its device's status as Warning: added
  # to the causes, the one that has counted longest first, and the status
  # raised to Warning unless it's Unhealthy, keeping when it began if it
  # doesn't move.
  defp count_them() do
    execute("""
    WITH counted AS (
      SELECT
        f.device_id,
        jsonb_build_object(
          'id', f.id,
          'kind', 'update_failure',
          'key', f.key,
          'level', 'warning',
          'since', to_char(f.confirmed_at, 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
        ) AS cause
      FROM device_health_detections AS f
      WHERE f.kind = 'update_failure' AND f.ended_at IS NULL AND f.stage = 'confirmed'
    )
    INSERT INTO device_health AS h (device_id, status, causes, status_since, metrics_judged, inserted_at, updated_at)
    SELECT
      device_id, 'warning', jsonb_build_array(cause), timezone('UTC', now()), false,
      timezone('UTC', now()), timezone('UTC', now())
    FROM counted
    ON CONFLICT (device_id) DO UPDATE SET
      causes = (
        SELECT jsonb_agg(c ORDER BY c->>'since', (c->>'id')::bigint)
        FROM jsonb_array_elements(h.causes || EXCLUDED.causes) AS c
      ),
      status = CASE WHEN h.status = 'unhealthy' THEN 'unhealthy' ELSE 'warning' END,
      status_since = CASE WHEN h.status IN ('warning', 'unhealthy') THEN h.status_since ELSE EXCLUDED.status_since END,
      updated_at = EXCLUDED.updated_at
    """)
  end
end
