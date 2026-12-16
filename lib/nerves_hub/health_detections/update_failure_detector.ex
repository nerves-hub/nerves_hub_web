defmodule NervesHub.HealthDetections.UpdateFailureDetector do
  @moduledoc """
  Finds devices that keep failing to take the firmware they're sent, as
  `update_failure` detections (`NervesHub.HealthDetections.Detection`).

  Every final outcome of a firmware update passes through
  `NervesHub.Devices.UpdateHistory.record/3`, which hands it here in its
  transaction (`record/3`), so the detection moves with the outcome or not
  at all:

    * A failure opens one, suspected, or adds to the one open. An update
      that failed (`:failed`), timed out (`:expired`) or that the device
      came back from still on other firmware (`:abandoned`) is a failure,
      and one the device came back from after its firmware reverted is
      told apart as `reverted`. One the device declined (`:ignored`) or put
      off (`:rescheduled`) isn't.
    * It's confirmed once the product's `confirm_after` updates in a row
      have failed (`UpdateFailureSettings`).
    * Taking firmware ends it as `:recovered`, unless the device joined
      saying its firmware reverted: that's never the success that ends one.

  One is open per device, whatever firmware it was sent: a new release
  keeps counting the same run, and the detection keeps each firmware it was
  sent. `reset_settled/1`, run every five minutes
  (`Workers.CheckUpdateFailures`), ends as `:reset` those whose device has
  nothing left to take: its group's release is the firmware it runs, or it
  left the group that sent it.

  A dismissed one keeps the device quiet until it takes firmware or is sent
  different firmware, which clears it (`cleared_at`), or until failing
  updates are turned off, which clears every one in the product.

  Status is worked out again in the same transaction whenever one is
  confirmed or a confirmed one ends, and announced once it commits
  (`Status.announce_after_commit/1`), since the outcome's callers can be
  inside a transaction of their own.
  """

  import Ecto.Query

  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Status
  alias NervesHub.HealthDetections.UpdateFailureSettings
  alias NervesHub.Helpers.JSONB
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @detector "update_failure"
  @key "firmware_update"
  @version "1"

  # The most failure times and firmware a detection keeps.
  @keep_failures 50
  @keep_targets 10

  # The class of the advisory lock a product's settings are read under: an
  # outcome takes it shared, a save that turns failing updates off takes it
  # alone (`lock_settings/2`). Postgres keeps two-key advisory locks apart
  # from single-key ones, and from `Status`'s class.
  @lock_class 41_660_002

  @reset_chunk 500

  @doc "The detector failing updates detections are stored with."
  @spec detector() :: String.t()
  def detector(), do: @detector

  @doc """
  Waits out a save of the product's failing updates settings, and keeps one
  from starting until the transaction ends: shared for an outcome, which
  then reads the settings, `:exclusive` for a save.

  An advisory lock rather than one on the product's row, so an outcome
  never waits on, or holds up, anything else that changes the product.
  """
  @spec lock_settings(pos_integer(), :shared | :exclusive) :: :ok
  def lock_settings(product_id, mode \\ :shared) do
    function = if mode == :exclusive, do: "pg_advisory_xact_lock", else: "pg_advisory_xact_lock_shared"
    _ = Repo.query!("SELECT #{function}($1, $2)", [@lock_class, product_id])
    :ok
  end

  @doc """
  Takes, ahead of recording several outcomes in one transaction, the locks
  `record/3` takes for each: the settings of their products, then their
  devices' health rows, each in order.

  Taken one outcome at a time, two transactions could each hold one the
  other waits for.
  """
  @spec lock_for([%{device_id: pos_integer(), product_id: pos_integer()}]) :: :ok
  def lock_for([]), do: :ok

  def lock_for(outcomes) when is_list(outcomes) do
    outcomes |> Enum.map(& &1.product_id) |> Enum.uniq() |> Enum.sort() |> Enum.each(&lock_settings/1)
    Status.lock_all(Enum.map(outcomes, & &1.device_id))
  end

  @doc """
  Moves the device's failing updates detection on for one update outcome,
  in the transaction that records it (`UpdateHistory.record/3`), and
  announces any change of status once it commits.

  `device` needs `:id`, `:org_id` and `:product_id`, and `opts` are
  `UpdateHistory.record/3`'s. Does nothing where the product has failing
  updates off, or for an outcome that isn't a success or a failure.
  """
  @spec record(
          %{
            required(:id) => pos_integer(),
            required(:org_id) => pos_integer(),
            required(:product_id) => pos_integer(),
            optional(any()) => any()
          },
          atom(),
          keyword()
        ) :: :ok
  def record(_device, status, _opts) when status in [:ignored, :rescheduled], do: :ok

  def record(device, status, opts) do
    :ok = lock_settings(device.product_id)

    with {:ok, settings} <- enabled_settings(device.product_id),
         {:ok, reverted?} <- reverted?(device.id),
         {:ok, event} <- event(status, reverted?) do
      at = opts |> Keyword.get_lazy(:timestamp, &DateTime.utc_now/0) |> DateTime.truncate(:second)

      # Two outcomes for one device at once would each move on the detection
      # they read, so the device's health row is locked before it's read,
      # after the settings, as every writer takes them.
      :ok = Status.lock_all([device.id])

      event
      |> apply_event(device, settings, at, opts)
      |> Status.announce_after_commit()
    else
      _nothing -> :ok
    end
  end

  defp enabled_settings(product_id) do
    Product
    |> where([p], p.id == ^product_id and is_nil(p.deleted_at))
    |> select([p], p.update_failures)
    |> Repo.one()
    |> case do
      %UpdateFailureSettings{enabled: true} = settings -> {:ok, settings}
      _off_or_gone -> :off
    end
  end

  # Whether the device's last join said its firmware had reverted. The
  # column takes NULL, which a join can send, so only a missing device is nil.
  defp reverted?(device_id) do
    Device
    |> where([d], d.id == ^device_id and is_nil(d.deleted_at))
    |> select([d], coalesce(d.firmware_auto_revert_detected, false))
    |> Repo.one()
    |> case do
      nil -> :gone
      reverted? -> {:ok, reverted? == true}
    end
  end

  defp event(:succeeded, false), do: {:ok, :succeeded}
  defp event(:succeeded, true), do: :not_a_success
  defp event(:abandoned, true), do: {:ok, {:failed, :reverted}}
  defp event(status, _reverted?) when status in [:failed, :expired, :abandoned], do: {:ok, {:failed, status}}

  defp apply_event(:succeeded, device, _settings, at, _opts) do
    _cleared = clear_quiet(device, at)

    case open(device) do
      nil -> []
      detection -> finish([detection], :recovered, at)
    end
  end

  defp apply_event({:failed, how}, device, settings, at, opts) do
    failure = failure(device, how, at, opts)

    case {open(device), quiet(device)} do
      {nil, %Detection{} = dismissed} ->
        if target_uuid(dismissed) == failure.target_uuid do
          []
        else
          _cleared = clear_quiet(device, at)
          open_new(device, failure)
        end

      {nil, nil} ->
        open_new(device, failure)

      {%Detection{} = detection, _quiet} ->
        add_failure(detection, failure, settings)
    end
  end

  defp open(device) do
    device |> detections() |> where([f], is_nil(f.ended_at)) |> Repo.one()
  end

  defp quiet(device) do
    device
    |> detections()
    |> where([f], f.end_reason == :dismissed and is_nil(f.cleared_at))
    |> order_by([f], desc: f.id)
    |> limit(1)
    |> Repo.one()
  end

  defp detections(device) do
    where(
      Detection,
      [f],
      f.device_id == ^device.id and f.product_id == ^device.product_id and f.kind == :update_failure and
        f.detector == @detector
    )
  end

  defp clear_quiet(device, at) do
    {count, _rows} =
      device
      |> detections()
      |> where([f], f.end_reason == :dismissed and is_nil(f.cleared_at))
      |> Repo.update_all(set: [cleared_at: at, updated_at: DateTime.to_naive(at)])

    count
  end

  defp target_uuid(%Detection{} = detection), do: get_in(detection.metadata, ["target", "uuid"])

  # What the outcome says about the failure, with the firmware named by
  # version as it is now.
  defp failure(device, how, at, opts) do
    target_uuid = opts[:target_firmware_uuid]
    source_uuid = opts[:source_firmware_uuid]
    versions = versions(device.product_id, Enum.reject([target_uuid, source_uuid], &is_nil/1))

    %{
      how: how,
      at: at,
      target_uuid: target_uuid,
      target: ref(target_uuid, versions),
      source: ref(source_uuid, versions),
      deployment_id: opts[:deployment_id],
      reason: reason(opts[:reason]),
      progress: progress(how, opts[:update_id])
    }
  end

  defp versions(_product_id, []), do: %{}

  defp versions(product_id, uuids) do
    Firmware
    |> where([f], f.product_id == ^product_id and f.uuid in ^uuids)
    |> select([f], {f.uuid, f.version})
    |> Repo.all()
    |> Map.new()
  end

  defp ref(uuid, versions) when is_binary(uuid) do
    if JSONB.storable?(uuid), do: %{"uuid" => uuid, "version" => Map.get(versions, uuid)}
  end

  defp ref(_uuid, _versions), do: nil

  # What the device said, as `UpdateHistory` keeps it, unless it can't be
  # written to `jsonb`.
  defp reason(reason) when is_binary(reason) and reason != "" do
    reason = String.slice(reason, 0, 200)
    if JSONB.storable?(reason), do: reason
  end

  defp reason(_reason), do: nil

  # How far a timed out update had got, from its attempt.
  defp progress(:expired, update_id) when is_binary(update_id) do
    case Ecto.UUID.cast(update_id) do
      {:ok, uuid} -> DeviceUpdateAttempt |> where([a], a.uuid == ^uuid) |> select([a], a.progress) |> Repo.one()
      :error -> nil
    end
  end

  defp progress(_how, _update_id), do: nil

  # Confirmed at 2 at the soonest, so a new one never changes status.
  defp open_new(device, failure) do
    timestamp = NaiveDateTime.utc_now(:second)

    row = %{
      org_id: device.org_id,
      product_id: device.product_id,
      device_id: device.id,
      kind: :update_failure,
      key: @key,
      direction: :up,
      detector: @detector,
      detector_version: @version,
      stage: :suspected,
      started_at: failure.at,
      detected_at: failure.at,
      latest: 1.0,
      latest_at: failure.at,
      last_outside_at: failure.at,
      metadata: metadata(%{}, failure),
      inserted_at: timestamp,
      updated_at: timestamp
    }

    {_count, _rows} =
      Repo.insert_all(Detection, [row],
        on_conflict: :nothing,
        conflict_target: {:unsafe_fragment, "(device_id, key, detector) WHERE ended_at IS NULL"}
      )

    []
  end

  defp add_failure(%Detection{} = detection, failure, settings) do
    count = round(detection.latest || 0) + 1
    confirms? = detection.stage == :suspected and count >= settings.confirm_after

    set = [
      latest: count / 1,
      latest_at: failure.at,
      last_outside_at: failure.at,
      metadata: metadata(detection.metadata, failure),
      updated_at: NaiveDateTime.utc_now(:second)
    ]

    set = if confirms?, do: set ++ [stage: :confirmed, confirmed_at: failure.at], else: set

    {written, _rows} =
      Detection
      |> where([f], f.id == ^detection.id and is_nil(f.ended_at))
      |> Repo.update_all(set: set)

    if confirms? and written == 1, do: Status.update([detection.device_id]), else: []
  end

  defp metadata(was, failure) do
    was = was || %{}
    how = Atom.to_string(failure.how)

    failures = Enum.take(List.wrap(was["failures"]) ++ [[DateTime.to_unix(failure.at), how]], -@keep_failures)
    counts = Map.update(was["counts"] || %{}, how, 1, &((&1 || 0) + 1))

    targets =
      case failure.target do
        nil ->
          List.wrap(was["targets"])

        target ->
          was["targets"]
          |> List.wrap()
          |> Enum.reject(&(&1["uuid"] == target["uuid"]))
          |> Enum.concat([Map.put(target, "failures", failures_to(was["targets"], target["uuid"]) + 1)])
          |> Enum.take(-@keep_targets)
      end

    %{
      "failures" => failures,
      "counts" => counts,
      "target" => failure.target,
      "targets" => targets,
      "source" => failure.source,
      "deployment_id" => failure.deployment_id,
      "how" => how,
      "reason" => failure.reason,
      "progress" => failure.progress
    }
  end

  defp failures_to(targets, uuid) do
    targets
    |> List.wrap()
    |> Enum.find_value(0, &(&1["uuid"] == uuid && (&1["failures"] || 0)))
  end

  # Ends `detections` as `reason`, after locking their devices' health rows,
  # and works their status out again. Returns the changes to announce.
  defp finish([], _reason, _at), do: []

  defp finish(detections, reason, at) do
    device_ids = Enum.map(detections, & &1.device_id)
    :ok = Status.lock_all(device_ids)

    {_count, ended} =
      Detection
      |> where([f], f.id in ^Enum.map(detections, & &1.id) and is_nil(f.ended_at))
      |> select([f], {f.device_id, f.stage})
      |> Repo.update_all(set: [ended_at: at, end_reason: reason, updated_at: DateTime.to_naive(at)])

    Status.update(for {device_id, :confirmed} <- ended, do: device_id)
  end

  ## Reset

  @doc """
  Ends as `:reset` the open failing updates detections whose device has
  nothing left to take, and returns how many it ended.

  A device has nothing left to take when the group that sent its latest
  failure is no longer its group, or that group's release is the firmware it
  runs. One from an update sent by hand, with no group, is left for a
  success or a person to end. Each chunk of #{@reset_chunk} is ended in a
  transaction of its own, under its products' settings locks, and its
  changes announced.
  """
  @spec reset_settled(DateTime.t()) :: non_neg_integer()
  def reset_settled(now \\ DateTime.utc_now()) do
    now = DateTime.truncate(now, :second)

    settled_query()
    |> select([f], %{id: f.id, product_id: f.product_id})
    |> Repo.all()
    |> Enum.chunk_every(@reset_chunk)
    |> Enum.reduce(0, fn chunk, ended -> ended + reset_chunk(chunk, now) end)
  end

  defp reset_chunk(chunk, now) do
    {:ok, {count, changes}} =
      Repo.transact(fn ->
        chunk |> Enum.map(& &1.product_id) |> Enum.uniq() |> Enum.sort() |> Enum.each(&lock_settings/1)

        # Read again under the locks: one a success or a person ended
        # meanwhile stays as they left it.
        ids = Enum.map(chunk, & &1.id)
        detections = settled_query() |> where([f], f.id in ^ids) |> Repo.all()
        changes = finish(detections, :reset, now)
        {:ok, {length(detections), changes}}
      end)

    :ok = Status.announce(changes)
    count
  end

  defp settled_query() do
    from(f in Detection,
      join: d in Device,
      on: d.id == f.device_id,
      left_join: g in DeploymentGroup,
      on: g.id == d.deployment_id,
      left_join: r in DeploymentRelease,
      on: r.id == g.current_deployment_release_id,
      left_join: fw in Firmware,
      on: fw.id == r.firmware_id,
      where: f.kind == :update_failure and f.detector == @detector and is_nil(f.ended_at),
      where: fragment("jsonb_typeof(?->'deployment_id') = 'number'", f.metadata),
      where:
        is_nil(d.deployment_id) or
          d.deployment_id != fragment("(?->>'deployment_id')::bigint", f.metadata) or
          fragment("? = ?->>'uuid'", fw.uuid, d.firmware_metadata)
    )
  end
end
