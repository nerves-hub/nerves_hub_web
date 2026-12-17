defmodule NervesHub.Devices.LocationsTest do
  use NervesHub.DataCase, async: false

  import Ecto.Query

  alias NervesHub.Analytics.Buffer
  alias NervesHub.AnalyticsRepo
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.DeviceLocation
  alias NervesHub.Devices.DeviceLocationHistory
  alias NervesHub.Devices.Locations
  alias NervesHub.Fixtures

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)

    device_info = %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id,
      connection_ref: connection.id
    }

    AnalyticsRepo.query!("TRUNCATE TABLE device_location_history")
    on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_location_history") end)

    %{device: device, connection: connection, device_info: device_info}
  end

  describe "DeviceLocation.read_report/1" do
    test "reads a location, with its accuracy and source" do
      assert DeviceLocation.read_report(%{
               "latitude" => -41.3159,
               "longitude" => 174.8185,
               "accuracy" => 20,
               "source" => "geoip"
             }) ==
               {:location, %{latitude: -41.3159, longitude: 174.8185, accuracy: 20.0, source: "geoip"}}
    end

    test "reads coordinates sent as strings holding a decimal" do
      assert {:location, %{latitude: -41.3159, longitude: 174.0, accuracy: 10.5}} =
               DeviceLocation.read_report(%{"latitude" => "-41.3159", "longitude" => "174", "accuracy" => "10.5"})
    end

    test "leaves out an accuracy or a source it can't use, keeping the location" do
      assert DeviceLocation.read_report(%{
               "latitude" => 1.5,
               "longitude" => 2.5,
               "accuracy" => -3,
               "source" => 42
             }) == {:location, %{latitude: 1.5, longitude: 2.5, accuracy: nil, source: nil}}
    end

    test "reads an error the device sent" do
      assert DeviceLocation.read_report(%{"error_code" => "HTTP_ERROR", "error_description" => "timeout"}) ==
               {:error, %{error_code: "HTTP_ERROR", error_description: "timeout"}}
    end

    test "reads a report without usable coordinates as an invalid location" do
      for report <- [
            %{},
            %{"latitude" => nil, "longitude" => nil},
            %{"latitude" => "", "longitude" => ""},
            %{"latitude" => 91, "longitude" => 0},
            %{"latitude" => 0, "longitude" => 180.5},
            %{"latitude" => "1e5", "longitude" => "2"},
            %{"lat" => 1, "lng" => 2},
            %{"error_code" => ""},
            "somewhere",
            ~U[2026-12-17 09:00:00Z]
          ] do
        assert {:error, %{error_code: "INVALID_LOCATION"}} = DeviceLocation.read_report(report)
      end
    end

    test "treats text PostgreSQL can't store as missing" do
      for bad <- ["gps\0", <<0xFF, 0xFE>>] do
        assert {:location, %{source: nil}} =
                 DeviceLocation.read_report(%{"latitude" => 1.5, "longitude" => 2.5, "source" => bad})

        assert {:error, %{error_code: "HTTP_ERROR", error_description: nil}} =
                 DeviceLocation.read_report(%{"error_code" => "HTTP_ERROR", "error_description" => bad})

        assert {:error, %{error_code: "INVALID_LOCATION"}} = DeviceLocation.read_report(%{"error_code" => bad})
      end
    end

    test "cuts text as PostgreSQL's left() does, by code point" do
      # One grapheme of 301 code points.
      source = "e" <> String.duplicate("\u0301", 300)

      assert {:location, %{source: cut}} =
               DeviceLocation.read_report(%{"latitude" => 1.5, "longitude" => 2.5, "source" => source})

      assert length(String.codepoints(cut)) == 255
      assert %{rows: [[^cut]]} = Repo.query!("SELECT left($1::text, 255)", [source])
    end
  end

  describe "record/3" do
    test "records the location and the connection it came in on", %{device_info: device_info, connection: connection} do
      assert {:ok, location} =
               Locations.record(device_info, %{"latitude" => -41.3, "longitude" => 174.8, "source" => "gps"})

      assert %DeviceLocation{
               latitude: -41.3,
               longitude: 174.8,
               source: "gps",
               error_code: nil
             } = location

      assert location.connection_ref == connection.id
      assert location.reported_at
    end

    test "a later location replaces the last one", %{device_info: device_info} do
      {:ok, _} = Locations.record(device_info, %{"latitude" => 1.0, "longitude" => 2.0, "accuracy" => 5})
      {:ok, location} = Locations.record(device_info, %{"latitude" => 3.0, "longitude" => 4.0})

      assert %DeviceLocation{latitude: 3.0, longitude: 4.0, accuracy: nil} = location
      assert Repo.aggregate(DeviceLocation, :count) == 1
    end

    test "an error keeps the last location", %{device_info: device_info} do
      {:ok, _} = Locations.record(device_info, %{"latitude" => 1.0, "longitude" => 2.0, "source" => "geoip"})

      {:ok, location} =
        Locations.record(device_info, %{"error_code" => "HTTP_ERROR", "error_description" => "timeout"})

      assert %DeviceLocation{
               latitude: 1.0,
               longitude: 2.0,
               source: "geoip",
               error_code: "HTTP_ERROR",
               error_description: "timeout"
             } = location

      assert location.error_at
    end

    test "a location clears the error before it", %{device_info: device_info} do
      {:ok, _} = Locations.record(device_info, %{"error_code" => "HTTP_ERROR"})
      {:ok, location} = Locations.record(device_info, %{"latitude" => 1.0, "longitude" => 2.0})

      assert %DeviceLocation{latitude: 1.0, error_code: nil, error_description: nil, error_at: nil} = location
    end

    test "a report without usable coordinates is recorded as an error", %{device_info: device_info} do
      {:ok, location} = Locations.record(device_info, %{"latitude" => 100, "longitude" => 0})

      assert %DeviceLocation{latitude: nil, error_code: "INVALID_LOCATION"} = location
    end

    test "survives the device connecting again", %{device: device, device_info: device_info} do
      {:ok, _} = Locations.record(device_info, %{"latitude" => 1.0, "longitude" => 2.0})

      {:ok, _connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)

      assert %DeviceLocation{latitude: 1.0} = Repo.get_by(DeviceLocation, device_id: device.id)
    end

    test "fails for a device that no longer exists", %{device_info: device_info} do
      device_info = %{device_info | device_id: -1}

      assert {:error, %Ecto.Changeset{}} = Locations.record(device_info, %{"latitude" => 1.0, "longitude" => 2.0})
    end

    test "writes every report to the history", %{device: device, device_info: device_info, connection: connection} do
      {:ok, _} = Locations.record(device_info, %{"latitude" => 1.0, "longitude" => 2.0, "source" => "gps"})
      {:ok, _} = Locations.record(device_info, %{"error_code" => "NO_FIX", "error_description" => "no satellites"})

      assert [location, error] = history(device)

      assert %DeviceLocationHistory{
               latitude: 1.0,
               longitude: 2.0,
               accuracy: nil,
               source: "gps",
               error_code: ""
             } = location

      assert location.connection_ref == connection.id
      assert location.org_id == device.org_id
      assert location.product_id == device.product_id

      assert %DeviceLocationHistory{
               latitude: nil,
               longitude: nil,
               source: "",
               error_code: "NO_FIX",
               error_description: "no satellites"
             } = error
    end
  end

  # Nodes on the release before `latest_device_locations` merge a location
  # into the connection's metadata. The trigger the migration adds records it.
  describe "a location merged into connection metadata" do
    test "is recorded, and taken out of the metadata", %{device: device, connection: connection} do
      :ok = Connections.merge_update_metadata(connection.id, %{"device_api_version" => "2.2.0"})

      :ok =
        Connections.merge_update_metadata(connection.id, %{
          "location" => %{"latitude" => "-41.3159", "longitude" => 174.8185, "source" => "geoip"}
        })

      assert %DeviceLocation{latitude: -41.3159, longitude: 174.8185, source: "geoip"} =
               location = Repo.get_by(DeviceLocation, device_id: device.id)

      assert location.connection_ref == connection.id
      assert Connections.get_latest_for_device(device.id).metadata == %{"device_api_version" => "2.2.0"}
    end

    test "is recorded as the reader in Elixir would", %{device: device, connection: connection} do
      :ok = Connections.merge_update_metadata(connection.id, %{"location" => %{"latitude" => 1.0, "longitude" => 2.0}})
      :ok = Connections.merge_update_metadata(connection.id, %{"location" => %{"error_code" => "HTTP_ERROR"}})

      assert %DeviceLocation{latitude: 1.0, error_code: "HTTP_ERROR"} =
               Repo.get_by(DeviceLocation, device_id: device.id)

      :ok = Connections.merge_update_metadata(connection.id, %{"location" => %{"latitude" => nil}})

      assert %DeviceLocation{latitude: 1.0, error_code: "INVALID_LOCATION"} =
               Repo.get_by(DeviceLocation, device_id: device.id)
    end

    test "other metadata is left alone", %{device: device, connection: connection} do
      :ok = Connections.merge_update_metadata(connection.id, %{"fwup_version" => "1.13.0"})

      assert Connections.get_latest_for_device(device.id).metadata == %{"fwup_version" => "1.13.0"}
      refute Repo.get_by(DeviceLocation, device_id: device.id)
    end
  end

  defp history(device) do
    :ok = Buffer.flush(DeviceLocationHistory)

    DeviceLocationHistory
    |> where(device_id: ^device.id)
    |> order_by(asc: :timestamp)
    |> AnalyticsRepo.all()
  end
end
