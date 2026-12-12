defmodule NervesHub.ManagedDeployments.Rollout do
  @moduledoc """
  How far a deployment group's current release has got: where each of the
  group's devices stands with it, how far each workflow step has come, and which
  devices it hasn't reached.

  The deployment groups list shows this for every group at once, so the counts
  are taken for a list of groups in a fixed number of queries rather than a few
  per group.

  ## Where a device stands

  Every device in a group is in exactly one of these, checked in this order:

    * `:updated` - it runs the release's firmware.
    * `:updates_off` - its updates are turned off, so it never gets the release.
    * `:updating` - it is taking the update now.
    * `:penalty_box` - it failed too many times in a row and is held back for a
      while. A workflow step counts these devices as failed.
    * `:failed` - its last attempt failed and it will be offered the update
      again.
    * `:waiting` - none of the above: its turn hasn't come, or the group is
      paused.
  """

  import Ecto.Query

  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.Firmwares.FirmwareDelta
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.ManagedDeployments.DeploymentWorkflowStep
  alias NervesHub.Repo

  @step_devices "deployment_workflow_steps_devices"

  @failed_delta_statuses [:failed, :timed_out]

  @states [:updated, :updates_off, :updating, :penalty_box, :failed, :waiting]

  @type state :: :updated | :updates_off | :updating | :penalty_box | :failed | :waiting

  @typedoc "What a group's rollout adds up to; see `status/4`."
  @type status :: :paused | :stopped | :awaiting_approval | :no_devices | :up_to_date | :rolling_out

  @type counts :: %{
          required(:total) => non_neg_integer(),
          required(state()) => non_neg_integer()
        }

  @type step_counts :: %{
          devices: non_neg_integer(),
          updated: non_neg_integer(),
          failed: non_neg_integer()
        }

  @type unreached :: %{
          device: Device.t(),
          state: :penalty_box | :delta_failed | :failed | :updates_off,
          step: DeploymentWorkflowStep.t() | nil,
          delta_source: String.t() | nil
        }

  @type failed_delta :: %{version: String.t(), devices: pos_integer()}

  @doc """
  Every state a device can be in, in the order they are checked.
  """
  @spec states() :: [state(), ...]
  def states(), do: @states

  @doc """
  An empty set of counts, for a group with no devices.
  """
  @spec empty_counts() :: counts()
  def empty_counts(), do: Map.new([{:total, 0} | Enum.map(@states, &{&1, 0})])

  @doc """
  How far the groups' current releases have come, in a fixed number of queries
  however many groups there are.

    * `counts` - how many of each group's devices are in each state, keyed by
      group id. A group with no devices gets `empty_counts/0`.
    * `step_counts` - how far each step of the releases has come, keyed by step
      id. A step's devices are the ones it claimed. The trailing catch-all claims
      none, so its devices are the group's devices no step of the release has
      claimed. An approval step has no devices of its own. `failed` counts
      devices in the penalty box, which is what a step counts against its
      failure tolerance.

  The groups' current releases are loaded with their firmware and steps if they
  weren't already, as `ManagedDeployments.get_deployment_groups_by_product/1`
  and `ManagedDeployments.get_by_product_and_id!/2` load them.
  """
  @spec progress([DeploymentGroup.t()], DateTime.t()) :: %{
          counts: %{pos_integer() => counts()},
          step_counts: %{pos_integer() => step_counts()}
        }
  def progress(deployment_groups, now \\ DateTime.utc_now())

  def progress([], _now), do: %{counts: %{}, step_counts: %{}}

  def progress(deployment_groups, now) do
    deployment_groups = Repo.preload(deployment_groups, current_release: [:firmware, :steps])
    tallies = tallies(deployment_groups, now)
    claimed = claimed_counts(deployment_groups, now)

    %{
      counts: Map.new(deployment_groups, &{&1.id, tally(tallies, &1).counts}),
      step_counts:
        for dg <- deployment_groups, step <- dg.current_release.steps, into: %{} do
          {step.id, step_counts(step, dg, tallies, claimed)}
        end
    }
  end

  defp tally(tallies, deployment_group), do: Map.get(tallies, deployment_group.id, empty_tally())

  defp empty_tally(), do: %{counts: empty_counts(), devices: empty_step_counts()}

  defp step_counts(%{type: :approval_required}, _deployment_group, _tallies, _claimed), do: empty_step_counts()

  defp step_counts(%{type: :update_devices} = step, _deployment_group, _tallies, claimed),
    do: claimed_count(claimed, step)

  # Each of a release's devices is claimed by one step at most, so what the
  # steps claimed can be taken away from the group's devices.
  defp step_counts(%{type: :catch_all}, deployment_group, tallies, claimed) do
    Enum.reduce(deployment_group.current_release.steps, tally(tallies, deployment_group).devices, fn step, left ->
      Map.merge(left, claimed_count(claimed, step), fn _key, all, taken -> all - taken end)
    end)
  end

  defp claimed_count(claimed, step), do: Map.get(claimed, step.id, empty_step_counts())

  defp empty_step_counts(), do: %{devices: 0, updated: 0, failed: 0}

  # Grouping on the firmware uuid itself, rather than on the state it decides,
  # lets Postgres hash the devices in parallel instead of sorting them all. The
  # devices_deployment_fw_uuid_stats statistics tell it how few groups that is;
  # the uuid must be read with ->> for them to apply.
  defp tallies(deployment_groups, now) do
    targets =
      for %{id: id, current_release: %{firmware: %Firmware{uuid: uuid}}} <- deployment_groups, into: %{}, do: {id, uuid}

    flags =
      Device
      |> from(as: :device)
      |> join(:left, [device: d], a in assoc(d, :inflight_update), on: a.deployment_id == d.deployment_id, as: :attempt)
      |> where([device: d], d.deployment_id in ^Map.keys(targets))
      |> Repo.exclude_deleted()
      |> select([device: d, attempt: a], %{
        deployment_id: d.deployment_id,
        uuid: fragment("? ->> 'uuid'", d.firmware_metadata),
        off: d.update_mode == :off,
        updating: not is_nil(a.id),
        blocked: coalesce(d.updates_blocked_until > ^now, false),
        failed: d.consecutive_failed_updates > 0
      })

    flags
    |> subquery()
    |> group_by([f], [f.deployment_id, f.uuid, f.off, f.updating, f.blocked, f.failed])
    |> select([f], {f.deployment_id, f.uuid, f.off, f.updating, f.blocked, f.failed, count()})
    |> Repo.all()
    |> Enum.reduce(%{}, fn {id, uuid, off, updating, blocked, failed, n}, acc ->
      updated? = is_binary(uuid) and uuid == targets[id]
      state = state(updated?, off, updating, blocked, failed)

      acc
      |> Map.put_new(id, empty_tally())
      |> update_in([id, :counts], &%{&1 | state => &1[state] + n, total: &1.total + n})
      |> update_in([id, :devices], fn devices ->
        %{
          devices: devices.devices + n,
          updated: devices.updated + if(updated?, do: n, else: 0),
          failed: devices.failed + if(blocked, do: n, else: 0)
        }
      end)
    end)
  end

  # The order the states are checked in; see the moduledoc.
  defp state(true, _off, _updating, _blocked, _failed), do: :updated
  defp state(_updated?, true, _updating, _blocked, _failed), do: :updates_off
  defp state(_updated?, _off, true, _blocked, _failed), do: :updating
  defp state(_updated?, _off, _updating, true, _failed), do: :penalty_box
  defp state(_updated?, _off, _updating, _blocked, true), do: :failed
  defp state(_updated?, _off, _updating, _blocked, _failed), do: :waiting

  defp claimed_counts(deployment_groups, now) do
    ids = Enum.map(deployment_groups, & &1.id)

    devices_with_current_firmware()
    |> join(:inner, [device: d], sd in @step_devices, on: sd.device_id == d.id, as: :step_device)
    |> join(:inner, [step_device: sd, release: r], s in DeploymentWorkflowStep,
      on: s.id == sd.deployment_workflow_step_id and s.deployment_release_id == r.id,
      as: :step
    )
    |> where([deployment_group: dg], dg.id in ^ids)
    |> where([device: d], is_nil(d.deleted_at))
    |> group_by([step: s], s.id)
    |> select([step: s, device: d, firmware: f], %{
      id: s.id,
      devices: count(d.id),
      updated: filter(count(d.id), fragment("? ->> 'uuid' = ?", d.firmware_metadata, f.uuid)),
      failed: filter(count(d.id), d.updates_blocked_until > ^now)
    })
    |> Repo.all()
    |> Map.new(&{&1.id, Map.delete(&1, :id)})
  end

  # Devices in a deployment group, with the group, its current release and that
  # release's firmware joined as `:deployment_group`, `:release` and `:firmware`.
  defp devices_with_current_firmware() do
    Device
    |> from(as: :device)
    |> join(:inner, [device: d], dg in DeploymentGroup, on: dg.id == d.deployment_id, as: :deployment_group)
    |> join(:inner, [deployment_group: dg], r in DeploymentRelease,
      on: r.id == dg.current_deployment_release_id,
      as: :release
    )
    |> join(:inner, [release: r], f in Firmware, on: f.id == r.firmware_id, as: :firmware)
  end

  @doc """
  The group's devices the release hasn't reached and won't without help: those
  in the penalty box, those waiting on a delta that failed, those whose last
  attempt failed, and those with updates turned off, in that order. Each comes
  with the release step it belongs to, which for a device no step claimed is
  the catch-all, if there is one, and, for one waiting on a failed delta, the
  version of the firmware the delta was built from.

  Returns at most `limit` of them, along with how many there are in all.
  """
  @spec unreached(DeploymentGroup.t(), pos_integer(), DateTime.t()) :: {[unreached()], non_neg_integer()}
  def unreached(deployment_group, limit, now \\ DateTime.utc_now()) do
    %{current_release: %{steps: steps}} = deployment_group

    query = unreached_query(deployment_group, now)

    total = Repo.aggregate(query, :count)

    rows =
      query
      |> join(:left, [device: d], c in subquery(release_claims(deployment_group)),
        on: c.device_id == d.id,
        as: :claim
      )
      |> order_by([device: d, failed_delta: fd],
        asc:
          fragment(
            "CASE WHEN ? = 'off' THEN 3 WHEN ? > ? THEN 0 WHEN ? IS NOT NULL THEN 1 ELSE 2 END",
            d.update_mode,
            d.updates_blocked_until,
            ^now,
            fd.id
          ),
        desc: d.consecutive_failed_updates,
        asc: d.identifier
      )
      |> limit(^limit)
      |> select([device: d, claim: c, failed_delta: fd, delta_source: f], {d, c.step_id, fd.id, f.version})
      |> Repo.all()

    steps_by_id = Map.new(steps, &{&1.id, &1})
    catch_all = Enum.find(steps, &(&1.type == :catch_all))

    unreached =
      Enum.map(rows, fn {device, step_id, failed_delta_id, source_version} ->
        step = if step_id, do: Map.get(steps_by_id, step_id), else: catch_all
        state = unreached_state(device, failed_delta_id, now)
        delta_source = if state == :delta_failed, do: source_version

        %{device: device, state: state, step: step, delta_source: delta_source}
      end)

    {unreached, total}
  end

  @doc """
  The versions whose deltas failed, each with how many devices are waiting on
  them: the devices `unreached/3` gives as `:delta_failed`, counted by the
  version the delta was built from. Oldest version first.

  They wait until the delta is built again, or until delta updates are turned
  off and they are sent the whole firmware.
  """
  @spec failed_deltas(DeploymentGroup.t(), DateTime.t()) :: [failed_delta()]
  def failed_deltas(deployment_group, now \\ DateTime.utc_now()) do
    deployment_group
    |> unreached_query(now)
    |> where([failed_delta: fd], not is_nil(fd.id))
    |> where([device: d], is_nil(d.updates_blocked_until) or d.updates_blocked_until <= ^now)
    |> group_by([delta_source: f], f.version)
    |> select([delta_source: f], %{version: f.version, devices: count()})
    |> Repo.all()
    |> Enum.sort_by(& &1.version, {:asc, Version})
  end

  # The group's devices not on the release's firmware that won't get it
  # without help, leaving out any taking an update now. The delta each is
  # waiting on, if it failed, is joined as `:failed_delta`, and the firmware it
  # runs as `:delta_source`.
  defp unreached_query(deployment_group, now) do
    %{current_release: %{firmware: firmware}} = deployment_group

    Device
    |> from(as: :device)
    |> join(:inner, [device: d], dg in DeploymentGroup, on: dg.id == d.deployment_id, as: :deployment_group)
    |> where([device: d], d.deployment_id == ^deployment_group.id)
    |> where(
      [device: d],
      is_nil(d.firmware_metadata) or fragment("? ->> 'uuid'", d.firmware_metadata) != ^firmware.uuid
    )
    |> join_failed_delta(deployment_group)
    |> where(
      [device: d, failed_delta: fd],
      d.update_mode == :off or d.updates_blocked_until > ^now or d.consecutive_failed_updates > 0 or
        not is_nil(fd.id)
    )
    |> where([device: d], d.id not in subquery(updating_device_ids(deployment_group)))
    |> Repo.exclude_deleted()
  end

  # The delta a device is held back for because it failed, matching
  # `Updates.available_for_update/2`. A group sending deltas only sends a
  # device the release once the delta from the firmware it runs to the
  # firmware it is headed for (a required release's, if it has one to take
  # first) is built, so a failed one holds it until it is built again or delta
  # updates are turned off. Only devices the group pushes updates to wait: a
  # device that manages its own updates is sent the whole firmware when it
  # asks. Firmware that can't be delta updated is sent whole too
  # (`Firmwares.get_delta_or_firmware/3`), so a failed delta to it holds no one.
  # Keep this in step with `Updates`' own check.
  defp join_failed_delta(query, deployment_group) do
    query
    |> join(:left, [device: d], f in Firmware,
      on:
        f.product_id == d.product_id and f.uuid == fragment("? ->> 'uuid'", d.firmware_metadata) and
          is_nil(f.deleted_at),
      as: :delta_source
    )
    |> ManagedDeployments.join_target_release(deployment_group)
    |> join(:left, [target_release: tr], tf in Firmware, on: tf.id == tr.firmware_id, as: :delta_target)
    |> join(
      :left,
      [device: d, deployment_group: dg, delta_source: f, target_release: tr, delta_target: tf],
      fd in FirmwareDelta,
      on:
        fd.source_id == f.id and fd.target_id == tr.firmware_id and fd.status in ^@failed_delta_statuses and
          dg.delta_updatable and tf.delta_updatable and d.update_mode == :automatic,
      as: :failed_delta
    )
  end

  defp unreached_state(device, failed_delta_id, now) do
    cond do
      device.update_mode == :off -> :updates_off
      penalty_box?(device, now) -> :penalty_box
      failed_delta_id -> :delta_failed
      true -> :failed
    end
  end

  defp penalty_box?(%Device{updates_blocked_until: %DateTime{} = until}, now), do: DateTime.after?(until, now)
  defp penalty_box?(_device, _now), do: false

  defp updating_device_ids(deployment_group) do
    DeviceUpdateAttempt
    |> DeviceUpdateAttempt.active()
    |> where([i], i.deployment_id == ^deployment_group.id)
    |> select([i], i.device_id)
  end

  # A device belongs to one step of a release, so this has a row per device at
  # most.
  defp release_claims(deployment_group) do
    @step_devices
    |> from(as: :step_device)
    |> join(:inner, [step_device: sd], s in DeploymentWorkflowStep,
      on: s.id == sd.deployment_workflow_step_id,
      as: :step
    )
    |> where([step: s], s.deployment_release_id == ^deployment_group.current_deployment_release_id)
    |> select([step_device: sd, step: s], %{device_id: sd.device_id, step_id: s.id})
  end

  @doc """
  What a group's rollout needs from someone, if anything, given its counts and
  the step it is stopped or waiting on.

    * `:paused` - the group is paused, so nothing moves until it is resumed.
    * `:stopped` - a step failed and is waiting to be retried or skipped.
    * `:awaiting_approval` - a step is waiting to be approved.
    * `:no_devices` - the group has no devices.
    * `:up_to_date` - every device that can take the release has it.
    * `:rolling_out` - anything else: the release is on its way.
  """
  @spec status(DeploymentGroup.t(), counts(), DeploymentWorkflowStep.t() | nil, DeploymentWorkflowStep.t() | nil) ::
          status()
  def status(deployment_group, counts, failed_step, awaiting_approval) do
    cond do
      not deployment_group.is_active -> :paused
      failed_step -> :stopped
      awaiting_approval -> :awaiting_approval
      counts.total == 0 -> :no_devices
      counts.updated + counts.updates_off == counts.total -> :up_to_date
      true -> :rolling_out
    end
  end
end
