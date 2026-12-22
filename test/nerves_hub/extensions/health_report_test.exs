defmodule NervesHub.Extensions.HealthReportTest do
  @moduledoc """
  What a health report leaves behind, now that the report payload is not stored
  as one blob: a status row, alarm rows, and metadata merged onto the
  connection.
  """

  use NervesHub.DataCase, async: true

  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Alarms
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Devices.DeviceLocation
  alias NervesHub.Devices.HealthEvaluation.Queue
  alias NervesHub.Devices.Locations
  alias NervesHub.Devices.MetricKeys
  alias NervesHub.Devices.Metrics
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

  # The same limits as the device channel's `report_device_metadata`, since
  # both go through `ReportedMetadata.merge/2`.
  test "metadata over the limits is dropped and the rest stored", %{device: device, state: state} do
    :ok =
      report(state, %{
        "metadata" => %{
          "serial_number" => "SN-1234",
          "location" => %{"latitude" => 0},
          "notes" => String.duplicate("a", 300)
        }
      })

    assert %{metadata: %{"serial_number" => "SN-1234"} = metadata} = Connections.get_latest_for_device(device.id)
    assert map_size(metadata) == 1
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
    # Recorded an hour ago: the trigger dates what it records by its
    # transaction's start, which in the test sandbox is before now, and it skips
    # a report older than the row's.
    an_hour_ago = DateTime.add(DateTime.utc_now(), -1, :hour)
    {:ok, _} = Locations.record(state.device_info, %{"latitude" => 1.0, "longitude" => 2.0}, an_hour_ago)

    :ok =
      report(state, %{
        "metadata" => %{
          # Usable, so it would replace the device's location if it reached
          # the metadata and its trigger.
          "location" => %{"latitude" => 5.0, "longitude" => 6.0},
          "connection_types" => ["x"],
          "device_api_version" => "9.9.9",
          "serial_number" => "SN-1234"
        }
      })

    assert %{metadata: metadata} = Connections.get_latest_for_device(device.id)
    refute Map.has_key?(metadata, "location")
    assert %DeviceLocation{latitude: 1.0, longitude: 2.0} = Repo.get_by!(DeviceLocation, device_id: device.id)
    assert metadata["serial_number"] == "SN-1234"
    refute Map.has_key?(metadata, "connection_types")
    refute Map.has_key?(metadata, "device_api_version")
  end

  test "entries jsonb can't hold are dropped and the rest kept", %{device: device, state: state} do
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

    assert %{metadata: %{"serial_number" => "SN-1234"} = metadata} = Connections.get_latest_for_device(device.id)
    assert map_size(metadata) == 1
  end

  # At the default limit, since the limit is application config and these tests
  # run alongside others: reports of new names, one report's worth at a time,
  # until the device's product runs out of room partway through one.
  test "names past the product's limit are left out and the rest of the report stored", %{
    device: device,
    state: state
  } do
    per_report = Metrics.max_keys_per_report()
    reports = div(MetricKeys.max_keys_per_product(), per_report) + 1

    for n <- 1..reports do
      names = Map.new(1..per_report, &{"report_#{n}_metric_#{String.pad_leading(to_string(&1), 2, "0")}", &1})

      :ok = report(state, %{"metrics" => names, "metadata" => %{"report" => n}})
    end

    room = MetricKeys.max_keys_per_product() - (reports - 1) * per_report
    latest = device.id |> Metrics.get_latest_metric_set() |> Map.delete("timestamp") |> Map.keys()

    assert length(latest) == room
    assert Enum.all?(latest, &String.starts_with?(&1, "report_#{reports}_"))
    assert %{metadata: %{"report" => ^reports}} = Connections.get_latest_for_device(device.id)
  end

  test "a report carrying neither alarms nor metadata still records status", %{device: device, state: state} do
    :ok = report(state, %{"metrics" => %{"cpu_usage_percent" => 12.0}})

    assert %{status: :healthy} = Repo.get_by!(DeviceHealth, device_id: device.id)
    assert Alarms.current_alarms_for_device(device) == nil
    assert %{metadata: %{}} = Connections.get_latest_for_device(device.id)
  end
end
