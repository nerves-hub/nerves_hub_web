defmodule NervesHub.Extensions.GeoTest do
  use NervesHub.DataCase, async: true

  import ExUnit.CaptureLog

  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.DeviceLocation
  alias NervesHub.Devices.PubSub
  alias NervesHub.Extensions.Geo
  alias NervesHub.Extensions.State
  alias NervesHub.Fixtures
  alias Phoenix.Socket.Broadcast

  @location %{"latitude" => -41.3159, "longitude" => 174.8185, "source" => "geoip", "accuracy" => 20}

  setup do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user)
    firmware = Fixtures.firmware_fixture(org_key, product)
    device = Fixtures.device_fixture(org, product, firmware)

    {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
    :ok = Connections.device_connected(connection.id)

    device_info = %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: org.id,
      product_id: product.id,
      connection_ref: connection.id
    }

    :ok = PubSub.subscribe(device.id)

    %{state: State.new(device_info), device: device}
  end

  describe "handle_in/3 location:update" do
    test "records the location and tells the device's page", %{state: state, device: device} do
      assert {^state, []} = Geo.handle_in("location:update", @location, state)

      assert %DeviceLocation{latitude: -41.3159, longitude: 174.8185, source: "geoip", accuracy: 20.0} =
               location(device)

      assert_receive %Broadcast{event: "location:updated", payload: %{}}
    end

    test "records a resolver's error, keeping the last location", %{state: state, device: device} do
      Geo.handle_in("location:update", @location, state)
      Geo.handle_in("location:update", %{"error_code" => "HTTP_ERROR", "error_description" => "timeout"}, state)

      assert %DeviceLocation{latitude: -41.3159, error_code: "HTTP_ERROR", error_description: "timeout"} =
               location(device)
    end

    test "keeps what it can use of a report PostgreSQL couldn't store whole", %{state: state, device: device} do
      for bad <- [
            Map.put(@location, "source", "gp\0s"),
            Map.put(@location, "source\0", "gps"),
            Map.put(@location, "source", <<0xFF, 0xFE>>),
            Map.put(@location, 1, "a key that isn't a string"),
            Map.put(@location, "at", ~U[2026-12-07 00:00:00Z]),
            Map.put(@location, "ext", %Msgpax.Ext{type: 1, data: "x"})
          ] do
        assert {^state, []} = Geo.handle_in("location:update", bad, state)

        assert %DeviceLocation{latitude: -41.3159, longitude: 174.8185, error_code: nil} = location(device)
      end
    end

    test "records a report that isn't an object as an invalid location", %{state: state, device: device} do
      Geo.handle_in("location:update", @location, state)

      for bad <- [nil, "here", [1.0, 2.0], 42, %Msgpax.Ext{type: 1, data: "x"}, ~U[2026-12-07 00:00:00Z]] do
        assert {^state, []} = Geo.handle_in("location:update", bad, state)

        assert %DeviceLocation{latitude: -41.3159, error_code: "INVALID_LOCATION"} = location(device)
      end
    end

    test "cuts long text rather than storing it whole", %{state: state, device: device} do
      Geo.handle_in("location:update", Map.put(@location, "source", String.duplicate("a", 5000)), state)

      assert location(device).source == String.duplicate("a", 255)
    end

    test "logs no more than that it failed when the device is gone", %{state: state, device: device} do
      {:ok, _} = Repo.delete(device)

      log = capture_log(fn -> assert {^state, []} = Geo.handle_in("location:update", @location, state) end)

      assert log =~ "[Geo] couldn't record the location"
      refute log =~ "-41.3"
      refute_received %Broadcast{event: "location:updated"}
    end
  end

  defp location(device), do: Repo.get_by!(DeviceLocation, device_id: device.id)
end
