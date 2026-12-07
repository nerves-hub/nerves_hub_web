defmodule NervesHub.Extensions.ComponentsTest do
  @moduledoc """
  The components extension: asking for the set, taking it, and what the
  platform does when it has to drop one.

  Storage is `NervesHub.Devices.ComponentsTest`'s subject; this is about the
  protocol around it.
  """

  use NervesHub.DataCase, async: false

  alias NervesHub.AnalyticsRepo
  alias NervesHub.ComponentUpdates.ComponentStatus
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Components, as: Store
  alias NervesHub.Extensions.Components
  alias NervesHub.Extensions.State
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.Repo

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    device_info = %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id
    }

    AnalyticsRepo.query!("TRUNCATE TABLE device_component_history")
    on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_component_history") end)

    %{
      user: user,
      org: org,
      product: product,
      firmware: firmware,
      device: device,
      device_info: device_info,
      state: State.new(device_info)
    }
  end

  @mcu %{"namespace" => "mcu", "vendor" => "raspberrypi", "model" => "rp2350", "serial" => "e6614c311b4a2c2f"}
  @lock %{"namespace" => "zwave", "vendor" => "0129", "model" => "lock", "serial" => "a", "versions" => %{}}

  test "asks for the whole set as it attaches", %{state: state} do
    assert {_state, [{:push, "components:sync", %{}} | _list]} = Components.attach(state)
  end

  test "stores a snapshot", %{device: device, state: state} do
    {_state, []} = Components.handle_in("snapshot", %{"components" => [@mcu]}, state)

    assert [%{namespace: "mcu", model: "rp2350"}] = Store.list_for_device(device)
  end

  test "a rejected snapshot changes nothing, and costs no token", %{device: device, state: state} do
    {_state, []} = Components.handle_in("snapshot", %{"components" => [@mcu]}, state)
    {_state, []} = Components.handle_in("snapshot", %{"components" => [@mcu, %{"namespace" => "mcu"}]}, state)

    assert [%{listed: true}] = Store.list_for_device(device)
  end

  test "a snapshot over the limit schedules one sync", %{state: state} do
    snapshot = %{"components" => [@mcu]}

    {state, []} = Components.handle_in("snapshot", snapshot, state)
    {state, []} = Components.handle_in("snapshot", snapshot, state)
    {state, []} = Components.handle_in("snapshot", snapshot, state)

    resync_ms = Components.resync_delay_ms()
    {state, [{:start_timer, :resync, ^resync_ms}]} = Components.handle_in("snapshot", snapshot, state)
    {state, []} = Components.handle_in("snapshot", snapshot, state)

    assert {_state, [{:cancel_timer, :resync}, {:push, "components:sync", %{}}]} =
             Components.handle_info(:resync, state)
  end

  test "a request from the web UI asks the device to look again", %{state: state} do
    assert {^state, [{:push, "components:sync", %{"refresh" => true}}]} = Components.handle_info(:refresh, state)
  end

  test "an event the contract doesn't have is ignored", %{state: state} do
    assert {^state, []} = Components.handle_in("added", @mcu, state)
  end

  describe "readings and state" do
    setup %{state: state} do
      {state, []} = Components.handle_in("snapshot", %{"components" => [@mcu]}, state)
      %{state: state}
    end

    defp readings(serial) do
      %{
        "reports" => [
          %{
            "namespace" => "mcu",
            "serial" => serial,
            "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
            "metrics" => %{"voltage" => 5.02}
          }
        ]
      }
    end

    defp lock_change(serial, value \\ "unlocked") do
      %{"namespace" => "mcu", "serial" => serial, "state" => "lock", "value" => value}
    end

    test "stores readings", %{device: device, state: state} do
      {_state, []} = Components.handle_in("readings", readings(@mcu["serial"]), state)

      assert [%{readings: %{"voltage" => %{"value" => 5.02}}}] = Store.list_for_device(device)
    end

    test "stores a state change", %{device: device, state: state} do
      {_state, []} = Components.handle_in("state", lock_change(@mcu["serial"]), state)

      assert [%{state: %{"lock" => %{"value" => "unlocked"}}}] = Store.list_for_device(device)
    end

    test "an unknown component asks for the set, at most once every thirty seconds", %{state: state} do
      {state, [{:push, "components:sync", %{}}]} = Components.handle_in("readings", readings("unknown"), state)
      {state, []} = Components.handle_in("state", lock_change("unknown"), state)

      # Thirty seconds on, it may ask again.
      state = State.assign(state, :unknown_synced_at, State.get(state, :unknown_synced_at) - 30_000)
      assert {_state, [{:push, "components:sync", %{}}]} = Components.handle_in("state", lock_change("unknown"), state)
    end

    test "readings over the limit are dropped", %{device: device, state: state} do
      # Emptied straight before the message rather than by sending five, which
      # a slow runner can take long enough over for the bucket to refill.
      Stream.repeatedly(fn -> Components.allow_readings?(state.device_info) end) |> Enum.find(&(not &1))

      {_state, []} = Components.handle_in("readings", readings(@mcu["serial"]), state)

      assert [%{readings: readings}] = Store.list_for_device(device)
      assert readings == %{}
    end

    test "a state change over the limit schedules a sync", %{state: state} do
      state =
        Enum.reduce(1..20, state, fn i, state ->
          {state, []} = Components.handle_in("state", lock_change(@mcu["serial"], "v#{i}"), state)
          state
        end)

      resync_ms = Components.resync_delay_ms()

      assert {_state, [{:start_timer, :resync, ^resync_ms}]} =
               Components.handle_in("state", lock_change(@mcu["serial"], "v21"), state)
    end

    test "a malformed state change is logged and ignored", %{state: state} do
      assert {^state, []} = Components.handle_in("state", lock_change(@mcu["serial"], ""), state)
    end
  end

  describe "updates" do
    setup %{user: user, org: org, product: product, firmware: firmware} do
      deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user, is_active: true})
      device = Fixtures.device_fixture(org, product, firmware, %{deployment_id: deployment_group.id})
      Fixtures.device_components_fixture(device, [@lock])

      artifact =
        Fixtures.component_artifact_fixture(product, user, %{namespace: "zwave", vendor: "0129", model: "lock"}, %{
          "version" => "2.2.2"
        })

      {:ok, _} =
        ManagedDeployments.create_deployment_release(deployment_group, firmware, nil, user, %{},
          component_artifacts: [artifact]
        )

      device_info = %DeviceInfo{device_id: device.id, org_id: org.id, product_id: product.id}

      %{device: device, device_info: device_info, state: State.new(device_info)}
    end

    test "sends the release's artifacts as it attaches", %{state: state} do
      assert {_state, [{:push, "components:target_versions", %{"artifacts" => [%{"version" => "2.2.2"}]}}]} =
               attach_and_send(state)
    end

    test "sends nothing more to a device not in a group", %{device: device, state: state} do
      {:ok, _} = device |> Ecto.Changeset.change(deployment_id: nil) |> Repo.update()

      assert {_state, []} = attach_and_send(state)
    end

    test "answers a request for the list once a minute", %{state: state} do
      assert {state, [{:push, "components:target_versions", _}]} =
               Components.handle_in("request_target_versions", %{}, state)

      assert {_state, []} = Components.handle_in("request_target_versions", %{}, state)
    end

    test "a release or a resume sends the list after a moment, once", %{state: state} do
      window = Components.target_versions_window_ms()

      {state, [{:send_after, :push_target_versions, delay}]} = Components.handle_info(:send_target_versions, state)
      assert delay in 0..window

      {state, []} = Components.handle_info(:send_target_versions, state)

      assert {state, [{:push, "components:target_versions", _}]} = Components.handle_info(:push_target_versions, state)
      assert {_state, [{:send_after, :push_target_versions, _}]} = Components.handle_info(:send_target_versions, state)
    end

    test "records how an update is going", %{state: state} do
      {state, [{:push, _, %{"artifacts" => [%{"update_id" => update_id}]}}]} = attach_and_send(state)

      status = %{"update_id" => update_id, "serial" => @lock["serial"], "status" => "installing", "progress" => 10}
      {_state, []} = Components.handle_in("update_status", status, state)

      assert %{status: :installing, progress: 10} = Repo.one!(ComponentStatus)
    end

    test "progress and the statuses a device never drops have buckets of their own", %{state: state} do
      {state, [{:push, _, %{"artifacts" => [%{"update_id" => update_id}]}}]} = attach_and_send(state)
      downloading = %{"update_id" => update_id, "serial" => @lock["serial"], "status" => "downloading"}
      installed = %{downloading | "status" => "installed"}

      drain(fn -> Components.allow_status?(state.device_info, downloading) end)
      {_state, []} = Components.handle_in("update_status", downloading, state)
      assert Repo.aggregate(ComponentStatus, :count) == 0

      {_state, []} = Components.handle_in("update_status", installed, state)
      assert %{status: :installed} = Repo.one!(ComponentStatus)

      # A device sending them in a loop still runs out.
      drain(fn -> Components.allow_status?(state.device_info, installed) end)
      retrying = Map.merge(installed, %{"status" => "retrying", "reason" => "download_failed"})
      {_state, []} = Components.handle_in("update_status", retrying, state)
      assert %{status: :installed} = Repo.one!(ComponentStatus)
    end

    test "sends the list as it attaches three times a minute, however the device joins", %{state: state} do
      # Each join starts from fresh state, as `state` is here.
      for _join <- 1..3 do
        assert {_state, [{:push, _, _}]} = attach_and_send(state)
      end

      assert {state, [{:push, "components:sync", %{}}]} = Components.attach(state)

      # Asking has a bucket of its own.
      assert {_state, [{:push, "components:target_versions", _}]} =
               Components.handle_in("request_target_versions", %{}, state)
    end

    test "settles an installed update from the next snapshot", %{state: state} do
      {state, [{:push, _, %{"artifacts" => [%{"update_id" => update_id}]}}]} = attach_and_send(state)

      status = %{"update_id" => update_id, "serial" => @lock["serial"], "status" => "installed"}
      {state, []} = Components.handle_in("update_status", status, state)

      lock = Map.put(@lock, "versions", %{"firmware" => "2.2.2"})
      {_state, []} = Components.handle_in("snapshot", %{"components" => [lock]}, state)

      assert %{outcome: :done} = Repo.one!(ComponentStatus)
    end
  end

  # Attaches, then runs the tick that sends the list. Attaching only asks for
  # it, so a failure to read the list can't take the channel down.
  defp attach_and_send(state) do
    {state, [{:push, "components:sync", %{}}, {:tick, :push_target_versions}]} = Components.attach(state)
    Components.handle_info(:push_target_versions, state)
  end

  # Spends a bucket, giving up after more hits than any bucket holds.
  defp drain(allow?), do: Enum.find(1..2_000, &(not allow?.() or &1 == 2_000))
end
