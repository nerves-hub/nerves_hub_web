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

  `changes/3` says what an evaluation changes about the device's
  detections, and the evaluation writes them with `write/3` in the
  transaction that works out its status (`NervesHub.HealthDetections.Status`).
  Nearly every evaluation changes nothing, and then writes nothing.

  A dismissed one keeps its metric quiet: nothing opens for it again until
  the metric has been back under its warning threshold, which clears it
  (`cleared_at`).
  """

  import Ecto.Query

  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Status
  alias NervesHub.Repo

  @detector "threshold"
  @version "1"

  # The most level changes a detection keeps.
  @levels_kept 100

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
          | {:clear, Detection.t()}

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
  What `judged` changes about the device's threshold detections, reading
  them first. See `changes/3`.
  """
  @spec changes(device(), judged()) :: [change()]
  def changes(%{device_id: device_id} = device, judged), do: changes(device, Status.detections(device_id), judged)

  @doc """
  What `judged` changes about the device's threshold detections, from its
  `detections` as `Status.detections/1` reads them: one to open for each
  metric over a threshold without one, one to update for each whose level or
  thresholds moved, and one to end for each metric back under, without
  readings or out of the profile.

  A dismissed one is cleared once its metric is back under or out of the
  profile, and until then nothing opens for its metric. One left open in
  another product, as when the device moved while its evaluation waited,
  ends `:moved`, and the device's product gets its own.
  """
  @spec changes(device(), [Detection.t()], judged()) :: [change()]
  def changes(%{product_id: product_id}, detections, judged) when is_list(detections) and is_map(judged) do
    {open, dismissed} =
      detections
      |> Enum.filter(&(&1.kind == :threshold))
      |> Enum.split_with(&is_nil(&1.ended_at))

    {here, elsewhere} = Enum.split_with(open, &(&1.product_id == product_id))
    {dismissed_here, dismissed_elsewhere} = Enum.split_with(dismissed, &(&1.product_id == product_id))

    {cleared, quiet} = Enum.split_with(dismissed_here, &(Map.get(judged, &1.key) in [:healthy, nil]))
    quiet_keys = MapSet.new(here ++ quiet, & &1.key)

    Enum.concat([
      for(detection <- elsewhere, do: {:end, detection, :moved}),
      for(detection <- cleared ++ dismissed_elsewhere, do: {:clear, detection}),
      here |> Enum.map(&change(&1, Map.get(judged, &1.key))) |> Enum.reject(&is_nil/1),
      for({key, %{} = breach} <- judged, not MapSet.member?(quiet_keys, key), do: {:open, key, breach})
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

    :ok = write_clears(changes, now, naive_now)
    :ok = write_ends(changes, now, naive_now)
    :ok = write_updates(changes, now, naive_now)
    :ok = write_opens(device, changes, now, naive_now)
  end

  defp write_clears(changes, now, naive_now) do
    case for({:clear, detection} <- changes, do: detection.id) do
      [] ->
        :ok

      ids ->
        {_count, _cleared} =
          Detection
          |> where([f], f.id in ^ids and is_nil(f.cleared_at))
          |> Repo.update_all(set: [cleared_at: now, updated_at: naive_now])

        :ok
    end
  end

  defp write_ends(changes, now, naive_now) do
    changes
    |> Enum.filter(&match?({:end, _detection, _reason}, &1))
    |> Enum.group_by(fn {:end, _detection, reason} -> reason end, fn {:end, detection, _reason} -> detection.id end)
    |> Enum.each(fn {reason, ids} ->
      Detection
      |> where([f], f.id in ^ids and is_nil(f.ended_at))
      |> Repo.update_all(set: [ended_at: now, end_reason: reason, updated_at: naive_now])
    end)
  end

  defp write_updates(changes, now, naive_now) do
    changes
    |> Enum.filter(&match?({:update, _detection, _breach}, &1))
    |> Enum.each(fn {:update, detection, breach} ->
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
    end)
  end

  defp write_opens(device, changes, now, naive_now) do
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
    levels = detection.metadata["levels"] || []

    levels =
      if detection.level == breach.level do
        levels
      else
        Enum.take(levels ++ [[DateTime.to_unix(now), Atom.to_string(breach.level)]], -@levels_kept)
      end

    Map.merge(detection.metadata, %{"levels" => levels, "warning" => breach.warning, "alert" => breach.alert})
  end
end
