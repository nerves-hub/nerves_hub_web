defmodule NervesHub.ManagedDeployments.MonitorTest do
  @moduledoc """
  A workflow's monitor step: which devices it watches, how it judges each,
  and how the coordinator walks it.
  """

  use NervesHub.DataCase, async: false

  import Ecto.Query

  alias NervesHub.DeviceEvents
  alias NervesHub.Devices
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Firmwares
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.DeploymentWorkflowStep
  alias NervesHub.ManagedDeployments.Monitor
  alias NervesHub.ManagedDeployments.Orchestrator.WorkflowCoordinator
  alias NervesHub.ManagedDeployments.Workflows
  alias NervesHub.Products.Notification
  alias NervesHub.Repo

  setup do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user)
    firmware = Fixtures.firmware_fixture(org_key, product)
    deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user, is_active: true})

    %{user: user, org: org, product: product, org_key: org_key, firmware: firmware, deployment_group: deployment_group}
  end

  defp definition(monitor \\ %{}, steps \\ nil) do
    steps =
      steps ||
        [
          %{"name" => "Canary", "matching_conditions" => %{"tags" => ["canary"]}},
          Map.merge(%{"name" => "Watch canaries", "type" => "monitor", "duration_minutes" => 60}, monitor)
        ]

    %{"version" => 1, "steps" => steps}
  end

  defp release_with(context, definition) do
    %{deployment_group: deployment_group, user: user, org_key: org_key, product: product} = context

    {:ok, deployment_group} =
      ManagedDeployments.update_deployment_group(deployment_group, %{workflow_definition: definition}, user)

    next_firmware = Fixtures.firmware_fixture(org_key, product, %{version: "0.0.2"})

    {:ok, {release, _}} =
      ManagedDeployments.create_deployment_release(deployment_group, next_firmware, nil, user, %{}, broadcast: false)

    {:ok, deployment_group} = ManagedDeployments.get_deployment_group(deployment_group.id)

    %{release: release, deployment_group: deployment_group, next_firmware: next_firmware}
  end

  defp add_device(context, tags \\ ["canary"]) do
    %{org: org, product: product, firmware: firmware, deployment_group: deployment_group} = context

    device = Fixtures.device_fixture(org, product, firmware, %{tags: tags, deployment_id: deployment_group.id})

    {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
    :ok = Connections.device_connected(connection.id)

    device
  end

  # The device took the release, three hours ago, from `before`.
  defp updated(device, %{deployment_group: deployment_group, next_firmware: firmware}, before) do
    {:ok, metadata} = Firmwares.metadata_from_firmware(firmware)
    {:ok, device} = Devices.update_firmware_metadata(device, metadata, :validated, false)

    Fixtures.update_attempt(device, :succeeded,
      firmware: firmware,
      deployment_group: deployment_group,
      health_status_before: before,
      ended_at: DateTime.add(DateTime.utc_now(), -3, :hour)
    )

    device
  end

  defp health(device, status) do
    {:ok, _} = Fixtures.device_health_fixture(%{device_id: device.id, status: status})
    device
  end

  defp disconnected(device, ago_minutes) do
    at = DateTime.add(DateTime.utc_now(), -ago_minutes, :minute)

    DeviceConnection
    |> where([c], c.device_id == ^device.id)
    |> Repo.update_all(set: [status: :disconnected, disconnected_at: at])
  end

  defp step(release, number), do: release.id |> Workflows.release_steps() |> Enum.find(&(&1.number == number))

  defp steps(release), do: Workflows.release_steps(release.id)

  # Starts the monitor step, as the coordinator would once the canaries had
  # all updated.
  defp start_monitor(%{release: release, deployment_group: deployment_group}) do
    {:ok, canary} = Workflows.start_step(deployment_group, step(release, 1))
    {:ok, _} = Workflows.complete_step(canary)
    {:ok, monitor} = Workflows.start_step(deployment_group, step(release, 2))
    monitor
  end

  # A step claims a device before it updates, and only one that's connected.
  defp claim(%{release: release, deployment_group: deployment_group}, number),
    do: Workflows.claim_devices(deployment_group, step(release, number))

  describe "a monitor step in a definition" do
    test "takes its settings, with the defaults for any left out", context do
      %{release: release} = release_with(context, definition())

      assert %DeploymentWorkflowStep{type: :monitor, name: "Watch canaries"} = monitor = step(release, 2)

      assert monitor.monitor == %DeploymentWorkflowStep.Monitor{
               duration_minutes: 60,
               watch: :all_updated,
               level: :unhealthy,
               compare_to_before: true
             }

      assert monitor.failure_tolerance.devices == 1
    end

    test "is refused without an update step before it", context do
      steps = [%{"name" => "Watch", "type" => "monitor", "duration_minutes" => 60}]

      assert {:error, changeset} =
               ManagedDeployments.update_deployment_group(
                 context.deployment_group,
                 %{workflow_definition: definition(%{}, steps)},
                 context.user
               )

      assert {"steps/0/type: A monitor step watches the devices earlier steps updated" <> _, _} =
               changeset.errors[:workflow_definition]
    end

    test "is refused without how long it watches", context do
      steps = [%{"name" => "Canary"}, %{"name" => "Watch", "type" => "monitor"}]

      assert {:error, changeset} =
               ManagedDeployments.update_deployment_group(
                 context.deployment_group,
                 %{workflow_definition: definition(%{}, steps)},
                 context.user
               )

      assert {"steps/1/duration_minutes: A monitor step needs duration_minutes" <> _, _} =
               changeset.errors[:workflow_definition]
    end
  end

  test "an update keeps the device's health status from when it was sent", context do
    device = add_device(context)
    health(device, :unhealthy)
    %{deployment_group: deployment_group} = release_with(context, definition())

    {:ok, attempt} = DeviceEvents.schedule_update(device.id, deployment_group, priority_queue: false)

    assert attempt.health_status_before == :unhealthy
  end

  describe "summary/4" do
    setup context do
      context = Map.merge(context, release_with(context, definition()))
      [worse, still_unhealthy, better, reverted, quiet, restarting] = for _ <- 1..6, do: add_device(context)
      # Not a canary, so not watched.
      other = add_device(context, [])
      assert claim(context, 1) == 6

      worse |> updated(context, :healthy) |> health(:unhealthy)
      still_unhealthy |> updated(context, :unhealthy) |> health(:unhealthy)
      better |> updated(context, :unhealthy) |> health(:healthy)

      # Took the release, then went back to the firmware it had.
      Fixtures.update_attempt(reverted, :succeeded,
        firmware: context.next_firmware,
        deployment_group: context.deployment_group
      )

      quiet |> updated(context, :healthy) |> disconnected(90)
      restarting |> updated(context, :healthy) |> disconnected(10)
      other |> updated(context, :healthy) |> health(:unhealthy)

      monitor = start_monitor(context)

      Map.merge(context, %{monitor: monitor, worse: worse, still_unhealthy: still_unhealthy, better: better})
    end

    test "counts each watched device once, by how it compares with before its update", context do
      assert Monitor.summary(context.deployment_group, context.monitor, steps(context.release)) == %{
               watched: 6,
               worse: 3,
               better: 1,
               not_counted: 1,
               same: 1,
               reasons: %{unhealthy: 1, reverted: 1, quiet: 1}
             }
    end

    test "counts a device that was already that way when it isn't comparing", context do
      monitor = %{context.monitor | monitor: %{context.monitor.monitor | compare_to_before: false}}

      assert %{worse: 4, not_counted: 0} = Monitor.summary(context.deployment_group, monitor, steps(context.release))
    end

    test "counts Warning too when that's its level", context do
      health(context.better, :warning)
      monitor = %{context.monitor | monitor: %{context.monitor.monitor | level: :warning}}

      # Unhealthy before and Warning now is better, not worse.
      assert %{worse: 3, better: 1} = Monitor.summary(context.deployment_group, monitor, steps(context.release))

      health(context.better, :unhealthy)
      health(context.worse, :warning)

      assert %{worse: 3, reasons: %{warning: 1}} =
               Monitor.summary(context.deployment_group, monitor, steps(context.release))
    end

    test "lists the devices that got worse first", context do
      rows = Monitor.devices(context.deployment_group, context.monitor, steps(context.release), verdicts: [:worse])

      assert length(rows) == 3
      assert Enum.all?(rows, &(&1.verdict == :worse))

      row = Enum.find(rows, &(&1.device_id == context.worse.id))
      assert %{before: :healthy, status: :unhealthy, reason: :unhealthy} = row
      assert %DateTime{} = row.updated_at
    end
  end

  describe "watch: :previous_step" do
    test "watches only the last update step's devices", context do
      steps = [
        %{"name" => "Canary", "matching_conditions" => %{"tags" => ["canary"]}},
        %{"name" => "Sites", "matching_conditions" => %{"tags" => ["site"]}},
        %{"name" => "Watch sites", "type" => "monitor", "duration_minutes" => 60, "watch" => "previous_step"}
      ]

      context = Map.merge(context, release_with(context, definition(%{}, steps)))
      canary = add_device(context)
      site = add_device(context, ["site"])
      assert claim(context, 1) == 1
      assert claim(context, 2) == 1

      canary |> updated(context, :healthy) |> health(:unhealthy)
      updated(site, context, :healthy)

      assert [%{name: "Sites"}] = Monitor.watched_steps(step(context.release, 3), steps(context.release))

      assert %{watched: 1, worse: 0} =
               Monitor.summary(context.deployment_group, step(context.release, 3), steps(context.release))
    end
  end

  describe "the coordinator" do
    setup context do
      context = Map.merge(context, release_with(context, definition(%{"failure_tolerance" => %{"devices" => 2}})))
      devices = for _ <- 1..3, do: add_device(context)
      assert claim(context, 1) == 3
      Map.put(context, :devices, Enum.map(devices, &updated(&1, context, :healthy)))
    end

    test "watches once the steps before it are done", context do
      # Every canary is on the release, so the first pass completes the canary
      # step and the next starts watching.
      assert WorkflowCoordinator.schedule_updates(context.deployment_group)
      refute WorkflowCoordinator.schedule_updates(context.deployment_group)

      assert %{status: :in_progress, started_at: %NaiveDateTime{}} = step(context.release, 2)
    end

    test "stops the rollout once enough devices get worse", context do
      WorkflowCoordinator.schedule_updates(context.deployment_group)
      WorkflowCoordinator.schedule_updates(context.deployment_group)

      [first, second, _third] = context.devices
      health(first, :unhealthy)
      refute WorkflowCoordinator.schedule_updates(context.deployment_group)
      assert step(context.release, 2).status == :in_progress

      health(second, :unhealthy)
      refute WorkflowCoordinator.schedule_updates(context.deployment_group)
      assert step(context.release, 2).status == :error
      assert step(context.release, 3).status == :waiting

      assert [%Notification{kind: :workflow_halted, metadata: metadata}] =
               Repo.all(from(n in Notification, where: n.product_id == ^context.product.id))

      assert %{"reason" => "got_worse", "failed_count" => 2} = metadata
    end

    test "completes when it has watched for as long as it means to", context do
      WorkflowCoordinator.schedule_updates(context.deployment_group)
      WorkflowCoordinator.schedule_updates(context.deployment_group)

      started_at = NaiveDateTime.add(NaiveDateTime.utc_now(), -61, :minute)

      Repo.update!(
        Ecto.Changeset.change(step(context.release, 2), started_at: NaiveDateTime.truncate(started_at, :second))
      )

      assert WorkflowCoordinator.schedule_updates(context.deployment_group)
      assert step(context.release, 2).status == :completed
    end

    test "starts a new watch when it's retried", context do
      WorkflowCoordinator.schedule_updates(context.deployment_group)
      WorkflowCoordinator.schedule_updates(context.deployment_group)

      [first, second, _third] = context.devices
      health(first, :unhealthy)
      health(second, :unhealthy)
      WorkflowCoordinator.schedule_updates(context.deployment_group)
      failed = step(context.release, 2)
      assert failed.status == :error

      health(second, :healthy)
      {:ok, retried} = Workflows.retry_step(context.deployment_group, failed, context.user)

      assert retried.status == :in_progress
      refute WorkflowCoordinator.schedule_updates(context.deployment_group)
      assert step(context.release, 2).status == :in_progress
    end

    test "won't watch again while as many are still worse as stopped it", context do
      WorkflowCoordinator.schedule_updates(context.deployment_group)
      WorkflowCoordinator.schedule_updates(context.deployment_group)

      [first, second, _third] = context.devices
      health(first, :unhealthy)
      health(second, :unhealthy)
      WorkflowCoordinator.schedule_updates(context.deployment_group)
      failed = step(context.release, 2)

      # Watching again judges the same devices on their status now, so it
      # would only stop again on the next pass.
      assert {:error, {:still_stopped, 2}} = Workflows.retry_step(context.deployment_group, failed, context.user)

      assert {:error, {:still_stopped, 2}} =
               Workflows.act_on_held_step(:retry, context.deployment_group, context.user)

      assert step(context.release, 2).status == :error
    end

    test "can be ended early, which lets the release carry on", context do
      WorkflowCoordinator.schedule_updates(context.deployment_group)
      WorkflowCoordinator.schedule_updates(context.deployment_group)

      assert {:ok, %{status: :skipped}} =
               Workflows.act_on_held_step(:end_watch, context.deployment_group, context.user)

      WorkflowCoordinator.schedule_updates(context.deployment_group)
      assert step(context.release, 3).status == :in_progress
    end
  end

  test "completes at once when the steps before it updated nothing", context do
    %{release: release, deployment_group: deployment_group} = release_with(context, definition())

    # No canaries, so the canary step completes with nothing, and so does the
    # monitor step after it.
    assert WorkflowCoordinator.schedule_updates(deployment_group)
    assert WorkflowCoordinator.schedule_updates(deployment_group)
    assert step(release, 2).status == :completed
  end
end
