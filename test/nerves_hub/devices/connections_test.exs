defmodule NervesHub.Devices.ConnectionsTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Devices.PubSub
  alias NervesHub.Devices.ReportedMetadata
  alias NervesHub.Fixtures
  alias Phoenix.Socket.Broadcast

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    {:ok, %{org: org, device: device, product: product, firmware: firmware}}
  end

  describe "connection lifecycle" do
    test "returns nil when device never connected", %{device: device} do
      refute Connections.get_latest_for_device(device.id)
    end

    test "records the address the device connected from", %{device: device} do
      assert {:ok, %DeviceConnection{}} =
               Connections.device_connecting(device.org_id, device.product_id, device.id, "203.0.113.7")

      assert %DeviceConnection{ip_address: "203.0.113.7"} = Connections.get_latest_for_device(device.id)
    end

    test "records no address when the socket couldn't tell us one", %{device: device} do
      assert {:ok, %DeviceConnection{}} =
               Connections.device_connecting(device.org_id, device.product_id, device.id)

      assert %DeviceConnection{ip_address: nil} = Connections.get_latest_for_device(device.id)
    end

    test "replaces the address when a device reconnects from somewhere else", %{device: device} do
      {:ok, _connection} =
        Connections.device_connecting(device.org_id, device.product_id, device.id, "203.0.113.7")

      {:ok, _connection} =
        Connections.device_connecting(device.org_id, device.product_id, device.id, "198.51.100.2")

      assert %DeviceConnection{ip_address: "198.51.100.2"} = Connections.get_latest_for_device(device.id)
    end

    test "keeps when the device last sent its components", %{device: device} do
      reported_at = ~U[2026-12-22 10:00:00.000000Z]
      {:ok, _} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      Repo.update_all(DeviceConnection, set: [components_reported_at: reported_at])

      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)

      assert %{id: id, components_reported_at: ^reported_at} = Connections.get_latest_for_device(device.id)
      assert id == connection.id
    end

    test "records the client library the device connected with", %{device: device} do
      assert {:ok, %DeviceConnection{lib: "nerves_hub_link", lib_version: "2.13.0"}} =
               Connections.device_connecting(device.org_id, device.product_id, device.id, nil, %{
                 lib: "nerves_hub_link",
                 lib_version: "2.13.0"
               })

      assert %DeviceConnection{lib: "nerves_hub_link", lib_version: "2.13.0"} =
               Connections.get_latest_for_device(device.id)
    end

    test "records an unknown client library when a reconnect doesn't name one", %{device: device} do
      {:ok, _connection} =
        Connections.device_connecting(device.org_id, device.product_id, device.id, nil, %{
          lib: "nerves_hub_link",
          lib_version: "2.13.0"
        })

      {:ok, _connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)

      assert %DeviceConnection{lib: nil, lib_version: nil} = Connections.get_latest_for_device(device.id)
    end

    test "transitions through connecting -> connected -> disconnected states", %{device: device} do
      topic = "internal:device:#{device.id}"
      PubSub.subscribe(device.id)

      assert {:ok, %DeviceConnection{id: ref, status: :connecting}} =
               Connections.device_connecting(device.org_id, device.product_id, device.id)

      assert %DeviceConnection{status: :connecting} = Connections.get_latest_for_device(device.id)
      assert_receive %Broadcast{topic: ^topic, event: "connection:change", payload: %{status: "connecting"}}, 500

      assert :ok = Connections.device_connected(ref)
      assert %DeviceConnection{status: :connected} = Connections.get_latest_for_device(device.id)
      assert_receive %Broadcast{topic: ^topic, event: "connection:change", payload: %{status: "online"}}, 500

      assert :ok = Connections.device_disconnected(ref)

      assert %DeviceConnection{status: :disconnected, disconnected_at: disconnected_at} =
               Connections.get_latest_for_device(device.id)

      refute is_nil(disconnected_at)
      assert_receive %Broadcast{topic: ^topic, event: "connection:change", payload: %{status: "offline"}}, 500
    end
  end

  describe "device_heartbeat/2" do
    test "updates last_seen_at and broadcasts heartbeat event", %{device: device} do
      topic = "internal:device:#{device.id}"
      PubSub.subscribe(device.id)

      assert {:ok, %DeviceConnection{id: connection_id, last_seen_at: first_seen_at} = connection} =
               Connections.device_connecting(device.org_id, device.product_id, device.id)

      assert_receive %Broadcast{topic: ^topic, event: "connection:change", payload: %{status: "connecting"}}, 500

      assert :ok = Connections.device_connected(connection_id)

      assert_receive %Broadcast{topic: ^topic, event: "connection:change", payload: %{status: "online"}}, 500

      Connections.device_heartbeat(connection_id)

      assert_receive %Broadcast{topic: ^topic, event: "connection:heartbeat"}, 500

      %DeviceConnection{id: ^connection_id, last_seen_at: last_seen_at, status: :connected} =
        Repo.reload(connection)

      assert DateTime.after?(last_seen_at, first_seen_at)
      assert %DeviceConnection{status: :connected} = Connections.get_latest_for_device(device.id)
    end
  end

  describe "device_leaving/3" do
    setup %{device: device} do
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)

      {:ok, %{connection: connection, wake_at: DateTime.add(DateTime.utc_now(), 5, :minute)}}
    end

    test "records the reason and wake time, and leaves the connection open", %{
      device: device,
      connection: connection,
      wake_at: wake_at
    } do
      PubSub.subscribe(device.id)
      topic = "internal:device:#{device.id}"

      assert :ok = Connections.device_leaving(connection.id, :deep_sleep, wake_at)

      # The device page reads the connection again on a heartbeat.
      assert_receive %Broadcast{topic: ^topic, event: "connection:heartbeat"}, 500

      assert %DeviceConnection{status: :connected, disconnected_reason: :deep_sleep, expected_wake_at: ^wake_at} =
               Connections.get_latest_for_device(device.id)
    end

    # The socket closes with no reason of its own, from a process that never
    # saw the `sleeping` message.
    test "a disconnect after it keeps the reason the device gave", %{
      device: device,
      connection: connection,
      wake_at: wake_at
    } do
      :ok = Connections.device_leaving(connection.id, :deep_sleep, wake_at)
      :ok = Connections.device_disconnected(connection.id)

      assert %DeviceConnection{status: :disconnected, disconnected_reason: :deep_sleep, expected_wake_at: ^wake_at} =
               Connections.get_latest_for_device(device.id)
    end

    test "a disconnect after it keeps the reason over one the socket gives", %{device: device, connection: connection} do
      :ok = Connections.device_leaving(connection.id, :rebooting)
      :ok = Connections.device_disconnected(connection.id, :reconnect_requested)

      assert %DeviceConnection{disconnected_reason: :rebooting} = Connections.get_latest_for_device(device.id)
    end

    test "a revoked key replaces a sleep the device announced", %{
      device: device,
      connection: connection,
      wake_at: wake_at
    } do
      :ok = Connections.device_leaving(connection.id, :deep_sleep, wake_at)
      :ok = Connections.device_disconnected(connection.id, :key_revoked)

      assert %DeviceConnection{disconnected_reason: :key_revoked} =
               connection = Connections.get_latest_for_device(device.id)

      assert DeviceConnection.sleep_state(connection) == nil
    end

    test "a sleep that arrives after a revoked key doesn't replace it", %{
      device: device,
      connection: connection,
      wake_at: wake_at
    } do
      :ok = Connections.device_disconnected(connection.id, :key_revoked)

      assert :error = Connections.device_leaving(connection.id, :deep_sleep, wake_at)

      assert %DeviceConnection{disconnected_reason: :key_revoked, expected_wake_at: nil} =
               connection = Connections.get_latest_for_device(device.id)

      assert DeviceConnection.sleep_state(connection) == nil
    end

    # The socket process and the channel process race; the reason lands
    # whichever wins.
    test "a reason that arrives after the disconnect is still recorded", %{device: device, connection: connection} do
      :ok = Connections.device_disconnected(connection.id)
      :ok = Connections.device_leaving(connection.id, :light_sleep)

      assert %DeviceConnection{status: :disconnected, disconnected_reason: :light_sleep} =
               Connections.get_latest_for_device(device.id)
    end

    test "the offline broadcast carries the reason and wake time", %{
      device: device,
      connection: connection,
      wake_at: wake_at
    } do
      :ok = Connections.device_leaving(connection.id, :deep_sleep, wake_at)
      PubSub.subscribe(device.id)

      :ok = Connections.device_disconnected(connection.id)

      assert_receive %Broadcast{
                       event: "connection:change",
                       payload: %{status: "offline", disconnected_reason: :deep_sleep, expected_wake_at: ^wake_at}
                     },
                     500
    end

    test "the stale sweep keeps a sleep the device announced", %{device: device, connection: connection} do
      :ok = Connections.device_leaving(connection.id, :deep_sleep)

      stale_time = DateTime.add(DateTime.utc_now(), -1, :day)
      connection |> Ecto.Changeset.change(%{last_seen_at: stale_time}) |> Repo.update!()

      assert :ok = Connections.clean_stale_connections()

      assert %DeviceConnection{status: :disconnected, disconnected_reason: :deep_sleep} =
               Connections.get_latest_for_device(device.id)
    end

    test "connecting again clears it", %{device: device, connection: connection, wake_at: wake_at} do
      :ok = Connections.device_leaving(connection.id, :deep_sleep, wake_at)
      :ok = Connections.device_disconnected(connection.id)

      {:ok, _connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)

      assert %DeviceConnection{disconnected_reason: nil, expected_wake_at: nil, wake_missed_at: nil} =
               Connections.get_latest_for_device(device.id)
    end

    test "returns :error for a connection that has been replaced", %{device: device} do
      assert :error = Connections.device_leaving(Ecto.UUID.generate(), :deep_sleep)
      assert Connections.get_latest_for_device(device.id).disconnected_reason == nil
    end
  end

  describe "update_network_interface/2" do
    test "updates device.network_interface", %{device: device} do
      assert {:ok, %DeviceConnection{id: ref, status: :connecting} = connection} =
               Connections.device_connecting(device.org_id, device.product_id, device.id)

      refute connection.network_interface

      {:ok, device} = Connections.update_network_interface(ref, "eth0")
      assert device.network_interface == :ethernet

      {:ok, device} = Connections.update_network_interface(ref, "en0")
      assert device.network_interface == :ethernet

      {:ok, device} = Connections.update_network_interface(ref, "wlan0")
      assert device.network_interface == :wifi

      {:ok, device} = Connections.update_network_interface(ref, "wwan0")
      assert device.network_interface == :cellular
    end

    test "sets to 'unknown' for invalid values", %{device: device} do
      assert {:ok, %DeviceConnection{id: ref, status: :connecting}} =
               Connections.device_connecting(device.org_id, device.product_id, device.id)

      {:ok, device} = Connections.update_network_interface(ref, "foobarbaz")

      assert device.network_interface == :unknown
    end

    test "sets to 'unknown' for nil", %{device: device} do
      assert {:ok, %DeviceConnection{id: ref, status: :connecting}} =
               Connections.device_connecting(device.org_id, device.product_id, device.id)

      {:ok, device} = Connections.update_network_interface(ref, nil)

      assert device.network_interface == :unknown
    end
  end

  describe "merge_update_metadata/2" do
    setup %{device: device} do
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      %{connection: connection}
    end

    test "merges into what's stored", %{connection: connection} do
      :ok = Connections.merge_update_metadata(connection.id, %{"a" => "1"})
      :ok = Connections.merge_update_metadata(connection.id, %{"b" => 2})

      assert %{"a" => "1", "b" => 2} = Repo.reload!(connection).metadata
    end

    test "refuses what jsonb can't hold rather than raising", %{connection: connection} do
      :ok = Connections.merge_update_metadata(connection.id, %{"a" => "1"})

      for bad <- [
            %{"a" => "nul\0byte"},
            %{"a" => <<0xFF, 0xFE>>},
            %{"a" => DateTime.utc_now()},
            %{location: "atom key"}
          ] do
        assert {:error, :not_storable} = Connections.merge_update_metadata(connection.id, bad)
      end

      assert Repo.reload!(connection).metadata == %{"a" => "1"}
    end

    test "leaves the row alone when the merge would make it too large", %{connection: connection} do
      :ok = Connections.merge_update_metadata(connection.id, %{"a" => String.duplicate("x", 10_000)})

      assert {:error, :too_large} =
               Connections.merge_update_metadata(connection.id, %{"b" => String.duplicate("y", 10_000)})

      assert Map.keys(Repo.reload!(connection).metadata) == ["a"]

      # Replacing a key counts the size after the merge, not before.
      :ok = Connections.merge_update_metadata(connection.id, %{"a" => String.duplicate("z", 10_000)})
    end

    test "says when there's no connection" do
      assert {:error, :not_found} = Connections.merge_update_metadata(Ecto.UUID.generate(), %{"a" => "1"})
    end
  end

  describe "merge_reported_metadata/4" do
    setup %{device: device} do
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      %{connection: connection}
    end

    test "refuses a report that would take the row past the size limit", %{connection: connection} do
      :ok = Connections.merge_update_metadata(connection.id, %{"location" => String.duplicate("x", 16_000)})

      assert {:error, {:full, ["b"]}} =
               Connections.merge_reported_metadata(connection.id, %{"b" => String.duplicate("y", 500)}, 32, [])

      assert Map.keys(Repo.reload!(connection).metadata) == ["location"]

      # So the platform's own writes still have the room they had.
      :ok = Connections.merge_update_metadata(connection.id, %{"location" => String.duplicate("z", 16_000)})
    end

    test "measures the row as PostgreSQL writes it, not as the device sent it", %{connection: connection} do
      # Within every per-key limit, but each control character is written
      # out as `\u0001`, six bytes for one.
      metadata =
        Map.new(1..ReportedMetadata.max_keys(), fn n ->
          key = String.duplicate("\u0001", ReportedMetadata.max_key_bytes() - 2) <> String.pad_leading("#{n}", 2, "0")
          {key, String.duplicate("\u0001", 40)}
        end)

      assert {^metadata, %{count: 0}} = ReportedMetadata.trim(metadata)

      assert {:error, {:full, new_keys}} =
               Connections.merge_reported_metadata(connection.id, metadata, ReportedMetadata.max_keys(), [])

      assert length(new_keys) == ReportedMetadata.max_keys()
      assert Repo.reload!(connection).metadata == %{}
    end
  end

  describe "clean_stale_connections/0" do
    test "marks stale connected connections as disconnected", %{device: device} do
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)

      # Get the configured interval and jitter
      interval = Application.get_env(:nerves_hub, :device_last_seen_update_interval_minutes)
      jitter = Application.get_env(:nerves_hub, :device_last_seen_update_interval_jitter_seconds)
      max_jitter = ceil(jitter / 60)

      # Set last_seen_at to be older than interval + jitter to make it stale
      stale_time = DateTime.utc_now() |> DateTime.add(-(interval + max_jitter + 2), :minute)

      connection
      |> Ecto.Changeset.change(%{last_seen_at: stale_time})
      |> Repo.update!()

      assert :ok = Connections.clean_stale_connections()

      updated_connection = Repo.reload(connection)
      assert updated_connection.status == :disconnected
      assert updated_connection.disconnected_reason == :stale_connection
      refute is_nil(updated_connection.disconnected_at)
    end

    test "does not mark recent connections as stale", %{device: device} do
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)

      # Set last_seen_at to recent time
      recent_time = DateTime.utc_now() |> DateTime.add(-5, :minute)

      connection
      |> Ecto.Changeset.change(%{last_seen_at: recent_time})
      |> Repo.update!()

      assert :ok = Connections.clean_stale_connections()

      updated_connection = Repo.reload(connection)
      assert updated_connection.status == :connected
      assert is_nil(updated_connection.disconnected_at)
    end

    test "only marks connected connections as stale, not already disconnected ones", %{
      device: device
    } do
      # Get the configured interval and jitter
      interval = Application.get_env(:nerves_hub, :device_last_seen_update_interval_minutes)
      jitter = Application.get_env(:nerves_hub, :device_last_seen_update_interval_jitter_seconds)
      max_jitter = ceil(jitter / 60)
      stale_time = DateTime.utc_now() |> DateTime.add(-(interval + max_jitter + 2), :minute)

      # Create a connection and then disconnect it manually
      disconnected_connection =
        Fixtures.device_connection_fixture(device, %{
          status: :connected,
          last_seen_at: stale_time
        })

      # Now update it to disconnected with a reason
      disconnected_connection =
        disconnected_connection
        |> Ecto.Changeset.change(%{
          status: :disconnected,
          disconnected_at: DateTime.utc_now(),
          disconnected_reason: :reconnect_requested
        })
        |> Repo.update!()

      assert :ok = Connections.clean_stale_connections()

      updated_connection = Repo.reload(disconnected_connection)
      assert updated_connection.status == :disconnected
      assert updated_connection.disconnected_reason == :reconnect_requested
    end

    test "processes connections in batches respecting the update limit", %{
      org: org,
      product: product,
      firmware: firmware
    } do
      # Get the configured interval and jitter
      interval = Application.get_env(:nerves_hub, :device_last_seen_update_interval_minutes)
      jitter = Application.get_env(:nerves_hub, :device_last_seen_update_interval_jitter_seconds)
      max_jitter = ceil(jitter / 60)
      stale_time = DateTime.utc_now() |> DateTime.add(-(interval + max_jitter + 2), :minute)

      # Create multiple stale connections for the same device
      connections =
        for _ <- 1..3 do
          device = Fixtures.device_fixture(org, product, firmware)

          Fixtures.device_connection_fixture(device, %{
            status: :connected,
            last_seen_at: stale_time
          })
        end

      # Set a small batch limit to test batching
      original_limit = Application.get_env(:nerves_hub, :device_connection_update_limit)

      try do
        Application.put_env(:nerves_hub, :device_connection_update_limit, 2)

        assert :ok = Connections.clean_stale_connections()

        # All connections should be marked as disconnected
        for connection <- connections do
          updated = Repo.reload(connection)
          assert updated.status == :disconnected
          assert updated.disconnected_reason == :stale_connection
        end
      after
        Application.put_env(:nerves_hub, :device_connection_update_limit, original_limit)
      end
    end
  end
end
