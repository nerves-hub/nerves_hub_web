defmodule NervesHub.HealthDetections.FlappingDetectorTest do
  # Every read is scoped to the test's own product, so connection history
  # other tests leave in ClickHouse never reaches it.
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts.Scope
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Extensions.PubSub, as: ExtensionsPubSub
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.FlappingDetector
  alias Phoenix.Socket.Broadcast

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    owner = Fixtures.user_fixture()
    org = Fixtures.org_fixture(owner)
    product = Fixtures.product_fixture(owner, org)
    org_key = Fixtures.org_key_fixture(org, owner, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    %{owner: owner, org: org, product: product, firmware: firmware, device: device, now: DateTime.utc_now(:second)}
  end

  # A connection of `device` that lasted a minute and dropped `minutes` before `now`.
  defp drop(device, now, minutes, extra \\ [network_interface: "wifi"]) do
    at = now |> DateTime.add(-round(minutes * 60), :second) |> usec()
    Fixtures.connection_history_fixture(device, DateTime.add(at, -1, :minute), at, extra)
  end

  # Connection times are kept to the microsecond.
  defp usec(%DateTime{} = at), do: %{at | microsecond: {0, 6}}

  defp open_detections(product) do
    Detection
    |> where([f], f.product_id == ^product.id and is_nil(f.ended_at))
    |> Repo.all()
  end

  describe "check/2" do
    test "suspects a device that dropped three times within an hour", %{product: product, device: device, now: now} do
      # Fourteen drops over the week before: two a day.
      for day <- 0..6, hour <- [3, 9], do: drop(device, now, day * 1_440 + hour * 60)
      for minutes <- [40, 30, 20], do: drop(device, now, minutes)

      assert {:ok, %{raised: 1}} = FlappingDetector.check(product.id, now)

      assert [detection] = open_detections(product)

      assert %Detection{
               kind: :flapping,
               key: "connection",
               detector: "flapping",
               stage: :suspected,
               latest: 3.0,
               typical: 2.0,
               metadata: %{"interface" => "wifi", "drops" => [_, _, _]}
             } = detection

      assert detection.device_id == device.id
      assert detection.started_at == DateTime.add(now, -40, :minute)
      assert detection.detected_at == DateTime.add(now, -20, :minute)
      assert detection.last_outside_at == DateTime.add(now, -20, :minute)
    end

    test "leaves planned drops out", %{product: product, device: device, now: now} do
      for minutes <- [40, 30, 20], do: drop(device, now, minutes, reason: :rebooting)
      for minutes <- [35, 25], do: drop(device, now, minutes, reason: :deep_sleep)

      assert {:ok, %{raised: 0}} = FlappingDetector.check(product.id, now)
      assert open_detections(product) == []
    end

    test "raises nothing from drops too far apart", %{product: product, device: device, now: now} do
      for minutes <- [170, 100, 20], do: drop(device, now, minutes)

      assert {:ok, %{raised: 0}} = FlappingDetector.check(product.id, now)
    end

    test "judges with the product's numbers", %{owner: owner, product: product, device: device, now: now} do
      {:ok, product} = HealthDetections.save_flapping(product, %{drops: 4}, owner)
      for minutes <- [40, 30, 20], do: drop(device, now, minutes)

      assert {:ok, %{raised: 0}} = FlappingDetector.check(product.id, now)

      drop(device, now, 10)
      assert {:ok, %{raised: 1}} = FlappingDetector.check(product.id, now)
    end

    test "does nothing in a product with flapping off", %{owner: owner, product: product, device: device, now: now} do
      {:ok, product} = HealthDetections.save_flapping(product, %{enabled: false}, owner)
      for minutes <- [40, 30, 20], do: drop(device, now, minutes)

      assert {:ok, %{raised: 0}} = FlappingDetector.check(product.id, now)
    end

    test "is not found for a deleted product", %{product: product} do
      Repo.update!(Ecto.Changeset.change(product, deleted_at: DateTime.utc_now(:second)))

      assert FlappingDetector.check(product.id) == {:error, :not_found}
    end

    test "counts new drops into an open one", %{product: product, device: device, now: now} do
      for minutes <- [40, 30, 20], do: drop(device, now, minutes)
      assert {:ok, %{raised: 1}} = FlappingDetector.check(product.id, now)

      later = DateTime.add(now, 10, :minute)
      for minutes <- [8, 3], do: drop(device, later, minutes, network_interface: "cellular")

      assert {:ok, %{raised: 0, updated: 1}} = FlappingDetector.check(product.id, later)
      assert [detection] = open_detections(product)
      assert detection.latest == 5.0
      assert detection.peak == 5.0
      assert detection.last_outside_at == DateTime.add(later, -3, :minute)
      assert %{"interface" => "cellular", "drops" => [_, _, _, _, _]} = detection.metadata

      # Nothing new: nothing written.
      assert {:ok, %{updated: 0}} = FlappingDetector.check(product.id, later)
    end

    test "confirms one still dropping when it's due", %{product: product, device: device, now: now} do
      for minutes <- [40, 30, 20], do: drop(device, now, minutes)
      assert {:ok, %{raised: 1}} = FlappingDetector.check(product.id, now)

      # Raised 20 minutes before `now`, so due 70 minutes after it.
      due = DateTime.add(now, 70, :minute)
      drop(device, due, 15)

      assert {:ok, %{confirmed: 1}} = FlappingDetector.check(product.id, due)
      assert [%Detection{stage: :confirmed, confirmed_at: ^due}] = open_detections(product)
    end

    test "makes its device Warning once it confirms one, and lets it go when it ends", %{
      product: product,
      device: device,
      now: now
    } do
      for minutes <- [40, 30, 20], do: drop(device, now, minutes)
      assert {:ok, %{raised: 1}} = FlappingDetector.check(product.id, now)
      # Suspected doesn't count.
      assert Repo.get_by(DeviceHealth, device_id: device.id) == nil

      due = DateTime.add(now, 70, :minute)
      drop(device, due, 15)
      :ok = ExtensionsPubSub.subscribe_reports(device.id)

      assert {:ok, %{confirmed: 1}} = FlappingDetector.check(product.id, due)
      assert_receive %Broadcast{event: "health_check_report"}

      assert %DeviceHealth{status: :warning, causes: [%{"kind" => "flapping"}]} =
               Repo.get_by(DeviceHealth, device_id: device.id)

      held = DateTime.add(due, 5, :minute)
      Fixtures.device_connection_fixture(device, %{established_at: usec(DateTime.add(held, -121, :minute))})

      assert {:ok, %{ended: 1}} = FlappingDetector.check(product.id, held)
      assert_receive %Broadcast{event: "health_check_report"}
      assert %DeviceHealth{status: :unknown, causes: []} = Repo.get_by(DeviceHealth, device_id: device.id)
    end

    test "ends one that stopped dropping before it was due", %{product: product, device: device, now: now} do
      for minutes <- [40, 30, 20], do: drop(device, now, minutes)
      assert {:ok, %{raised: 1}} = FlappingDetector.check(product.id, now)

      due = DateTime.add(now, 70, :minute)

      assert {:ok, %{ended: 1, confirmed: 0}} = FlappingDetector.check(product.id, due)
      assert open_detections(product) == []

      assert [%Detection{stage: :suspected, end_reason: :recovered, ended_at: ^due}] =
               Repo.all(where(Detection, product_id: ^product.id))
    end

    test "ends one once the device has held a connection for the hold", %{product: product, device: device} do
      now = DateTime.utc_now(:second)
      detection = Fixtures.flapping_detection_fixture(device)
      Fixtures.device_connection_fixture(device, %{established_at: usec(DateTime.add(now, -121, :minute))})

      assert {:ok, %{ended: 1}} = FlappingDetector.check(product.id, now)
      assert %Detection{end_reason: :recovered, stage: :confirmed} = Repo.reload(detection)
    end

    test "keeps one open while the device is offline, or hasn't held long enough", %{product: product} = context do
      offline = Fixtures.device_fixture(context.org, product, context.firmware)
      short = Fixtures.device_fixture(context.org, product, context.firmware)
      now = DateTime.utc_now(:second)

      Fixtures.flapping_detection_fixture(offline)
      Fixtures.flapping_detection_fixture(short)

      Fixtures.device_connection_fixture(offline, %{
        status: :disconnected,
        established_at: usec(DateTime.add(now, -1, :day)),
        disconnected_at: usec(DateTime.add(now, -1, :minute))
      })

      Fixtures.device_connection_fixture(short, %{established_at: usec(DateTime.add(now, -119, :minute))})

      assert {:ok, %{ended: 0}} = FlappingDetector.check(product.id, now)
      assert length(open_detections(product)) == 2
    end

    test "raises nothing again from the burst that raised one that ended", %{product: product, device: device} do
      now = DateTime.utc_now(:second)
      for minutes <- [40, 30, 20], do: drop(device, now, minutes)
      assert {:ok, %{raised: 1}} = FlappingDetector.check(product.id, now)

      [detection] = open_detections(product)
      Repo.update!(Ecto.Changeset.change(detection, ended_at: now, end_reason: :recovered))

      assert {:ok, %{raised: 0}} = FlappingDetector.check(product.id, now)

      later = DateTime.add(now, 5, :minute)
      for seconds <- [100, 60, 20], do: drop(device, later, seconds / 60)
      assert {:ok, %{raised: 1}} = FlappingDetector.check(product.id, later)
    end

    test "keeps a dismissed device quiet until it settles", %{owner: owner, org: org, product: product, device: device} do
      now = DateTime.utc_now(:second)
      detection = Fixtures.flapping_detection_fixture(device)
      scope = owner |> Repo.reload!() |> Scope.for_user() |> Scope.put_org(org)

      assert {:ok, %Detection{end_reason: :dismissed}} = HealthDetections.dismiss(scope, detection.id, :expected, nil)

      for minutes <- [12, 8, 4], do: drop(device, now, minutes)
      assert {:ok, %{raised: 0, cleared: 0}} = FlappingDetector.check(product.id, now)

      # Settled: it's held one connection for the hold since.
      Fixtures.device_connection_fixture(device, %{established_at: usec(DateTime.add(now, -3, :hour))})
      assert {:ok, %{raised: 0, cleared: 1}} = FlappingDetector.check(product.id, now)
      assert %Detection{cleared_at: ^now} = Repo.reload(detection)

      # Only drops after it settled count toward another.
      later = DateTime.add(now, 10, :minute)
      for minutes <- [8, 6, 4], do: drop(device, later, minutes)
      assert {:ok, %{raised: 1}} = FlappingDetector.check(product.id, later)
    end

    test "raises nothing for a device that left the product", %{
      org: org,
      owner: owner,
      product: product,
      device: device
    } do
      now = DateTime.utc_now(:second)
      for minutes <- [40, 30, 20], do: drop(device, now, minutes)

      other = Fixtures.product_fixture(owner, org, %{name: "other"})
      {:ok, _moved} = NervesHub.Devices.move(device, other, owner)

      assert {:ok, %{raised: 0}} = FlappingDetector.check(product.id, now)
    end
  end
end
