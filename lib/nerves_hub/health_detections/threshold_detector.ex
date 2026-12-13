defmodule NervesHub.HealthDetections.ThresholdDetector do
  @moduledoc """
  Keeps a device's threshold detections in step with its health evaluations.

  `NervesHub.Devices.HealthEvaluation` judges each metric of a device's health
  profile as its reports arrive. Every metric it finds over a threshold has
  one open detection here (`kind: :threshold`, one per metric, `key` the
  metric's), whose `level` moves between `:warning` and `:unhealthy` on the
  same row. When the metric is back under, or the device reports none of it,
  or it leaves the profile, the detection ends. See
  `NervesHub.HealthDetections.Detection` for what each row keeps.

  `changes/2` reads the device's open ones and says what an evaluation
  changes, and the evaluation writes them with `write/3` in the transaction
  that saves its verdict. Nearly every evaluation changes nothing, and then
  writes nothing.

  Disconnects, the built-in threshold, isn't kept as a detection: it's to be
  removed. Detections count toward nothing yet: the device's status is still
  the one `HealthEvaluation` stores in `device_health`. `compare/0` counts the
  devices whose status would change if it were worked out from these.
  """

  import Ecto.Query

  alias NervesHub.HealthDetections.Detection
  alias NervesHub.Repo

  @detector "threshold"
  @version "1"

  # The most level changes a detection keeps.
  @levels_kept 100

  # The most devices `compare/0` gives as examples.
  @examples 25

  @typedoc "A metric over a threshold: its level, which way is unhealthy, and its thresholds."
  @type breach() :: %{
          level: :warning | :unhealthy,
          direction: :up | :down,
          warning: number(),
          alert: number()
        }

  @typedoc """
  How an evaluation judged each metric of the device's profile, by key: over
  a threshold, under them all (`:healthy`), or with no readings in its window
  (`:unknown`). A metric left out isn't in the profile.
  """
  @type judged() :: %{String.t() => breach() | :healthy | :unknown}

  @typedoc "What an evaluation changes about a device's threshold detections."
  @type change() ::
          {:open, String.t(), breach()}
          | {:update, Detection.t(), breach()}
          | {:end, Detection.t(), :recovered | :offline | :switched_off | :moved}

  @typedoc "The device an evaluation judged."
  @type device() :: %{
          required(:device_id) => pos_integer(),
          required(:product_id) => pos_integer(),
          required(:org_id) => pos_integer(),
          optional(atom()) => any()
        }

  @doc "The detector's name, as its detections store it."
  @spec detector() :: String.t()
  def detector(), do: @detector

  @doc """
  What `judged` changes about the device's open threshold detections: one to
  open for each metric over a threshold without one, one to update for each
  whose level or thresholds moved, and one to end for each metric back under,
  without readings or out of the profile.

  One left open in another product, as when the device moved while its
  evaluation waited, ends `:moved`, and the device's product gets its own.
  """
  @spec changes(device(), judged()) :: [change()]
  def changes(%{device_id: device_id, product_id: product_id}, judged) when is_map(judged) do
    {here, elsewhere} =
      Detection
      |> where([f], f.device_id == ^device_id and f.kind == :threshold and is_nil(f.ended_at))
      |> Repo.all()
      |> Enum.split_with(&(&1.product_id == product_id))

    open_keys = MapSet.new(here, & &1.key)

    Enum.concat([
      for(detection <- elsewhere, do: {:end, detection, :moved}),
      here |> Enum.map(&change(&1, Map.get(judged, &1.key))) |> Enum.reject(&is_nil/1),
      for({key, %{} = breach} <- judged, not MapSet.member?(open_keys, key), do: {:open, key, breach})
    ])
  end

  defp change(detection, %{} = breach) do
    if changed?(detection, breach), do: {:update, detection, breach}
  end

  defp change(detection, :healthy), do: {:end, detection, :recovered}
  defp change(detection, :unknown), do: {:end, detection, :offline}
  defp change(detection, nil), do: {:end, detection, :switched_off}

  defp changed?(detection, breach) do
    detection.level != breach.level or detection.direction != breach.direction or
      detection.metadata["warning"] != breach.warning or detection.metadata["alert"] != breach.alert
  end

  @doc """
  Writes `changes` for the device, at `now`: ends first, so a metric whose
  detection ended as moved opens again in the device's product.

  An update or an end only touches a detection still open, and an open never
  goes beside one already open for the same metric.
  """
  @spec write(device(), [change()], DateTime.t()) :: :ok
  def write(device, changes, %DateTime{} = now) when is_list(changes) do
    naive_now = DateTime.to_naive(now)

    changes
    |> Enum.filter(&match?({:end, _detection, _reason}, &1))
    |> Enum.group_by(fn {:end, _detection, reason} -> reason end, fn {:end, detection, _reason} -> detection.id end)
    |> Enum.each(fn {reason, ids} ->
      Detection
      |> where([f], f.id in ^ids and is_nil(f.ended_at))
      |> Repo.update_all(set: [ended_at: now, end_reason: reason, updated_at: naive_now])
    end)

    for {:update, detection, breach} <- changes do
      Detection
      |> where([f], f.id == ^detection.id and is_nil(f.ended_at))
      |> Repo.update_all(
        set: [
          level: breach.level,
          direction: breach.direction,
          latest_at: now,
          metadata: updated_metadata(detection, breach, now),
          updated_at: naive_now
        ]
      )
    end

    case for({:open, key, breach} <- changes, do: new_row(device, key, breach, now, naive_now)) do
      [] ->
        :ok

      rows ->
        {_count, _rows} =
          Repo.insert_all(Detection, rows,
            on_conflict: :nothing,
            conflict_target: {:unsafe_fragment, "(device_id, key, detector) WHERE ended_at IS NULL"}
          )

        :ok
    end
  end

  defp new_row(device, key, breach, now, naive_now) do
    %{
      org_id: device.org_id,
      product_id: device.product_id,
      device_id: device.device_id,
      kind: :threshold,
      key: key,
      direction: breach.direction,
      detector: @detector,
      detector_version: @version,
      stage: :confirmed,
      level: breach.level,
      started_at: now,
      detected_at: now,
      confirmed_at: now,
      latest_at: now,
      metadata: %{
        "levels" => [[DateTime.to_unix(now), Atom.to_string(breach.level)]],
        "warning" => breach.warning,
        "alert" => breach.alert
      },
      inserted_at: naive_now,
      updated_at: naive_now
    }
  end

  # A new level is added to the levels it went through; new thresholds
  # replace the old.
  defp updated_metadata(%Detection{} = detection, breach, now) do
    levels =
      if detection.level == breach.level,
        do: detection.metadata["levels"] || [],
        else:
          Enum.take(
            (detection.metadata["levels"] || []) ++ [[DateTime.to_unix(now), Atom.to_string(breach.level)]],
            -@levels_kept
          )

    Map.merge(detection.metadata, %{"levels" => levels, "warning" => breach.warning, "alert" => breach.alert})
  end

  @typedoc """
  Devices counted by `compare/0`, in one product or the whole instance.

  `not_healthy` have a stored status of warning or unhealthy. `same` would
  keep it if status came from their open threshold detections, and
  `different` wouldn't. Both leave Disconnects out of the stored status,
  since it's to be removed. `disconnects` are the ones whose stored status
  Disconnects raises above what their other thresholds give.
  """
  @type counts() :: %{
          not_healthy: non_neg_integer(),
          same: non_neg_integer(),
          different: non_neg_integer(),
          disconnects: non_neg_integer()
        }

  @doc """
  Every device's stored health status beside the one its open threshold
  detections would give it, for the server's Health detections page.

  Gives the counts for the instance and each product with a device in them,
  and up to #{@examples} devices that differ. A device's stored status is
  read without Disconnects, and a device that's neither warning nor
  unhealthy and has no open threshold detection isn't counted.
  """
  @spec compare() :: %{
          total: counts(),
          products: [map()],
          examples: [map()]
        }
  def compare() do
    # One statement, so the comparison, which every device with a status or
    # a detection goes into, is worked out once for both.
    %{rows: [[products, examples]]} =
      Repo.query!(
        """
        #{compared_sql()},
        by_product AS (
          SELECT c.product_id, p.name AS product_name, o.name AS org_name,
            count(*) FILTER (WHERE c.status IS NOT NULL) AS not_healthy,
            count(*) FILTER (WHERE c.stored IS NOT DISTINCT FROM c.detected) AS same,
            count(*) FILTER (WHERE c.stored IS DISTINCT FROM c.detected) AS different,
            count(*) FILTER (WHERE c.status IS NOT NULL AND c.status <> COALESCE(c.stored, 'healthy')) AS disconnects
          FROM compared AS c
          JOIN products AS p ON p.id = c.product_id
          JOIN orgs AS o ON o.id = c.org_id
          GROUP BY c.product_id, p.name, o.name
        ),
        differing AS (
          SELECT c.device_id, c.identifier, p.name AS product_name, o.name AS org_name,
            c.status, c.stored, c.detected, c.keys
          FROM compared AS c
          JOIN products AS p ON p.id = c.product_id
          JOIN orgs AS o ON o.id = c.org_id
          WHERE c.stored IS DISTINCT FROM c.detected
          ORDER BY c.device_id
          LIMIT #{@examples}
        )
        SELECT
          (SELECT COALESCE(jsonb_agg(
             jsonb_build_array(product_id, product_name, org_name, not_healthy, same, different, disconnects)
             ORDER BY different DESC, not_healthy DESC, product_id), '[]'::jsonb)
           FROM by_product),
          (SELECT COALESCE(jsonb_agg(
             jsonb_build_array(device_id, identifier, product_name, org_name, status, stored, detected, keys)
             ORDER BY device_id), '[]'::jsonb)
           FROM differing)
        """,
        [@detector]
      )

    products =
      Enum.map(products, fn [product_id, product_name, org_name, not_healthy, same, different, disconnects] ->
        %{
          product_id: product_id,
          product_name: product_name,
          org_name: org_name,
          counts: %{not_healthy: not_healthy, same: same, different: different, disconnects: disconnects}
        }
      end)

    examples =
      Enum.map(examples, fn [device_id, identifier, product_name, org_name, status, stored, detected, keys] ->
        %{
          device_id: device_id,
          identifier: identifier,
          product_name: product_name,
          org_name: org_name,
          status: status_atom(status),
          stored: status_atom(stored),
          detected: status_atom(detected),
          keys: keys || []
        }
      end)

    zero = %{not_healthy: 0, same: 0, different: 0, disconnects: 0}

    %{
      total: Enum.reduce(products, zero, &Map.merge(&2, &1.counts, fn _key, a, b -> a + b end)),
      products: products,
      examples: examples
    }
  end

  # Each device with a stored status of warning or unhealthy, an open
  # threshold detection, or both: its stored status (`status`), that status
  # without Disconnects (`stored`), and the worst level of its open
  # detections (`detected`), with their metrics (`keys`).
  defp compared_sql() do
    """
    WITH stored AS (
      SELECT h.device_id, h.status,
        CASE
          WHEN jsonb_typeof(h.status_reasons -> 'unhealthy') = 'object'
            AND (h.status_reasons -> 'unhealthy') - 'disconnects' <> '{}'::jsonb THEN 'unhealthy'
          WHEN jsonb_typeof(h.status_reasons -> 'warning') = 'object'
            AND (h.status_reasons -> 'warning') - 'disconnects' <> '{}'::jsonb THEN 'warning'
        END AS level
      FROM device_health AS h
      WHERE h.status IN ('warning', 'unhealthy')
    ),
    detected AS (
      SELECT f.device_id,
        CASE WHEN bool_or(f.level = 'unhealthy') THEN 'unhealthy' ELSE 'warning' END AS level,
        array_agg(f.key ORDER BY f.key) AS keys
      FROM device_health_detections AS f
      WHERE f.kind = 'threshold' AND f.detector = $1 AND f.ended_at IS NULL
      GROUP BY f.device_id
    ),
    compared AS (
      SELECT d.id AS device_id, d.identifier, d.org_id, d.product_id,
        s.status, s.level AS stored, t.level AS detected, t.keys
      FROM stored AS s
      FULL JOIN detected AS t ON t.device_id = s.device_id
      JOIN devices AS d ON d.id = COALESCE(s.device_id, t.device_id) AND d.deleted_at IS NULL
    )
    """
  end

  defp status_atom(nil), do: nil
  defp status_atom(status) when status in ["healthy", "warning", "unhealthy"], do: String.to_existing_atom(status)
end
