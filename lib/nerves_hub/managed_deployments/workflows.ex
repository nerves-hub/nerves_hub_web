defmodule NervesHub.ManagedDeployments.Workflows do
  @moduledoc """
  Reading and advancing the workflow steps attached to a deployment release.

  Steps are generated when a release is created (see
  `NervesHub.ManagedDeployments.DeploymentRelease`) and are walked in `number`
  order by `NervesHub.ManagedDeployments.Orchestrator.WorkflowCoordinator`.

  ## Which devices a step covers

  A step's membership is decided once and then recorded, rather than recomputed
  on every pass. `match_limit: 20` means "twenty canaries", and re-running the
  match each time would pick a different twenty as devices connect and
  disconnect, so a step would never finish. `claim_devices/2` writes the devices
  it picked into `deployment_workflow_steps_devices` and only ever tops the step
  up towards its limit. A step given a share instead (`match_percent`) has it
  worked out into a `match_limit` once, as it starts.

  A device belongs to at most one step of a release. Claiming skips anything an
  earlier step already took, which is what stops the trailing `catch_all` from
  swallowing the canaries.

  Matching does not consider whether a device is connected — an offline canary is
  still a canary, and excluding it would let the workflow declare a stage good
  without ever having tried it. Connectivity is a scheduling question, answered
  later by `NervesHub.Devices.Updates.available_for_workflow_step/3`.

  ## Devices with a required release to take first

  The steps ahead of the catch_all stage the current release. A device that must
  take a required release before it (see
  `NervesHub.ManagedDeployments.join_target_release/1`) is left out of them: it
  is not claimed, not updated, and not waited for, including when it was claimed
  before the release was marked required. Updating it would spend a stage's place
  on a different release, and waiting for it would hold the stage open until it
  had taken both. The catch_all takes it once it is reached, and sees it through
  the required release and on to the current one.

  Every transition broadcasts `step/updated` on `deployment_release:<id>` so an
  open deployment group page can move the step along without polling, and
  each one an organization's integrations hear of is announced to them
  (`NervesHub.ManagedDeployments.WorkflowEvents`).
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias NervesHub.Accounts.User
  alias NervesHub.AuditLogs.DeploymentGroupTemplates
  alias NervesHub.Devices.Device
  alias NervesHub.FirmwareUpdates
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.ManagedDeployments.DeploymentWorkflowStep
  alias NervesHub.ManagedDeployments.Monitor
  alias NervesHub.ManagedDeployments.WorkflowEvents
  alias NervesHub.ProductNotifications
  alias NervesHub.Repo
  alias Phoenix.Channel.Server, as: PhoenixChannelServer

  require Logger

  @join_table "deployment_workflow_steps_devices"

  @doc """
  The steps a release made now would walk through, from a group's workflow
  definition, with the catch_all a release adds after them. Built, not saved,
  for showing a definition before any release has used it.
  """
  @spec definition_steps(map() | nil) :: [DeploymentWorkflowStep.t()]
  def definition_steps(nil), do: []

  def definition_steps(workflow_definition) do
    workflow_definition
    |> DeploymentRelease.workflow_step_changesets()
    |> Enum.map(&Changeset.apply_changes/1)
  end

  @doc """
  The steps of a release, in order.

  The orchestrator keeps a deployment group in its state for the life of the
  release, so the steps preloaded alongside it go stale as soon as one is
  started or completed. Read them back rather than trusting that copy.
  """
  @spec release_steps(integer()) :: [DeploymentWorkflowStep.t()]
  def release_steps(deployment_release_id) do
    DeploymentWorkflowStep
    |> where([s], s.deployment_release_id == ^deployment_release_id)
    |> order_by([s], asc: s.number)
    |> Repo.all()
  end

  @doc """
  The step currently holding the workflow open for someone to approve, if any.

  Only a started step counts. An approval step further down the list has not been
  reached yet, and asking about it early would be asking about a decision that may
  never need making.
  """
  @spec awaiting_approval(integer()) :: DeploymentWorkflowStep.t() | nil
  def awaiting_approval(nil), do: nil

  def awaiting_approval(deployment_release_id) do
    DeploymentWorkflowStep
    |> where([s], s.deployment_release_id == ^deployment_release_id)
    |> where([s], s.type == :approval_required and s.status == :in_progress and is_nil(s.approved_at))
    |> Repo.one()
  end

  @doc """
  Every step holding a workflow open for approval across the given products,
  longest waiting first, for a page that covers several products, such as the
  organizations home page.

  Each step comes with its release's firmware and deployment group. Only a
  group's current release counts, which is the one `awaiting_approval/1` is
  asked about from the group's own page.
  """
  @spec awaiting_approval_in_products([pos_integer()]) :: [DeploymentWorkflowStep.t()]
  def awaiting_approval_in_products([]), do: []

  def awaiting_approval_in_products(product_ids) when is_list(product_ids) do
    DeploymentWorkflowStep
    |> join(:inner, [s], r in assoc(s, :deployment_release))
    |> join(:inner, [s, r], g in DeploymentGroup, on: g.current_deployment_release_id == r.id)
    |> join(:left, [s, r], f in assoc(r, :firmware))
    |> where([s, r, g], g.product_id in ^product_ids)
    |> where([s], s.type == :approval_required and s.status == :in_progress and is_nil(s.approved_at))
    |> order_by([s], asc: s.started_at, asc: s.id)
    |> preload([s, r, g, f], deployment_release: {r, firmware: f, deployment_group: g})
    |> Repo.all()
  end

  @doc """
  The monitor step watching the devices a release's earlier steps updated,
  if one is.
  """
  @spec watching(integer() | nil) :: DeploymentWorkflowStep.t() | nil
  def watching(nil), do: nil

  def watching(deployment_release_id) do
    DeploymentWorkflowStep
    |> where([s], s.deployment_release_id == ^deployment_release_id)
    |> where([s], s.type == :monitor and s.status == :in_progress)
    |> Repo.one()
  end

  @doc """
  The step whose failure has stopped the workflow, if one has.
  """
  @spec failed_step(integer() | nil) :: DeploymentWorkflowStep.t() | nil
  def failed_step(nil), do: nil

  def failed_step(deployment_release_id) do
    DeploymentWorkflowStep
    |> where([s], s.deployment_release_id == ^deployment_release_id and s.status == :error)
    |> order_by([s], asc: s.number)
    |> limit(1)
    |> Repo.one()
  end

  @doc """
  Assign matching devices to a step, up to its match limit.

  Returns the number of devices newly claimed. Safe to call repeatedly: a step
  short of its limit tops up as more devices appear, and one already at its limit
  claims nothing.
  """
  @spec claim_devices(DeploymentGroup.t(), DeploymentWorkflowStep.t()) :: non_neg_integer()
  def claim_devices(_deployment_group, %DeploymentWorkflowStep{type: :approval_required}), do: 0

  # A monitor step watches the devices earlier steps claimed, and updates none.
  def claim_devices(_deployment_group, %DeploymentWorkflowStep{type: :monitor}), do: 0

  # A catch_all covers whatever the other steps left, which is a question that can
  # be asked of the other steps' claims. Recording it as well would mean a row per
  # device per release — at 400k devices that is 400k rows to write, keep and
  # migrate, to record something already known.
  def claim_devices(_deployment_group, %DeploymentWorkflowStep{type: :catch_all}), do: 0

  def claim_devices(deployment_group, step) do
    case remaining_match_limit(deployment_group, step) do
      0 ->
        0

      remaining ->
        now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

        entries =
          deployment_group
          |> claimable_devices_query(step)
          |> maybe_limit(remaining)
          |> select([device: d], d.id)
          |> Repo.all()
          |> Enum.map(&%{deployment_workflow_step_id: step.id, device_id: &1, inserted_at: now, updated_at: now})

        {claimed, _} = Repo.insert_all(@join_table, entries, on_conflict: :nothing)

        claimed
    end
  end

  @doc """
  How many devices a step is working on.

  A `catch_all` records no claims — its devices are whatever the other steps did
  not take — so this is zero for one. A device that has left the group, and a
  device with a required release to take first, are left out: the step neither
  updates nor waits for those, so they should not take up its match limit or
  count towards its failure tolerance.
  """
  @spec claimed_device_count(DeploymentGroup.t(), DeploymentWorkflowStep.t()) :: non_neg_integer()
  def claimed_device_count(_deployment_group, %DeploymentWorkflowStep{type: type}) when type in [:catch_all, :monitor],
    do: 0

  def claimed_device_count(deployment_group, step) do
    deployment_group
    |> step_devices_query(step)
    |> maybe_exclude_devices_needing_required_release(deployment_group, step)
    |> Repo.aggregate(:count)
  end

  @doc """
  How many of a step's devices are not yet running the release's firmware.

  Deleted devices are left out — one would otherwise hold a step open forever.
  """
  @spec outstanding_device_count(DeploymentGroup.t(), DeploymentWorkflowStep.t()) :: non_neg_integer()
  def outstanding_device_count(deployment_group, step) do
    firmware_uuid = deployment_group.current_release.firmware.uuid

    deployment_group
    |> step_devices_query(step)
    |> maybe_exclude_devices_needing_required_release(deployment_group, step)
    |> where(
      [device: d],
      is_nil(d.firmware_metadata) or fragment("? #>> '{\"uuid\"}'", d.firmware_metadata) != ^firmware_uuid
    )
    |> Repo.aggregate(:count)
  end

  @doc """
  How many of a step's devices have failed to take *this* step's update.

  A device counts as failed once it is in the penalty box, which is where
  `NervesHub.Devices.Updates` puts it after `device_failure_threshold` attempts.
  Its own retries have already been spent by that point.

  A step only claims devices that were out of the box at the time, so one that is
  in it now was put there while this step had it.
  """
  @spec failed_device_count(DeploymentGroup.t(), DeploymentWorkflowStep.t()) :: non_neg_integer()
  def failed_device_count(deployment_group, step) do
    now = DateTime.utc_now()

    deployment_group
    |> step_devices_query(step)
    |> maybe_exclude_devices_needing_required_release(deployment_group, step)
    |> where([device: d], not is_nil(d.updates_blocked_until) and d.updates_blocked_until > ^now)
    |> Repo.aggregate(:count)
  end

  @doc """
  Whether enough of a step's devices have failed to fail the step.

  A step with no tolerance never fails: that is the trailing `catch_all`, which
  has nothing after it to hold back, and an `approval_required` step, which has
  no devices of its own.
  """
  @spec step_failed?(DeploymentGroup.t(), DeploymentWorkflowStep.t()) :: boolean()
  def step_failed?(deployment_group, step) do
    case failure_limit(step, claimed_device_count(deployment_group, step)) do
      :never -> false
      limit -> failed_device_count(deployment_group, step) >= limit
    end
  end

  @doc """
  How many device failures this step tolerates before it is failed.

  A percentage is of the devices the step claimed, and never rounds down to
  nothing — "5% of 10 devices" means one, not zero.
  """
  @spec failure_limit(DeploymentWorkflowStep.t(), non_neg_integer()) :: pos_integer() | :never
  def failure_limit(%DeploymentWorkflowStep{failure_tolerance: nil}, _claimed), do: :never

  def failure_limit(%DeploymentWorkflowStep{failure_tolerance: %{devices: devices}}, _claimed) when is_integer(devices),
    do: max(devices, 1)

  def failure_limit(%DeploymentWorkflowStep{failure_tolerance: %{percent: percent}}, claimed)
      when is_integer(percent) do
    claimed
    |> Kernel.*(percent)
    |> Kernel./(100)
    |> Float.ceil()
    |> trunc()
    |> max(1)
  end

  def failure_limit(_step, _claimed), do: :never

  @doc """
  The devices a step covers that are still part of the deployment group.

  One that has been moved elsewhere, or deleted, is no longer this step's
  business and would otherwise hold it open indefinitely.

  A `catch_all` covers everything the release's other steps have not claimed,
  which is why it needs no claims of its own.
  """
  @spec step_devices_query(DeploymentGroup.t(), DeploymentWorkflowStep.t()) :: Ecto.Query.t()
  def step_devices_query(deployment_group, %DeploymentWorkflowStep{type: :catch_all} = step) do
    deployment_group
    |> deployment_group_devices_query()
    |> exclude(:order_by)
    |> where(
      [device: d],
      d.id not in subquery(actively_claimed_device_ids_query(step.deployment_release_id))
    )
  end

  def step_devices_query(deployment_group, step) do
    Device
    |> from(as: :device)
    |> join(:inner, [device: d], sd in ^@join_table,
      on: sd.device_id == d.id and sd.deployment_workflow_step_id == ^step.id,
      as: :step_device
    )
    |> Repo.exclude_deleted()
    |> where([device: d], d.deployment_id == ^deployment_group.id)
  end

  @doc """
  How many more devices a step may have updating at once.
  """
  @spec available_slots(DeploymentGroup.t(), DeploymentWorkflowStep.t()) :: non_neg_integer()
  def available_slots(deployment_group, step) do
    (step.concurrency - inflight_for_step(deployment_group, step))
    |> max(0)
    |> round()
  end

  # A catch_all has no claims to count against, and by the time it is running it
  # is the only step scheduling anything, so everything updating for the
  # deployment group is its doing.
  defp inflight_for_step(deployment_group, %DeploymentWorkflowStep{type: :catch_all}) do
    FirmwareUpdates.count_inflight_updates_for(deployment_group)
  end

  defp inflight_for_step(_deployment_group, step) do
    FirmwareUpdates.count_inflight_updates_for_workflow_step(step)
  end

  @doc """
  Whether a step has done its job and the workflow may move on.

  A `catch_all` never completes. It is the release's steady state: devices keep
  arriving and devices revert, so there is no point at which it is finished. An
  `approval_required` step completes once somebody approves it. Anything else
  completes when every device it claimed is running the release's firmware —
  including when it claimed none, which is how a workflow gets past a stage no
  device matches.
  """
  @spec step_complete?(DeploymentGroup.t(), DeploymentWorkflowStep.t()) :: boolean()
  def step_complete?(_deployment_group, %DeploymentWorkflowStep{type: :catch_all}), do: false

  def step_complete?(_deployment_group, %DeploymentWorkflowStep{type: :approval_required} = step) do
    not is_nil(step.approved_at)
  end

  def step_complete?(deployment_group, step) do
    outstanding_device_count(deployment_group, step) == 0 and
      not more_to_claim?(deployment_group, step)
  end

  # A step that has claimed nothing yet, because everything it matches is offline
  # or boxed for the moment, has not done its job — it has done nothing. Letting
  # it complete would hand its devices to the catch_all and turn a staged rollout
  # into an unstaged one over a momentary blip. It waits instead, and claims them
  # when they turn up.
  #
  # Once the match limit is reached there is nothing more for the step to take,
  # however many devices it still matches: that is what the limit means.
  defp more_to_claim?(deployment_group, step) do
    case remaining_match_limit(deployment_group, step) do
      0 ->
        false

      _ ->
        deployment_group
        |> unclaimed_matching_devices_query(step)
        |> Repo.exists?()
    end
  end

  @doc """
  Mark a waiting step as in progress.

  An approval step is announced as waiting for approval rather than as
  started, since waiting is all it does. Waiting halts the workflow, so its
  halt is raised as it starts.

  A step limited to a share of the devices it matches (`match_percent`) gets
  its `match_limit` here, worked out with `share/2` from the devices it
  matches that earlier steps haven't taken. So "10% of the rest" after a 1%
  ring is 10% of what the ring left.

  `{:error, :not_waiting}` when the step has moved since it was read, as when
  somebody skipped it.
  """
  @spec start_step(DeploymentGroup.t(), DeploymentWorkflowStep.t()) ::
          {:ok, DeploymentWorkflowStep.t()} | {:error, :not_waiting}
  def start_step(deployment_group, step) do
    start = fn ->
      with {:ok, step} <- lock_step(step, &(&1.status == :waiting), :not_waiting) do
        step = update_step!(step, [status: :in_progress, started_at: now()] ++ worked_out_share(deployment_group, step))

        notice =
          if step.type == :approval_required do
            :ok = WorkflowEvents.announce(step, "awaiting_approval")
            raise_halt(deployment_group, step, :awaiting_approval)
          else
            :ok = WorkflowEvents.announce(step, "started")
            nil
          end

        {:ok, {step, notice}}
      end
    end

    with {:ok, step} <- change_step(start) do
      if step.type == :approval_required, do: :ok = measure_halt(deployment_group, step, :awaiting_approval)

      {:ok, step}
    end
  end

  @doc """
  How many devices a step limited to `percent` of `count` covers: rounded
  up, and never none, so 5% of 30 devices is 2 and 1% of 40 is 1.
  """
  @spec share(non_neg_integer(), 1..100) :: pos_integer()
  def share(count, percent), do: max(div(count * percent + 99, 100), 1)

  defp worked_out_share(
         deployment_group,
         %DeploymentWorkflowStep{type: :update_devices, matching_conditions: %{match_percent: percent}} = step
       )
       when is_integer(percent) do
    matching = deployment_group |> unclaimed_matching_devices_query(step) |> Repo.aggregate(:count)

    [matching_conditions: %{match_limit: share(matching, percent)}]
  end

  defp worked_out_share(_deployment_group, _step), do: []

  @doc """
  Mark an in-progress step as finished.

  `{:error, :not_in_progress}` when the step has moved since it was read.
  """
  @spec complete_step(DeploymentWorkflowStep.t()) :: {:ok, DeploymentWorkflowStep.t()} | {:error, :not_in_progress}
  def complete_step(step) do
    change_step(fn ->
      with {:ok, step} <- lock_step(step, &(&1.status == :in_progress), :not_in_progress) do
        step = update_step!(step, status: :completed, finished_at: now())

        # An approval step completes because somebody approved it.
        :ok = WorkflowEvents.announce(step, "completed", user: step.approved_by_id)

        {:ok, {step, nil}}
      end
    end)
  end

  @doc """
  Whether a step is waiting for somebody to approve it.
  """
  @spec approvable?(DeploymentWorkflowStep.t()) :: boolean()
  def approvable?(%DeploymentWorkflowStep{type: :approval_required, status: :in_progress, approved_at: nil}), do: true
  def approvable?(%DeploymentWorkflowStep{}), do: false

  @doc """
  Record a user's approval of an `approval_required` step.

  Approving only unblocks the step; the coordinator completes it on its next
  pass, which keeps every status change in one place.

  The approval is audited as the user's, with `:via` in `opts` naming where
  they gave it when that was not the deployment group's page, such as Slack.
  Skipping and retrying take the same option.
  """
  @spec approve_step(DeploymentGroup.t(), DeploymentWorkflowStep.t(), User.t(), keyword()) ::
          {:ok, DeploymentWorkflowStep.t()} | {:error, :not_approvable}
  def approve_step(deployment_group, step, user, opts \\ []) do
    change_step(fn ->
      with {:ok, step} <- lock_step(step, &approvable?/1, :not_approvable) do
        step = update_step!(step, approved_at: now(), approved_by_id: user.id)

        notice = resolve_halt_notification(step, deployment_group)
        :ok = WorkflowEvents.resolved(step, "approved", user)
        :ok = DeploymentGroupTemplates.audit_workflow_step_action(user, deployment_group, step, :approved, opts[:via])

        {:ok, {step, notice}}
      end
    end)
  end

  @doc """
  Fail a step, stopping the workflow where it stands.

  Nothing further is scheduled until somebody retries or skips it. That is the
  point of a staged rollout: the stage that went wrong should not hand on to the
  next one.

  `failed_devices`, how many of the step's devices could not take the update,
  or for a monitor step how many of the devices it watches got worse, is
  passed on in the announcement, and in the halt raised with it.

  `{:error, :not_in_progress}` when the step has moved since it was read, as
  when somebody skipped it during the pass that found it failing.
  """
  @spec fail_step(DeploymentGroup.t(), DeploymentWorkflowStep.t(), non_neg_integer()) ::
          {:ok, DeploymentWorkflowStep.t()} | {:error, :not_in_progress}
  def fail_step(deployment_group, step, failed_devices) do
    fail = fn ->
      with {:ok, step} <- lock_step(step, &(&1.status == :in_progress), :not_in_progress) do
        step = update_step!(step, status: :error, finished_at: now())

        :ok = WorkflowEvents.announce(step, "failed", failed_devices: failed_devices)
        notice = raise_halt(deployment_group, step, halt_reason(step, failed_devices))

        {:ok, {step, notice}}
      end
    end

    with {:ok, step} <- change_step(fail) do
      :ok = measure_halt(deployment_group, step, :failed)
      {:ok, step}
    end
  end

  defp halt_reason(%DeploymentWorkflowStep{type: :monitor}, devices), do: {:got_worse, devices}
  defp halt_reason(_step, devices), do: {:failed, devices}

  @doc """
  Whether a step can be skipped.

  The trailing `catch_all` cannot: nothing follows it to pick its devices up, so
  skipping it would quietly end the release rather than move it along. A step
  that has already finished has nothing to skip.
  """
  @spec skippable?(DeploymentWorkflowStep.t()) :: boolean()
  def skippable?(%DeploymentWorkflowStep{type: :catch_all}), do: false
  def skippable?(%DeploymentWorkflowStep{status: status}), do: status in [:waiting, :in_progress, :error]

  @doc """
  Whether a step can be retried. Only a failed one has anything to retry.
  """
  @spec retryable?(DeploymentWorkflowStep.t()) :: boolean()
  def retryable?(%DeploymentWorkflowStep{status: status}), do: status == :error

  @doc """
  Skip a step.

  Its claim on its devices is released, so a later step — usually the trailing
  `catch_all` — picks them up rather than leaving them stranded on old firmware.
  This is the way out of a stage held open by a device that will not come back.
  """
  @spec skip_step(DeploymentGroup.t(), DeploymentWorkflowStep.t(), User.t(), keyword()) ::
          {:ok, DeploymentWorkflowStep.t()} | {:error, :not_skippable}
  def skip_step(deployment_group, step, user, opts \\ []) do
    change_step(fn ->
      with {:ok, step} <- lock_step(step, &skippable?/1, :not_skippable) do
        _ = release_claimed_devices(step)

        step = update_step!(step, status: :skipped, skipped_at: now(), skipped_by_id: user.id)

        notice = resolve_halt_notification(step, deployment_group)
        :ok = WorkflowEvents.announce(step, "skipped", user: user)
        :ok = WorkflowEvents.resolved(step, "skipped", user)
        :ok = DeploymentGroupTemplates.audit_workflow_step_action(user, deployment_group, step, :skipped, opts[:via])

        {:ok, {step, notice}}
      end
    end)
  end

  @doc """
  Retry a failed step.

  The devices that failed are let out of the penalty box and their attempts
  cleared, because leaving them there would mean the retry failed again
  immediately on the same evidence. The step goes back to running and is
  scheduled again on the orchestrator's next pass.

  A `monitor` step starts a new watch of the same devices, judged on their
  status now, so it's refused with `{:still_stopped, worse}` while as many
  of them are still worse as stop it (`Monitor.still_stopped/2`): it would
  only stop again on that next pass.
  """
  @spec retry_step(DeploymentGroup.t(), DeploymentWorkflowStep.t(), User.t(), keyword()) ::
          {:ok, DeploymentWorkflowStep.t()} | {:error, :not_retryable | {:still_stopped, pos_integer()}}
  def retry_step(deployment_group, step, user, opts \\ []) do
    change_step(fn ->
      with {:ok, step} <- lock_step(step, &retryable?/1, :not_retryable),
           :ok <- watchable_again(deployment_group, step) do
        {released, _} =
          deployment_group
          |> step_devices_query(step)
          |> exclude(:order_by)
          # `update_attempts` is emptied for nodes still on the previous
          # release, which count the penalty box from it.
          |> Repo.update_all(
            set: [updates_blocked_until: nil, update_attempts_reset_at: DateTime.utc_now(:second), update_attempts: []]
          )

        notice = resolve_halt_notification(step, deployment_group)

        Logger.info("Workflow step retried",
          deployment_id: deployment_group.id,
          step_number: step.number,
          user_id: user.id,
          devices_released: released
        )

        step = update_step!(step, status: :in_progress, finished_at: nil, started_at: now())

        :ok = WorkflowEvents.announce(step, "started", user: user)
        :ok = WorkflowEvents.resolved(step, "retried", user)
        :ok = DeploymentGroupTemplates.audit_workflow_step_action(user, deployment_group, step, :retried, opts[:via])

        {:ok, {step, notice}}
      end
    end)
  end

  defp watchable_again(deployment_group, %DeploymentWorkflowStep{type: :monitor} = step) do
    case Monitor.still_stopped(deployment_group, step) do
      nil -> :ok
      worse -> {:error, {:still_stopped, worse}}
    end
  end

  defp watchable_again(_deployment_group, _step), do: :ok

  @doc """
  Approves, skips or retries the step a deployment group's current release is
  held on, as `user`, and tells the group's orchestrator to look again. Approve
  acts on the step awaiting approval, skip and retry on the failed one.
  `:end_watch` skips the monitor step that's watching, which ends its watch
  early and lets the release carry on.

  The step is looked up afresh rather than taken from a page, so one somebody
  else has already dealt with is refused with `:moved_on` instead of acted on
  twice. Watching a monitor step again can also be refused with
  `{:still_stopped, worse}`; see `retry_step/4`.
  """
  @spec act_on_held_step(:approve | :skip | :retry | :end_watch, DeploymentGroup.t(), User.t()) ::
          {:ok, DeploymentWorkflowStep.t()} | {:error, :moved_on | {:still_stopped, pos_integer()}}
  def act_on_held_step(action, %DeploymentGroup{} = deployment_group, %User{} = user)
      when action in [:approve, :skip, :retry, :end_watch] do
    release_id = deployment_group.current_deployment_release_id

    step =
      case action do
        :approve -> awaiting_approval(release_id)
        :end_watch -> watching(release_id)
        _skip_or_retry -> failed_step(release_id)
      end

    with %DeploymentWorkflowStep{} <- step,
         {:ok, step} <- act_on_step(action, deployment_group, step, user) do
      :ok = ManagedDeployments.broadcast(deployment_group, "deployments/update")
      {:ok, step}
    else
      {:error, {:still_stopped, _worse}} = still_stopped -> still_stopped
      _ -> {:error, :moved_on}
    end
  end

  defp act_on_step(:approve, deployment_group, step, user), do: approve_step(deployment_group, step, user)
  defp act_on_step(:skip, deployment_group, step, user), do: skip_step(deployment_group, step, user)
  defp act_on_step(:end_watch, deployment_group, step, user), do: skip_step(deployment_group, step, user)
  defp act_on_step(:retry, deployment_group, step, user), do: retry_step(deployment_group, step, user)

  # A workflow that has stopped raises a notification, since nothing else would
  # say so. Starting again takes it back: the list is what needs attention now,
  # not everything that ever did.
  defp resolve_halt_notification(step, %DeploymentGroup{} = deployment_group) do
    {:ok, resolved} =
      ProductNotifications.resolve_workflow_halted_notification!(
        deployment_group.product_id,
        deployment_group.id,
        step.id,
        broadcast: false
      )

    if resolved == :resolved, do: {deployment_group.product_id, "resolved"}
  end

  # A halted workflow is quiet: devices go on connecting, the deployment group
  # still says it is active, and the only sign is a diagram nobody is looking at.
  # So the halt is recorded against the deployment group and raised to whoever
  # looks after the product, in the transaction that halts it. Raised after it,
  # a failure in between left the workflow halted with nothing said, and nothing
  # says it later: a pass that finds a failed step stops there, and one that
  # finds a step waiting for approval has nothing new to say.
  defp raise_halt(deployment_group, step, {:failed, failed_devices} = reason) do
    :ok = DeploymentGroupTemplates.audit_workflow_step_failed(deployment_group, step, failed_devices)
    _ = ProductNotifications.create_workflow_halted_notification!(deployment_group, step, reason, broadcast: false)

    {deployment_group.product_id, "created"}
  end

  defp raise_halt(deployment_group, step, {:got_worse, devices} = reason) do
    :ok = DeploymentGroupTemplates.audit_monitor_step_failed(deployment_group, step, devices)
    _ = ProductNotifications.create_workflow_halted_notification!(deployment_group, step, reason, broadcast: false)

    {deployment_group.product_id, "created"}
  end

  defp raise_halt(deployment_group, step, :awaiting_approval) do
    :ok = DeploymentGroupTemplates.audit_workflow_awaiting_approval(deployment_group, step)

    _ =
      ProductNotifications.create_workflow_halted_notification!(deployment_group, step, :awaiting_approval,
        broadcast: false
      )

    {deployment_group.product_id, "created"}
  end

  defp measure_halt(deployment_group, step, reason) do
    :telemetry.execute(
      [:nerves_hub, :deployments, :workflow, :halted],
      %{count: 1},
      %{deployment_id: deployment_group.id, step_number: step.number, step_type: step.type, reason: reason}
    )
  end

  defp release_claimed_devices(step) do
    @join_table
    |> from(as: :step_device)
    |> where([step_device: sd], sd.deployment_workflow_step_id == ^step.id)
    |> Repo.delete_all()
  end

  # Devices in the deployment group that match the step and have not already been
  # claimed by one of the release's steps.
  # A step's `match_limit` is how many devices it updates, so a slot should go to
  # a device the step can actually update. One that is disconnected, or sitting
  # in the penalty box, or already on the release's firmware, would take up a
  # place in the cohort and give nothing back — and, being unable to move, would
  # hold the step open until somebody skipped it.
  #
  # A device passed over here is not lost. It stays unclaimed, so a later pass
  # takes it if the step still has room, and the catch_all covers it once the
  # step has finished.
  defp claimable_devices_query(deployment_group, step) do
    deployment_group
    |> unclaimed_matching_devices_query(step)
    |> order_by_queue_management(deployment_group.queue_management)
    |> where([latest_connection: lc], lc.status == :connected)
    |> where(
      [device: d],
      is_nil(d.updates_blocked_until) or d.updates_blocked_until <= ^DateTime.utc_now()
    )
    |> where(
      [device: d],
      is_nil(d.firmware_metadata) or
        fragment("? #>> '{\"uuid\"}'", d.firmware_metadata) != ^release_firmware_uuid(deployment_group)
    )
  end

  defp release_firmware_uuid(deployment_group), do: deployment_group.current_release.firmware.uuid

  # Devices the step matches and nothing has claimed yet, whether or not they can
  # be updated this moment. This is what says there is still work in the step.
  # Only steps ahead of the catch_all claim, so a device with a required release
  # to take first is never one of them.
  defp unclaimed_matching_devices_query(deployment_group, step) do
    deployment_group
    |> matching_devices_query(step)
    |> where([device: d], d.id not in subquery(claimed_device_ids_query(step.deployment_release_id)))
    |> exclude_devices_needing_required_release(deployment_group)
  end

  # The catch_all is where a device with a required release to take first is
  # updated, so only the steps ahead of it leave those devices out.
  defp maybe_exclude_devices_needing_required_release(query, _deployment_group, %{type: :catch_all}), do: query

  defp maybe_exclude_devices_needing_required_release(query, deployment_group, _step) do
    exclude_devices_needing_required_release(query, deployment_group)
  end

  @doc """
  Leaves out of a device query, bound as `:device`, the devices that must
  take a required release before the group's current one. The steps ahead of
  the catch_all neither update nor wait for those, and a monitor step
  doesn't watch them.

  Checked up front so a group that has never marked a release required pays
  nothing for working out each device's next release.
  """
  @spec exclude_devices_needing_required_release(Ecto.Queryable.t(), DeploymentGroup.t()) :: Ecto.Query.t()
  def exclude_devices_needing_required_release(query, deployment_group) do
    if ManagedDeployments.earlier_required_release?(deployment_group) do
      query
      |> join(:inner, [device: d], dg in assoc(d, :deployment_group), as: :deployment_group)
      |> ManagedDeployments.join_target_release()
      |> where([deployment_group: dg, target_release: tr], tr.id == dg.current_deployment_release_id)
    else
      query
    end
  end

  defp matching_devices_query(deployment_group, %DeploymentWorkflowStep{matching_conditions: nil}) do
    deployment_group
    |> deployment_group_devices_query()
    |> join_latest_connection()
  end

  defp matching_devices_query(deployment_group, %DeploymentWorkflowStep{matching_conditions: conditions}) do
    deployment_group
    |> deployment_group_devices_query()
    |> join_latest_connection()
    |> maybe_match_tags(conditions.tags)
    |> maybe_match_network_interfaces(conditions.network_interfaces)
  end

  defp join_latest_connection(query) do
    join(query, :inner, [device: d], lc in assoc(d, :latest_connection), as: :latest_connection)
  end

  defp deployment_group_devices_query(deployment_group) do
    Device
    |> from(as: :device)
    |> where([device: d], d.deployment_id == ^deployment_group.id)
    |> Repo.exclude_deleted()
  end

  # Which devices a step takes is where the deployment group's queue management
  # decides something: a step covering thirty of a hundred canaries is choosing
  # which thirty, and FIFO or LIFO is the answer the group already gives. By the
  # time devices are being scheduled they have all been claimed and will all be
  # updated, so ordering there settles little.
  defp order_by_queue_management(query, :LIFO) do
    order_by(query, [device: d], desc_nulls_last: d.first_seen_at)
  end

  defp order_by_queue_management(query, _fifo) do
    order_by(query, [latest_connection: lc], asc: lc.established_at)
  end

  defp maybe_match_tags(query, tags) when tags in [nil, []], do: query

  # `@>` is "contains all of", so a device has to carry every tag the step asks
  # for, matching how a deployment group's `release_tags` are applied.
  defp maybe_match_tags(query, tags) do
    where(query, [device: d], fragment("? @> ?", d.tags, ^tags))
  end

  defp maybe_match_network_interfaces(query, interfaces) when interfaces in [nil, []], do: query

  defp maybe_match_network_interfaces(query, interfaces) do
    where(query, [latest_connection: lc], lc.network_interface in ^interfaces)
  end

  @doc """
  The devices a release's unfinished steps are holding.

  A step that has finished is not holding anything: its devices go back to being
  the catch_all's business, which is how a canary that reverts long after its
  stage passed gets updated again. Only a step still working, or stopped and
  waiting on a person, keeps its devices to itself.
  """
  @spec actively_claimed_device_ids_query(integer()) :: Ecto.Query.t()
  def actively_claimed_device_ids_query(deployment_release_id) do
    deployment_release_id
    |> claimed_device_ids_query()
    |> where([step: s], s.status in [:waiting, :in_progress, :error])
  end

  @doc """
  The devices already claimed by one of a release's steps, whatever its state.

  Claiming uses this rather than `actively_claimed_device_ids_query/1`: a device
  belongs to one step of a release, so a later stage should not spend its
  `match_limit` on devices an earlier stage already saw to.
  """
  @spec claimed_device_ids_query(integer()) :: Ecto.Query.t()
  def claimed_device_ids_query(deployment_release_id) do
    @join_table
    |> from(as: :step_device)
    |> join(:inner, [step_device: sd], s in DeploymentWorkflowStep,
      on: s.id == sd.deployment_workflow_step_id,
      as: :step
    )
    |> where([step: s], s.deployment_release_id == ^deployment_release_id)
    |> select([step_device: sd], sd.device_id)
  end

  defp remaining_match_limit(_deployment_group, %DeploymentWorkflowStep{matching_conditions: nil}), do: :unlimited

  defp remaining_match_limit(_deployment_group, %DeploymentWorkflowStep{matching_conditions: %{match_limit: nil}}),
    do: :unlimited

  defp remaining_match_limit(
         deployment_group,
         %DeploymentWorkflowStep{matching_conditions: %{match_limit: limit}} = step
       ) do
    max(limit - claimed_device_count(deployment_group, step), 0)
  end

  defp maybe_limit(query, :unlimited), do: query
  defp maybe_limit(query, count), do: limit(query, ^count)

  # A step's change commits with everything that goes with it: the devices it
  # releases, the notification it raises or resolves and what it announces.
  # `fun` returns the step and that notification's change, if any. The pages
  # are told once it has committed, so they never read back what it replaced.
  defp change_step(fun) do
    with {:ok, {step, notice}} <- Repo.transact(fun) do
      :ok = broadcast(step, "step/updated", %{id: step.id, number: step.number, status: step.status})
      :ok = broadcast_notice(notice)
      {:ok, step}
    end
  end

  defp broadcast_notice(nil), do: :ok
  defp broadcast_notice({product_id, event}), do: ProductNotifications.broadcast(product_id, event)

  # The step as it stands, locked until the change commits, if it can still make
  # the change. The orchestrator works from steps read at the start of its pass,
  # and a step can be clicked on the dashboard and in Slack at once, so the copy
  # a caller holds may be out of date. Writing it back would undo whatever moved
  # the step since: a skip turned back into a failure, or a step retried twice.
  defp lock_step(step, allowed?, reason) do
    DeploymentWorkflowStep
    |> where([s], s.id == ^step.id)
    |> lock("FOR UPDATE")
    |> Repo.one()
    |> case do
      %DeploymentWorkflowStep{} = current ->
        if allowed?.(current), do: {:ok, current}, else: {:error, reason}

      nil ->
        {:error, reason}
    end
  end

  defp update_step!(step, changes) do
    Repo.update!(Changeset.change(step, Map.new(changes)))
  end

  defp now(), do: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

  @spec broadcast(DeploymentWorkflowStep.t(), String.t(), map()) :: :ok | {:error, term()}
  defp broadcast(%DeploymentWorkflowStep{deployment_release_id: release_id}, event, payload) do
    PhoenixChannelServer.broadcast(
      NervesHub.PubSub,
      "deployment_release:#{release_id}",
      event,
      payload
    )
  end
end
