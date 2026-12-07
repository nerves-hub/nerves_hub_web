defmodule NervesHub.Devices.Updates do
  @moduledoc """
  Device update-orchestration context.

  This module owns the logic that decides whether and what to update a device
  with: finding devices that are available for (priority) updates, resolving the
  update payload for a device, verifying update eligibility, managing the penalty
  box, and recording update attempts.
  """

  import Ecto.Query

  alias Ecto.Multi
  alias NervesHub.AuditLogs
  alias NervesHub.AuditLogs.DeviceTemplates
  alias NervesHub.DeploymentOrchestratorEvents
  alias NervesHub.DeviceEvents
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceFirmware
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.PubSub
  alias NervesHub.Devices.UpdatePayload
  alias NervesHub.Firmwares
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.Firmwares.FirmwareDelta
  alias NervesHub.FirmwareUpdates
  alias NervesHub.Integrations
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentWorkflowStep
  alias NervesHub.ManagedDeployments.Workflows
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Webhooks.Payloads

  require Logger

  def firmware_validated(device_info) do
    Repo.transact(fn ->
      with device when not is_nil(device) <- Devices.get_device(device_info.device_id),
           device_changeset = Device.firmware_validated(device),
           {:ok, device} <- Repo.update(device_changeset),
           device_firmware_changeset = DeviceFirmware.firmware_validated(device),
           {:ok, _device_firmware} <- Repo.update(device_firmware_changeset),
           :ok <- DeviceTemplates.audit_firmware_validated(device_info),
           :ok <-
             Integrations.dispatch(device_info.product_id, "device.firmware_validated", fn ->
               Payloads.firmware_validated(device_info)
             end) do
        {:ok, device}
      end
    end)

    PubSub.broadcast(device_info.device_id, "firmware:validated", %{})

    :ok
  end

  @doc """
  Fetch devices associated with a deployment for updating.

  Devices must be:
  - online
  - have automatic updates enabled
  - not currently updating
  - not be running the same firmware version associated with the deployment
  - not in the penalty box (based on `updates_blocked_until`)
  - not in the pause after an update that expired, or that the device came
    back without (`DeviceUpdateAttempt`'s `pause_ends_at`)

  If the deployment group's `queue_management` is `:FIFO` (the default), devices
  are ordered by their `latest_connection`: devices connected the longest will be
  updated first.

  If it is `:LIFO`, devices are ordered by most recently connected for the first
  time (`device.first_seen_at`).
  """
  @spec available_for_update(DeploymentGroup.t(), non_neg_integer()) :: [Device.t()]
  def available_for_update(deployment_group, count) do
    build_available_devices_query(deployment_group, count, [])
    |> Repo.all()
  end

  @doc """
  Get devices eligible for priority queue updates.

  Similar to `available_for_update/2` but filters devices whose firmware version
  is less than or equal to the priority_queue_firmware_version_threshold.
  """
  @spec available_for_priority_update(DeploymentGroup.t(), non_neg_integer()) :: [Device.t()]

  # No threshold set, return empty list
  def available_for_priority_update(%DeploymentGroup{priority_queue_firmware_version_threshold: threshold}, _count)
      when is_nil(threshold), do: []

  def available_for_priority_update(deployment_group, count) do
    threshold = deployment_group.priority_queue_firmware_version_threshold

    build_available_devices_query(deployment_group, count, version_threshold: threshold)
    |> Repo.all()
  end

  @doc """
  Get devices eligible for an update that belong to a workflow step.

  The same eligibility rules as `available_for_update/2`, narrowed to the devices
  claimed by the step. Which devices a step covers is decided once, when the step
  claims them (see `NervesHub.ManagedDeployments.Workflows.claim_devices/2`);
  this only answers which of them can be sent an update right now.
  """
  @spec available_for_workflow_step(DeploymentGroup.t(), DeploymentWorkflowStep.t(), non_neg_integer()) :: [Device.t()]
  def available_for_workflow_step(deployment_group, step, count) do
    build_available_devices_query(deployment_group, count, workflow_step: step)
    |> Repo.all()
  end

  # Builds the query for finding available devices for updates
  # Options:
  #   - :version_threshold - Optional firmware version threshold for priority queue filtering
  #   - :workflow_step - Optional workflow step to restrict the devices to
  defp build_available_devices_query(deployment_group, count, opts) do
    now = DateTime.utc_now(:second)
    version_threshold = Keyword.get(opts, :version_threshold)
    workflow_step = Keyword.get(opts, :workflow_step)

    Device
    |> from(as: :device)
    |> join(:inner, [d], dc in assoc(d, :latest_connection), as: :latest_connection)
    |> join(:inner, [d], dg in assoc(d, :deployment_group), as: :deployment_group)
    |> join(:left, [d], ifu in assoc(d, :inflight_update), as: :inflight_update)
    |> ManagedDeployments.join_current_release()
    |> join_release_firmware()
    |> join_firmware()
    |> ManagedDeployments.join_target_release(deployment_group)
    |> where([device: d], d.deployment_id == ^deployment_group.id)
    |> where([device: d], d.update_mode == :automatic)
    |> where([device: d], not is_nil(d.firmware_metadata))
    |> where([device: d], d.firmware_validation_status in [:validated, :unknown])
    |> where([device: d], coalesce(d.updates_blocked_until, "1970-01-01 00:00:00") |> type(:naive_datetime) < ^now)
    |> where([deployment_group: dg], dg.is_active == true)
    # A release whose deltas are still being queued or built holds back every
    # device headed for it, since any of them may be waiting on one; devices
    # headed elsewhere carry on. Once they are built, only a device whose own
    # delta failed is held, by `maybe_wait_for_delta/2`.
    |> where([target_release: tr], tr.delta_status != :preparing)
    # this is a short circuit to avoid a race condition where a new deployment release is created by
    # the orchestrator is about to run this query before the orchestrator has refreshed its information
    |> where(
      [deployment_group: dg],
      dg.current_deployment_release_id == ^deployment_group.current_deployment_release_id
    )
    |> where([latest_connection: lc], lc.status == :connected)
    # A device not on the current release always has a release to take, whichever
    # one `:target_release` says it is, so this can compare against the current
    # release. By uuid, not through `:firmware`, so a device already on it is
    # ruled out without looking up its firmware.
    |> where(
      [device: d, release_firmware: rf],
      fragment("(? #>> '{\"uuid\"}') IS DISTINCT FROM ?", d.firmware_metadata, rf.uuid)
    )
    |> where([inflight_update: ifu], is_nil(ifu))
    # A device whose last update expired, or that came back without it, may
    # still be working on it. It's sent nothing new until the pause after that
    # attempt ends, so a report it sends late reopens the right one.
    |> where(
      [device: d],
      not exists(
        from(a in DeviceUpdateAttempt,
          where: a.device_id == parent_as(:device).id and a.pause_ends_at > ^now,
          select: 1
        )
      )
    )
    |> maybe_wait_for_delta(deployment_group)
    |> maybe_version_threshold(version_threshold)
    |> maybe_filter_by_network_interfaces(deployment_group.release_network_interfaces)
    |> maybe_release_tags(deployment_group.release_tags)
    |> maybe_limit_to_workflow_step(workflow_step)
    |> order_by_queue_management(deployment_group.queue_management)
    |> limit(^count)
  end

  defp maybe_limit_to_workflow_step(query, nil), do: query

  # A catch_all covers whatever the release's unfinished steps are not holding, so
  # it is defined by their claims rather than by any of its own. A finished step
  # holds nothing, which is what lets the catch_all update a device that reverts
  # long after its own stage passed.
  defp maybe_limit_to_workflow_step(query, %DeploymentWorkflowStep{type: :catch_all} = step) do
    where(
      query,
      [device: d],
      d.id not in subquery(Workflows.actively_claimed_device_ids_query(step.deployment_release_id))
    )
  end

  # A step ahead of the catch_all leaves a device with a required release to take
  # first to the catch_all, even one it claimed before that release was marked
  # required. See `NervesHub.ManagedDeployments.Workflows`.
  defp maybe_limit_to_workflow_step(query, %DeploymentWorkflowStep{id: step_id}) do
    query
    |> join(:inner, [device: d], sd in "deployment_workflow_steps_devices",
      on: sd.device_id == d.id and sd.deployment_workflow_step_id == ^step_id,
      as: :workflow_step_device
    )
    |> where([deployment_group: dg, target_release: tr], tr.id == dg.current_deployment_release_id)
  end

  # Live firmware only. A build deleted and uploaded again has two rows with its
  # uuid, and joining both lists the device twice, once through a row that never
  # matches the current release.
  defp join_firmware(query) do
    join(query, :left, [d], f in Firmware,
      on:
        f.product_id == d.product_id and f.uuid == fragment("(? #>> '{\"uuid\"}')", d.firmware_metadata) and
          is_nil(f.deleted_at),
      as: :firmware
    )
  end

  # The current release's firmware. No `deleted_at` check is needed: firmware a
  # group's current release names can't be deleted (`Firmwares.deletion_blockers/1`).
  defp join_release_firmware(query) do
    join(query, :inner, [current_release: cr], rf in Firmware, on: rf.id == cr.firmware_id, as: :release_firmware)
  end

  # A device whose delta failed waits for it to be built again rather than being
  # sent the whole firmware it was spared. A device with no delta, because none
  # was built from the firmware it runs, is sent the whole firmware.
  #
  # With delta updates off every device is sent the whole firmware
  # (`Firmwares.get_delta_or_firmware/3`), so none waits. Turning them off is
  # how a person sends the devices waiting on a failed delta the whole firmware
  # instead.
  #
  # Firmware that can't be delta updated is sent whole too, so a delta to it
  # holds no one. The builder still starts one towards it, and for fwup
  # firmware without delta support that build fails, which would otherwise
  # leave its devices waiting on a delta they'd never be sent.
  #
  # `Rollout.unreached/3` lists the devices held here; keep the two in step.
  defp maybe_wait_for_delta(query, %DeploymentGroup{delta_updatable: false}), do: query

  defp maybe_wait_for_delta(query, _deployment_group) do
    query
    |> join(:inner, [target_release: tr], tf in Firmware, on: tf.id == tr.firmware_id, as: :target_firmware)
    |> join(:left, [firmware: f, target_release: tr, target_firmware: tf], fd in FirmwareDelta,
      on: fd.source_id == f.id and fd.target_id == tr.firmware_id and tf.delta_updatable,
      as: :firmware_delta
    )
    |> where([firmware_delta: fd], is_nil(fd.id) or fd.status == :completed)
  end

  # Filter by network interface if release_network_interfaces is specified
  # Empty list means allow all interfaces
  defp maybe_filter_by_network_interfaces(query, []) do
    query
  end

  defp maybe_filter_by_network_interfaces(query, interfaces) do
    where(query, [latest_connection: lc], lc.network_interface in ^interfaces)
  end

  defp maybe_version_threshold(query, nil), do: query

  # Eligible when the device's reported version is at or below the threshold.
  # Uses `semver_sort_key/1` (SemVer precedence via byte ordering) under
  # `COLLATE "C"` — the DB's `en_US.utf8` default would invert pre-release order.
  # A non-semver device version yields a NULL key, so the comparison is NULL and
  # the device is excluded (quarantined) rather than raising, as the previous
  # `semver_match` did when casting a malformed version to int[].
  defp maybe_version_threshold(query, version_threshold) do
    where(
      query,
      [d],
      fragment(
        ~s|semver_sort_key(? #>> '{"version"}') COLLATE "C" <= semver_sort_key(?) COLLATE "C"|,
        d.firmware_metadata,
        ^version_threshold
      )
    )
  end

  defp maybe_release_tags(query, release_tags) when release_tags != [] do
    where(query, [d], fragment("? @> ?", d.tags, ^release_tags))
  end

  defp maybe_release_tags(query, _release_tags), do: query

  defp order_by_queue_management(query, :FIFO) do
    order_by(query, [latest_connection: lc], asc: lc.established_at)
  end

  defp order_by_queue_management(query, :LIFO) do
    order_by(query, [d], desc_nulls_last: d.first_seen_at)
  end

  @doc """
  Resolve an update for the device's deployment

  The firmware offered is the release the device is headed for next, which is
  the current release unless a required release comes first (see
  `NervesHub.ManagedDeployments.join_target_release/1`). Pass `:target_release`
  in `opts` when it has already been looked up.
  """
  @spec resolve_update(Device.t()) :: UpdatePayload.t()
  def resolve_update(device, deployment_group \\ nil, opts \\ [])

  def resolve_update(%Device{status: :registered}, nil, _), do: %UpdatePayload{update_available: false}

  def resolve_update(%Device{deployment_id: nil}, nil, _), do: %UpdatePayload{update_available: false}

  # A device is provisioned as soon as its socket connects, but its firmware is
  # only recorded when its channel join lands. Until then there is nothing to
  # compare the deployment group's firmware against.
  def resolve_update(%Device{firmware_metadata: nil}, nil, _), do: %UpdatePayload{update_available: false}

  def resolve_update(%Device{firmware_metadata: fw_meta} = device, nil, _) do
    Logger.metadata(device_id: device.id, source_firmware_uuid: Map.get(fw_meta, :uuid))
    {:ok, deployment_group} = ManagedDeployments.get_deployment_group(device)

    opts =
      if proxy_url = get_in(deployment_group.org.settings.firmware_proxy_url) do
        [firmware_proxy_url: proxy_url]
      else
        []
      end

    resolve_update(device, deployment_group, opts)
  end

  def resolve_update(device, deployment_group, opts) do
    case verify_update_eligibility(device, deployment_group) do
      {:ok, _device} ->
        target_release = opts[:target_release] || ManagedDeployments.target_release(deployment_group, device)

        case Firmwares.get_delta_or_firmware(device, deployment_group, target_release.firmware) do
          {:ok, firmware_or_delta} ->
            {:ok, meta} = Firmwares.metadata_from_firmware(target_release.firmware)

            {:ok, url} = Firmwares.get_firmware_url(firmware_or_delta)

            firmware_url =
              if opts[:firmware_proxy_url] do
                opts[:firmware_proxy_url] <> "?firmware=#{Base.url_encode64(url, padding: false)}"
              else
                url
              end

            %UpdatePayload{
              update_available: true,
              firmware_url: firmware_url,
              firmware_meta: meta,
              deployment_group: deployment_group,
              deployment_id: deployment_group.id,
              size: firmware_or_delta.size,
              checksum: firmware_or_delta.checksum,
              partials_checksums: firmware_or_delta.partials_checksums
            }
        end

      {:error, :deployment_group_not_active, _device} ->
        %UpdatePayload{update_available: false}

      {:error, :up_to_date, _device} ->
        %UpdatePayload{update_available: false}

      {:error, :updates_blocked, _device} ->
        %UpdatePayload{update_available: false}
    end
  end

  @typedoc """
  A device's update attempts that count against its failure limits, as
  `failure_counts/3` counts them.
  """
  @type failure_count :: %{total: non_neg_integer(), recent: non_neg_integer()}

  @typedoc """
  Where a device stands against its deployment group's release, as
  `update_status/3` reports it.
  """
  @type update_status ::
          :unknown | :up_to_date | :deployment_group_inactive | :updates_off | :updates_blocked | :update_available

  @doc """
  Where the device stands against its deployment group's release: running it
  already, held back from it and why, or due it.

  `deployment_group` must have its current release and that release's
  firmware loaded. `:unknown` is a device that hasn't reported its firmware
  yet.

  Unlike `verify_update_eligibility/3` it changes nothing, so a page can show
  it as often as it renders.
  """
  @spec update_status(Device.t(), DeploymentGroup.t(), DateTime.t()) :: update_status()
  def update_status(device, deployment_group, now \\ DateTime.utc_now())

  def update_status(%Device{firmware_metadata: nil}, _deployment_group, _now), do: :unknown

  def update_status(device, deployment_group, now) do
    cond do
      device_matches_deployment_group?(device, deployment_group) -> :up_to_date
      not deployment_group.is_active -> :deployment_group_inactive
      device.update_mode == :off -> :updates_off
      device_in_penalty_box?(device, now) -> :updates_blocked
      true -> :update_available
    end
  end

  @doc """
  Is there firmware waiting for this device, without minting a URL for it?

  Answers the device's own "anything for me?" question. Deliberately free of the
  side effects `verify_update_eligibility/3` carries — that one clears inflight
  updates and can put a device in the penalty box, neither of which a device
  should be able to trigger by asking a question.

  It also mints no firmware URL. Those are signed and time limited, so a device
  that checks at 02:00 and updates at 04:00 would find a dead link; the URL is
  fetched when it is about to be used, by `request_update`.
  """
  @spec check_update(Device.t()) :: %{available?: boolean(), firmware_meta: map() | nil}
  def check_update(device, now \\ DateTime.utc_now())

  def check_update(%Device{deployment_id: nil}, _now), do: %{available?: false, firmware_meta: nil}

  def check_update(%Device{firmware_metadata: nil}, _now), do: %{available?: false, firmware_meta: nil}

  def check_update(%Device{} = device, now) do
    {:ok, deployment_group} = ManagedDeployments.get_deployment_group(device)

    if update_status(device, deployment_group, now) == :update_available do
      target_release = ManagedDeployments.target_release(deployment_group, device)
      {:ok, meta} = Firmwares.metadata_from_firmware(target_release.firmware)
      %{available?: true, firmware_meta: meta}
    else
      %{available?: false, firmware_meta: nil}
    end
  end

  @doc """
  How many update attempts count against each of `devices`' failure limits.

  `total` is every attempt that ended without the device taking the firmware
  since its attempts were last reset (`update_attempts_reset_at`), other than
  a reschedule (`DeviceUpdateAttempt.failures/0`). `recent` is those of them
  that ended within the deployment group's failure rate window. One query for
  all of them, so the orchestrator counts a batch at once. A device with none
  is left out of the map.
  """
  @spec failure_counts([Device.t()], DeploymentGroup.t(), DateTime.t()) :: %{pos_integer() => failure_count()}
  def failure_counts(devices, deployment_group, now \\ DateTime.utc_now())

  def failure_counts([], _deployment_group, _now), do: %{}

  def failure_counts(devices, %DeploymentGroup{} = deployment_group, now) do
    window_start = DateTime.add(now, -deployment_group.device_failure_rate_seconds, :second)

    DeviceUpdateAttempt
    |> join(:inner, [a], d in Device, on: d.id == a.device_id)
    |> where([a], a.device_id in ^Enum.map(devices, & &1.id))
    |> where([a], a.status in ^DeviceUpdateAttempt.failures())
    |> where([a, d], is_nil(d.update_attempts_reset_at) or a.ended_at > d.update_attempts_reset_at)
    |> group_by([a], a.device_id)
    |> select([a], {a.device_id, %{total: count(), recent: filter(count(), a.ended_at > ^window_start)}})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Devices that haven't been automatically blocked are not in the penalty window.
  Devices that have a time greater than now are in the penalty window.
  """
  @spec device_in_penalty_box?(device_or_device_info :: Device.t() | DeviceInfo.t(), now :: DateTime.t()) :: boolean()
  def device_in_penalty_box?(device_or_device_info, now \\ DateTime.utc_now())

  def device_in_penalty_box?(%DeviceInfo{device_updates_blocked_until: nil}, _now), do: false

  def device_in_penalty_box?(%Device{updates_blocked_until: nil}, _now), do: false

  def device_in_penalty_box?(%DeviceInfo{} = device_info, now) do
    DateTime.after?(device_info.device_updates_blocked_until, now)
  end

  def device_in_penalty_box?(%Device{} = device, now) do
    DateTime.after?(device.updates_blocked_until, now)
  end

  @doc """
  Whether the device is barred from taking firmware right now.

  A `:device_managed` device is not blocked — it is simply never pushed to, which
  the orchestrator's available-devices query enforces. It still reaches here when
  it asks for an update itself, and must pass.
  """
  @spec updates_blocked?(Device.t(), DateTime.t()) :: boolean()
  def updates_blocked?(device, now \\ DateTime.utc_now()) do
    device.update_mode == :off || device_in_penalty_box?(device, now)
  end

  def device_matches_deployment_group?(device, deployment_group) do
    device.firmware_metadata.uuid == deployment_group.current_release.firmware.uuid
  end

  def verify_update_eligibility(device, deployment_group, now \\ DateTime.utc_now()) do
    cond do
      not deployment_group.is_active ->
        {:error, :deployment_group_not_active, device}

      device_matches_deployment_group?(device, deployment_group) ->
        {:error, :up_to_date, device}

      updates_blocked?(device, now) ->
        FirmwareUpdates.clear_inflight_update(device)

        {:error, :updates_blocked, device}

      true ->
        enforce_failure_limits(device, deployment_group)
    end
  end

  @doc """
  Put the device in the penalty box if it has failed to update too often, by the
  deployment group's failure rate or its failure threshold.

  The penalty resets the device's update attempts, so once it ends the device has
  a full set of tries again. This is the one place a device is penalized for its
  failures, whether the orchestrator is about to send it an update or
  `verify_update_eligibility/3` is about to hand one out.

  `counts` is `failure_counts/3` for a batch the device is in, counted once for
  all of them. Without it, the device's are counted here.

  A device over its limits is never updated, even when recording the penalty
  fails; the failure is logged instead.
  """
  @spec enforce_failure_limits(Device.t(), DeploymentGroup.t(), %{pos_integer() => failure_count()} | nil) ::
          {:ok, Device.t()} | {:error, :updates_blocked, Device.t()}
  def enforce_failure_limits(device, deployment_group, counts \\ nil) do
    counts = counts || failure_counts([device], deployment_group)
    failures = Map.get(counts, device.id, %{total: 0, recent: 0})

    cond do
      failures.recent >= deployment_group.device_failure_rate_amount ->
        put_device_in_penalty_box(device, deployment_group, :exceeded_failure_rate)

      failures.total >= deployment_group.device_failure_threshold ->
        put_device_in_penalty_box(device, deployment_group, :exceeded_failure_threshold)

      true ->
        {:ok, device}
    end
  end

  defp put_device_in_penalty_box(device, deployment_group, reason) do
    blocked_until =
      DateTime.utc_now()
      |> DateTime.truncate(:second)
      |> DateTime.add(deployment_group.penalty_timeout_minutes * 60, :second)

    # The firmware the device kept failing to take, which a required release can
    # make something other than the current release's.
    target_release = ManagedDeployments.target_release(deployment_group, device)

    device = Repo.preload(device, [:org, :product, :current_device_firmware])

    # The penalty, its audit and the cleared inflight update go together or not
    # at all. A Multi checks its changeset before it opens a transaction, so a
    # penalty that cannot be recorded does not abort the one
    # `DeviceEvents.schedule_update/3` has open.
    Multi.new()
    |> Multi.update(
      :device,
      Device.changeset(device, %{
        updates_blocked_until: blocked_until,
        update_attempts_reset_at: DateTime.utc_now(:second)
      })
    )
    |> Multi.run(:audit, fn _repo, %{device: device} ->
      {:ok, DeviceTemplates.audit_firmware_upgrade_blocked(deployment_group, device, target_release.firmware)}
    end)
    |> Multi.run(:inflight_update, fn _repo, %{device: device} ->
      {:ok, FirmwareUpdates.clear_inflight_update(device)}
    end)
    |> Repo.transact()
    |> case do
      {:ok, %{device: device}} ->
        Logger.info("Device #{device.identifier} put in penalty box until #{blocked_until}", %{
          identifier: device.identifier,
          org: device.org.name,
          product: device.product.name,
          platform: deployment_group.platform,
          # A device that has not reported its firmware since device firmwares were
          # introduced has none on record
          current_firmware_version: get_in(device.current_device_firmware.firmware_metadata.version),
          upgrading_firmware_version: target_release.firmware.version,
          reason: reason
        })

        DeviceEvents.updated(device)

        {:error, :updates_blocked, device}

      {:error, :device, changeset, _changes} ->
        Logger.warning("Device #{device.identifier} could not be put in the penalty box", %{
          identifier: device.identifier,
          errors: inspect(changeset.errors)
        })

        # Refused all the same, as a device with updates off is, so whatever
        # was inflight goes.
        _ = FirmwareUpdates.clear_inflight_update(device)

        {:error, :updates_blocked, device}
    end
  end

  @doc """
  Set a device's update mode.

  `enable_updates/2` and `disable_updates/2` remain as the two-state shortcuts
  the UI toggle and the bulk actions use; this is the general form, and the one
  a device uses when it asks to manage its own updates.

  Moving to `:automatic` re-evaluates the device against its deployment group
  straight away, so a device that opts back in does not wait for its next
  reconnect to be considered.

  To set the mode inside a transaction of your own, use `save_update_mode/3`
  and `update_mode_committed/1` instead.
  """
  @spec set_update_mode(Device.t(), Device.update_mode(), AuditLogs.actor() | :device) ::
          {:ok, Device.t()} | {:error, :not_permitted} | {:error, any(), any(), any()}
  def set_update_mode(device, mode, actor) do
    with {:ok, device} <- save_update_mode(device, mode, actor) do
      _ = update_mode_committed(device)
      {:ok, device}
    end
  end

  @doc """
  Save and audit a device's new update mode as `set_update_mode/3` does, but
  leave the deployment orchestrator alone.

  This is for a caller that sets the mode inside a transaction of its own. When
  told about a device, the orchestrator reads it from the database. Told before
  that transaction commits, it would find the old mode and pass the device
  over. Call `update_mode_committed/1` once the transaction has committed.
  """
  @spec save_update_mode(Device.t(), Device.update_mode(), AuditLogs.actor() | :device) ::
          {:ok, Device.t()} | {:error, :not_permitted} | {:error, any(), any(), any()}
  def save_update_mode(device, mode, actor)

  # Two rules bound what a device may do to itself: :off is the operator's alone,
  # so a device can neither freeze itself out of reach nor unfreeze itself; and
  # :device_managed needs the grant, without which any device could take itself
  # out of its deployment group's rollout unasked.
  def save_update_mode(%Device{}, :off, :device), do: {:error, :not_permitted}

  def save_update_mode(%Device{managed_updates_allowed: false}, :device_managed, :device), do: {:error, :not_permitted}

  def save_update_mode(%Device{} = device, mode, actor) when mode in [:off, :automatic, :device_managed] do
    description =
      case actor do
        :device -> "Device #{device.identifier} set its update mode to #{mode}"
        actor -> "#{AuditLogs.actor_name(actor)} set the update mode for device #{device.identifier} to #{mode}"
      end

    params =
      if mode == :automatic do
        %{update_mode: mode, update_attempts_reset_at: DateTime.utc_now(:second)}
      else
        %{update_mode: mode}
      end

    # The device itself is the audit actor when it sets its own mode, which is how
    # the log distinguishes a device opting in from a user or API key changing it for them.
    audit_actor = if actor == :device, do: device, else: actor

    Devices.update_device_with_audit(device, params, audit_actor, description, :update_mode_changed)
  end

  @doc """
  Have the deployment orchestrator consider a device whose new update mode has
  been committed.

  Only a device moved to `:automatic` in a deployment group needs this. It is
  how a device that opts back in is considered straight away rather than at its
  next reconnect.
  """
  @spec update_mode_committed(Device.t()) :: :ok
  def update_mode_committed(%Device{update_mode: :automatic, deployment_id: deployment_id} = device)
      when not is_nil(deployment_id) do
    DeploymentOrchestratorEvents.device_updated(device)
  end

  def update_mode_committed(%Device{}), do: :ok

  @doc """
  Return a device to automatic updates because its firmware cannot ask for them.

  A `:device_managed` device running firmware that predates device-managed
  updates is stranded: the orchestrator does not push to it, and it has no way to
  ask. Most often it arrived here by auto-reverting onto an older image after a
  failed update, which is exactly when being stuck is least affordable.

  The device is the audit actor, because its own firmware is what forced this —
  no operator asked for it, and the log should not imply one did.
  """
  @spec revert_unsupported_update_mode(Device.t()) ::
          {:ok, Device.t()} | {:error, any(), any(), any()}
  def revert_unsupported_update_mode(%Device{} = device) do
    description =
      "Device #{device.identifier} was returned to automatic updates: its firmware is too old to manage its own"

    params = %{update_mode: :automatic}

    case Devices.update_device_with_audit(device, params, device, description, :update_mode_changed) do
      {:ok, device} = result ->
        _ =
          if device.deployment_id do
            DeploymentOrchestratorEvents.device_updated(device)
          end

        result

      {:error, _, _, _} = result ->
        result
    end
  end

  @doc """
  Stop the deployment group overwriting firmware that was just pushed by hand.

  Only moves a device out of `:automatic`. A device that manages its own updates
  is already not pushed to, and freezing it would silently take away a mode it
  or an operator chose; an already-frozen device has nothing to change.
  """
  @spec pause_automatic_updates(Device.t(), AuditLogs.actor()) ::
          {:ok, Device.t()} | {:error, any(), any(), any()}
  def pause_automatic_updates(%Device{update_mode: :automatic} = device, actor) do
    description =
      "#{AuditLogs.actor_name(actor)} paused automatic updates for device #{device.identifier} to send firmware manually"

    Devices.update_device_with_audit(device, %{update_mode: :off}, actor, description, :updates_disabled)
  end

  def pause_automatic_updates(%Device{} = device, _actor), do: {:ok, device}

  @doc """
  Allow or forbid a device putting itself into `:device_managed`.

  Forbidding does not move a device that is already there — that is an operator's
  call to make explicitly with `set_update_mode/3`, so revoking the grant cannot
  quietly drag a fleet back into rollout.
  """
  @spec set_managed_updates_allowed(Device.t(), boolean(), AuditLogs.actor()) ::
          {:ok, Device.t()} | {:error, any(), any(), any()}
  def set_managed_updates_allowed(%Device{} = device, enabled, actor) when is_boolean(enabled) do
    description =
      "#{AuditLogs.actor_name(actor)} #{(enabled && "allowed") || "disallowed"} device-managed updates for device #{device.identifier}"

    Devices.update_device_with_audit(
      device,
      %{managed_updates_allowed: enabled},
      actor,
      description,
      :managed_updates_changed
    )
  end

  @spec enable_updates(Device.t() | [Device.t()], AuditLogs.actor()) ::
          {:ok, Device.t()} | {:error, any(), any(), any()}
  def enable_updates(%Device{} = device, actor) do
    description = "#{AuditLogs.actor_name(actor)} enabled updates for device #{device.identifier}"
    params = %{update_mode: :automatic, update_attempts_reset_at: DateTime.utc_now(:second)}

    case Devices.update_device_with_audit(device, params, actor, description, :updates_enabled) do
      {:ok, device} = result ->
        _ =
          if device.deployment_id do
            DeploymentOrchestratorEvents.device_updated(device)
          end

        result

      {:error, _, _, _} = result ->
        result
    end
  end

  @spec disable_updates(Device.t() | [Device.t()], AuditLogs.actor()) ::
          {:ok, Device.t()} | {:error, any(), any(), any()}
  def disable_updates(%Device{} = device, actor) do
    description = "#{AuditLogs.actor_name(actor)} disabled updates for device #{device.identifier}"
    params = %{update_mode: :off}
    Devices.update_device_with_audit(device, params, actor, description, :updates_disabled)
  end

  @doc """
  The product's devices whose firmware updates are failing, worst first.

  A device qualifies on two counts: its updates are blocked right now, and it
  has a run of failures behind it. The second is what makes this a list of
  devices in trouble rather than a list of blocked devices — a device that
  asked to be rescheduled is blocked too, and has failed at nothing.

  "Worst" is the consecutive failure count, how many attempts in a row have
  ended without the device taking its firmware since it last did, so the top of
  the list is the devices stuck in the loop rather than the ones that happened
  to fail once this afternoon. Ties break on the longest-running failure.

  Reads PostgreSQL alone, so it answers in a deployment with no analytics, and
  answers quickly: the count is a column kept as each outcome is recorded
  rather than summed out of the history. See
  `NervesHub.Devices.UpdateHistory`.
  """
  @spec failing_updates(Product.t(), non_neg_integer(), DateTime.t()) :: [Device.t()]
  def failing_updates(%Product{} = product, limit \\ 10, now \\ DateTime.utc_now()) do
    product
    |> failing_updates_query(now)
    |> order_by([d], desc: d.consecutive_failed_updates, asc_nulls_last: d.first_update_failure_at)
    |> limit(^limit)
    |> Repo.all()
  end

  @doc """
  How many of the product's devices are failing to take their firmware.
  """
  @spec failing_updates_count(Product.t(), DateTime.t()) :: non_neg_integer()
  def failing_updates_count(%Product{} = product, now \\ DateTime.utc_now()) do
    product
    |> failing_updates_query(now)
    |> Repo.aggregate(:count)
  end

  @doc """
  How many devices are failing to take their firmware in each of the given
  products, and when the last of them comes out of the penalty box.

  The same devices `failing_updates/3` lists, counted across products at once
  for a page that covers several, such as the organizations home page. A
  product with none is left out of the map.
  """
  @spec failing_updates_by_product([pos_integer()], DateTime.t()) :: %{
          pos_integer() => %{count: pos_integer(), blocked_until: DateTime.t()}
        }
  def failing_updates_by_product(product_ids, now \\ DateTime.utc_now())

  def failing_updates_by_product([], _now), do: %{}

  def failing_updates_by_product(product_ids, now) when is_list(product_ids) do
    product_ids
    |> failing_updates_query(now)
    |> group_by([d], d.product_id)
    |> select([d], {d.product_id, %{count: count(d.id), blocked_until: max(d.updates_blocked_until)}})
    |> Repo.all()
    |> Map.new()
  end

  defp failing_updates_query(%Product{id: product_id}, now), do: failing_updates_query([product_id], now)

  defp failing_updates_query(product_ids, now) when is_list(product_ids) do
    Device
    |> where([d], d.product_id in ^product_ids)
    |> where([d], not is_nil(d.updates_blocked_until) and d.updates_blocked_until > ^now)
    |> where([d], d.consecutive_failed_updates > 0)
    |> Repo.exclude_deleted()
  end

  def clear_penalty_box(%Device{} = device, actor) do
    description = "#{AuditLogs.actor_name(actor)} removed device #{device.identifier} from the penalty box"
    params = %{updates_blocked_until: nil, update_attempts_reset_at: DateTime.utc_now(:second)}
    Devices.update_device_with_audit(device, params, actor, description, :penalty_box_cleared)
  end
end
