defmodule NervesHub.Repo.Migrations.AddAlarmDetections do
  @moduledoc """
  Keeps the alarms devices raise as health detections.

  - `products.alarms` is how a product's devices' alarms are kept as
    detections and what each counts as
    (`NervesHub.HealthDetections.AlarmSettings`). It's `{}` until the
    product's members change it, which reads as the defaults, where no alarm
    counts. It can't be NULL: Ecto loads a NULL embed as nil, not as its
    defaults.
  - An index on each product's open alarm detections.
  - Every alarm raised now opens a detection, started when it was raised,
    and confirmed if that was at least 10 minutes ago, the default. No alarm
    counts until a product's members say so, so no device's status changes.

  A node on the previous release can't load a detection of a kind it
  doesn't know, so it fails to read a device's detections once one of them
  is an alarm.
  """
  use Ecto.Migration

  def up() do
    alter table(:products) do
      add(:alarms, :map, null: false, default: %{})
    end

    create(
      index(:device_health_detections, [:product_id],
        name: :device_health_detections_open_alarms_index,
        where: "kind = 'alarm' AND ended_at IS NULL"
      )
    )

    flush()

    _opened = backfill(repo())
    :ok
  end

  def down() do
    execute("DELETE FROM device_health_detections WHERE kind = 'alarm'")
    drop(index(:device_health_detections, [:product_id], name: :device_health_detections_open_alarms_index))

    alter table(:products) do
      remove(:alarms)
    end
  end

  @doc """
  Opens an alarm detection for each alarm raised on a device that wasn't
  deleted, unless one is open for it already, and returns how many it
  opened. A time ahead of now, from a device's clock, is taken as now. A
  device gets at most `ALARM_DETECTIONS_MAX_NAMES_PER_DEVICE` (20 unless the
  instance sets it), its earliest, as `AlarmDetector` keeps it to, and each
  keeps the first 1,000 characters of its description.
  """
  @spec backfill(Ecto.Repo.t()) :: non_neg_integer()
  def backfill(repo) do
    max_names =
      :nerves_hub
      |> Application.get_env(:alarm_detections, [])
      |> Keyword.get(:max_names_per_device, 20)

    %{num_rows: opened} =
      repo.query!(
        """
        WITH alarms AS (
          SELECT a.device_id, a.alarm, left(a.description, 1000) AS description,
            date_trunc('second', LEAST(a.raised_at, timezone('UTC', now()))) AS raised_at,
            row_number() OVER (PARTITION BY a.device_id ORDER BY a.raised_at, a.alarm) AS nth
          FROM device_alarms AS a
        )
        INSERT INTO device_health_detections
          (org_id, product_id, device_id, kind, key, direction, detector, detector_version, stage,
           started_at, detected_at, confirmed_at, latest, latest_at, last_outside_at, metadata,
           inserted_at, updated_at)
        SELECT
          d.org_id, d.product_id, d.id, 'alarm', a.alarm, 'up', 'alarm', '1',
          CASE WHEN a.raised_at <= timezone('UTC', now()) - interval '10 minutes'
            THEN 'confirmed' ELSE 'suspected' END,
          a.raised_at,
          a.raised_at,
          CASE WHEN a.raised_at <= timezone('UTC', now()) - interval '10 minutes'
            THEN a.raised_at + interval '10 minutes' END,
          1,
          a.raised_at,
          a.raised_at,
          jsonb_build_object(
            'raised', true,
            'description', a.description,
            'edges', jsonb_build_array(jsonb_build_array(floor(extract(epoch FROM a.raised_at))::bigint, 'raised'))
          ),
          date_trunc('second', timezone('UTC', now())),
          date_trunc('second', timezone('UTC', now()))
        FROM alarms AS a
        JOIN devices AS d ON d.id = a.device_id AND d.deleted_at IS NULL
        WHERE a.nth <= $1
        ON CONFLICT (device_id, key, detector) WHERE ended_at IS NULL DO NOTHING
        """,
        [max_names]
      )

    opened
  end
end
