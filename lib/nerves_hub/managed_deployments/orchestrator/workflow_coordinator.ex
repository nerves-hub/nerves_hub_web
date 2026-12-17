defmodule NervesHub.ManagedDeployments.Orchestrator.WorkflowCoordinator do
  @moduledoc """
  Scheduling for a deployment group whose current release carries workflow steps.

  Where `DefaultCoordinator` treats the group as one pool, a workflow walks the
  release's steps in order. One step is active at a time: it claims the devices
  it covers, updates them at its own concurrency, and hands off once they are all
  on the release's firmware.

  A step completing is not the deployment group completing. A deployment group is
  never done — devices keep arriving, and devices that revert fall back out of
  date — so the trailing `:catch_all` step is the steady state: it starts, and
  then stays `:in_progress` for the life of the release, absorbing whatever turns
  up. Only the steps ahead of it complete, and completing is what lets the next
  stage begin.

  A step waits for every device it claimed, including ones that are offline. That
  is the point of a canary stage — declaring it good because its devices could
  not be reached would defeat it — but it does mean a canary that never comes
  back holds the workflow where it is until somebody skips the step.

  A step that cannot update enough of its devices fails outright rather than
  waiting, and the workflow stops there until somebody retries or skips it. How
  many failures it takes is the step's own `failure_tolerance`.

  A `:monitor` step updates nothing. It watches the devices earlier steps
  updated for its `duration_minutes` and completes when that's over, or fails
  as soon as `failure_tolerance` of them get worse (`ManagedDeployments.Monitor`).
  Nothing tells the orchestrator when a device's health changes, so its
  periodic trigger is what brings each look.
  """

  use NervesHub.ManagedDeployments.Orchestrator.Coordinator

  alias NervesHub.Devices.Updates
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.DeploymentWorkflowStep
  alias NervesHub.ManagedDeployments.Monitor
  alias NervesHub.ManagedDeployments.Orchestrator.Coordinator
  alias NervesHub.ManagedDeployments.Workflows

  require Logger

  @impl Coordinator
  def schedule_updates(deployment_group) do
    # The orchestrator holds a deployment group for the life of the release, so
    # the steps preloaded on it are a snapshot from before any of this ran.
    steps = Workflows.release_steps(deployment_group.current_deployment_release_id)

    # A failed step holds the workflow where it is. `active_step/1` looks for one
    # running or waiting, and a failed step is neither, so without this the
    # workflow would step straight over the stage that just went wrong.
    if Enum.any?(steps, &(&1.status == :error)) do
      false
    else
      case active_step(deployment_group, steps) do
        nil ->
          false

        step ->
          # One answer for the whole pass; a step asks for it several times over
          deployment_group
          |> ManagedDeployments.load_earlier_required_release()
          |> run_step(step, steps)
      end
    end
  end

  # Nothing to schedule while a workflow waits on a person. The step is completed
  # on the pass after somebody approves it, and the orchestrator's periodic
  # trigger is what brings us back to notice.
  defp run_step(deployment_group, %DeploymentWorkflowStep{type: :approval_required} = step, _steps) do
    complete_if_done(deployment_group, step, false)
  end

  # A step with nothing to watch, because the steps before it updated nothing,
  # completes at once, as an update step with no devices does.
  defp run_step(deployment_group, %DeploymentWorkflowStep{type: :monitor} = step, steps) do
    summary = Monitor.summary(deployment_group, step, steps)
    limit = Workflows.failure_limit(step, summary.watched)

    cond do
      limit != :never and summary.watched > 0 and summary.worse >= limit ->
        # Not failed when somebody moved the step during this pass, such as by
        # ending its watch early.
        _ =
          with {:ok, step} <- Workflows.fail_step(deployment_group, step, summary.worse) do
            Logger.warning("Workflow monitor step stopped the rollout",
              deployment_id: deployment_group.id,
              step_number: step.number,
              watched: summary.watched,
              got_worse: summary.worse,
              tolerance: limit
            )
          end

        false

      summary.watched == 0 or Monitor.over?(step) ->
        complete_monitor(deployment_group, step, summary)

      true ->
        false
    end
  end

  defp run_step(deployment_group, step, _steps) do
    claimed = Workflows.claim_devices(deployment_group, step)

    if claimed > 0 do
      Logger.info("Workflow step claimed devices",
        deployment_id: deployment_group.id,
        step_number: step.number,
        claimed: claimed
      )
    end

    if Workflows.step_failed?(deployment_group, step) do
      failed_count = Workflows.failed_device_count(deployment_group, step)

      # Not failed when somebody moved the step during this pass, such as by
      # skipping it. The next pass reads it as it now stands.
      _ =
        with {:ok, step} <- Workflows.fail_step(deployment_group, step, failed_count) do
          Logger.warning("Workflow step failed",
            deployment_id: deployment_group.id,
            step_number: step.number,
            failed_devices: failed_count,
            tolerance: Workflows.failure_limit(step, Workflows.claimed_device_count(deployment_group, step))
          )
        end

      false
    else
      complete_if_done(deployment_group, step, schedule_step_devices(deployment_group, step))
    end
  end

  defp schedule_step_devices(deployment_group, step) do
    slots = Workflows.available_slots(deployment_group, step)

    if slots > 0 do
      available = Updates.available_for_workflow_step(deployment_group, step, slots)
      updated_count = schedule_devices!(available, deployment_group)

      # Some devices were passed over for failures rather than for lack of slots,
      # so there may still be room for others.
      length(available) != updated_count
    else
      false
    end
  end

  # Run again either way, as `complete_if_done/3` does.
  defp complete_monitor(deployment_group, step, summary) do
    _ =
      with {:ok, step} <- Workflows.complete_step(step) do
        Logger.info("Workflow step completed",
          deployment_id: deployment_group.id,
          step_number: step.number,
          step_type: step.type,
          watched: summary.watched,
          got_worse: summary.worse
        )
      end

    true
  end

  # `run_again?` carries whether scheduling alone warrants another pass. A step
  # completing always does, so the next one starts without waiting for the
  # periodic trigger.
  defp complete_if_done(deployment_group, step, run_again?) do
    if Workflows.step_complete?(deployment_group, step) do
      # Run again either way: to start the next step, or to read this one as it
      # now stands if somebody moved it during this pass.
      _ =
        with {:ok, step} <- Workflows.complete_step(step) do
          Logger.info("Workflow step completed",
            deployment_id: deployment_group.id,
            step_number: step.number,
            step_type: step.type
          )
        end

      true
    else
      run_again?
    end
  end

  # The step in progress, or the next one waiting to start. Steps arrive ordered
  # by number.
  defp active_step(deployment_group, steps) do
    with nil <- Enum.find(steps, &(&1.status == :in_progress)) do
      steps
      |> Enum.find(&(&1.status == :waiting))
      |> case do
        nil -> nil
        step -> start_step(deployment_group, step)
      end
    end
  end

  # Skipped since this pass read it, a step is left for the next pass.
  defp start_step(deployment_group, step) do
    case Workflows.start_step(deployment_group, step) do
      {:ok, %DeploymentWorkflowStep{type: :approval_required} = step} ->
        Logger.info("Workflow waiting for approval",
          deployment_id: deployment_group.id,
          step_number: step.number
        )

        step

      {:ok, step} ->
        step

      {:error, :not_waiting} ->
        nil
    end
  end
end
