defmodule NervesHub.HealthDetections.UpdateFailuresTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.UpdateFailures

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

  defp scope(user, org), do: user |> Repo.reload!() |> Scope.for_user() |> Scope.put_org(org)

  # A Firmware History run of failures to `uuid`, `from` and `to` minutes ago.
  defp run(key, uuid, from, to, now) do
    %{key: key, target: %{uuid: uuid}, first_at: DateTime.add(now, -from, :minute), at: DateTime.add(now, -to, :minute)}
  end

  # A failing updates detection to `uuid`, opened `minutes` ago.
  defp failing(device, uuid, minutes, now, attrs \\ %{}) do
    detection =
      Fixtures.update_failure_detection_fixture(
        device,
        Map.put(attrs, :started_at, DateTime.add(now, -minutes, :minute))
      )

    detection
    |> Ecto.Changeset.change(metadata: Map.put(detection.metadata, "target", %{"uuid" => uuid, "version" => "2.5.0"}))
    |> Repo.update!()
  end

  describe "for_runs/3" do
    test "puts a confirmed detection under the newest run of its firmware it was open during", context do
      %{owner: owner, org: org, device: device, now: now} = context
      target = Ecto.UUID.generate()
      detection = failing(device, target, 90, now)

      runs = [
        run("other-firmware", Ecto.UUID.generate(), 30, 10, now),
        run("newer", target, 60, 40, now),
        run("older", target, 85, 70, now),
        run("before-it", target, 200, 120, now)
      ]

      assert %{"newer" => %Detection{id: id}} = by_run = UpdateFailures.for_runs(scope(owner, org), device, runs)
      assert id == detection.id
      assert map_size(by_run) == 1
    end

    test "counts a run of an earlier firmware it counted failures to", context do
      %{owner: owner, org: org, device: device, now: now} = context
      earlier = Ecto.UUID.generate()
      detection = failing(device, Ecto.UUID.generate(), 90, now)

      detection
      |> Ecto.Changeset.change(
        metadata: Map.put(detection.metadata, "targets", [%{"uuid" => earlier, "failures" => 3}])
      )
      |> Repo.update!()

      assert %{"earlier" => %Detection{}} =
               UpdateFailures.for_runs(scope(owner, org), device, [run("earlier", earlier, 80, 60, now)])
    end

    test "leaves out a suspected one and one that ended before the run", context do
      %{owner: owner, org: org, device: device, now: now} = context
      target = Ecto.UUID.generate()
      _suspected = failing(device, target, 90, now, %{stage: :suspected, confirmed_at: nil})

      _ended =
        failing(device, target, 300, now, %{
          ended_at: DateTime.add(now, -200, :minute),
          end_reason: :recovered,
          confirmed_at: DateTime.add(now, -250, :minute)
        })

      assert UpdateFailures.for_runs(scope(owner, org), device, [run("run", target, 60, 40, now)]) == %{}
    end

    test "says who dismissed one", %{owner: owner, org: org, device: device, now: now} do
      target = Ecto.UUID.generate()

      failing(device, target, 90, now, %{
        ended_at: DateTime.add(now, -30, :minute),
        end_reason: :dismissed,
        feedback: :expected,
        feedback_by_id: owner.id
      })

      assert %{"run" => %Detection{feedback_by: %{id: id}}} =
               UpdateFailures.for_runs(scope(owner, org), device, [run("run", target, 60, 40, now)])

      assert id == owner.id
    end

    test "is empty for a member who doesn't see the device", %{org: org, device: device, now: now} do
      target = Ecto.UUID.generate()
      failing(device, target, 90, now)

      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})

      assert UpdateFailures.for_runs(scope(member, org), device, [run("run", target, 60, 40, now)]) == %{}
    end
  end

  describe "Detection.confirmed_at_failure/1" do
    test "counts back from the latest failure", %{device: device} do
      # Failures 60, 40, 20 and 5 minutes ago, confirmed 20 minutes ago.
      assert device |> Fixtures.update_failure_detection_fixture() |> Detection.confirmed_at_failure() == 3
    end

    test "is nil once the failure that confirmed it is no longer kept", %{device: device, now: now} do
      failures = for minutes <- [10, 5], do: [now |> DateTime.add(-minutes, :minute) |> DateTime.to_unix(), "failed"]
      detection = Fixtures.update_failure_detection_fixture(device, %{latest: 60.0})

      assert detection
             |> Map.put(:metadata, Map.put(detection.metadata, "failures", failures))
             |> Detection.confirmed_at_failure() == nil
    end

    test "is nil for one not confirmed", %{device: device} do
      detection = Fixtures.update_failure_detection_fixture(device, %{stage: :suspected, confirmed_at: nil})
      assert Detection.confirmed_at_failure(detection) == nil
    end
  end
end
