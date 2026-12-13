defmodule NervesHub.Repo.Migrations.AddThresholdDetections do
  @moduledoc """
  Adds `level` to `device_health_detections`, and opens a threshold detection for each threshold a device's health status is over now.

  A threshold detection is a device's metric over a threshold of its health
  profile, at `level` `warning` or `unhealthy`, which moves on the same row
  until the metric is back under. Health evaluation keeps them from now on,
  beside `device_health`, but only as each device reports. So every threshold
  a device's status names now (`device_health.status_reasons`) opens one,
  started when that status was saved. Disconnects is left out: it's to be
  removed, so it isn't kept as a detection.

  A threshold has no usual range, latest reading or peak to keep, so those
  columns, which anomalies and flapping connections fill, can be empty now.

  The previous release reads only the kinds it knows, so it never sees these.
  """
  use Ecto.Migration

  @anomaly_columns ~w(usual_low typical usual_high latest peak last_outside_at)a

  def up() do
    alter table(:device_health_detections) do
      add(:level, :text)
    end

    for column <- @anomaly_columns do
      execute("ALTER TABLE device_health_detections ALTER COLUMN #{column} DROP NOT NULL")
    end

    flush()

    _opened = backfill(repo())
    :ok
  end

  def down() do
    execute("DELETE FROM device_health_detections WHERE kind = 'threshold'")

    for column <- @anomaly_columns do
      execute("ALTER TABLE device_health_detections ALTER COLUMN #{column} SET NOT NULL")
    end

    alter table(:device_health_detections) do
      remove(:level)
    end
  end

  @doc """
  Opens a threshold detection for each threshold a device's stored status
  names, unless one is open for it already, and returns how many it opened.
  """
  @spec backfill(Ecto.Repo.t()) :: non_neg_integer()
  def backfill(repo) do
    %{num_rows: opened} =
      repo.query!("""
      INSERT INTO device_health_detections
        (org_id, product_id, device_id, kind, key, direction, detector, detector_version, stage, level,
         started_at, detected_at, confirmed_at, latest_at, metadata, inserted_at, updated_at)
      SELECT DISTINCT ON (d.id, r.key)
        d.org_id, d.product_id, d.id, 'threshold', r.key,
        CASE WHEN r.reason ->> 'operator' = 'lte' THEN 'down' ELSE 'up' END,
        'threshold', '1', 'confirmed', r.level,
        date_trunc('second', h.updated_at),
        date_trunc('second', h.updated_at),
        date_trunc('second', h.updated_at),
        date_trunc('second', h.updated_at),
        jsonb_build_object(
          'levels',
          jsonb_build_array(jsonb_build_array(floor(extract(epoch FROM h.updated_at))::bigint, r.level))
        ),
        date_trunc('second', timezone('UTC', now())),
        date_trunc('second', timezone('UTC', now()))
      FROM device_health AS h
      JOIN devices AS d ON d.id = h.device_id AND d.deleted_at IS NULL
      CROSS JOIN LATERAL (
        SELECT key, 'unhealthy' AS level, 1 AS rank, value AS reason
        FROM jsonb_each(
          CASE WHEN jsonb_typeof(h.status_reasons -> 'unhealthy') = 'object'
            THEN h.status_reasons -> 'unhealthy' ELSE '{}'::jsonb END
        )
        UNION ALL
        SELECT key, 'warning', 2, value
        FROM jsonb_each(
          CASE WHEN jsonb_typeof(h.status_reasons -> 'warning') = 'object'
            THEN h.status_reasons -> 'warning' ELSE '{}'::jsonb END
        )
      ) AS r
      WHERE h.status IN ('warning', 'unhealthy') AND r.key <> 'disconnects'
      ORDER BY d.id, r.key, r.rank
      ON CONFLICT (device_id, key, detector) WHERE ended_at IS NULL DO NOTHING
      """)

    opened
  end
end
