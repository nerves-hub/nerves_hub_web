defmodule NervesHub.FirmwareUpdates do
  import Ecto.Query

  alias Ecto.Changeset
  alias NervesHub.AuditLogs.DeviceTemplates
  alias NervesHub.DeploymentOrchestratorEvents
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceFirmware
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.PubSub
  alias NervesHub.Devices.UpdateHistory
  alias NervesHub.Devices.UpdateStats
  alias NervesHub.Firmwares.FirmwareMetadata
  alias NervesHub.HealthDetections.UpdateFailureDetector
  alias NervesHub.Helpers.Logging
  alias NervesHub.Integrations
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentWorkflowStep
  alias NervesHub.RateLimit.UpdateReports, as: UpdateReportsLimit
  alias NervesHub.Repo
  alias NervesHub.Webhooks.Payloads

  # The shortest time a reschedule blocks a device for, the same minimum
  # nerves_hub_link applies before it sends one. Without it a device asking for
  # no delay would be offered the update again on the next pass.
  @min_reschedule_minutes 5

  @uuid_pattern "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"

  # The statuses a report can name that the server knows, and "joined", for an
  # attempt a device names as it joins (`resume_update/2`).
  @known_reports [
    "joined" | Enum.map(DeviceUpdateAttempt.active_statuses() ++ DeviceUpdateAttempt.outcomes(), &to_string/1)
  ]

  # One ignored report event per device per minute, as a bucket that takes
  # sixty seconds to fill and an event that empties it, the way
  # `NervesHub.Devices.Metrics` spaces its notifications.
  @ignored_report_tokens_per_sec 1
  @ignored_report_max_capacity 60
  @ignored_report_token_cost 60

  # Rows deleted per statement by `delete_ended_attempts/1`, so one run never
  # holds a long lock or a huge transaction.
  @delete_batch_size 10_000

  # The pause after an unanswered attempt for a device in no deployment group,
  # the same as the deployment group setting's default.
  @default_unanswered_update_pause_minutes 15

  # When the pause after an attempt that ended at `ended_at` ends: the pause the
  # device's deployment group sets, or the default for a device in none.
  # Worked out in the statement that ends the attempt, so ending one costs no
  # extra query.
  defmacrop pause_ends_at(ended_at, device_id) do
    quote do
      fragment(
        "? + make_interval(mins => COALESCE((SELECT pdg.unanswered_update_pause_minutes FROM devices AS pd JOIN deployments AS pdg ON pdg.id = pd.deployment_id WHERE pd.id = ?), ?))",
        type(unquote(ended_at), :utc_datetime),
        unquote(device_id),
        unquote(@default_unanswered_update_pause_minutes)
      )
    end
  end

  @doc """
  Takes the locks that recording a success for `device` takes, in the order
  every other writer takes them.

  A join on new firmware calls this before it changes the device's row, then
  records the success (`firmware_update_successful/2`). That ends or reopens
  the device's attempts that went unanswered, and records the outcome of each
  still in its pause, so this locks those attempts first, as
  `record_unanswered_outcomes/1` and a report that reopens one do. Then it
  takes the product's failing updates settings and the device's health row
  (`UpdateFailureDetector.lock_for/1`), before the device's row, as
  `NervesHub.Devices.move/3` does.
  """
  @spec lock_for_outcome(Device.t()) :: :ok
  def lock_for_outcome(%Device{} = device) do
    latest =
      DeviceUpdateAttempt
      |> where([a], a.device_id == ^device.id)
      |> order_by(desc: :id)
      |> limit(1)
      |> select([a], a.id)

    # Only the attempts a success can touch before it records anything: the
    # latest, if it went unanswered (`reopen_latest_attempt/3`), and any in
    # their pause. The one in progress is locked after the health row, by
    # every path that ends it.
    _ =
      DeviceUpdateAttempt
      |> where([a], a.device_id == ^device.id)
      |> where(
        [a],
        not is_nil(a.pause_ends_at) or
          (a.id in subquery(latest) and a.status in ^DeviceUpdateAttempt.unanswered())
      )
      |> order_by(:id)
      |> lock("FOR UPDATE")
      |> select([a], a.id)
      |> Repo.all()

    UpdateFailureDetector.lock_for([%{product_id: device.product_id, device_id: device.id}])
  end

  @spec firmware_update_successful(Device.t(), FirmwareMetadata.t() | nil) ::
          {:ok, Device.t()} | {:error, Changeset.t()}
  def firmware_update_successful(%Device{firmware_metadata: nil} = device, _previous_metadata) do
    # Nothing meaningful to record — the device joined without a usable
    # firmware uuid (see update_firmware_metadata/4 with nil metadata).
    {:ok, device}
  end

  def firmware_update_successful(device, previous_metadata) do
    :telemetry.execute([:nerves_hub, :devices, :update, :successful], %{count: 1}, %{
      identifier: device.identifier,
      firmware_uuid: device.firmware_metadata.uuid
    })

    Repo.transact(fn ->
      DeviceTemplates.audit_firmware_updated(device)

      device =
        device
        |> Repo.preload(:inflight_update)
        |> reopen_succeeded_attempt()

      # Anything still waiting out a pause is final now, and recorded ahead of
      # this success.
      _ = record_unanswered_outcomes(device_id: device.id)

      _ =
        if device.inflight_update do
          if device.inflight_update.deployment_id do
            DeploymentGroup
            |> where([d], d.id == ^device.inflight_update.deployment_id)
            |> Repo.update_all(inc: [current_updated_devices: 1])

            # let the orchestrator know that an inflight update completed
            DeploymentOrchestratorEvents.device_updated(device)
          end

          end_inflight_update(device.id, :succeeded,
            source_firmware_uuid: firmware_uuid(previous_metadata),
            recorded: true
          )

          link_install(device)
        end

      _ = UpdateStats.log_update(device, previous_metadata)

      _ =
        UpdateHistory.record(device, :succeeded,
          deployment_id: inflight_field(device.inflight_update, :deployment_id),
          source_firmware_uuid: firmware_uuid(previous_metadata),
          target_firmware_uuid: device.firmware_metadata.uuid,
          # The inflight row is written as the update is sent.
          started_at: inflight_field(device.inflight_update, :inserted_at),
          update_id: inflight_field(device.inflight_update, :uuid)
        )

      device
      |> Device.clear_updates_information_changeset()
      |> Repo.update()
    end)
  end

  @doc """
  Records what a device reported about its update: `status` is the stage or
  outcome it reported, and `info` the rest of the report.

  ## Options

    * `:update_id` - the attempt the report is about, the `uuid` the device was
      sent with the update (`NervesHub.Devices.UpdatePayload`). A report that
      names one goes to that attempt or to none. It's ignored if another
      attempt is in progress, and with none in progress it reopens the
      device's latest attempt only if that's the one named and it went
      unanswered. An ID that isn't a UUID names no attempt. A report without
      one goes to whatever the device has in progress, as reports from older
      clients always have.
  """
  @spec status_update(status :: String.t(), device_id :: pos_integer(), info :: map(), opts :: Keyword.t()) ::
          :ok | {:error, any()}
  def status_update(status, device_id, info \\ %{}, opts \\ [])

  def status_update("ignored", device_id, info, opts) do
    do_status_update(
      device_id,
      "ignored",
      %{reason: info["reason"]},
      fn device ->
        deployment_group = deployment_group(device)

        _ =
          if deployment_group do
            blocked_for_mins = deployment_group.penalty_timeout_minutes

            blocked_until = DateTime.utc_now(:second) |> DateTime.add(blocked_for_mins, :minute)

            {:ok, _device} = Devices.update_device(device, %{updates_blocked_until: blocked_until})
          end

        DeviceTemplates.audit_firmware_upgrade_ignored(device, deployment_group, info["reason"])

        end_reported_update(device, :ignored, info["reason"])
      end,
      preload: :deployment,
      on_missing: :reopen_or_insert,
      update_id: opts[:update_id]
    )
  end

  # `delay_for` is in minutes, which is what nerves_hub_link sends and what
  # `update_rejected` gives a device back (docs/device_managed_updates.md).
  def status_update("rescheduled", device_id, %{"delay_for" => delay_for} = info, opts) do
    delay_minutes = max(delay_for, @min_reschedule_minutes)
    blocked_until = NaiveDateTime.utc_now(:second) |> NaiveDateTime.add(delay_minutes, :minute)
    payload = %{blocked_until: blocked_until, reason: info["reason"]}

    callback = fn device ->
      end_reported_update(device, :rescheduled, info["reason"])

      DeviceTemplates.audit_firmware_upgrade_rescheduled(
        device,
        blocked_until,
        info["reason"]
      )

      if deployment_group(device) do
        {:ok, _device} = Devices.update_device(device, %{updates_blocked_until: blocked_until})
      end
    end

    do_status_update(device_id, "rescheduled", payload, callback,
      preload: :deployment,
      on_missing: :reopen_or_insert,
      update_id: opts[:update_id]
    )
  end

  def status_update("failed", device_id, info, opts) do
    do_status_update(
      device_id,
      "failed",
      %{reason: info["reason"]},
      fn device ->
        end_reported_update(device, :failed, info["reason"])

        if deployment_group = deployment_group(device) do
          blocked_for_mins = deployment_group.penalty_timeout_minutes

          blocked_until = DateTime.utc_now(:second) |> DateTime.add(blocked_for_mins, :minute)

          DeviceTemplates.audit_firmware_upgrade_failed(device, info["reason"],
            penalty_timeout_minutes: blocked_for_mins
          )

          {:ok, _device} = Devices.update_device(device, %{updates_blocked_until: blocked_until})
        else
          DeviceTemplates.audit_firmware_upgrade_failed(device, info["reason"])
        end
      end,
      preload: :deployment,
      on_missing: :reopen_or_insert,
      update_id: opts[:update_id]
    )
  end

  def status_update(status, device_id, info, opts) when status in ["downloading", "updating"] do
    do_status_update(
      device_id,
      status,
      info,
      fn %{inflight_update: ifu} = device ->
        # The event follows the row rather than the device: a stage change or
        # once every 15 seconds, not every percent the device reports.
        if to_string(ifu.status) != status or should_persist?(ifu) do
          DeviceUpdateAttempt.update_status_changeset(ifu, status, info["progress"])
          |> Repo.update!()
          |> dispatch_progress(device)
        end
      end,
      update_id: opts[:update_id]
    )
  end

  # The inflight row is written before an update is sent, and the device reports
  # `received` before `started`. With no row, `started` is not an update:
  # nerves_hub_link reports it for every download, archives included. Reopening
  # an attempt for one would block updates to the device until it expired again.
  # One that names its update is about that update, and reopens it as any other
  # report would.
  def status_update("started", device_id, info, opts) do
    on_missing = if update_id(opts), do: :reopen, else: :nothing
    record_status(device_id, "started", info, on_missing: on_missing, update_id: opts[:update_id])
  end

  # Nothing else records an outcome reported here, unlike `failed` or `ignored`,
  # so with no attempt in progress there is nothing to end or reopen.
  def status_update(status, device_id, info, opts) do
    on_missing = if DeviceUpdateAttempt.outcome(status), do: :nothing, else: :reopen
    record_status(device_id, status, info, on_missing: on_missing, update_id: opts[:update_id])
  end

  defp record_status(device_id, status, info, opts) do
    do_status_update(
      device_id,
      status,
      info,
      fn %{inflight_update: attempt} = device ->
        case DeviceUpdateAttempt.outcome(status) do
          nil ->
            DeviceUpdateAttempt.update_status_changeset(attempt, status, nil)
            |> Repo.update!()
            |> dispatch_progress(device)

          outcome ->
            {_count, _} = end_with_reported_stage(device.id, outcome, nil)
            dispatch_progress(%{attempt | status: outcome, progress: nil}, device)
        end
      end,
      opts
    )
  end

  defp dispatch_progress(inflight_update, device) do
    Integrations.dispatch(device.product_id, "device.firmware_update.progress", fn ->
      Payloads.firmware_update_progress(
        device,
        to_string(inflight_update.status),
        inflight_update.progress,
        inflight_update.firmware_uuid
      )
    end)
  end

  defp do_status_update(device_id, status, payload, update_fn, opts) do
    Repo.transaction(fn ->
      case fetch_device(device_id, status, opts) do
        # About an attempt the device isn't working on, so nothing at all.
        :ignored ->
          {:ok, nil}

        # No attempt to report on, and none to reopen. Progress is still shown
        # on the device's page, for an update the server didn't send, though
        # nothing is written.
        %{inflight_update: nil} = device ->
          if Keyword.get(opts, :on_missing, :reopen) == :reopen,
            do: broadcast_firmware_update_status!(device_id, status, payload)

          {:ok, device}

        device ->
          _ = update_fn.(device)

          broadcast_firmware_update_status!(device_id, status, payload)

          {:ok, device}
      end
    end)
    |> case do
      {:ok, _device} ->
        :ok

      {:error, reason} ->
        Logging.log_message_to_sentry("Error updating inflight update status", %{reason: reason})
        {:error, reason}
    end
  end

  def update_inflight_update(device_id, status, progress \\ nil, persist_update? \\ true)

  def update_inflight_update(device_id, status, progress, true) do
    case DeviceUpdateAttempt.outcome(status) do
      nil ->
        DeviceUpdateAttempt
        |> where(device_id: ^device_id)
        |> DeviceUpdateAttempt.active()
        |> Repo.update_all(set: [status: status, progress: progress, updated_at: DateTime.utc_now(:second)])

      outcome ->
        end_with_reported_stage(device_id, outcome, progress)
    end
    |> case do
      {1, _} -> broadcast_firmware_update_status!(device_id, status, %{"progress" => progress})
      _ -> true
    end

    :ok
  end

  def update_inflight_update(device_id, status, progress, false) do
    broadcast_firmware_update_status!(device_id, status, %{"progress" => progress})
    :ok
  end

  @doc """
  Deletes the device's update in progress, leaving no record of it.

  For refusing an update because the device's updates are blocked, which is
  normally an update the device has not been sent. An update that reaches an
  outcome ends with it instead, and stays.
  """
  def clear_inflight_update(%DeviceInfo{device_id: id}) do
    clear_inflight_update(id)
  end

  def clear_inflight_update(%Device{id: id}) do
    clear_inflight_update(id)
  end

  def clear_inflight_update(device_id) do
    DeviceUpdateAttempt
    |> where([iu], iu.device_id == ^device_id)
    |> DeviceUpdateAttempt.active()
    |> Repo.delete_all()
  end

  @doc """
  Ends the device's update because it came back without having taken it.

  A device that rejoins while it is not downloading anything, still running the
  firmware it had, did not do what it was asked, and says nothing about why,
  which is why this outcome has to be inferred here rather than reported like a
  `failed` or an `ignored`. On a fleet that is failing to update it is usually
  the common case. The attempt is kept, as `:abandoned`.

  A device can also come back still working on its update without saying so.
  The outcome is recorded once the pause after it passes
  (`record_unanswered_outcomes/1`), unless a report from the device reopens the
  attempt first.

  Returns `:ok` whether or not there was an update to end, so a device joining
  with nothing inflight is not an error.
  """
  @spec abandon_inflight_update(Device.t()) :: :ok
  def abandon_inflight_update(%Device{} = device) do
    changes = DeviceUpdateAttempt.end_changes(:abandoned, source_firmware_uuid: firmware_uuid(device.firmware_metadata))
    ended_at = Keyword.fetch!(changes, :ended_at)

    {_count, _} =
      DeviceUpdateAttempt
      |> where([iu], iu.device_id == ^device.id)
      |> DeviceUpdateAttempt.active()
      |> update([iu], set: [pause_ends_at: pause_ends_at(^ended_at, iu.device_id)])
      |> Repo.update_all(set: changes)

    :ok
  end

  @doc """
  Resumes the update a device says, as it joins, that it's still working on:
  `update_id`, the `uuid` the update was sent with.

  That attempt stays in progress if it is. Any other attempt in progress is one
  the device isn't working on, and is abandoned (`abandon_inflight_update/1`).
  With none in progress, the device's latest attempt is reopened if it's the one
  named and it went unanswered, as a report naming it would reopen it
  (`status_update/4`).
  """
  @spec resume_update(Device.t(), String.t()) :: :ok
  def resume_update(%Device{} = device, update_id) when is_binary(update_id) do
    update_id = cast_update_id(update_id)

    {:ok, _} =
      Repo.transact(fn ->
        case Repo.preload(device, :inflight_update, force: true).inflight_update do
          %{uuid: ^update_id} -> {:ok, :kept}
          %DeviceUpdateAttempt{} -> {:ok, abandon_inflight_update(device)}
          nil -> {:ok, reopen_latest_attempt(device, "joined", update_id: update_id)}
        end
      end)

    :ok
  end

  @doc """
  Ends, as `:expired`, every update that has heard nothing from its device for
  30 minutes.

  The outcome is recorded once the pause after it passes
  (`record_unanswered_outcomes/1`), unless a report from the device reopens the
  attempt first.

  Returns how many it ended.
  """
  @spec expire_inflight_updates() :: non_neg_integer()
  def expire_inflight_updates() do
    changes = Keyword.delete(DeviceUpdateAttempt.end_changes(:expired), :source_firmware_uuid)
    ended_at = Keyword.fetch!(changes, :ended_at)

    {counts, results} =
      DeviceUpdateAttempt
      |> DeviceUpdateAttempt.active()
      |> join(:inner, [iu], d in assoc(iu, :device))
      |> where([iu], iu.updated_at < fragment("NOW() - INTERVAL '30 minutes'"))
      # The firmware the device reported, when it is a UUID at all: the device
      # sends it, and a cast that fails would fail every expiry with it.
      |> update([iu, d],
        set: [
          source_firmware_uuid:
            fragment(
              "CASE WHEN (? #>> '{uuid}') ~* ? THEN (? #>> '{uuid}')::uuid END",
              d.firmware_metadata,
              @uuid_pattern,
              d.firmware_metadata
            ),
          pause_ends_at: pause_ends_at(^ended_at, d.id)
        ]
      )
      |> select([iu, d], d.id)
      |> Repo.update_all(set: changes)

    Enum.each(results, &update_inflight_update(&1, "expired", nil, false))

    counts
  end

  @doc """
  Records the outcome of each attempt that expired or was abandoned, once a late
  report can no longer reopen it.

    * `due_by: now` records every attempt whose pause has ended by `now`, which
      `NervesHub.Workers.ExpireInflightUpdates` does every 5 minutes.
    * `device_id: id` records the device's attempts still in their pause, for
      when it's sent a newer one, or takes firmware, and they can't be reopened.
      Recorded first, their outcomes come ahead of the next one's.

  An attempt reopened after its outcome was recorded has nothing more to record
  when it goes unanswered again: only its pause ends. Returns how many it
  recorded.
  """
  @spec record_unanswered_outcomes([due_by: DateTime.t()] | [device_id: pos_integer()]) :: non_neg_integer()
  def record_unanswered_outcomes(filter) do
    paused =
      DeviceUpdateAttempt
      |> where([a], not is_nil(a.pause_ends_at))
      |> paused_by(filter)

    Repo.transact(fn ->
      {_count, _} =
        paused
        |> where([a], not is_nil(a.recorded_at))
        |> Repo.update_all(set: [pause_ends_at: nil])

      {count, attempts} =
        paused
        |> where([a], is_nil(a.recorded_at))
        |> join(:inner, [a], d in assoc(a, :device))
        |> select([a, d], %{
          device_id: d.id,
          org_id: d.org_id,
          product_id: d.product_id,
          status: a.status,
          deployment_id: a.deployment_id,
          source_firmware_uuid: a.source_firmware_uuid,
          target_firmware_uuid: a.firmware_uuid,
          update_id: a.uuid,
          ended_at: a.ended_at
        })
        |> Repo.update_all(set: [pause_ends_at: nil, recorded_at: DateTime.utc_now(:second)])

      # Recording an outcome locks its product's failing updates settings and
      # its device's health row. Taken here in order, after the attempts as
      # every writer takes them (`lock_for_outcome/1`), two batches can't
      # deadlock on them.
      attempts = Enum.sort_by(attempts, & &1.device_id)
      :ok = UpdateFailureDetector.lock_for(attempts)

      Enum.each(attempts, fn attempt ->
        UpdateHistory.record(
          %{id: attempt.device_id, org_id: attempt.org_id, product_id: attempt.product_id},
          attempt.status,
          deployment_id: attempt.deployment_id,
          source_firmware_uuid: attempt.source_firmware_uuid,
          target_firmware_uuid: attempt.target_firmware_uuid,
          timestamp: attempt.ended_at,
          update_id: attempt.update_id
        )
      end)

      {:ok, count}
    end)
    |> then(fn {:ok, count} -> count end)
  end

  defp paused_by(query, due_by: %DateTime{} = now), do: where(query, [a], a.pause_ends_at <= ^now)
  defp paused_by(query, device_id: device_id), do: where(query, [a], a.device_id == ^device_id)

  @doc """
  Deletes every update attempt that ended before `before`, a batch at a time.

  Returns how many it deleted. Attempts in progress are never touched.
  """
  @spec delete_ended_attempts(DateTime.t()) :: non_neg_integer()
  def delete_ended_attempts(%DateTime{} = before) do
    delete_ended_attempts(before, 0)
  end

  defp delete_ended_attempts(before, deleted) do
    batch =
      DeviceUpdateAttempt
      |> where([a], a.ended_at < ^before)
      |> select([a], a.id)
      |> limit(@delete_batch_size)

    DeviceUpdateAttempt
    |> where([a], a.id in subquery(batch))
    |> Repo.delete_all()
    |> case do
      {count, _} when is_integer(count) and count < @delete_batch_size -> deleted + count
      {count, _} when is_integer(count) -> delete_ended_attempts(before, deleted + count)
    end
  end

  @doc """
  The device's update in progress, if it has one.

  That includes a `:completed` one: the device page reads "complete, waiting for
  device to restart" off it until the device rejoins on the new firmware.
  """
  def inflight_update_for(%Device{id: device_id}) when not is_nil(device_id) do
    DeviceUpdateAttempt
    |> where([iu], iu.device_id == ^device_id)
    |> DeviceUpdateAttempt.active()
    |> Repo.one()
  end

  def inflight_updates_for(%DeploymentGroup{} = deployment_group) do
    DeviceUpdateAttempt
    |> DeviceUpdateAttempt.active()
    |> where([iu], iu.deployment_id == ^deployment_group.id)
    |> preload([:device])
    |> Repo.all()
  end

  @doc """
  Count inflight updates for a deployment group, excluding priority queue updates.
  This ensures normal queue capacity is calculated independently.
  """
  def count_inflight_updates_for(%DeploymentGroup{} = deployment_group) do
    DeviceUpdateAttempt
    |> DeviceUpdateAttempt.active()
    |> where([iu], iu.deployment_id == ^deployment_group.id)
    |> where([iu], iu.priority_queue == false)
    |> Repo.aggregate(:count)
  end

  @doc """
  Count inflight updates for the devices a workflow step has claimed.

  A workflow step paces its own devices, so the deployment group's concurrency is
  not what limits it.
  """
  @spec count_inflight_updates_for_workflow_step(DeploymentWorkflowStep.t()) :: non_neg_integer()
  def count_inflight_updates_for_workflow_step(%DeploymentWorkflowStep{id: step_id}) do
    DeviceUpdateAttempt
    |> DeviceUpdateAttempt.active()
    |> join(:inner, [iu], sd in "deployment_workflow_steps_devices",
      on: sd.device_id == iu.device_id and sd.deployment_workflow_step_id == ^step_id
    )
    |> Repo.aggregate(:count)
  end

  @doc """
  Count inflight updates that are in the priority queue for a deployment group.
  """
  @spec count_inflight_priority_updates_for(DeploymentGroup.t()) :: non_neg_integer()
  def count_inflight_priority_updates_for(%DeploymentGroup{} = deployment_group) do
    DeviceUpdateAttempt
    |> DeviceUpdateAttempt.active()
    |> where([iu], iu.deployment_id == ^deployment_group.id)
    |> where([iu], iu.priority_queue == true)
    |> Repo.aggregate(:count)
  end

  defp broadcast_firmware_update_status!(device_id, status, extra_info) do
    payload = Map.put(extra_info, "stage", status)
    PubSub.broadcast(device_id, "firmware_update_progress", payload)
  end

  # The device's update ended. Reads the deployment group and the firmware it
  # was being moved to off the inflight row, which every caller is about to
  # end, and the firmware it is running off the device itself.
  defp record_outcome(device, status, reason) do
    UpdateHistory.record(device, status,
      deployment_id: inflight_field(device.inflight_update, :deployment_id),
      source_firmware_uuid: firmware_uuid(device.firmware_metadata),
      target_firmware_uuid: inflight_field(device.inflight_update, :firmware_uuid),
      reason: reason,
      update_id: inflight_field(device.inflight_update, :uuid)
    )
  end

  # The device reported how its update ended, from the firmware it is still on.
  # Recorded unless the attempt was reopened after its expiry or abandonment was
  # recorded: an attempt has one recorded outcome, which only a success adds to.
  defp end_reported_update(%{inflight_update: attempt} = device, outcome, reason) do
    record? = is_nil(attempt.recorded_at)

    _ = if record?, do: record_outcome(device, outcome, reason)

    end_inflight_update(device.id, outcome,
      reason: reason,
      source_firmware_uuid: firmware_uuid(device.firmware_metadata),
      recorded: record?
    )
  end

  # An outcome the device sent as a plain status or a progress stage, which
  # nothing else records, unlike `failed` or `ignored`. It ends an attempt the
  # server asked for. One it never asked for, the row `fetch_device/2` made for
  # a report that had none, is deleted instead: kept, a device repeating a report
  # and an outcome would leave a row behind for each pair.
  defp end_with_reported_stage(device_id, outcome, progress) do
    attempt =
      DeviceUpdateAttempt
      |> where(device_id: ^device_id)
      |> DeviceUpdateAttempt.active()

    attempt
    |> where([a], is_nil(a.firmware_id))
    |> Repo.delete_all()
    |> case do
      {0, _} ->
        attempt
        |> where([a], not is_nil(a.firmware_id))
        |> Repo.update_all(set: [progress: progress] ++ DeviceUpdateAttempt.end_changes(outcome))

      deleted ->
        deleted
    end
  end

  # The device's update in progress ends with `outcome`. The row stays, as the
  # history of that attempt.
  defp end_inflight_update(device_id, outcome, opts) do
    {_count, _} =
      DeviceUpdateAttempt
      |> where([iu], iu.device_id == ^device_id)
      |> DeviceUpdateAttempt.active()
      |> Repo.update_all(set: DeviceUpdateAttempt.end_changes(outcome, opts))

    :ok
  end

  # The firmware the device joined on, recorded as it joined
  # (`NervesHub.Devices.update_firmware_metadata/4`), is the install this
  # attempt led to when it's the firmware the attempt sent. Only that
  # firmware's row, and only one not yet linked, in case the device's current
  # row is an older one.
  defp link_install(%Device{current_device_firmware_id: nil}), do: {0, nil}

  defp link_install(%Device{inflight_update: %{firmware_uuid: uuid}, firmware_metadata: %{uuid: uuid}} = device) do
    DeviceFirmware
    |> where([df], df.id == ^device.current_device_firmware_id and is_nil(df.update_id))
    |> where([df], fragment("? ->> 'uuid'", df.firmware_metadata) == ^uuid)
    |> Repo.update_all(set: [update_id: device.inflight_update.uuid])
  end

  # The device joined on other firmware than the attempt sent, from a local
  # update or a revert, so the attempt didn't lead to this install.
  defp link_install(_device), do: {0, nil}

  # Total rather than a field access: a device can join with no firmware
  # metadata at all, and an update can be recorded before it has any.
  defp firmware_uuid(%{uuid: uuid}), do: uuid
  defp firmware_uuid(_), do: nil

  # Likewise for the inflight row: a firmware update can succeed without one,
  # when the device took firmware nobody here asked it to take.
  defp inflight_field(nil, _field), do: nil
  defp inflight_field(inflight_update, field), do: Map.get(inflight_update, field)

  # The device, with its update in progress, or `:ignored` for a report about an
  # attempt not in progress (`named_attempt/4`). A device with none was usually
  # sent one that expired, or that it came back without, while it carried on
  # working on it. `:on_missing` says what the report `status` does then:
  #
  #   * `:reopen`, the default, reopens that attempt (`reopen_latest_attempt/3`),
  #     or leaves the device with none.
  #   * `:reopen_or_insert` inserts an attempt with no firmware when there is
  #     none to reopen, for an outcome the device reported, which the caller
  #     ends at once. It keeps a record of what the device said. A report
  #     naming its attempt never inserts one: it's about an update the server
  #     sent, not one it didn't.
  #   * `:nothing` leaves the device with none.
  defp fetch_device(device_id, status, opts) do
    device = load_device(device_id, opts)

    case update_id(opts) do
      nil -> any_attempt(device, status, opts)
      update_id -> named_attempt(device, status, update_id, opts)
    end
  end

  defp load_device(device_id, opts) do
    Device
    |> join(:left, [d], ifu in assoc(d, :inflight_update))
    |> then(fn query ->
      if opts[:preload] == :deployment do
        join(query, :left, [d, ifu], d in assoc(ifu, :deployment_group))
        |> join(:left, [d, ifu, dg], cr in assoc(dg, :current_release))
        |> preload([d, ifu, dg, cr], inflight_update: {ifu, deployment_group: {dg, current_release: cr}})
      else
        preload(query, [d, ifu], inflight_update: ifu)
      end
    end)
    |> select([d, ifu], [
      :id,
      :identifier,
      :product_id,
      :org_id,
      :firmware_metadata,
      :updates_blocked_until
    ])
    |> where([d], d.id == ^device_id)
    |> Repo.one!()
  end

  defp any_attempt(%{inflight_update: nil} = device, status, opts) do
    case Keyword.get(opts, :on_missing, :reopen) do
      :nothing ->
        device

      on_missing ->
        case reopen_latest_attempt(device, status) do
          # Read again, so the attempt comes with what `opts` preloads. An
          # attempt already in progress is another request starting an update
          # for the device at the same moment, which the report then goes to.
          result when result in [:reopened, :in_progress] ->
            fetch_device(device.id, status, Keyword.put(opts, :on_missing, :nothing))

          :none when on_missing == :reopen_or_insert ->
            insert_reported_attempt(device, status, opts)

          :none ->
            device
        end
    end
  end

  defp any_attempt(device, _status, _opts), do: device

  # A report that names its attempt goes to that attempt or to none, so one
  # about an update the device has moved on from can't land on the next.
  defp named_attempt(%{inflight_update: %{uuid: update_id}} = device, _status, update_id, _opts), do: device

  defp named_attempt(%{inflight_update: %DeviceUpdateAttempt{}} = device, status, _update_id, _opts),
    do: ignore_report(device, status, true)

  defp named_attempt(device, status, update_id, opts) do
    if Keyword.get(opts, :on_missing, :reopen) != :nothing and
         reopen_latest_attempt(device, status, update_id: update_id) in [:reopened, :in_progress] do
      # Read again, as above. An attempt another request started since is
      # only this report's if it's the one named, which the read decides.
      fetch_device(device.id, status, Keyword.put(opts, :on_missing, :nothing))
    else
      ignore_report(device, status, false)
    end
  end

  # The attempt a report names, or nil when it names none.
  defp update_id(opts) do
    case opts[:update_id] do
      id when id in [nil, ""] -> nil
      id -> cast_update_id(id)
    end
  end

  # An ID that isn't a UUID is kept as it came, so it matches no attempt rather
  # than counting as no ID.
  defp cast_update_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> id
    end
  end

  # How often a device reports on an update it isn't working on, whether
  # because it went on to another or because the server ended this one for
  # good, and from which client. At most once a minute per device
  # (`NervesHub.RateLimit.UpdateReports`): a device still downloading an
  # update the server moved on from reports every percent.
  defp ignore_report(device, status, another_in_progress?) do
    case UpdateReportsLimit.hit(
           "device_#{device.id}",
           @ignored_report_tokens_per_sec,
           @ignored_report_max_capacity,
           @ignored_report_token_cost
         ) do
      {:allow, _count} ->
        :telemetry.execute(
          [:nerves_hub, :devices, :update, :report_ignored],
          %{count: 1},
          Map.merge(
            %{identifier: device.identifier, report: known_report(status), another_in_progress: another_in_progress?},
            client(device)
          )
        )

      {:deny, _ms} ->
        :ok
    end

    :ignored
  end

  # The status a device reported, for telemetry and the log line: the device
  # chooses it, so one the server doesn't know is named as "other".
  defp known_report(status) when status in @known_reports, do: status
  defp known_report(_status), do: "other"

  # The client library and version the device last connected with.
  defp client(device) do
    connection = Repo.preload(device, :latest_connection).latest_connection
    %{lib: connection && connection.lib, lib_version: connection && connection.lib_version}
  end

  defp insert_reported_attempt(device, status, opts) do
    # Another request can be recording an update for this device at the same
    # moment, in a transaction the read above could not see. The insert waits
    # for it to commit and then gives way, and the device is read again with
    # its row, rather than the conflict being raised.
    DeviceUpdateAttempt.empty_requested_changeset(device)
    |> Repo.insert!(on_conflict: :nothing, conflict_target: DeviceUpdateAttempt.active_conflict_target())
    |> case do
      %DeviceUpdateAttempt{id: nil} ->
        fetch_device(device.id, status, Keyword.put(opts, :on_missing, :nothing))

      inflight_update ->
        # the record was built here rather than by the query above, so the
        # association is unloaded. It has no deployment_id, so nil is correct.
        Map.put(device, :inflight_update, Map.put(inflight_update, :deployment_group, nil))
    end
  end

  # A device joined on the firmware of an attempt that had already expired, or
  # been abandoned, so it was working on that one all along.
  defp reopen_succeeded_attempt(%Device{inflight_update: nil} = device) do
    case reopen_latest_attempt(device, "succeeded", accept: &(&1.firmware_uuid == device.firmware_metadata.uuid)) do
      :reopened -> Repo.preload(device, :inflight_update, force: true)
      _ -> device
    end
  end

  defp reopen_succeeded_attempt(device), do: device

  # Puts the device's latest attempt back in progress, for a report that came
  # after it ended without the device saying how (`DeviceUpdateAttempt.unanswered/0`).
  # Only the latest: the device can't still be working on an older one. Every
  # other outcome is final, and so is an attempt the server never sent, which
  # has no firmware.
  #
  # An attempt still waiting out its pause has no outcome recorded yet, and
  # keeps none: the report decides it. One past its pause has, by
  # `record_unanswered_outcomes/1` or a node on the previous release, and keeps
  # `recorded_at` so a second failure isn't recorded too.
  #
  # `:update_id` reopens it only if it's the attempt the report named, and
  # `:accept` only if the function given returns true for it.
  #
  # Returns `:reopened`, `:none`, or `:in_progress` when another request has
  # started an update for the device since it was read. The reopen runs in a
  # savepoint, so colliding with one that hasn't committed yet leaves the
  # caller's transaction usable.
  defp reopen_latest_attempt(device, status, opts \\ []) do
    update_id = opts[:update_id]
    accept? = Keyword.get(opts, :accept, fn _attempt -> true end)

    latest =
      DeviceUpdateAttempt
      |> where([a], a.device_id == ^device.id)
      |> order_by(desc: :id)
      |> limit(1)
      |> Repo.one()

    cond do
      is_nil(latest) ->
        :none

      latest.status in DeviceUpdateAttempt.active_statuses() ->
        :in_progress

      latest.status in DeviceUpdateAttempt.unanswered() and not is_nil(latest.firmware_uuid) and
        (is_nil(update_id) or latest.uuid == update_id) and accept?.(latest) ->
        with :reopened <- reopen(latest), do: emit_reopened(device, latest, status, not is_nil(update_id))

      true ->
        :none
    end
  end

  defp reopen(attempt) do
    DeviceUpdateAttempt
    |> where([a], a.id == ^attempt.id)
    # Ended, as it was when it was read, or this leaves it alone.
    |> where([a], a.status in ^DeviceUpdateAttempt.unanswered())
    |> update([a],
      set: [
        status: ^:requested,
        ended_at: nil,
        reason: nil,
        source_firmware_uuid: nil,
        pause_ends_at: nil,
        recorded_at:
          fragment(
            "CASE WHEN ? IS NULL THEN COALESCE(?, ?) ELSE ? END",
            a.pause_ends_at,
            a.recorded_at,
            a.ended_at,
            a.recorded_at
          ),
        updated_at: ^NaiveDateTime.utc_now(:second)
      ]
    )
    |> Repo.update_all([], mode: :savepoint)
    |> case do
      {1, _} -> :reopened
      {0, _} -> :none
    end
  rescue
    error in Postgrex.Error ->
      if match?(%{postgres: %{code: :unique_violation}}, error),
        do: :in_progress,
        else: reraise(error, __STACKTRACE__)
  end

  # How long after an attempt ended the device spoke up, and which client it
  # was, to show which clients go quiet mid-update, for how long, and whether
  # the pause is long enough. `with_update_id` says whether the report named
  # the attempt, or was taken to be about it.
  defp emit_reopened(device, attempt, status, with_update_id?) do
    now = DateTime.utc_now(:second)

    :telemetry.execute(
      [:nerves_hub, :devices, :update, :reopened],
      %{count: 1, seconds_since_ended: max(DateTime.diff(now, attempt.ended_at), 0)},
      Map.merge(
        %{
          identifier: device.identifier,
          outcome: attempt.status,
          report: known_report(status),
          within_pause: not is_nil(attempt.pause_ends_at) and DateTime.after?(attempt.pause_ends_at, now),
          with_update_id: with_update_id?
        },
        client(device)
      )
    )

    :reopened
  end

  # Guards against an unloaded association being mistaken for a deployment
  # group, which is truthy and blows up on the first field access.
  defp deployment_group(%{inflight_update: %{deployment_group: %DeploymentGroup{} = deployment_group}}),
    do: deployment_group

  defp deployment_group(_device), do: nil

  defp should_persist?(ifu) do
    some_secs_ago = NaiveDateTime.utc_now() |> NaiveDateTime.add(-15, :second)
    NaiveDateTime.before?(ifu.updated_at, some_secs_ago)
  end
end
