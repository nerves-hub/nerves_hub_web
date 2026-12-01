defmodule NervesHub.FirmwareUpdatesTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.AuditLogs
  alias NervesHub.Devices
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.Updates
  alias NervesHub.FirmwareUpdates
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments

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
    # committed. Its read then finds no inflight row, and its insert waits on
    # that transaction and collides with the row it commits. The row goes in
    # here between the read and the insert, which is where that commit lands.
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
      assert %{status: :downloading, progress: 10} = FirmwareUpdates.inflight_update_for(device)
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

  # A report with no attempt in progress records one with no firmware. An
  # outcome that nothing else records deletes it rather than keeping it, or a
  # device repeating the pair would leave a row behind each time.
  describe "an outcome reported for an attempt the server never asked for" do
    setup %{device: device} do
      :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 10})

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
