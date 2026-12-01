defmodule NervesHub.Devices.UpdatesTest do
  use NervesHub.DataCase, async: true
  use Mimic

  import ExUnit.CaptureLog

  alias NervesHub.AuditLogs
  alias NervesHub.DeploymentOrchestratorEvents
  alias NervesHub.DeviceEvents
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices
  alias NervesHub.Devices.PubSub
  alias NervesHub.Devices.Updates
  alias NervesHub.Fixtures
  alias NervesHub.Repo
  alias Phoenix.Socket.Broadcast

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    deployment_group = Fixtures.deployment_group_fixture(firmware, %{is_active: true, user: user})
    device = Fixtures.device_fixture(org, product, firmware, %{tags: ["beta"]})

    # Update firmware UUID so device isn't "up to date" by default
    {:ok, device} = set_different_firmware_uuid(device)

    %{user: user, org: org, product: product, firmware: firmware, device: device, deployment_group: deployment_group}
  end

  describe "verify_update_eligibility/3" do
    test "returns error when deployment group is not active", %{device: device, deployment_group: deployment_group} do
      inactive_group = %{deployment_group | is_active: false}

      assert {:error, :deployment_group_not_active, ^device} =
               Updates.verify_update_eligibility(device, inactive_group)
    end

    test "returns error and clears inflight update when updates_enabled is false", %{
      device: device,
      deployment_group: deployment_group
    } do
      device = %{device | update_mode: :off}

      assert {:error, :updates_blocked, ^device} =
               Updates.verify_update_eligibility(device, deployment_group)
    end
  end

  describe "update_status/3" do
    setup %{deployment_group: deployment_group} do
      %{deployment_group: Repo.preload(deployment_group, current_release: :firmware)}
    end

    test "is up to date when the device runs the group's release", %{
      device: device,
      deployment_group: deployment_group
    } do
      uuid = deployment_group.current_release.firmware.uuid
      device = %{device | firmware_metadata: %{device.firmware_metadata | uuid: uuid}}

      assert Updates.update_status(device, deployment_group) == :up_to_date
      # Even when it couldn't take an update now
      assert Updates.update_status(%{device | update_mode: :off}, deployment_group) == :up_to_date
    end

    test "is available to a device that can take it", %{device: device, deployment_group: deployment_group} do
      assert Updates.update_status(device, deployment_group) == :update_available
    end

    test "says why a device behind the release isn't taking it", %{
      device: device,
      deployment_group: deployment_group
    } do
      now = DateTime.utc_now()

      assert Updates.update_status(device, %{deployment_group | is_active: false}) == :deployment_group_inactive
      assert Updates.update_status(%{device | update_mode: :off}, deployment_group) == :updates_off

      blocked = %{device | updates_blocked_until: DateTime.add(now, 60)}
      assert Updates.update_status(blocked, deployment_group, now) == :updates_blocked

      # A penalty that has run out holds nothing back
      assert Updates.update_status(blocked, deployment_group, DateTime.add(now, 120)) == :update_available
    end

    test "is unknown before the device reports its firmware", %{device: device, deployment_group: deployment_group} do
      assert Updates.update_status(%{device | firmware_metadata: nil}, deployment_group) == :unknown
    end

    test "changes nothing", %{device: device, deployment_group: deployment_group} do
      fail_days_apart(device, 3)

      assert Updates.update_status(device, deployment_group) == :update_available

      device = Repo.reload(device)
      refute Updates.device_in_penalty_box?(device)
      assert %{total: 3} = Updates.failure_counts([device], deployment_group)[device.id]
    end
  end

  describe "failure_counts/3" do
    test "counts every way an attempt ends without the device taking the firmware, but a reschedule", %{
      device: device,
      deployment_group: deployment_group
    } do
      for outcome <- [:failed, :expired, :abandoned, :ignored, :rescheduled, :succeeded] do
        Fixtures.ended_update_attempt(device, outcome)
      end

      {:ok, _in_progress} = Fixtures.inflight_update(device, deployment_group)

      assert Updates.failure_counts([device], deployment_group) == %{device.id => %{total: 4, recent: 4}}
    end

    test "counts only what ended after the device's attempts were last reset", %{
      device: device,
      deployment_group: deployment_group
    } do
      now = DateTime.utc_now(:second)
      Fixtures.failed_update_attempts(device, 2, DateTime.add(now, -2, :hour))
      Fixtures.failed_update_attempts(device, 1, DateTime.add(now, -30, :minute))

      {:ok, device} = Devices.update_device(device, %{update_attempts_reset_at: DateTime.add(now, -1, :hour)})

      assert %{total: 1} = Updates.failure_counts([device], deployment_group)[device.id]
    end

    test "counts as recent what ended within the group's failure rate window", %{
      device: device,
      deployment_group: deployment_group
    } do
      now = DateTime.utc_now(:second)
      deployment_group = %{deployment_group | device_failure_rate_seconds: 180}

      for seconds_ago <- [10, 100, 1000] do
        Fixtures.ended_update_attempt(device, :failed, DateTime.add(now, -seconds_ago, :second))
      end

      assert Updates.failure_counts([device], deployment_group, now) == %{device.id => %{total: 3, recent: 2}}
    end

    test "counts a batch of devices at once, leaving out those with none", context do
      %{org: org, product: product, firmware: firmware, device: device, deployment_group: deployment_group} = context
      failing = Fixtures.device_fixture(org, product, firmware)
      Fixtures.failed_update_attempts(failing, 2)

      assert Updates.failure_counts([device, failing], deployment_group) == %{failing.id => %{total: 2, recent: 2}}
      assert Updates.failure_counts([], deployment_group) == %{}
    end
  end

  describe "enforce_failure_limits/3" do
    test "lets a device under its limits through", %{device: device, deployment_group: deployment_group} do
      assert {:ok, ^device} = Updates.enforce_failure_limits(device, deployment_group)
    end

    test "penalty boxes a device that has met its failure threshold and resets its attempts", %{
      device: device,
      deployment_group: deployment_group
    } do
      fail_days_apart(device, 3)

      topic = DeviceEvents.topic(device)
      :ok = Phoenix.PubSub.subscribe(NervesHub.PubSub, topic)

      assert {:error, :updates_blocked, device} = Updates.enforce_failure_limits(device, deployment_group)

      assert Updates.device_in_penalty_box?(device)
      assert Updates.failure_counts([device], deployment_group) == %{}

      assert Enum.any?(AuditLogs.logs_for(device), &(&1.description =~ "automatically blocked"))
      assert_receive %Broadcast{topic: ^topic, event: "updated"}, 500
    end

    test "penalty boxes a device that has met its failure rate", %{device: device, deployment_group: deployment_group} do
      Fixtures.failed_update_attempts(device, deployment_group.device_failure_rate_amount)
      deployment_group = %{deployment_group | device_failure_threshold: 100}

      assert {:error, :updates_blocked, device} = Updates.enforce_failure_limits(device, deployment_group)
      assert Updates.device_in_penalty_box?(device)
    end

    test "goes by the counts it's given for a batch rather than counting again", %{
      device: device,
      deployment_group: deployment_group
    } do
      fail_days_apart(device, 3)

      assert {:ok, ^device} = Updates.enforce_failure_limits(device, deployment_group, %{})

      assert {:error, :updates_blocked, _device} =
               Updates.enforce_failure_limits(device, deployment_group, %{device.id => %{total: 3, recent: 0}})
    end

    test "doesn't let a device update when its penalty can't be recorded", %{
      device: device,
      deployment_group: deployment_group
    } do
      fail_days_apart(device, 3)
      {:ok, device} = Devices.delete_device(device)

      log =
        capture_log(fn ->
          assert {:error, :updates_blocked, _device} = Updates.enforce_failure_limits(device, deployment_group)
        end)

      assert log =~ "could not be put in the penalty box"
      refute Repo.reload(device).updates_blocked_until

      # Nor is a penalty that was never recorded audited as one.
      refute Enum.any?(AuditLogs.logs_for(device), &(&1.description =~ "automatically blocked"))
    end
  end

  # Nodes on the previous release count the penalty box from `update_attempts`,
  # so a reset here has to empty it, even when the device in hand predates what
  # they added to it.
  describe "a reset, for nodes on the previous release" do
    test "a penalty empties update_attempts", %{device: device, deployment_group: deployment_group} do
      fail_days_apart(device, 3)
      add_old_node_attempt(device)

      assert {:error, :updates_blocked, _device} = Updates.enforce_failure_limits(device, deployment_group)

      assert Repo.reload(device).update_attempts == []
    end

    test "clearing the penalty box empties update_attempts", %{device: device, user: user} do
      add_old_node_attempt(device)

      {:ok, _device} = Updates.clear_penalty_box(device, user)

      assert Repo.reload(device).update_attempts == []
    end

    test "enabling updates empties update_attempts", %{device: device, user: user} do
      add_old_node_attempt(device)

      {:ok, _device} = Updates.enable_updates(device, user)

      assert Repo.reload(device).update_attempts == []
    end

    test "a change that isn't a reset leaves update_attempts be", %{device: device, user: user} do
      add_old_node_attempt(device)

      {:ok, _device} = Updates.set_update_mode(device, :off, user)

      assert [_attempt] = Repo.reload(device).update_attempts
    end
  end

  describe "device_in_penalty_box?/2" do
    test "returns false for DeviceInfo with nil updates_blocked_until" do
      device_info = %DeviceInfo{device_updates_blocked_until: nil}
      refute Updates.device_in_penalty_box?(device_info)
    end

    test "returns true for DeviceInfo with future updates_blocked_until" do
      future = DateTime.add(DateTime.utc_now(), 60, :second)
      device_info = %DeviceInfo{device_updates_blocked_until: future}
      assert Updates.device_in_penalty_box?(device_info)
    end

    test "returns false for DeviceInfo with past updates_blocked_until" do
      past = DateTime.add(DateTime.utc_now(), -60, :second)
      device_info = %DeviceInfo{device_updates_blocked_until: past}
      refute Updates.device_in_penalty_box?(device_info)
    end

    test "returns false for Device with nil updates_blocked_until", %{device: device} do
      refute Updates.device_in_penalty_box?(device)
    end
  end

  describe "available_for_priority_update/2" do
    test "returns empty list when priority_queue_firmware_version_threshold is nil", %{
      deployment_group: deployment_group
    } do
      group_without_threshold = %{deployment_group | priority_queue_firmware_version_threshold: nil}
      result = Updates.available_for_priority_update(group_without_threshold, 10)
      assert result == []
    end
  end

  describe "firmware_validated/1" do
    test "updates device firmware_validation_status and broadcasts", %{device: device} do
      device_info = to_device_info(device)

      PubSub.subscribe(device.id)

      :ok = Updates.firmware_validated(device_info)

      assert_receive %Broadcast{event: "firmware:validated"}, 500

      device = Repo.reload(device)
      assert device.firmware_validation_status == :validated
    end

    test "updates DeviceFirmware record's validation status", %{device: device} do
      device_info = to_device_info(device)

      :ok = Updates.firmware_validated(device_info)

      device = Repo.preload(Repo.reload(device), :current_device_firmware)

      if df = device.current_device_firmware do
        assert df.firmware_validation_status == :validated
      end
    end
  end

  describe "enable_updates/2" do
    test "enables updates and resets update attempts", %{
      device: device,
      deployment_group: deployment_group,
      user: user
    } do
      {:ok, device} = Devices.update_device(device, %{updates_enabled: false})
      fail_days_apart(device, 1)

      {:ok, updated_device} = Updates.enable_updates(device, user)
      assert updated_device.updates_enabled
      assert Updates.failure_counts([updated_device], deployment_group) == %{}
    end

    test "triggers DeploymentOrchestratorEvents when device has a deployment_id", %{
      device: device,
      user: user,
      deployment_group: deployment_group
    } do
      {:ok, device} =
        Devices.update_device(device, %{
          deployment_id: deployment_group.id,
          updates_enabled: false
        })

      test_pid = self()

      expect(DeploymentOrchestratorEvents, :device_updated, fn _device ->
        send(test_pid, :orchestrator_notified)
        :ok
      end)

      {:ok, _device} = Updates.enable_updates(device, user)

      assert_receive :orchestrator_notified
    end

    test "does not call DeploymentOrchestratorEvents when device has no deployment_id", %{
      device: device,
      user: user
    } do
      {:ok, device} = Devices.update_device(device, %{deployment_id: nil, updates_enabled: false})

      reject(DeploymentOrchestratorEvents, :device_updated, 1)

      {:ok, _device} = Updates.enable_updates(device, user)
    end
  end

  describe "clear_penalty_box/2" do
    test "resets updates_blocked_until and update attempts", %{
      device: device,
      deployment_group: deployment_group,
      user: user
    } do
      future = DateTime.add(DateTime.utc_now(), 3600, :second)

      {:ok, device} = Devices.update_device(device, %{updates_blocked_until: future, updates_enabled: false})
      fail_days_apart(device, 1)

      {:ok, cleared_device} = Updates.clear_penalty_box(device, user)

      assert is_nil(cleared_device.updates_blocked_until)
      assert Updates.failure_counts([cleared_device], deployment_group) == %{}
      # The penalty box is a separate mechanism, so clearing it leaves the mode be.
      assert cleared_device.update_mode == device.update_mode
    end
  end

  describe "set_update_mode/3" do
    test "turns updates off when they were automatic", %{device: device, user: user} do
      {:ok, device} = Devices.update_device(device, %{update_mode: :automatic})

      {:ok, updated} = Updates.set_update_mode(device, :off, user)
      assert updated.update_mode == :off
    end

    test "turns updates back on when they were off", %{device: device, user: user} do
      {:ok, device} = Devices.update_device(device, %{update_mode: :off})

      {:ok, updated} = Updates.set_update_mode(device, :automatic, user)
      assert updated.update_mode == :automatic
    end

    test "hands a device to itself when an operator allows it", %{device: device, user: user} do
      {:ok, device} = Updates.set_update_mode(device, :device_managed, user)
      assert device.update_mode == :device_managed
    end
  end

  # ---- helpers ----

  # Failed attempts far enough apart that only the failure threshold is met,
  # never the rate
  defp fail_days_apart(device, count) do
    now = DateTime.utc_now(:second)

    for days <- 1..count, do: Fixtures.ended_update_attempt(device, :failed, DateTime.add(now, -days, :day))
  end

  # An attempt as a node on the previous release records it, behind the back of
  # the device struct in hand
  defp add_old_node_attempt(device) do
    {1, _} =
      Devices.Device
      |> where(id: ^device.id)
      |> Repo.update_all(set: [update_attempts: [DateTime.utc_now(:second)]])
  end

  defp set_different_firmware_uuid(device) do
    firmware_metadata = %{
      architecture: "x86_64",
      platform: "platform",
      product: "valid product",
      version: "0.0.1",
      uuid: Ecto.UUID.generate()
    }

    Devices.update_firmware_metadata(device, firmware_metadata, :unknown, false)
  end

  defp to_device_info(device) do
    %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id
    }
  end

  describe "failing_updates_by_product/2" do
    test "counts a product's blocked devices that have failed, with the latest block", %{device: device} do
      now = DateTime.utc_now(:second)
      until = DateTime.add(now, 30, :minute)

      {:ok, _} = Devices.update_device(device, %{updates_blocked_until: until, consecutive_failed_updates: 3})

      assert Updates.failing_updates_by_product([device.product_id], now) == %{
               device.product_id => %{count: 1, blocked_until: until}
             }
    end

    test "leaves out a device that asked to be rescheduled", %{device: device} do
      now = DateTime.utc_now(:second)

      {:ok, _} =
        Devices.update_device(device, %{
          updates_blocked_until: DateTime.add(now, 30, :minute),
          consecutive_failed_updates: 0
        })

      assert Updates.failing_updates_by_product([device.product_id], now) == %{}
    end

    test "leaves out a device whose block has ended", %{device: device} do
      now = DateTime.utc_now(:second)

      {:ok, _} =
        Devices.update_device(device, %{
          updates_blocked_until: DateTime.add(now, -1, :minute),
          consecutive_failed_updates: 3
        })

      assert Updates.failing_updates_by_product([device.product_id], now) == %{}
    end

    test "is empty for no products" do
      assert Updates.failing_updates_by_product([]) == %{}
    end
  end
end
