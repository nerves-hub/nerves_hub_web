defmodule NervesHub.FirmwareUpdatesTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.AuditLogs
  alias NervesHub.Devices
  alias NervesHub.Devices.DeviceFirmware
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.PubSub
  alias NervesHub.Devices.Updates
  alias NervesHub.FirmwareUpdates
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias Phoenix.Socket.Broadcast

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    deployment_group = Fixtures.deployment_group_fixture(firmware, %{is_active: true, user: user})
    device = Fixtures.device_fixture(org, product, firmware, %{status: :provisioned})

    %{deployment_group: deployment_group, device: device}
  end

  describe "a device that has written the firmware but not rebooted" do
    # `:completed` means the device finished writing, not that it is running the
    # new firmware. Its row lives until it rejoins, and until then it is still
    # occupying one of the deployment's slots. Counting it as finished would let
    # the orchestrator schedule past its concurrency limit, and would offer
    # another update to a device on its way down.
    setup %{deployment_group: deployment_group, device: device} do
      {:ok, inflight} =
        DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)
        |> Repo.insert()

      :ok = FirmwareUpdates.update_inflight_update(device.id, "completed", nil, true)

      %{inflight: inflight}
    end

    test "still counts against the deployment's concurrency", %{deployment_group: deployment_group} do
      assert FirmwareUpdates.count_inflight_updates_for(deployment_group) == 1
    end

    test "is still listed as updating", %{deployment_group: deployment_group, device: device} do
      assert [listed] = FirmwareUpdates.inflight_updates_for(deployment_group)
      assert listed.device_id == device.id
    end

    test "is not offered another update", %{deployment_group: deployment_group, device: device} do
      refute device.id in Enum.map(Updates.available_for_update(deployment_group, 10), & &1.id)
    end
  end

  describe "status_update/4 without an inflight update" do
    # A device can report a terminal update status with no inflight_updates row —
    # eg. a manual `fwup` run, or after the row expired. `fetch_device/2` builds a
    # placeholder for those, and its `deployment_group` association must not be
    # mistaken for a real deployment group.

    test "'failed' doesn't block the device and records a device scoped audit log", %{device: device} do
      assert :ok = FirmwareUpdates.status_update("failed", device.id, %{"reason" => "fwup error"})

      assert is_nil(Devices.get_device(device.id).updates_blocked_until)

      assert [log] = AuditLogs.logs_for(device)
      assert_actor(log, device)
      assert log.description =~ "reported an error (\"fwup error\") while trying to update its firmware."
      refute log.description =~ "Updates will be blocked"
    end

    test "'ignored' doesn't block the device and records a device scoped audit log", %{device: device} do
      assert :ok = FirmwareUpdates.status_update("ignored", device.id, %{"reason" => "busy"})

      assert is_nil(Devices.get_device(device.id).updates_blocked_until)

      assert [log] = AuditLogs.logs_for(device)
      assert_actor(log, device)
      assert log.description =~ "ignored the manual firmware upgrade request because of \"busy\""
    end

    test "'rescheduled' doesn't block the device and records a device scoped audit log", %{device: device} do
      info = %{"delay_for" => 15, "reason" => "on battery"}

      assert :ok = FirmwareUpdates.status_update("rescheduled", device.id, info)

      assert is_nil(Devices.get_device(device.id).updates_blocked_until)

      assert [log] = AuditLogs.logs_for(device)
      assert_actor(log, device)
      assert log.description =~ "During a manual firmware update request"
      assert log.description =~ "on battery"
    end

    # With no attempt in progress, an outcome nothing else records has nothing
    # to end.
    test "an outcome with no callback of its own records nothing", %{device: device} do
      for status <- ["expired", "succeeded", "abandoned"] do
        assert :ok = FirmwareUpdates.status_update(status, device.id)
      end

      refute Repo.exists?(where(DeviceUpdateAttempt, device_id: ^device.id))
    end
  end

  describe "status_update/4 with a deployment group inflight update" do
    setup %{deployment_group: deployment_group, device: device} do
      deployment_group = ManagedDeployments.load_current_release(deployment_group)

      {:ok, _inflight_update} =
        DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)
        |> Repo.insert()

      %{deployment_group: deployment_group}
    end

    test "'failed' blocks the device for the penalty timeout", %{
      deployment_group: deployment_group,
      device: device
    } do
      assert :ok = FirmwareUpdates.status_update("failed", device.id, %{"reason" => "fwup error"})

      assert blocked_until = Devices.get_device(device.id).updates_blocked_until
      assert_blocked_for(blocked_until, deployment_group.penalty_timeout_minutes)

      assert [log] = AuditLogs.logs_for(device)
      assert_actor(log, deployment_group)
      assert log.description =~ "Updates will be blocked for #{deployment_group.penalty_timeout_minutes} minutes"
    end

    test "'ignored' blocks the device for the penalty timeout", %{
      deployment_group: deployment_group,
      device: device
    } do
      assert :ok = FirmwareUpdates.status_update("ignored", device.id, %{"reason" => "busy"})

      assert blocked_until = Devices.get_device(device.id).updates_blocked_until
      assert_blocked_for(blocked_until, deployment_group.penalty_timeout_minutes)

      assert [log] = AuditLogs.logs_for(device)
      assert_actor(log, deployment_group)
      assert log.description =~ "ignored the scheduled firmware upgrade request"
    end

    test "'rescheduled' blocks the device until the requested time", %{
      deployment_group: deployment_group,
      device: device
    } do
      info = %{"delay_for" => 15, "reason" => "on battery"}

      assert :ok = FirmwareUpdates.status_update("rescheduled", device.id, info)

      assert blocked_until = Devices.get_device(device.id).updates_blocked_until
      assert_blocked_for(blocked_until, 15)

      assert [log] = AuditLogs.logs_for(device)
      assert_actor(log, deployment_group)
      assert log.description =~ "During an update request from \"#{deployment_group.name}\""
    end

    test "'rescheduled' blocks the device for at least 5 minutes", %{
      deployment_group: deployment_group,
      device: device
    } do
      for delay_for <- [0, 1, 4] do
        if delay_for > 0, do: offer_update(deployment_group, device)

        assert :ok = FirmwareUpdates.status_update("rescheduled", device.id, %{"delay_for" => delay_for})

        assert blocked_until = Devices.get_device(device.id).updates_blocked_until
        assert_blocked_for(blocked_until, 5)
      end
    end

    test "asking to wait three times does not reach the failure threshold", %{
      deployment_group: deployment_group,
      device: device
    } do
      for round <- 1..3 do
        if round > 1, do: offer_update(deployment_group, device)

        assert :ok = FirmwareUpdates.status_update("received", device.id)
        assert :ok = FirmwareUpdates.status_update("rescheduled", device.id, %{"delay_for" => 15})
      end

      assert Updates.failure_counts([device], deployment_group) == %{}
    end

    test "an attempt that goes ahead still counts", %{deployment_group: deployment_group, device: device} do
      assert :ok = FirmwareUpdates.status_update("received", device.id)
      assert :ok = FirmwareUpdates.status_update("failed", device.id, %{"reason" => "fwup error"})

      assert %{total: 1} = Updates.failure_counts([device], deployment_group)[device.id]
    end
  end

  defp offer_update(deployment_group, device) do
    {:ok, _inflight_update} =
      DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)
      |> Repo.insert()
  end

  describe "status_update/4 racing the update it reports on" do
    # A device can report on an update before the transaction recording it has
    # committed. Its read then finds no inflight row, and the row that commits
    # is the device's latest attempt by the time the report looks for one to
    # reopen. The row goes in here, right after the read.
    test "reports against the row that was recorded rather than raising", %{
      deployment_group: deployment_group,
      device: device
    } do
      deployment_group = ManagedDeployments.load_current_release(deployment_group)

      record_update_after_the_read(device, deployment_group)

      assert :ok = FirmwareUpdates.status_update("received", device.id)

      assert %{status: :received, deployment_id: deployment_id} = FirmwareUpdates.inflight_update_for(device)
      assert deployment_id == deployment_group.id
    end
  end

  describe "an update attempt that has ended" do
    setup %{deployment_group: deployment_group, device: device} do
      {:ok, attempt} =
        DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)
        |> Repo.insert()

      :ok = FirmwareUpdates.status_update("failed", device.id, %{"reason" => "disk full"})

      %{attempt: attempt}
    end

    test "keeps its row, with how it ended", %{attempt: attempt, device: device} do
      assert %DeviceUpdateAttempt{status: :failed, reason: "disk full", ended_at: %DateTime{}} =
               ended = Repo.reload(attempt)

      assert ended.source_firmware_uuid == device.firmware_metadata.uuid
      # A UUIDv7
      assert String.at(ended.uuid, 14) == "7"
    end

    test "is no longer the device's update", %{deployment_group: deployment_group, device: device} do
      assert is_nil(FirmwareUpdates.inflight_update_for(device))
      assert is_nil(Repo.preload(device, :inflight_update, force: true).inflight_update)
      assert FirmwareUpdates.count_inflight_updates_for(deployment_group) == 0
      assert FirmwareUpdates.inflight_updates_for(deployment_group) == []
    end

    test "leaves the device free for its next attempt, and only one", %{
      deployment_group: deployment_group,
      device: device
    } do
      changeset = DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)

      assert {:ok, next} = Repo.insert(changeset)

      assert {:error, %Ecto.Changeset{errors: [device_id: {_, [constraint: :unique, constraint_name: _]}]}} =
               Repo.insert(changeset)

      assert FirmwareUpdates.inflight_update_for(device).id == next.id
    end

    test "is not reopened by a report that follows it", %{attempt: attempt, device: device} do
      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 10})

      assert %{status: :failed} = Repo.reload(attempt)
      assert is_nil(FirmwareUpdates.inflight_update_for(device))
      assert Repo.aggregate(where(DeviceUpdateAttempt, device_id: ^device.id), :count) == 1
    end

    test "keeps its first outcome", %{attempt: attempt, device: device} do
      :ok = FirmwareUpdates.abandon_inflight_update(device)

      assert %{status: :failed} = Repo.reload(attempt)
    end
  end

  # An outcome can also arrive as a plain status or a progress stage, and the
  # attempt it ends still needs its `ended_at` for retention to delete it.
  describe "an outcome reported outside its own callback" do
    setup %{deployment_group: deployment_group, device: device} do
      {:ok, attempt} =
        DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)
        |> Repo.insert()

      %{attempt: attempt}
    end

    test "as a status, ends the attempt", %{attempt: attempt, device: device} do
      :ok = FirmwareUpdates.status_update("expired", device.id)

      assert %{status: :expired, ended_at: %DateTime{}} = Repo.reload(attempt)
      assert is_nil(FirmwareUpdates.inflight_update_for(device))
    end

    test "as a progress stage, ends the attempt", %{attempt: attempt, device: device} do
      :ok = FirmwareUpdates.update_inflight_update(device.id, "failed", nil, true)

      assert %{status: :failed, ended_at: %DateTime{}} = Repo.reload(attempt)
      assert is_nil(FirmwareUpdates.inflight_update_for(device))
    end

    test "a stage that isn't an outcome leaves it in progress", %{attempt: attempt, device: device} do
      :ok = FirmwareUpdates.update_inflight_update(device.id, "downloading", 40, true)

      assert %{status: :downloading, progress: 40, ended_at: nil} = Repo.reload(attempt)
    end
  end

  # Nodes on the previous release record a report with no attempt in progress
  # as one with no firmware. An outcome that nothing else records deletes it
  # rather than keeping it, or a device repeating the pair would leave a row
  # behind each time.
  describe "an outcome reported for an attempt the server never asked for" do
    setup %{device: device} do
      {:ok, _placeholder} = Repo.insert(DeviceUpdateAttempt.empty_requested_changeset(device.id))

      assert %{firmware_id: nil} = FirmwareUpdates.inflight_update_for(device)

      :ok
    end

    test "as a status, deletes it", %{device: device} do
      :ok = FirmwareUpdates.status_update("expired", device.id)

      refute Repo.exists?(where(DeviceUpdateAttempt, device_id: ^device.id))
    end

    test "as a progress stage, deletes it", %{device: device} do
      :ok = FirmwareUpdates.update_inflight_update(device.id, "failed", nil, true)

      refute Repo.exists?(where(DeviceUpdateAttempt, device_id: ^device.id))
    end
  end

  test "keeps 200 characters of the reason a device gives", %{deployment_group: deployment_group, device: device} do
    {:ok, attempt} =
      DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)
      |> Repo.insert()

    :ok = FirmwareUpdates.status_update("failed", device.id, %{"reason" => String.duplicate("x", 1_000)})

    assert %{reason: reason} = Repo.reload(attempt)
    assert String.length(reason) == 200
  end

  describe "abandon_inflight_update/1" do
    test "ends the update as abandoned, and keeps it", %{deployment_group: deployment_group, device: device} do
      {:ok, attempt} =
        DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)
        |> Repo.insert()

      :ok = FirmwareUpdates.abandon_inflight_update(device)

      assert %{status: :abandoned, ended_at: %DateTime{}} = ended = Repo.reload(attempt)
      assert ended.source_firmware_uuid == device.firmware_metadata.uuid
    end
  end

  describe "expire_inflight_updates/0" do
    test "ends an update the device has gone quiet on as expired", %{deployment_group: deployment_group, device: device} do
      {:ok, quiet} =
        DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)
        |> Repo.insert()

      age(quiet, :updated_at, minute: 31)

      assert FirmwareUpdates.expire_inflight_updates() == 1

      assert %{status: :expired, ended_at: %DateTime{}} = expired = Repo.reload(quiet)
      assert expired.source_firmware_uuid == device.firmware_metadata.uuid

      # Once ended, it is not expired again.
      assert FirmwareUpdates.expire_inflight_updates() == 0
    end

    test "counts an update the device never answered against its failure limits", %{
      deployment_group: deployment_group,
      device: device
    } do
      {:ok, quiet} =
        DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)
        |> Repo.insert()

      age(quiet, :updated_at, minute: 31)

      assert FirmwareUpdates.expire_inflight_updates() == 1
      assert %{total: 1} = Updates.failure_counts([device], deployment_group)[device.id]
    end

    # The device reports its own firmware metadata, so its uuid can be anything.
    test "expires an update for a device reporting firmware that isn't a UUID", %{
      deployment_group: deployment_group,
      device: device
    } do
      {:ok, quiet} =
        DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)
        |> Repo.insert()

      age(quiet, :updated_at, minute: 31)

      {1, _} =
        Devices.Device
        |> where(id: ^device.id)
        |> update(set: [firmware_metadata: fragment("jsonb_set(firmware_metadata, '{uuid}', '\"not-a-uuid\"')")])
        |> Repo.update_all([])

      assert FirmwareUpdates.expire_inflight_updates() == 1
      assert %{status: :expired, source_firmware_uuid: nil} = Repo.reload(quiet)
    end
  end

  describe "delete_ended_attempts/1" do
    test "deletes only the attempts that ended before the cutoff", %{
      deployment_group: deployment_group,
      device: device
    } do
      insert_attempt = fn ->
        {:ok, attempt} =
          DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)
          |> Repo.insert()

        attempt
      end

      old = insert_attempt.()
      :ok = FirmwareUpdates.status_update("failed", device.id)
      age(old, :ended_at, day: 400)

      recent = insert_attempt.()
      :ok = FirmwareUpdates.status_update("failed", device.id)

      # In progress, however long ago it started.
      current = insert_attempt.()
      age(current, :inserted_at, day: 400)

      cutoff = DateTime.add(DateTime.utc_now(), -365, :day)

      assert FirmwareUpdates.delete_ended_attempts(cutoff) == 1

      assert is_nil(Repo.reload(old))
      assert Repo.reload(recent)
      assert Repo.reload(current)
    end
  end

  # The view nodes on the previous release read and write while a deploy rolls
  # out. They only ever knew attempts in progress, and must not see any other.
  describe "the inflight_updates view" do
    test "shows only attempts in progress", %{deployment_group: deployment_group, device: device} do
      {:ok, ended} = Fixtures.inflight_update(device, deployment_group)
      :ok = FirmwareUpdates.status_update("failed", device.id)
      {:ok, current} = Fixtures.inflight_update(device, deployment_group)

      assert Repo.all(from(i in "inflight_updates", select: i.id)) == [current.id]
      refute ended.id == current.id
    end

    test "takes an insert, as the previous release makes one", %{deployment_group: deployment_group, device: device} do
      now = NaiveDateTime.utc_now(:second)

      {1, _} =
        Repo.insert_all("inflight_updates", [
          %{
            device_id: device.id,
            deployment_id: deployment_group.id,
            status: "requested",
            priority_queue: false,
            inserted_at: now,
            updated_at: now
          }
        ])

      assert %DeviceUpdateAttempt{status: :requested, uuid: uuid} = FirmwareUpdates.inflight_update_for(device)
      assert {:ok, _} = Ecto.UUID.cast(uuid)
    end
  end

  # An update the device never said the end of, which expired or which it came
  # back without, may still be running on the device. A report that comes
  # afterwards reopens it, and its outcome waits out a pause before it's
  # recorded, so that a reopened attempt is recorded once.
  describe "a report after an update went unanswered" do
    setup %{deployment_group: deployment_group, device: device} do
      {:ok, device} = Devices.update_device(device, %{deployment_id: deployment_group.id})
      {:ok, attempt} = Fixtures.inflight_update(device, deployment_group)

      %{attempt: attempt, device: device}
    end

    test "reopens the attempt it expired from", %{attempt: attempt, device: device} do
      expire(attempt)

      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 40})

      assert %{status: :downloading, progress: 40, ended_at: nil, pause_ends_at: nil, recorded_at: nil} =
               Repo.reload(attempt)

      assert only_attempt(device).id == attempt.id
    end

    test "reopens the attempt the device came back without", %{attempt: attempt, device: device} do
      :ok = FirmwareUpdates.abandon_inflight_update(device)

      :ok = FirmwareUpdates.status_update("completed", device.id)

      assert %{status: :completed, ended_at: nil, source_firmware_uuid: nil} = Repo.reload(attempt)
    end

    test "ends the reopened attempt with what it reports, and records it once", %{
      attempt: attempt,
      device: device
    } do
      expire(attempt)

      :ok = FirmwareUpdates.status_update("failed", device.id, %{"reason" => "fwup error"})

      assert %{status: :failed, reason: "fwup error", recorded_at: %DateTime{}, pause_ends_at: nil} =
               Repo.reload(attempt)

      assert only_attempt(device).id == attempt.id
      assert consecutive_failures(device) == 1
      assert FirmwareUpdates.record_unanswered_outcomes(due_by: after_the_pause()) == 0
      assert consecutive_failures(device) == 1
    end

    test "doesn't reopen for 'started', which archives send too", %{attempt: attempt, device: device} do
      expire(attempt)

      :ok = FirmwareUpdates.status_update("started", device.id)

      assert %{status: :expired} = Repo.reload(attempt)
    end

    test "only reopens the device's latest attempt", %{
      attempt: attempt,
      deployment_group: deployment_group,
      device: device
    } do
      expire(attempt)
      {:ok, newer} = Fixtures.inflight_update(device, deployment_group)
      :ok = FirmwareUpdates.status_update("failed", device.id)

      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 40})

      assert %{status: :expired} = Repo.reload(attempt)
      assert %{status: :failed} = Repo.reload(newer)
      assert is_nil(FirmwareUpdates.inflight_update_for(device))
    end

    test "doesn't reopen an attempt with no firmware, which the server never sent", %{
      attempt: attempt,
      device: device
    } do
      :ok = FirmwareUpdates.status_update("failed", device.id)
      {:ok, placeholder} = Repo.insert(DeviceUpdateAttempt.empty_requested_changeset(device.id))
      :ok = FirmwareUpdates.abandon_inflight_update(device)

      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 40})

      assert %{status: :failed} = Repo.reload(attempt)
      assert %{status: :abandoned} = Repo.reload(placeholder)
      assert is_nil(FirmwareUpdates.inflight_update_for(device))
    end

    test "says how long after the attempt ended it came, and from which client", %{
      attempt: attempt,
      device: device
    } do
      Fixtures.device_connection_fixture(device, %{lib: "nerves_hub_link", lib_version: "2.8.0"})
      expire(attempt)
      ref = :telemetry_test.attach_event_handlers(self(), [[:nerves_hub, :devices, :update, :reopened]])

      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 40})

      assert_received {[:nerves_hub, :devices, :update, :reopened], ^ref, %{count: 1, seconds_since_ended: seconds},
                       metadata}

      assert seconds in 0..5

      assert metadata == %{
               identifier: device.identifier,
               outcome: :expired,
               report: "downloading",
               within_pause: true,
               with_update_id: false,
               lib: "nerves_hub_link",
               lib_version: "2.8.0"
             }
    end
  end

  describe "an update that went unanswered and wasn't reopened" do
    setup %{deployment_group: deployment_group, device: device} do
      {:ok, device} = Devices.update_device(device, %{deployment_id: deployment_group.id})
      {:ok, attempt} = Fixtures.inflight_update(device, deployment_group)

      %{attempt: attempt, device: device}
    end

    test "waits out the deployment group's pause before its outcome is recorded", %{
      attempt: attempt,
      deployment_group: deployment_group,
      device: device
    } do
      {1, _} =
        ManagedDeployments.DeploymentGroup
        |> where(id: ^deployment_group.id)
        |> Repo.update_all(set: [unanswered_update_pause_minutes: 5])

      expire(attempt)

      assert %{ended_at: ended_at, pause_ends_at: pause_ends_at, recorded_at: nil} = Repo.reload(attempt)
      assert DateTime.diff(pause_ends_at, ended_at, :minute) == 5

      assert FirmwareUpdates.record_unanswered_outcomes(due_by: DateTime.add(ended_at, 4, :minute)) == 0
      assert consecutive_failures(device) == 0

      assert FirmwareUpdates.record_unanswered_outcomes(due_by: DateTime.add(ended_at, 5, :minute)) == 1
      assert %{status: :expired, pause_ends_at: nil, recorded_at: %DateTime{}} = Repo.reload(attempt)
      assert consecutive_failures(device) == 1

      # Once.
      assert FirmwareUpdates.record_unanswered_outcomes(due_by: after_the_pause()) == 0
      assert consecutive_failures(device) == 1
    end

    test "waits 15 minutes for a device in no deployment group", %{attempt: attempt, device: device} do
      {:ok, _device} = Devices.update_device(device, %{deployment_id: nil})

      :ok = FirmwareUpdates.abandon_inflight_update(device)

      assert %{ended_at: ended_at, pause_ends_at: pause_ends_at} = Repo.reload(attempt)
      assert DateTime.diff(pause_ends_at, ended_at, :minute) == 15
    end

    test "holds the device back from the orchestrator until the pause ends", %{
      attempt: attempt,
      deployment_group: deployment_group,
      device: device
    } do
      Fixtures.device_connection_fixture(device)

      {:ok, _device} =
        Devices.update_firmware_metadata(device, %{"uuid" => Ecto.UUID.generate()}, :validated, false)

      expire(attempt)
      refute device.id in Enum.map(Updates.available_for_update(deployment_group, 10), & &1.id)

      {1, _} =
        DeviceUpdateAttempt
        |> where(id: ^attempt.id)
        |> update(set: [pause_ends_at: fragment("now() - interval '1 minute'")])
        |> Repo.update_all([])

      assert device.id in Enum.map(Updates.available_for_update(deployment_group, 10), & &1.id)
    end

    test "is recorded as soon as the device is sent a newer update", %{
      attempt: attempt,
      deployment_group: deployment_group,
      device: device
    } do
      expire(attempt)

      {:ok, _newer} = NervesHub.DeviceEvents.schedule_update(device.id, deployment_group)

      assert %{status: :expired, pause_ends_at: nil, recorded_at: %DateTime{}} = Repo.reload(attempt)
      assert consecutive_failures(device) == 1
    end

    test "can still be reopened past its pause, and a second failure isn't recorded", %{
      attempt: attempt,
      device: device
    } do
      expire(attempt)
      assert FirmwareUpdates.record_unanswered_outcomes(due_by: after_the_pause()) == 1
      ref = :telemetry_test.attach_event_handlers(self(), [[:nerves_hub, :devices, :update, :reopened]])

      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 40})

      assert_received {_event, ^ref, _measurements, %{within_pause: false}}
      assert %{status: :downloading, recorded_at: %DateTime{}} = Repo.reload(attempt)

      :ok = FirmwareUpdates.status_update("failed", device.id, %{"reason" => "fwup error"})

      assert %{status: :failed} = Repo.reload(attempt)
      assert consecutive_failures(device) == 1
    end

    # A node on the previous release records an unanswered outcome at once and
    # sets no pause.
    test "counts as recorded with no pause to wait out", %{attempt: attempt, device: device} do
      expire(attempt)
      {1, _} = Repo.update_all(where(DeviceUpdateAttempt, id: ^attempt.id), set: [pause_ends_at: nil])

      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 40})

      assert %{recorded_at: recorded_at, ended_at: nil} = Repo.reload(attempt)
      refute is_nil(recorded_at)
    end
  end

  describe "a device joining on the firmware of an update that went unanswered" do
    setup %{deployment_group: deployment_group, device: device} do
      {:ok, device} = Devices.update_device(device, %{deployment_id: deployment_group.id})
      {:ok, attempt} = Fixtures.inflight_update(device, deployment_group)
      expire(attempt)

      # The fixture device already runs the group's firmware, which is what
      # the attempt sent it.
      previous_metadata = %{device.firmware_metadata | uuid: Ecto.UUID.generate()}

      %{attempt: attempt, device: device, previous_metadata: previous_metadata}
    end

    test "ends that attempt as its success, in place of the expiry", %{
      attempt: attempt,
      deployment_group: deployment_group,
      device: device,
      previous_metadata: previous_metadata
    } do
      {:ok, _device} = FirmwareUpdates.firmware_update_successful(device, previous_metadata)

      assert %{status: :succeeded, recorded_at: %DateTime{}, pause_ends_at: nil} = Repo.reload(attempt)
      assert Repo.reload(deployment_group).current_updated_devices == 1
      assert FirmwareUpdates.record_unanswered_outcomes(due_by: after_the_pause()) == 0
      assert consecutive_failures(device) == 0
    end

    test "after its expiry was recorded, still ends it as a success", %{
      attempt: attempt,
      device: device,
      previous_metadata: previous_metadata
    } do
      assert FirmwareUpdates.record_unanswered_outcomes(due_by: after_the_pause()) == 1

      {:ok, _device} = FirmwareUpdates.firmware_update_successful(device, previous_metadata)

      assert %{status: :succeeded} = Repo.reload(attempt)
      assert consecutive_failures(device) == 0
    end

    test "on other firmware, records the attempt's outcome first and leaves it", %{
      attempt: attempt,
      device: device,
      previous_metadata: previous_metadata
    } do
      other = %{device | firmware_metadata: %{device.firmware_metadata | uuid: Ecto.UUID.generate()}}

      {:ok, _device} = FirmwareUpdates.firmware_update_successful(other, previous_metadata)

      assert %{status: :expired, pause_ends_at: nil, recorded_at: %DateTime{}} = Repo.reload(attempt)
    end
  end

  # The device sends back the ID each update was sent with. A report that names
  # its attempt goes to that attempt or to none.
  describe "a report that names its attempt" do
    setup %{deployment_group: deployment_group, device: device} do
      {:ok, device} = Devices.update_device(device, %{deployment_id: deployment_group.id})
      {:ok, attempt} = Fixtures.inflight_update(device, deployment_group)
      Fixtures.device_connection_fixture(device, %{lib: "custom#my-agent", lib_version: "0.3.0"})

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:nerves_hub, :devices, :update, :reopened],
          [:nerves_hub, :devices, :update, :report_ignored]
        ])

      %{attempt: attempt, device: device, ref: ref}
    end

    test "goes to that attempt while it's in progress", %{attempt: attempt, device: device} do
      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 40}, update_id: attempt.uuid)

      assert %{status: :downloading, progress: 40} = Repo.reload(attempt)
    end

    test "is ignored while another attempt is in progress", %{
      attempt: attempt,
      deployment_group: deployment_group,
      device: device,
      ref: ref
    } do
      expire(attempt)
      {:ok, newer} = Fixtures.inflight_update(device, deployment_group)
      PubSub.subscribe(device.id)

      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 40}, update_id: attempt.uuid)
      :ok = FirmwareUpdates.status_update("failed", device.id, %{"reason" => "fwup error"}, update_id: attempt.uuid)

      assert %{status: :expired} = Repo.reload(attempt)
      assert %{status: :requested, progress: nil} = Repo.reload(newer)
      assert consecutive_failures(device) == 0
      refute_received %Broadcast{event: "firmware_update_progress"}

      assert_received {[:nerves_hub, :devices, :update, :report_ignored], ^ref, %{count: 1}, metadata}

      assert metadata == %{
               identifier: device.identifier,
               report: "downloading",
               another_in_progress: true,
               lib: "custom#my-agent",
               lib_version: "0.3.0"
             }
    end

    # A device still downloading an update the server moved on from reports
    # on it every percent.
    test "is counted at most once a minute per device", %{attempt: attempt, device: device, ref: ref} do
      for progress <- [40, 41, 42] do
        :ok =
          FirmwareUpdates.status_update("downloading", device.id, %{"progress" => progress},
            update_id: Ecto.UUID.generate()
          )
      end

      assert %{status: :requested} = Repo.reload(attempt)
      assert_received {[:nerves_hub, :devices, :update, :report_ignored], ^ref, _measurements, _metadata}
      refute_received {[:nerves_hub, :devices, :update, :report_ignored], ^ref, _measurements, _metadata}
    end

    test "is counted under 'other' for a status the server doesn't know", %{device: device, ref: ref} do
      :ok = FirmwareUpdates.status_update("made up by the device", device.id, %{}, update_id: Ecto.UUID.generate())

      assert_received {[:nerves_hub, :devices, :update, :report_ignored], ^ref, _measurements, %{report: "other"}}
    end

    test "reopens it when it went unanswered", %{attempt: attempt, device: device, ref: ref} do
      expire(attempt)

      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 40}, update_id: attempt.uuid)

      assert %{status: :downloading, progress: 40, ended_at: nil} = Repo.reload(attempt)
      assert_received {[:nerves_hub, :devices, :update, :reopened], ^ref, _measurements, %{with_update_id: true}}
    end

    # Without an ID it's taken to be about the device's latest attempt.
    test "doesn't reopen the device's latest attempt when it isn't the one named", %{
      attempt: attempt,
      device: device,
      ref: ref
    } do
      expire(attempt)

      :ok =
        FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 40}, update_id: Ecto.UUID.generate())

      assert %{status: :expired} = Repo.reload(attempt)

      assert_received {[:nerves_hub, :devices, :update, :report_ignored], ^ref, _measurements,
                       %{another_in_progress: false}}
    end

    test "doesn't reopen one that ended any other way", %{attempt: attempt, device: device} do
      :ok = FirmwareUpdates.status_update("failed", device.id, %{"reason" => "fwup error"})

      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 40}, update_id: attempt.uuid)

      assert %{status: :failed} = Repo.reload(attempt)
    end

    # Without an ID, an outcome reported with no attempt in progress is kept on
    # an attempt with no firmware. With one, it's about an update the server
    # sent, and there's nothing to keep it on.
    test "never records an attempt with no firmware", %{attempt: attempt, device: device} do
      :ok = FirmwareUpdates.status_update("failed", device.id, %{"reason" => "fwup error"})
      %{updates_blocked_until: blocked_until} = Devices.get_device(device.id)
      logs = AuditLogs.logs_for(device)

      for status <- ["failed", "ignored", "rescheduled"] do
        info = %{"reason" => "busy", "delay_for" => 15}
        :ok = FirmwareUpdates.status_update(status, device.id, info, update_id: Ecto.UUID.generate())
      end

      assert [%{id: id}] = Repo.all(where(DeviceUpdateAttempt, device_id: ^device.id))
      assert id == attempt.id
      assert Devices.get_device(device.id).updates_blocked_until == blocked_until
      assert AuditLogs.logs_for(device) == logs
      assert consecutive_failures(device) == 1
    end

    # Without an ID, `started` is taken to be an archive's download.
    test "reopens it for 'started'", %{attempt: attempt, device: device} do
      expire(attempt)

      :ok = FirmwareUpdates.status_update("started", device.id, %{}, update_id: attempt.uuid)

      assert %{status: :started, ended_at: nil} = Repo.reload(attempt)
    end

    test "ends it with the outcome reported", %{attempt: attempt, device: device} do
      :ok = FirmwareUpdates.status_update("failed", device.id, %{"reason" => "fwup error"}, update_id: attempt.uuid)

      assert %{status: :failed, reason: "fwup error"} = Repo.reload(attempt)
      assert consecutive_failures(device) == 1
    end

    test "names no attempt with an ID that isn't a UUID", %{attempt: attempt, device: device, ref: ref} do
      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 40}, update_id: "not-a-uuid")

      assert %{status: :requested} = Repo.reload(attempt)

      assert_received {[:nerves_hub, :devices, :update, :report_ignored], ^ref, _measurements,
                       %{another_in_progress: true}}
    end

    test "names none with an empty ID", %{attempt: attempt, device: device, ref: ref} do
      expire(attempt)

      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 40}, update_id: "")

      assert %{status: :downloading} = Repo.reload(attempt)
      assert_received {[:nerves_hub, :devices, :update, :reopened], ^ref, _measurements, %{with_update_id: false}}
    end
  end

  describe "resume_update/2" do
    setup %{deployment_group: deployment_group, device: device} do
      {:ok, device} = Devices.update_device(device, %{deployment_id: deployment_group.id})
      {:ok, attempt} = Fixtures.inflight_update(device, deployment_group)

      %{attempt: attempt, device: device}
    end

    test "keeps the attempt named in progress", %{attempt: attempt, device: device} do
      assert :ok = FirmwareUpdates.resume_update(device, attempt.uuid)

      assert %{status: :requested, ended_at: nil} = Repo.reload(attempt)
    end

    test "abandons another attempt in progress", %{attempt: attempt, device: device} do
      assert :ok = FirmwareUpdates.resume_update(device, Ecto.UUID.generate())

      assert %{status: :abandoned, pause_ends_at: %DateTime{}} = Repo.reload(attempt)
    end

    test "reopens the attempt named when it went unanswered", %{attempt: attempt, device: device} do
      expire(attempt)
      ref = :telemetry_test.attach_event_handlers(self(), [[:nerves_hub, :devices, :update, :reopened]])

      assert :ok = FirmwareUpdates.resume_update(device, attempt.uuid)

      assert %{status: :requested, ended_at: nil, pause_ends_at: nil} = Repo.reload(attempt)

      assert_received {_event, ^ref, _measurements, %{report: "joined", outcome: :expired, with_update_id: true}}
    end

    test "leaves an unanswered attempt it doesn't name", %{attempt: attempt, device: device} do
      expire(attempt)

      assert :ok = FirmwareUpdates.resume_update(device, Ecto.UUID.generate())

      assert %{status: :expired} = Repo.reload(attempt)
    end
  end

  describe "the install an update led to" do
    # The fixture device already runs the group's firmware. Joining on it again,
    # from other firmware, records a new install of it, as a join does before
    # the success is recorded.
    setup %{deployment_group: deployment_group, device: device} do
      {:ok, device} = Devices.update_device(device, %{deployment_id: deployment_group.id})
      previous_metadata = %{device.firmware_metadata | uuid: Ecto.UUID.generate()}

      join = fn device ->
        {:ok, device} =
          Devices.update_firmware_metadata(device, Map.from_struct(device.firmware_metadata), :unknown, false)

        {:ok, device} = FirmwareUpdates.firmware_update_successful(device, previous_metadata)
        Repo.get!(DeviceFirmware, device.current_device_firmware_id)
      end

      %{device: device, join: join}
    end

    test "is linked to the attempt that sent it", %{deployment_group: deployment_group, device: device, join: join} do
      {:ok, attempt} = Fixtures.inflight_update(device, deployment_group)

      install = join.(device)

      assert install.update_id == attempt.uuid
      assert Repo.preload(install, :update_attempt).update_attempt.id == attempt.id
    end

    test "is linked to nothing when the device took firmware it wasn't sent", %{device: device, join: join} do
      assert join.(device).update_id == nil
    end

    test "loses its link once the attempt is deleted", %{deployment_group: deployment_group, device: device, join: join} do
      {:ok, attempt} = Fixtures.inflight_update(device, deployment_group)
      install = join.(device)
      age(attempt, :ended_at, day: 400)

      assert FirmwareUpdates.delete_ended_attempts(DateTime.add(DateTime.utc_now(), -365, :day)) == 1

      assert Repo.reload(install).update_id == nil
    end

    # A local update or a revert while the attempt was in progress.
    test "isn't linked when the device joined on other firmware than the attempt sent", %{
      deployment_group: deployment_group,
      device: device
    } do
      {:ok, attempt} = Fixtures.inflight_update(device, deployment_group)
      other = %{Map.from_struct(device.firmware_metadata) | uuid: Ecto.UUID.generate()}

      {:ok, device} = Devices.update_firmware_metadata(device, other, :unknown, false)
      {:ok, _device} = FirmwareUpdates.firmware_update_successful(device, nil)

      assert %{status: :succeeded} = Repo.reload(attempt)
      assert Repo.get!(DeviceFirmware, device.current_device_firmware_id).update_id == nil
    end

    test "isn't linked when the device's current install is of other firmware", %{
      deployment_group: deployment_group,
      device: device
    } do
      {:ok, _attempt} = Fixtures.inflight_update(device, deployment_group)
      other = %{Map.from_struct(device.firmware_metadata) | uuid: Ecto.UUID.generate()}
      {:ok, joined} = Devices.update_firmware_metadata(device, other, :unknown, false)

      # On the attempt's firmware, with the other install as its current one.
      stale = %{device | current_device_firmware_id: joined.current_device_firmware_id}
      {:ok, _device} = FirmwareUpdates.firmware_update_successful(stale, nil)

      assert Repo.get!(DeviceFirmware, joined.current_device_firmware_id).update_id == nil
    end
  end

  # Inserts the deployment group's inflight row the first time this process
  # reads from `devices`, which is the status update reading the device.
  defp record_update_after_the_read(device, deployment_group) do
    test = self()
    handler_id = "record-update-after-the-read-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:nerves_hub, :repo, :query],
      fn _event, _measurements, %{source: source}, _config ->
        if self() == test and source == "devices" do
          :telemetry.detach(handler_id)

          {:ok, _inflight_update} =
            DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)
            |> Repo.insert()
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  # Ends the attempt the way the expiry job does, after 30 minutes of quiet.
  defp expire(attempt) do
    age(attempt, :updated_at, minute: 31)
    assert FirmwareUpdates.expire_inflight_updates() == 1
  end

  defp only_attempt(device), do: Repo.one!(where(DeviceUpdateAttempt, device_id: ^device.id))

  defp consecutive_failures(device), do: Devices.get_device(device.id).consecutive_failed_updates

  # Past the deployment group's default pause after an unanswered update.
  defp after_the_pause(), do: DateTime.add(DateTime.utc_now(:second), 16, :minute)

  # Moves one of the attempt's timestamps back by `ago`.
  defp age(%DeviceUpdateAttempt{id: id}, field, ago) do
    {1, _} =
      DeviceUpdateAttempt
      |> where(id: ^id)
      |> update(set: [{^field, fragment("now() - ?::interval", ^Duration.new!(ago))}])
      |> Repo.update_all([])

    :ok
  end

  defp assert_actor(log, %type{id: id}) do
    assert log.actor_type == type
    assert log.actor_id == id
  end

  defp assert_blocked_for(blocked_until, minutes) do
    expected = DateTime.utc_now() |> DateTime.add(minutes, :minute)

    assert_in_delta DateTime.to_unix(blocked_until), DateTime.to_unix(expected), 5
  end
end
