defmodule NervesHub.Extensions.GeoTest do
  use NervesHub.DataCase, async: true

  import ExUnit.CaptureLog

  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Connections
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
    test "stores the location and tells the device's page", %{state: state, device: device} do
      assert {^state, []} = Geo.handle_in("location:update", @location, state)

      assert location(device) == @location
      assert_receive %Broadcast{event: "location:updated", payload: @location}
    end

    test "stores a resolver's error", %{state: state, device: device} do
      error = %{"error_code" => "HTTP_ERROR", "error_description" => "timeout"}

      Geo.handle_in("location:update", error, state)

      assert location(device) == error
    end

    test "replaces the last location whole", %{state: state, device: device} do
      Geo.handle_in("location:update", @location, state)
      Geo.handle_in("location:update", %{"latitude" => 1.0, "longitude" => 2.0}, state)

      assert location(device) == %{"latitude" => 1.0, "longitude" => 2.0}
    end

    test "drops what jsonb can't hold, keeping the last location, without raising", %{state: state, device: device} do
      Geo.handle_in("location:update", @location, state)
      assert_receive %Broadcast{event: "location:updated"}

      bad_locations = [
        Map.put(@location, "source", "gp\0s"),
        Map.put(@location, "source\0", "gps"),
        Map.put(@location, "source", <<0xFF, 0xFE>>),
        Map.put(@location, 1, "a key that isn't a string"),
        Map.put(@location, "at", ~U[2026-12-07 00:00:00Z]),
        Map.put(@location, "ext", %Msgpax.Ext{type: 1, data: "x"}),
        %Msgpax.Ext{type: 1, data: "x"},
        ~U[2026-12-07 00:00:00Z]
      ]

      for bad <- bad_locations do
        log = capture_log(fn -> assert {^state, []} = Geo.handle_in("location:update", bad, state) end)

        assert log =~ "[Geo] dropped a location"
        refute log =~ "-41.3"
        assert location(device) == @location
        refute_received %Broadcast{event: "location:updated"}
      end
    end

    test "drops a location over 2048 bytes as JSON", %{state: state, device: device} do
      Geo.handle_in("location:update", @location, state)

      # 2048 bytes exactly: {"source":"…"} is 13 bytes around the value.
      fits = %{"source" => String.duplicate("a", 2048 - 13)}
      too_big = %{"source" => String.duplicate("a", 2048 - 12)}

      log = capture_log(fn -> Geo.handle_in("location:update", too_big, state) end)
      assert log =~ ~s(over 2048 bytes, keys ["source"])
      assert location(device) == @location

      Geo.handle_in("location:update", fits, state)
      assert location(device) == fits
    end

    test "drops a location that isn't an object", %{state: state, device: device} do
      Geo.handle_in("location:update", @location, state)

      for bad <- [nil, "here", [1.0, 2.0], 42] do
        capture_log(fn -> assert {^state, []} = Geo.handle_in("location:update", bad, state) end)

        assert location(device) == @location
      end
    end
  end

  defp location(device) do
    Connections.get_latest_for_device(device.id).metadata["location"]
  end
end
