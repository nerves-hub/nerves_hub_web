defmodule NervesHub.HealthDetections.UpdateFailureDetectorTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts.Scope
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Names
  alias NervesHub.HealthDetections.Status
  alias NervesHub.HealthDetections.UpdateFailureDetector
  alias NervesHub.Workers.AnnounceHealthStatus
  alias NervesHub.Workers.RefreshHealthStatus

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    owner = Fixtures.user_fixture()
    org = Fixtures.org_fixture(owner)
    product = Fixtures.product_fixture(owner, org)
    org_key = Fixtures.org_key_fixture(org, owner, tmp_dir)
    running = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "2.4.0"})
    target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "2.5.0"})
    group = Fixtures.deployment_group_fixture(target, %{name: "Production Fleet", user: owner})
    device = Fixtures.device_fixture(org, product, running, %{deployment_id: group.id})

    %{
      owner: owner,
      org: org,
      product: product,
      org_key: org_key,
      running: running,
      target: target,
      group: group,
      device: device,
      now: DateTime.utc_now(:second)
    }
  end

  # One outcome of an update to `target`, `minutes` before `now`.
  defp outcome(device, status, target, running, now, minutes, extra \\ []) do
    UpdateFailureDetector.record(
      device,
      status,
      [
        target_firmware_uuid: target.uuid,
        source_firmware_uuid: running.uuid,
        deployment_id: device.deployment_id,
        timestamp: DateTime.add(now, -minutes, :minute)
      ] ++ extra
    )
  end

  defp detections(device), do: Detection |> where([f], f.device_id == ^device.id) |> order_by(:id) |> Repo.all()

  defp open_detection(device), do: Enum.find(detections(device), &is_nil(&1.ended_at))

  defp health(device), do: Repo.get_by(DeviceHealth, device_id: device.id)

  describe "record/3" do
    test "opens a suspected one at the first failure", ctx do
      :ok = outcome(ctx.device, :failed, ctx.target, ctx.running, ctx.now, 30, reason: "fwup: Unexpected end of input")

      assert %Detection{
               kind: :update_failure,
               key: "firmware_update",
               detector: "update_failure",
               stage: :suspected,
               latest: 1.0,
               confirmed_at: nil
             } = detection = open_detection(ctx.device)

      assert detection.started_at == DateTime.add(ctx.now, -30, :minute)

      assert %{
               target: %{uuid: target_uuid, version: "2.5.0"},
               source: %{version: "2.4.0"},
               how: :failed,
               reason: "fwup: Unexpected end of input",
               deployment_id: group_id,
               counts: %{failed: 1, expired: 0, abandoned: 0, reverted: 0}
             } = Detection.update_failure(detection)

      assert target_uuid == ctx.target.uuid
      assert group_id == ctx.group.id
      assert [{_at, :failed}] = Detection.update_failures(detection)
      assert Names.detection(detection) == "Update to 2.5.0 failed once"

      # Suspected counts for nothing, so there's nothing to announce.
      refute_enqueued(worker: AnnounceHealthStatus)
    end

    test "confirms it at the third failure in a row, which makes the device Warning", ctx do
      for {status, minutes} <- [failed: 30, expired: 20, abandoned: 10] do
        :ok = outcome(ctx.device, status, ctx.target, ctx.running, ctx.now, minutes)
      end

      detection = open_detection(ctx.device)
      assert %Detection{stage: :confirmed, latest: 3.0} = detection
      assert detection.confirmed_at == DateTime.add(ctx.now, -10, :minute)
      assert Names.update_failure(detection, in_a_row: true) == "Update to 2.5.0 failed 3 times in a row"
      assert %{counts: %{failed: 1, expired: 1, abandoned: 1}} = Detection.update_failure(detection)

      assert %DeviceHealth{status: :warning, causes: [%{"kind" => "update_failure", "level" => "warning"}]} =
               health(ctx.device)

      assert_enqueued(worker: AnnounceHealthStatus)
    end

    test "a product's own number confirms it", ctx do
      {:ok, _product} = HealthDetections.save_update_failures(ctx.product, %{confirm_after: 2}, ctx.owner)

      for minutes <- [20, 10], do: :ok = outcome(ctx.device, :failed, ctx.target, ctx.running, ctx.now, minutes)

      assert %Detection{stage: :confirmed, latest: 2.0} = open_detection(ctx.device)
    end

    test "a declined or rescheduled update isn't a failure", ctx do
      :ok = outcome(ctx.device, :ignored, ctx.target, ctx.running, ctx.now, 20)
      :ok = outcome(ctx.device, :rescheduled, ctx.target, ctx.running, ctx.now, 10)

      assert detections(ctx.device) == []
    end

    test "taking firmware ends it as recovered, and the device is no longer Warning", ctx do
      for minutes <- [40, 30, 20], do: :ok = outcome(ctx.device, :failed, ctx.target, ctx.running, ctx.now, minutes)
      :ok = outcome(ctx.device, :succeeded, ctx.target, ctx.running, ctx.now, 10)

      assert [%Detection{end_reason: :recovered, ended_at: ended_at}] = detections(ctx.device)
      assert ended_at == DateTime.add(ctx.now, -10, :minute)
      assert %DeviceHealth{status: :unknown, causes: []} = health(ctx.device)
    end

    test "a new release keeps counting the same run", ctx do
      other = Fixtures.firmware_fixture(ctx.org_key, ctx.product, %{dir: ctx.tmp_dir, version: "2.5.1"})

      :ok = outcome(ctx.device, :failed, ctx.target, ctx.running, ctx.now, 30)
      :ok = outcome(ctx.device, :failed, other, ctx.running, ctx.now, 20)

      assert [detection] = detections(ctx.device)
      assert detection.latest == 2.0
      assert Names.detection(detection) == "Update to 2.5.1 failed twice"

      assert [%{"version" => "2.5.0", "failures" => 1}, %{"version" => "2.5.1", "failures" => 1}] =
               detection.metadata["targets"]
    end

    test "coming back still on its old firmware after it reverted is told apart", ctx do
      {1, _} = Device |> where(id: ^ctx.device.id) |> Repo.update_all(set: [firmware_auto_revert_detected: true])

      for minutes <- [30, 20], do: :ok = outcome(ctx.device, :abandoned, ctx.target, ctx.running, ctx.now, minutes)

      detection = open_detection(ctx.device)
      assert %{how: :reverted, counts: %{reverted: 2, abandoned: 0}} = Detection.update_failure(detection)
      assert Names.update_failure(detection, in_a_row: true) == "Reverted from 2.5.0 twice in a row"
    end

    test "a join saying its firmware reverted never ends one", ctx do
      :ok = outcome(ctx.device, :failed, ctx.target, ctx.running, ctx.now, 30)
      {1, _} = Device |> where(id: ^ctx.device.id) |> Repo.update_all(set: [firmware_auto_revert_detected: true])
      :ok = outcome(ctx.device, :succeeded, ctx.running, ctx.target, ctx.now, 20)

      assert %Detection{latest: 1.0} = open_detection(ctx.device)
    end

    test "counts a device whose join left whether it reverted empty", ctx do
      {1, _} = Device |> where(id: ^ctx.device.id) |> Repo.update_all(set: [firmware_auto_revert_detected: nil])
      :ok = outcome(ctx.device, :failed, ctx.target, ctx.running, ctx.now, 30)

      assert %Detection{latest: 1.0} = open_detection(ctx.device)

      :ok = outcome(ctx.device, :succeeded, ctx.running, ctx.target, ctx.now, 20)
      assert open_detection(ctx.device) == nil
    end

    test "does nothing in a product with failing updates off", ctx do
      {:ok, _product} = HealthDetections.save_update_failures(ctx.product, %{enabled: false}, ctx.owner)
      :ok = outcome(ctx.device, :failed, ctx.target, ctx.running, ctx.now, 30)

      assert detections(ctx.device) == []
    end
  end

  describe "a dismissed one" do
    setup ctx do
      for minutes <- [40, 30, 20], do: :ok = outcome(ctx.device, :failed, ctx.target, ctx.running, ctx.now, minutes)
      scope = %Scope{user: ctx.owner, org: ctx.org, product: ctx.product}
      {:ok, dismissed} = HealthDetections.dismiss(scope, open_detection(ctx.device).id, :expected, "bench unit")
      %{dismissed: dismissed}
    end

    test "stops counting, and writes an Activity entry", ctx do
      assert %Detection{end_reason: :dismissed, cleared_at: nil} = ctx.dismissed
      assert %DeviceHealth{status: :unknown} = health(ctx.device)

      assert [%{kind: :update_failure_dismissed, description: description}] =
               NervesHub.AuditLogs.logs_for(ctx.device) |> Enum.filter(&(&1.kind == :update_failure_dismissed))

      assert description =~ ~s(dismissed failing updates "Update to 2.5.0 failed 3 times")
    end

    test "keeps the device quiet while it's sent the same firmware", ctx do
      :ok = outcome(ctx.device, :failed, ctx.target, ctx.running, ctx.now, 10)

      assert [%Detection{end_reason: :dismissed, cleared_at: nil}] = detections(ctx.device)
    end

    test "opens a new one once it's sent different firmware", ctx do
      other = Fixtures.firmware_fixture(ctx.org_key, ctx.product, %{dir: ctx.tmp_dir, version: "2.5.1"})
      :ok = outcome(ctx.device, :failed, other, ctx.running, ctx.now, 10)

      assert [%Detection{end_reason: :dismissed, cleared_at: cleared_at}, %Detection{stage: :suspected}] =
               detections(ctx.device)

      assert cleared_at
    end

    test "is cleared once the device takes firmware", ctx do
      :ok = outcome(ctx.device, :succeeded, ctx.target, ctx.running, ctx.now, 10)
      :ok = outcome(ctx.device, :failed, ctx.target, ctx.running, ctx.now, 5)

      assert [%Detection{end_reason: :dismissed, cleared_at: %DateTime{}}, %Detection{stage: :suspected}] =
               detections(ctx.device)
    end
  end

  describe "save_update_failures/3" do
    test "turning it off ends the open ones and clears the dismissed, and refreshes status", ctx do
      for minutes <- [40, 30, 20], do: :ok = outcome(ctx.device, :failed, ctx.target, ctx.running, ctx.now, minutes)

      {:ok, product} = HealthDetections.save_update_failures(ctx.product, %{enabled: false}, ctx.owner)

      refute product.update_failures.enabled
      assert [%Detection{end_reason: :switched_off}] = detections(ctx.device)
      assert_enqueued(worker: RefreshHealthStatus, args: %{product_id: ctx.product.id})
    end

    test "refuses a number outside 2 to 20", ctx do
      assert {:error, %Ecto.Changeset{}} =
               HealthDetections.save_update_failures(ctx.product, %{confirm_after: 1}, ctx.owner)
    end
  end

  describe "reset_settled/1" do
    setup ctx do
      for minutes <- [40, 30, 20], do: :ok = outcome(ctx.device, :failed, ctx.target, ctx.running, ctx.now, minutes)
      :ok
    end

    test "keeps one while its group still has firmware for it", ctx do
      assert UpdateFailureDetector.reset_settled(ctx.now) == 0
      assert %Detection{} = open_detection(ctx.device)
    end

    test "ends one whose device left its group", ctx do
      {1, _} = Device |> where(id: ^ctx.device.id) |> Repo.update_all(set: [deployment_id: nil])

      assert UpdateFailureDetector.reset_settled(ctx.now) == 1
      assert [%Detection{end_reason: :reset}] = detections(ctx.device)
      assert %DeviceHealth{status: :unknown, causes: []} = health(ctx.device)
    end

    test "ends one whose group's release is the firmware the device runs", ctx do
      back = Fixtures.deployment_group_fixture(ctx.running, %{name: "Rolled back", user: ctx.owner})
      {1, _} = Device |> where(id: ^ctx.device.id) |> Repo.update_all(set: [deployment_id: back.id])

      {1, _} =
        Detection
        |> where([f], f.device_id == ^ctx.device.id)
        |> update([f],
          set: [metadata: fragment("jsonb_set(?, '{deployment_id}', to_jsonb(?::bigint))", f.metadata, ^back.id)]
        )
        |> Repo.update_all([])

      assert UpdateFailureDetector.reset_settled(ctx.now) == 1
    end

    test "keeps one from an update sent by hand", ctx do
      manual = Fixtures.device_fixture(ctx.org, ctx.product, ctx.running)
      :ok = outcome(manual, :failed, ctx.target, ctx.running, ctx.now, 10)

      {1, _} = Device |> where(id: ^ctx.device.id) |> Repo.update_all(set: [deployment_id: nil])

      assert UpdateFailureDetector.reset_settled(ctx.now) == 1
      assert %Detection{} = open_detection(manual)
    end
  end

  describe "announcing" do
    test "a queued change is announced as it was saved", ctx do
      for minutes <- [40, 30, 20], do: :ok = outcome(ctx.device, :failed, ctx.target, ctx.running, ctx.now, minutes)

      assert [%{args: %{"changes" => [change]}}] = all_enqueued(worker: AnnounceHealthStatus)

      assert {%{device_id: device_id}, %DeviceHealth{status: :warning, causes: [_]}, nil} =
               Status.change_from_args(change)

      assert device_id == ctx.device.id

      assert :ok = perform_job(AnnounceHealthStatus, %{"changes" => [change]})
    end
  end
end
