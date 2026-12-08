defmodule NervesHub.Extensions.HealthReportTest do
  @moduledoc """
  What a health report leaves behind, now that the report payload is not stored
  as one blob: a status row, alarm rows, and metadata merged onto the
  connection.
  """

  use NervesHub.DataCase, async: true

  import ExUnit.CaptureLog

  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Alarms
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Devices.HealthEvaluation.Queue
  alias NervesHub.Extensions.Health
  alias NervesHub.Extensions.State
  alias NervesHub.Fixtures

  setup do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user)
    firmware = Fixtures.firmware_fixture(org_key, product)
    device = Fixtures.device_fixture(org, product, firmware)
    connection = Fixtures.device_connection_fixture(device)

    state =
      State.new(%DeviceInfo{
        device_id: device.id,
        product_id: product.id,
        org_id: org.id,
        connection_ref: connection.id
      })

    %{device: device, product: product, connection: connection, state: state}
  end

  # Each report is judged before the next, as the queue does when reports are
  # far enough apart not to be merged.
  defp report(state, value) do
    {_state, []} = Health.handle_in("report", %{"value" => value}, state)
    Queue.drain(device_id: state.device_info.device_id)
  end

  test "stores the status, the alarms and the metadata", %{device: device, state: state} do
    :ok =
      report(state, %{
        "metrics" => %{"cpu_usage_percent" => 12.0},
        "alarms" => %{"Elixir.MyApp.HighTemp" => "too hot"},
        "metadata" => %{"serial_number" => "SN-1234"}
      })

    assert %{status: :healthy} = Repo.get_by!(DeviceHealth, device_id: device.id)
    assert [{"MyApp.HighTemp", "too hot", %DateTime{}}] = Alarms.current_alarms_for_device(device)
    assert %{metadata: %{"serial_number" => "SN-1234"}} = Connections.get_latest_for_device(device.id)
  end

  test "a second report replaces the status row rather than appending", %{device: device, state: state} do
    :ok = report(state, %{"metrics" => %{"cpu_usage_percent" => 12.0}})
    :ok = report(state, %{"metrics" => %{"cpu_usage_percent" => 99.0}})

    assert Repo.aggregate(where(DeviceHealth, device_id: ^device.id), :count) == 1
    assert %{status: :unhealthy} = Repo.get_by!(DeviceHealth, device_id: device.id)
  end

  test "an alarm that clears is removed on the next report", %{device: device, state: state} do
    :ok = report(state, %{"alarms" => %{"HighTemp" => "too hot"}})
    assert [{"HighTemp", "too hot", %DateTime{}}] = Alarms.current_alarms_for_device(device)

    :ok = report(state, %{"alarms" => %{}})
    assert Alarms.current_alarms_for_device(device) == nil
  end

  test "metadata merges rather than replacing", %{device: device, state: state} do
    :ok = report(state, %{"metadata" => %{"serial_number" => "SN-1234"}})
    :ok = report(state, %{"metadata" => %{"firmware" => "1.2.3"}})

    assert %{metadata: %{"serial_number" => "SN-1234", "firmware" => "1.2.3"}} =
             Connections.get_latest_for_device(device.id)
  end

  test "a report whose alarms are not a map leaves stored alarms alone", %{device: device, state: state} do
    :ok = report(state, %{"alarms" => %{"HighTemp" => "too hot"}})
    :ok = report(state, %{"alarms" => ["HighTemp"]})

    assert [{"HighTemp", "too hot", %DateTime{}}] = Alarms.current_alarms_for_device(device)
  end

  test "a report without an alarms key leaves stored alarms alone", %{device: device, state: state} do
    # What a device sends once the alarms extension carries its alarms.
    :ok = report(state, %{"alarms" => %{"HighTemp" => "too hot"}})
    :ok = report(state, %{"metrics" => %{"cpu_usage_percent" => 12.0}})

    assert [{"HighTemp", "too hot", %DateTime{}}] = Alarms.current_alarms_for_device(device)
  end

  test "metadata can't replace keys other messages write", %{device: device, state: state} do
    :ok = Connections.merge_update_metadata(state.device_info.connection_ref, %{"location" => %{"latitude" => 1}})

    log =
      capture_log(fn ->
        :ok =
          report(state, %{
            "metadata" => %{
              "location" => "the lab",
              "connection_types" => ["x"],
              "device_api_version" => "9.9.9",
              "serial_number" => "SN-1234"
            }
          })
      end)

    assert log =~ "dropped 3 metadata entries"

    assert %{metadata: metadata} = Connections.get_latest_for_device(device.id)
    assert metadata["location"] == %{"latitude" => 1}
    assert metadata["serial_number"] == "SN-1234"
    refute Map.has_key?(metadata, "connection_types")
    refute Map.has_key?(metadata, "device_api_version")
  end

  test "entries jsonb can't hold are dropped and the rest kept", %{device: device, state: state} do
    log =
      capture_log(fn ->
        :ok =
          report(state, %{
            "metadata" => %{
              "nul" => "a\0b",
              "invalid" => <<0xFF>>,
              "struct" => %Msgpax.Ext{type: 1, data: "x"},
              1 => "integer key",
              "" => "empty key",
              "serial_number" => "SN-1234"
            }
          })
      end)

    assert log =~ "dropped 5 metadata entries"
    assert %{metadata: %{"serial_number" => "SN-1234"} = metadata} = Connections.get_latest_for_device(device.id)
    assert map_size(metadata) == 1
  end

  test "oversized metadata is dropped whole", %{device: device, state: state} do
    log =
      capture_log(fn ->
        :ok = report(state, %{"metadata" => %{"notes" => String.duplicate("x", 5000), "serial_number" => "SN-1234"}})
      end)

    assert log =~ "over 4096 bytes"
    assert Connections.get_latest_for_device(device.id).metadata == %{}
  end

  test "a report carrying neither alarms nor metadata still records status", %{device: device, state: state} do
    :ok = report(state, %{"metrics" => %{"cpu_usage_percent" => 12.0}})

    assert %{status: :healthy} = Repo.get_by!(DeviceHealth, device_id: device.id)
    assert Alarms.current_alarms_for_device(device) == nil
    assert %{metadata: %{}} = Connections.get_latest_for_device(device.id)
  end
end
