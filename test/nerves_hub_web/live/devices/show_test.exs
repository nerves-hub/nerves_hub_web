defmodule NervesHubWeb.Live.Devices.ShowTest do
  use NervesHubWeb.ConnCase.Browser, async: true
  use Mimic

  import Ecto.Query, only: [from: 2, where: 2]
  import Phoenix.ChannelTest

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.User
  alias NervesHub.AuditLogs
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.Deployments
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.Locations
  alias NervesHub.Devices.Metrics
  alias NervesHub.Devices.NetworkIdentities
  alias NervesHub.Devices.Pinning
  alias NervesHub.Devices.Updates
  alias NervesHub.Extensions.PubSub
  alias NervesHub.Firmwares
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.FirmwareUpdates
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.Products
  alias NervesHub.Repo
  alias NervesHubWeb.Components.DateTimes
  alias NervesHubWeb.Endpoint
  alias Phoenix.Socket.Broadcast

  setup %{fixture: %{device: device}} do
    Endpoint.subscribe("device:#{device.id}")
  end

  test "user is redirected to login when trying to view a device, but the user isn't logged in" do
    build_conn()
    |> visit("/org/snoot/boop/devices/toot")
    |> assert_path("/login")
    |> assert_has("div", text: "You must login to access this page.")
  end

  describe "shows device" do
    test "when device has no firmware", %{
      conn: conn,
      org: org,
      product: product
    } do
      {:ok, device} =
        Devices.create_device(product, %{identifier: "no-firmware-device"})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: "no-firmware-device")
      |> assert_has("span", text: "Never connected")
    end

    test "with its last seen unknown when it connected before connection records were kept", %{
      conn: conn,
      org: org,
      product: product,
      fixture: %{firmware: firmware}
    } do
      # provisioned by its first connection, but with no connection row
      device = Fixtures.device_fixture(org, product, firmware, %{status: :provisioned})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("span", text: "last seen unknown")
      |> refute_has("span", text: "Never connected")
    end

    test "with a button for copying the identifier", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has(
        ~s(button#copy-device-identifier[phx-hook="CopyToClipboard"][data-copy-value="#{device.identifier}"])
      )
    end

    test "with a button for copying each metadata value", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      # Metadata rides the connection now, not the health row.
      _ = Fixtures.device_connection_fixture(device, %{metadata: %{"serial_number" => "SN-1234"}})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has(~s(button#copy-metadata-serial_number[phx-hook="CopyToClipboard"][data-copy-value="SN-1234"]))
    end

    test "a metadata key that's empty doesn't break the page", %{conn: conn, org: org, product: product, device: device} do
      _ = Fixtures.device_connection_fixture(device, %{metadata: %{"" => "x", "serial_number" => "SN-1234"}})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("span", text: "Serial number")
    end
  end

  describe "the copy buttons" do
    test "reveal on keyboard focus, but not after a mouse click", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      # Metadata rides the connection now, not the health row.
      _ = Fixtures.device_connection_fixture(device, %{metadata: %{"serial_number" => "SN-1234"}})

      session = visit(conn, "/org/#{org.name}/#{product.name}/devices/#{device.identifier}")

      # A click leaves the button focused, so `focus:` would keep it visible
      # after the pointer moves away. `focus-visible:` only matches keyboard
      # focus, which is what we want here.
      # The device identifier's copy button is always shown, so only the
      # metadata one hides.
      session
      |> assert_has(~s(button#copy-metadata-serial_number[class*="focus-visible:opacity-100"]))
      |> refute_has(~s(button#copy-metadata-serial_number[class*="focus:opacity-100"]))
    end
  end

  describe "who is currently viewing the device page" do
    setup %{fixture: %{org: org}} do
      # https://hexdocs.pm/phoenix/Phoenix.Presence.html#module-testing-with-presence
      on_exit(fn ->
        for pid <- NervesHubWeb.Presence.fetchers_pids() do
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, _, _, _}, 1000
        end
      end)

      user_two = Fixtures.user_fixture()
      {:ok, _} = Accounts.add_org_user(org, user_two, %{role: :view})

      {:ok, %{user_two: user_two}}
    end

    test "only the current user", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("#present-users > #presences-#{user.id} > span", text: user_initials(user))
    end

    test "two users, same device", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user,
      user_two: user_two
    } do
      token_two = NervesHub.Accounts.create_user_session_token(user_two)

      conn_two =
        build_conn()
        |> init_test_session(%{"user_token" => token_two})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("#present-users > #presences-#{user.id} > span", text: user_initials(user))

      conn_two
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("#present-users > #presences-#{user.id} > span", text: user_initials(user))
      |> assert_has("#present-users > #presences-#{user_two.id} > span",
        text: user_initials(user_two)
      )
    end

    test "each viewer shows their own picture, not the current user's", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user,
      user_two: user_two
    } do
      picture = "https://example.com/user-two.png"

      user_two =
        user_two
        |> Ecto.Changeset.change(profile_picture_url: picture)
        |> NervesHub.Repo.update!()

      token_two = NervesHub.Accounts.create_user_session_token(user_two)

      conn_two =
        build_conn()
        |> init_test_session(%{"user_token" => token_two})

      conn_two
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#present-users > #presences-#{user_two.id} > img[src='#{picture}']")

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#present-users > #presences-#{user.id} > span", text: user_initials(user))
      |> refute_has("#present-users > #presences-#{user.id} > img")
      |> assert_has("#present-users > #presences-#{user_two.id} > img[src='#{picture}']")
      |> refute_has("#present-users > #presences-#{user_two.id} > span")
    end

    test "two users, different devices", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user,
      user_two: user_two
    } do
      {:ok, firmware} = Firmwares.get_firmware_by_product_id_and_uuid(device.product_id, device.firmware_metadata.uuid)
      device_two = Fixtures.device_fixture(org, product, firmware)

      token_two = NervesHub.Accounts.create_user_session_token(user_two)

      conn_two =
        build_conn()
        |> init_test_session(%{"user_token" => token_two})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("#present-users > #presences-#{user.id} > span", text: user_initials(user))

      conn_two
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device_two.identifier}")
      |> assert_has("h1", text: device_two.identifier)
      |> assert_has("#present-users > #presences-#{user_two.id} > span",
        text: user_initials(user_two)
      )
      |> refute_has("#present-users > #presences-#{user.id} > span", text: user_initials(user))
    end

    defp user_initials(user) do
      user.name
      |> String.split()
      |> Enum.map_join("", fn w -> String.at(w, 0) |> String.upcase() end)
    end
  end

  describe "handle_event" do
    test "delete device", %{conn: conn, org: org, product: product, device: device} do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/settings")
      |> assert_has("h1", text: device.identifier)
      |> click_button("Delete device")
      |> assert_path("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/settings")
      |> assert_has("div", text: "Device is deleted and must be restored to use.")

      device = Devices.get_device(device.id)

      refute is_nil(device.deleted_at)
    end

    test "reboot allowed", %{conn: conn, fixture: fixture} do
      %{device: device} = fixture
      {:ok, view, _html} = live(conn, device_show_path(fixture))

      before_audit_count = AuditLogs.logs_for(device) |> length()

      _view = render_change(view, :reboot, %{})
      assert_broadcast("reboot", %{})

      after_audit_count = AuditLogs.logs_for(device) |> length()

      assert after_audit_count == before_audit_count + 1
    end

    test "reboot blocked", %{conn: conn, fixture: fixture} do
      Repo.preload(fixture.user, :org_users)
      |> Map.get(:org_users)
      |> Enum.map(&NervesHub.Accounts.change_org_user_role(&1, :view))

      {:ok, view, _html} = live(conn, device_show_path(fixture))

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(render_change(view, :reboot, %{}))
    end
  end

  describe "a member with the view role on the details tab" do
    setup %{conn: conn, fixture: fixture} do
      Repo.update_all(Accounts.OrgUser, set: [role: :view])

      {:ok, view, _html} = live(conn, device_show_path(fixture))

      %{view: view}
    end

    test "doesn't see the tag or deployment group controls", %{conn: conn, fixture: fixture} do
      {:ok, _device} = Repo.update(Ecto.Changeset.change(fixture.device, deployment_id: fixture.deployment_group.id))

      conn
      |> visit(device_show_path(fixture))
      |> assert_has("h1", text: fixture.device.identifier)
      |> refute_has("button[phx-click=remove-tag]")
      |> refute_has("#add-tag-open")
      |> refute_has("#add-tag-form")
      |> refute_has("button[phx-click=remove-from-deployment-group]")
    end

    test "can't add a tag", %{view: view, fixture: %{device: device}} do
      assert_unauthorized(view, "add-tag", %{"tag" => "sneaky"})

      assert Repo.reload(device).tags == device.tags
    end

    test "can't remove a tag", %{view: view, fixture: %{device: device}} do
      [tag | _] = device.tags

      assert_unauthorized(view, "remove-tag", %{"tag" => tag})

      assert Repo.reload(device).tags == device.tags
    end

    test "can't remove the device from its deployment group", %{conn: conn, fixture: fixture} do
      %{device: device, deployment_group: deployment_group} = fixture
      {:ok, _device} = Repo.update(Ecto.Changeset.change(device, deployment_id: deployment_group.id))

      {:ok, view, _html} = live(conn, device_show_path(fixture))

      assert_unauthorized(view, "remove-from-deployment-group", %{})

      assert Repo.reload(device).deployment_id == deployment_group.id
    end

    test "can't set the location by hand", %{view: view, fixture: %{device: device}} do
      render_click(view, "update-device-location", %{"lat" => 1.0, "lng" => 2.0})

      assert_unauthorized(view, "save-location-changes", %{})

      assert is_nil(Repo.reload(device).custom_location_coordinates)
    end

    test "can't clear a location set by hand", %{conn: conn, fixture: fixture} do
      {:ok, device} = Devices.update_device(fixture.device, %{custom_location_coordinates: [1.0, 2.0]})

      {:ok, view, _html} = live(conn, device_show_path(fixture))

      assert_unauthorized(view, "clear-manual-location-information", %{})

      assert Repo.reload(device).custom_location_coordinates == [1.0, 2.0]
    end
  end

  describe "handle_info" do
    test "device connecting updates the UI", %{conn: conn, fixture: fixture} do
      conn
      |> visit(device_show_path(fixture))
      |> assert_has("span[data-connection-status=unknown]")
      |> unwrap(fn view ->
        {:ok, connection} =
          Connections.device_connecting(fixture.device.org_id, fixture.device.product_id, fixture.device.id)

        :ok = Connections.device_connected(connection.id)
        render(view)
      end)
      |> assert_has("span[data-connection-status=connected]")
    end

    test "a device that went to sleep shows as asleep, with when it is due back", %{conn: conn, fixture: fixture} do
      device = fixture.device
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)
      :ok = Connections.device_leaving(connection.id, :deep_sleep, DateTime.add(DateTime.utc_now(), 10, :minute))
      :ok = Connections.device_disconnected(connection.id)

      conn
      |> visit(device_show_path(fixture))
      |> assert_has("span.sleep-mark[data-connection-status=asleep]")
      |> assert_has("#device-sleep-status span", text: "Asleep")
      |> assert_has("#device-sleep-status span", text: "back in 9 minutes")
      |> assert_has("#device-sleep-status [role=tooltip]", text: "In deep sleep. Expected back at")
    end

    test "a device that goes to sleep while the page is open shows as asleep", %{conn: conn, fixture: fixture} do
      device = fixture.device
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)

      conn
      |> visit(device_show_path(fixture))
      |> assert_has("span[data-connection-status=connected]")
      |> unwrap(fn view ->
        :ok = Connections.device_leaving(connection.id, :deep_sleep, DateTime.add(DateTime.utc_now(), 10, :minute))
        :ok = Connections.device_disconnected(connection.id)
        render(view)
      end)
      |> assert_has("span.sleep-mark[data-connection-status=asleep][title='Asleep, back in 9 minutes']")
      |> assert_has("#device-sleep-status span", text: "back in 9 minutes")
    end

    test "a device later than it said shows as overdue", %{conn: conn, fixture: fixture} do
      device = fixture.device
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_leaving(connection.id, :deep_sleep, DateTime.add(DateTime.utc_now(), -20, :minute))
      :ok = Connections.device_disconnected(connection.id)

      conn
      |> visit(device_show_path(fixture))
      |> assert_has("span.sleep-mark[data-connection-status=overdue]")
      |> assert_has("#device-sleep-status span", text: "Overdue")
      |> assert_has("#device-sleep-status span", text: "was due back 20 minutes ago")
    end

    test "a device that went offline without saying shows no sleep summary", %{conn: conn, fixture: fixture} do
      device = fixture.device
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_disconnected(connection.id)

      conn
      |> visit(device_show_path(fixture))
      |> assert_has("span[data-connection-status=disconnected]")
      |> refute_has("#device-sleep-status")
    end

    test "connection:status updates assigns when coming online", %{
      conn: conn,
      fixture: fixture,
      device: device,
      deployment_group: deployment_group
    } do
      {:ok, deployment_group} =
        ManagedDeployments.update_deployment_group(
          deployment_group,
          %{is_active: true},
          fixture.user
        )

      # Set device status to :provisioned for deployment group eligibility
      %{status: :provisioned} = device = Devices.set_as_provisioned!(device)

      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)

      # mismatch device and deployment group firmware so "Send Update" form doesn't display
      original_firmware_platform = device.firmware_metadata.platform

      updated_firmware_metadata =
        device.firmware_metadata
        |> Map.from_struct()
        |> Map.put(:platform, "foobar")

      {:ok, device} =
        Devices.update_firmware_metadata(device, updated_firmware_metadata, :unknown, false)

      conn
      |> visit(device_show_path(fixture))
      |> assert_has("span[data-connection-status=connected]")
      |> refute_has("div", text: "Assigned Deployment Group")
      |> refute_has("span", text: "Update available")
      |> refute_has("option", text: "Select a version")
      |> assert_has("div", text: "No device health information has been received.")
      |> refute_has("div", text: "CPU use")
      |> unwrap(fn view ->
        :ok = Connections.device_disconnected(connection.id)
        render(view)
      end)
      |> assert_has("span[data-connection-status=disconnected]")
      |> unwrap(fn view ->
        restored_firmware_metadata =
          device.firmware_metadata
          |> Map.from_struct()
          |> Map.put(:platform, original_firmware_platform)
          |> Map.put(:uuid, "foobar123")

        {:ok, device} =
          Devices.update_firmware_metadata(device, restored_firmware_metadata, :unknown, false)

        device = Deployments.update_deployment_group(device, deployment_group)

        {:ok, _} = Metrics.record(to_device_info(device), %{"cpu_usage_percent" => 22})

        {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
        :ok = Connections.device_connected(connection.id)

        PubSub.broadcast_report(device.id, "health_check_report", %{})

        render(view)
      end)
      |> assert_has("#firmware-updates-card a", text: deployment_group.name)
      |> assert_has("span", text: "Update available")
      |> assert_has("option", text: "Select a version")
      |> refute_has("div", text: "No device health information has been received.")
      |> assert_has("div", text: "22")
    end
  end

  describe "firmware update progress" do
    test "no firmware update progress", %{conn: conn, org: org, product: product, device: device} do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> refute_has("div", text: "Progress")
      |> refute_has("div.progress")
    end

    test "shows the update once it's requested", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      {:ok, _inflight_update} =
        DeviceUpdateAttempt.manual_requested_changeset(device.id, firmware)
        |> Repo.insert()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#updating-panel", text: "Updating to #{firmware.version}")
      |> assert_has("#updating-panel", text: "Waiting for device")
      |> assert_has("#updating-panel", text: "Sent")
      |> assert_has("#updating-panel", text: "Then installs and reboots")
      |> assert_has("#device-header span", text: "Waiting for device")
    end

    test "shows the update received by the device as starting", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      {:ok, _inflight_update} =
        DeviceUpdateAttempt.manual_requested_changeset(device.id, firmware)
        |> Repo.insert()

      FirmwareUpdates.update_inflight_update(device.id, "received", nil, true)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#updating-panel", text: "Starting")
      |> assert_has("#updating-panel", text: "Started")
    end

    test "shows how far the download has got", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      {:ok, _inflight_update} =
        DeviceUpdateAttempt.manual_requested_changeset(device.id, firmware)
        |> Repo.insert()

      FirmwareUpdates.update_inflight_update(device.id, "downloading", 50, true)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#updating-panel", text: "Downloading · 50%")
      |> assert_has("#updating-panel [role=progressbar][aria-valuenow='50']")
      |> assert_has("#device-header span", text: "Downloading 50%")
    end

    test "shows the firmware being written as installing", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      {:ok, _inflight_update} =
        DeviceUpdateAttempt.manual_requested_changeset(device.id, firmware)
        |> Repo.insert()

      FirmwareUpdates.update_inflight_update(device.id, "updating", 50, true)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#updating-panel", text: "Installing · 50%")
      |> assert_has("#updating-panel", text: "Then reboots")
      |> assert_has("#device-header span", text: "Installing 50%")
    end

    test "shows nothing for an update that has ended", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      {:ok, _inflight_update} =
        DeviceUpdateAttempt.manual_requested_changeset(device.id, firmware)
        |> Repo.insert()

      FirmwareUpdates.update_inflight_update(device.id, "expired", nil, true)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> refute_has("#updating-panel")
    end

    test "shows a completed update as rebooting", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      {:ok, _inflight_update} =
        DeviceUpdateAttempt.manual_requested_changeset(device.id, firmware)
        |> Repo.insert()

      FirmwareUpdates.update_inflight_update(device.id, "completed", nil, true)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#updating-panel", text: "Installed · rebooting")
      |> assert_has("#updating-panel [role=progressbar][aria-valuenow='100']")
      |> assert_has("#device-header span", text: "Rebooting")
    end

    test "follows the device's progress reports", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      {:ok, _inflight_update} =
        DeviceUpdateAttempt.manual_requested_changeset(device.id, firmware)
        |> Repo.insert()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#updating-panel", text: "Waiting for device")
      |> unwrap(fn view ->
        FirmwareUpdates.update_inflight_update(device.id, "received", nil, false)
        render(view)
      end)
      |> assert_has("#updating-panel", text: "Starting")
      |> unwrap(fn view ->
        FirmwareUpdates.update_inflight_update(device.id, "downloading", 35, false)
        render(view)
      end)
      |> assert_has("#updating-panel", text: "Downloading · 35%")
      |> unwrap(fn view ->
        FirmwareUpdates.update_inflight_update(device.id, "updating", 70, false)
        render(view)
      end)
      |> assert_has("#updating-panel", text: "Installing · 70%")
      |> unwrap(fn view ->
        FirmwareUpdates.update_inflight_update(device.id, "completed", nil, false)
        render(view)
      end)
      |> assert_has("#updating-panel", text: "Installed · rebooting")
    end

    test "looks up the next update once one has ended", %{
      conn: conn,
      org: org,
      org_key: org_key,
      product: product,
      device: device,
      firmware: firmware,
      tmp_dir: tmp_dir
    } do
      next_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "2.4.0"})

      {:ok, _inflight_update} =
        DeviceUpdateAttempt.manual_requested_changeset(device.id, firmware)
        |> Repo.insert()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> unwrap(fn view ->
        FirmwareUpdates.update_inflight_update(device.id, "downloading", 35, true)
        render(view)
      end)
      |> assert_has("#updating-panel", text: "Updating to #{firmware.version}")
      |> unwrap(fn view ->
        :ok = FirmwareUpdates.status_update("failed", device.id, %{})

        {:ok, _inflight_update} =
          DeviceUpdateAttempt.manual_requested_changeset(device.id, next_firmware)
          |> Repo.insert()

        FirmwareUpdates.update_inflight_update(device.id, "downloading", 10, true)
        render(view)
      end)
      |> assert_has("#updating-panel", text: "Updating to 2.4.0")
      |> assert_has("#updating-panel", text: "Downloading · 10%")
    end

    # A node on an earlier release records progress on an update it lost track
    # of as an attempt with no firmware, so one can be in progress while a
    # release rolls out.
    test "opens on an update with no firmware", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      Repo.insert!(%DeviceUpdateAttempt{device_id: device.id, status: :downloading, progress: 35})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#updating-panel", text: "Updating firmware")
      |> assert_has("#updating-panel", text: "Downloading · 35%")
      |> assert_has("#device-header", text: device.firmware_metadata.version)
    end

    test "follows an update with no firmware", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> refute_has("#updating-panel")
      |> unwrap(fn view ->
        Repo.insert!(%DeviceUpdateAttempt{device_id: device.id, status: :started})
        :ok = FirmwareUpdates.status_update("downloading", device.id, %{"progress" => 20})
        render(view)
      end)
      |> assert_has("#updating-panel", text: "Updating firmware")
      |> assert_has("#updating-panel", text: "Downloading · 20%")
    end

    test "hides the update after the device has restarted", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      {:ok, _inflight_update} =
        DeviceUpdateAttempt.manual_requested_changeset(device.id, firmware)
        |> Repo.insert()

      FirmwareUpdates.update_inflight_update(device.id, "completed", nil, true)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#updating-panel", text: "Installed · rebooting")
      |> unwrap(fn view ->
        send(view.pid, %Broadcast{
          topic: "internal:device:#{device.id}",
          event: "connection:change",
          payload: %{status: "offline"}
        })

        render(view)
      end)
      |> assert_has("#updating-panel", text: "Installed · rebooting")
      |> unwrap(fn view ->
        Repo.delete_all(DeviceUpdateAttempt)

        send(view.pid, %Broadcast{
          topic: "internal:device:#{device.id}",
          event: "connection:change",
          payload: %{status: "online"}
        })

        render(view)
      end)
      |> refute_has("#updating-panel")
    end
  end

  describe "geo location" do
    setup do
      Application.put_env(:nerves_hub, :mapbox_access_token, "abc")
    end

    test "the map is hidden when mapbox isn't configured", %{conn: conn, org: org, product: product, device: device} do
      Application.put_env(:nerves_hub, :mapbox_access_token, nil)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> refute_has("div", text: "Location", exact: true)
    end

    test "the map is hidden when geo is disabled for the product", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _product} = Products.disable_extension_setting(product, "geo")

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> refute_has("div", text: "Location", exact: true)
    end

    test "the map is hidden when geo is disabled for the device", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _device} = Devices.disable_extension_setting(device, "geo")

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> refute_has("div", text: "Location", exact: true)
    end

    test "general info moves to the top of the right column when the map is hidden", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#details-tab > div:first-child h2", text: "General info", exact: true)
      |> refute_has("#details-tab > div:last-child h2", text: "General info", exact: true)

      {:ok, _device} = Devices.disable_extension_setting(device, "geo")

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> refute_has("#details-tab > div:first-child h2", text: "General info", exact: true)
      |> assert_has("#details-tab > div:last-child > div:first-child h2", text: "General info", exact: true)
    end

    test "no location reported", %{conn: conn, org: org, product: product, device: device} do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("div", text: "Location")
      |> assert_has("div", text: "No location information found.")
    end

    test "a report without usable coordinates", %{conn: conn, org: org, product: product, device: device} do
      {:ok, _} = Locations.record(to_device_info(device), %{"latitude" => "", "longitude" => ""})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("div", text: "An error occurred during location resolution: INVALID_LOCATION")
    end

    test "a location error occurred", %{conn: conn, org: org, product: product, device: device} do
      {:ok, _} = Locations.record(to_device_info(device), %{"error_code" => "BOOP", "error_description" => "BEEP"})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("div", text: "Location")
      |> assert_has("div", text: "An error occurred during location resolution: BOOP")
      |> assert_has("div", text: "BEEP")
    end

    test "a location with no source still shows its map", %{conn: conn, org: org, product: product, device: device} do
      {:ok, _} = Locations.record(to_device_info(device), %{"latitude" => 1.5, "longitude" => 2.5})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has(~s(div#device-location-map[data-center-lat="1.5"]))
      |> assert_has("div", text: "1.5000° N, 2.5000° E")
      |> refute_has("#location-card", text: "·")
    end

    test "a location whose fields aren't text or numbers doesn't break the page", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      device_info = to_device_info(device)

      # Before any location, which an error after it wouldn't replace on the page.
      {:ok, _} = Locations.record(device_info, %{"error_code" => %{"a" => 1}, "error_description" => ["b"]})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("div", text: "An error occurred during location resolution: INVALID_LOCATION")

      for location <- [
            %{"latitude" => %{"a" => 1}, "longitude" => [2], "source" => "gps"},
            %{"latitude" => Integer.pow(10, 400), "longitude" => 2, "source" => "gps"},
            %{"latitude" => 1.5, "longitude" => 2.5, "source" => %{"a" => 1}},
            %{"latitude" => 1.5, "longitude" => 2.5, "source" => "gps\0"},
            %{"latitude" => 1.5, "longitude" => 2.5, "source" => <<0xFF>>},
            %{"somewhere" => true}
          ] do
        {:ok, _} = Locations.record(device_info, location)

        conn
        |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
        |> assert_has("h1", text: device.identifier)
        |> assert_has("h2", text: "Location")
      end
    end

    test "the happy path", %{conn: conn, org: org, product: product, device: device} do
      {:ok, _} =
        Locations.record(to_device_info(device), %{
          "latitude" => "-41.3159",
          "longitude" => "174.8185",
          "accuracy" => "20",
          "source" => "geoip"
        })

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("div", text: "Location")
      |> assert_has("div", text: "Approximate, from GeoIP")
      |> assert_has(~s(div#device-location-map[data-center-lat="-41.3159"]))
      |> assert_has(~s(div#device-location-map[data-center-lng="174.8185"]))
    end

    test "an error after a location keeps the map", %{conn: conn, org: org, product: product, device: device} do
      {:ok, _} = Locations.record(to_device_info(device), %{"latitude" => 1.5, "longitude" => 2.5})
      {:ok, _} = Locations.record(to_device_info(device), %{"error_code" => "HTTP_ERROR"})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has(~s(div#device-location-map[data-center-lat="1.5"]))
      |> refute_has("div", text: "An error occurred during location resolution")
    end

    test "the location stays when the device connects again", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _} = Locations.record(to_device_info(device), %{"latitude" => 1.5, "longitude" => 2.5})
      {:ok, _connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has(~s(div#device-location-map[data-center-lat="1.5"]))
    end

    test "says when the location was reported, and on which connection", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      connection = connect(device)
      reported_at = DateTime.add(DateTime.utc_now(), -3, :day)

      {:ok, _} =
        Locations.record(
          %{to_device_info(device) | connection_ref: connection.id},
          %{"latitude" => 1.5, "longitude" => 2.5},
          reported_at
        )

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#location-report-age", text: "Reported 3 days ago")
      |> assert_has("#location-report [role=tooltip]",
        text: DateTimes.to_local_string(reported_at, "UTC", :short_datetime, false)
      )
      |> assert_has("#location-report [role=tooltip]", text: "Sent on this connection")

      :ok = Connections.device_disconnected(connection.id)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#location-report [role=tooltip]", text: "Sent on the device's last connection")

      _connection = connect(device)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#location-report-age", text: "Reported 3 days ago")
      |> assert_has("#location-report [role=tooltip]", text: "Sent before the device last connected")
    end

    test "a failed lookup after a location says so, and which location is shown", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      now = DateTime.utc_now()
      reported_at = DateTime.add(now, -3, :day)
      failed_at = DateTime.add(now, -2, :minute)

      {:ok, _} = Locations.record(to_device_info(device), %{"latitude" => 1.5, "longitude" => 2.5}, reported_at)

      {:ok, _} =
        Locations.record(
          to_device_info(device),
          %{"error_code" => "HTTP_ERROR", "error_description" => "timeout"},
          failed_at
        )

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has(~s(div#device-location-map[data-center-lat="1.5"]))
      |> assert_has("#location-report-age", text: "Lookup failed 2 minutes ago")
      |> refute_has("#location-report-age", text: "Reported")
      |> assert_has("#location-report [role=tooltip] .font-mono", text: "HTTP_ERROR")
      |> assert_has("#location-report [role=tooltip]", text: "timeout")
      |> assert_has("#location-report [role=tooltip]",
        text:
          "Failed #{DateTimes.to_local_string(failed_at, "UTC", :short_datetime, false)}. " <>
            "Showing the location reported #{DateTimes.to_local_string(reported_at, "UTC", :short_datetime, false)}."
      )

      {:ok, _} =
        Locations.record(
          to_device_info(device),
          %{"latitude" => 1.5, "longitude" => 2.5},
          DateTime.add(now, -1, :minute)
        )

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#location-report-age", text: "Reported 1 minute ago")
      |> refute_has("#location-report-age", text: "Lookup failed")
    end

    test "a report with no usable coordinates after a location is an invalid location", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      now = DateTime.utc_now()
      reported_at = DateTime.add(now, -3, :day)
      sent_at = DateTime.add(now, -2, :minute)

      {:ok, _} = Locations.record(to_device_info(device), %{"latitude" => 1.5, "longitude" => 2.5}, reported_at)
      {:ok, _} = Locations.record(to_device_info(device), %{"latitude" => "", "longitude" => ""}, sent_at)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#location-report-age", text: "Invalid location 2 minutes ago")
      |> assert_has("#location-report [role=tooltip] .font-mono", text: "INVALID_LOCATION")
      |> assert_has("#location-report [role=tooltip]",
        text: "Sent #{DateTimes.to_local_string(sent_at, "UTC", :short_datetime, false)}. Showing the location reported"
      )
    end

    test "a location set by hand doesn't say when it was reported", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _} = Locations.record(to_device_info(device), %{"latitude" => 1.5, "longitude" => 2.5})
      {:ok, device} = Devices.update_device(device, %{custom_location_coordinates: [3.0, 4.0]})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has(~s(div#device-location-map[data-center-lat="3.0"]))
      |> refute_has("#location-report-age")
    end
  end

  describe "map style" do
    setup %{device: device} do
      Application.put_env(:nerves_hub, :mapbox_access_token, "abc")

      {:ok, _} =
        Locations.record(to_device_info(device), %{
          "latitude" => "-41.3159",
          "longitude" => "174.8185",
          "source" => "geoip"
        })

      :ok
    end

    test "the map follows the theme until the user picks a style", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("div#device-location-map")
      |> refute_has("div#device-location-map[data-map-style]")
      |> assert_has(~s(#map-style-menu button[aria-checked="true"]), text: "Match theme")
    end

    test "picking a style saves it and restyles the map", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> click_button(~s(#map-style-menu button[phx-value-style="satellite"]), "Satellite")
      |> assert_has(~s(div#device-location-map[data-map-style="satellite"]))
      |> assert_has(~s(#map-style-menu button[aria-checked="true"]), text: "Satellite")

      assert %{map_style: :satellite} = Accounts.get_user!(user.id).display_preferences
    end

    test "picking Match theme goes back to following the theme", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      {:ok, _user} = Accounts.update_user_map_style(user, :outdoors)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has(~s(div#device-location-map[data-map-style="outdoors"]))
      |> click_button("#map-style-menu button", "Match theme")
      |> refute_has("div#device-location-map[data-map-style]")

      assert %{map_style: nil} = Accounts.get_user!(user.id).display_preferences
    end

    test "picking a style keeps the user's other preferences", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      {:ok, user} = Accounts.update_user_default_columns(user, :device_list_columns, [:health, :tags])

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> click_button(~s(#map-style-menu button[phx-value-style="streets"]), "Streets")

      assert %{map_style: :streets, device_list_columns: [:health, :tags]} =
               Accounts.get_user!(user.id).display_preferences
    end

    test "the location editor uses the user's style", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      {:ok, _user} = Accounts.update_user_map_style(user, :satellite_streets)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> click_button("Manually update location")
      |> assert_has(~s(div#device-location-map-with-geocoder[data-map-style="satellite_streets"]))
      |> click_button(~s(#map-style-menu button[phx-value-style="dark"]), "Dark")
      |> assert_has(~s(div#device-location-map-with-geocoder[data-map-style="dark"]))
    end

    test "an unknown style isn't saved", %{conn: conn, org: org, product: product, device: device, user: user} do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> unwrap(fn view ->
        view
        |> element(~s(#map-style-menu button[phx-value-style="streets"]))
        |> render_click(%{"style" => "watercolor"})
      end)
      |> assert_has("#flash-error", text: "Your map style couldn't be saved.")

      assert is_nil(Accounts.get_user!(user.id).display_preferences)
    end

    test "a style that's no longer known loads as following the theme", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      # As if a style had been removed after the user picked it.
      {1, _} =
        Repo.update_all(
          from(u in User,
            where: u.id == ^user.id,
            update: [set: [display_preferences: fragment(~s|jsonb_build_object('map_style', 'watercolor')|)]]
          ),
          []
        )

      assert %{map_style: nil} = Accounts.get_user!(user.id).display_preferences

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("div#device-location-map")
      |> refute_has("div#device-location-map[data-map-style]")
    end
  end

  describe "arranging the details boxes" do
    setup do
      Application.put_env(:nerves_hub, :mapbox_access_token, "abc")
    end

    test "dropping a box saves the layout and renders it", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#device-details-left > #device-details-box-general_info")
      |> unwrap(fn view ->
        view
        |> element("#device-details-left")
        |> render_hook("arrange-device-details", %{
          "left" => ["deployment", "health"],
          "right" => ["general_info", "location", "network_identities", "support_scripts"]
        })
      end)
      |> assert_has("#device-details-right > #device-details-box-general_info:first-child")
      |> assert_has("#device-details-left > #device-details-box-deployment:first-child")

      # Alarms are a row in the Health card, so the old alarms box isn't on the
      # page to be dragged and goes back to the place it had.
      assert %{
               device_details_left: [:deployment | _] = left,
               device_details_right: [:general_info, :location | _]
             } =
               Accounts.get_user!(user.id).display_preferences

      assert Enum.sort(left) == [:alarms, :deployment, :health]
    end

    test "a hidden box keeps its place in the saved layout", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      {:ok, _device} = Devices.disable_extension_setting(device, "geo")

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> refute_has("#device-details-box-location")
      |> unwrap(fn view ->
        view
        |> element("#device-details-right")
        |> render_hook("arrange-device-details", %{
          "left" => ["health", "alarms", "deployment"],
          "right" => ["network_identities", "general_info", "support_scripts"]
        })
      end)

      assert %{device_details_right: [:location, :network_identities, :general_info, :support_scripts]} =
               Accounts.get_user!(user.id).display_preferences
    end

    test "hidden boxes in the same column go back in their old order", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      {:ok, _user} =
        Accounts.update_user_device_details_layout(
          user,
          [:health, :location, :alarms, :general_info],
          [:deployment, :network_identities, :support_scripts]
        )

      # Hides both the map and alarms, which sit next to each other on the left.
      {:ok, device} = Devices.disable_extension_setting(device, "geo")
      {:ok, _device} = Devices.disable_extension_setting(device, "health")

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> refute_has("#device-details-box-location")
      |> refute_has("#device-details-box-alarms")
      |> unwrap(fn view ->
        view
        |> element("#device-details-right")
        |> render_hook("arrange-device-details", %{
          "left" => ["health", "general_info"],
          "right" => ["network_identities", "deployment", "support_scripts"]
        })
      end)

      assert %{
               device_details_left: [:health, :location, :alarms, :general_info],
               device_details_right: [:network_identities, :deployment, :support_scripts]
             } = Accounts.get_user!(user.id).display_preferences
    end

    test "a box name that's no longer known is skipped when the user loads", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      # As if a box had been removed after this layout was saved.
      {1, _} =
        Repo.update_all(
          from(u in User,
            where: u.id == ^user.id,
            update: [
              set: [
                display_preferences:
                  fragment(
                    ~s|jsonb_build_object('device_details_left', '["retired_box", "general_info", "health"]'::jsonb, 'device_details_right', '["location"]'::jsonb)|
                  )
              ]
            ]
          ),
          []
        )

      assert %{device_details_left: [:general_info, :health], device_details_right: [:location]} =
               Accounts.get_user!(user.id).display_preferences

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#device-details-left > #device-details-box-general_info:first-child")
    end

    test "an arranged layout isn't rearranged when the map is hidden", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      {:ok, _user} =
        Accounts.update_user_device_details_layout(
          user,
          [:health, :alarms, :general_info, :deployment],
          [:location, :network_identities, :support_scripts]
        )

      {:ok, _device} = Devices.disable_extension_setting(device, "geo")

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#device-details-left > #device-details-box-general_info")
      |> assert_has("#device-details-right > #device-details-box-network_identities:first-child")
    end

    test "unknown box names are ignored", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> unwrap(fn view ->
        view
        |> element("#device-details-left")
        |> render_hook("arrange-device-details", %{
          "left" => ["health", "weather", "alarms", "general_info", "deployment"],
          "right" => ["location", "network_identities", "support_scripts"]
        })
      end)

      assert %{device_details_left: [:health, :alarms, :general_info, :deployment]} =
               Accounts.get_user!(user.id).display_preferences
    end
  end

  describe "device health" do
    test "opening the page is the whole of its part in health reporting", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      refute PubSub.watched?(device.id, :health)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)

      # The page used to run a timer and ask the device for a report itself,
      # once per open page, on top of the interval the platform already had.
      # Now it says it is watching and `NervesHub.Extensions.Health` does the
      # asking -- once, however many people are looking.
      assert PubSub.watched?(device.id, :health)
    end

    test "no device health", %{conn: conn, org: org, product: product, device: device} do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("div", text: "Health")
      |> assert_has("div", text: "No device health information has been received.")
    end

    test "has active alarms", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      Fixtures.device_alarms_fixture(device, %{"SomeAlarm" => "Some description"})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("div", text: "Health")
      |> assert_has("div", text: "Alarms")
      |> assert_has("code", text: "SomeAlarm")
    end

    test "has no active alarms", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("div", text: "Health")
      |> assert_has("#alarms", text: "None active")

      Fixtures.device_alarms_fixture(device, %{})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("div", text: "Health")
      |> assert_has("#alarms", text: "None active")
    end

    test "alarms appear and clear while the page is open", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      session =
        conn
        |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
        |> assert_has("#alarms", text: "None active")

      :ok = Devices.Alarms.raise_alarm(to_device_info(device), "SomeAlarm", "Some description")

      session = assert_has(session, "code", text: "SomeAlarm", timeout: 1000)

      :ok = Devices.Alarms.clear_alarm(to_device_info(device), "SomeAlarm")

      assert_has(session, "#alarms", text: "None active", timeout: 1000)
    end

    test "alarms show when only the alarms extension is on", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _} = Products.disable_extension_setting(product, "health")
      {:ok, _} = Products.enable_extension_setting(product, "alarms")

      Fixtures.device_alarms_fixture(device, %{"SomeAlarm" => "Some description"})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("div", text: "Alarms")
      |> assert_has("code", text: "SomeAlarm")
    end

    test "full set of metrics", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      metrics = %{
        "cpu_temp" => 30,
        "load_15min" => 0.00,
        "load_1min" => 0.00,
        "load_5min" => 0.00,
        "mem_size_mb" => 7892,
        "mem_used_mb" => 100,
        "mem_used_percent" => 60
      }

      assert {:ok, stored} = Metrics.record(to_device_info(device), metrics)

      assert map_size(stored) == 7

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("div", text: "Health")
      |> assert_has("div", text: "Load average")
      |> assert_has("span", text: "0", exact: true, count: 3)
      |> assert_has("div", text: "Memory")
      |> assert_has("span", text: "100")
      |> assert_has("span", text: "60")
      |> assert_has("div", text: "CPU")
      |> assert_has("span", text: "30 °C")
    end

    test "cpu temp missing", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      metrics = %{
        "load_15min" => 1.23,
        "load_1min" => 4.56,
        "load_5min" => 7.89,
        "mem_size_mb" => 7892,
        "mem_used_mb" => 100,
        "mem_used_percent" => 60
      }

      assert {:ok, stored} = Metrics.record(to_device_info(device), metrics)

      assert map_size(stored) == 6

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("div", text: "Health")
      |> assert_has("div", text: "Load average")
      |> assert_has("span", text: "1.23")
      |> assert_has("span", text: "4.56")
      |> assert_has("span", text: "7.89")
      |> assert_has("div", text: "Memory")
      |> assert_has("span", text: "100")
      |> assert_has("span", text: "60")
      |> assert_has("span", text: "Last reported")
      |> assert_has("time", text: "now")
    end

    test "rounds load averages and shows disk as its own gauge", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      metrics = %{
        "load_1min" => 0.3168665579,
        "load_5min" => 0.2655176992,
        "load_15min" => 0.1808042,
        "disk_used_percentage" => 78.2,
        "disk_total_kb" => 31_457_280,
        "disk_available_kb" => 6_815_744
      }

      assert {:ok, stored} = Metrics.record(to_device_info(device), metrics)

      assert map_size(stored) == 6

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#health-card span", text: "0.32", exact: true)
      |> assert_has("#health-card span", text: "0.27", exact: true)
      |> assert_has("#health-card span", text: "0.18", exact: true)
      |> refute_has("#health-card", text: "0.3168")
      |> assert_has("#health-card span", text: "Disk · 30 GB")
      |> assert_has("#health-card span", text: "23.5", exact: true)
      |> assert_has("#health-card span", text: "78%")
    end

    # A device over the per-report key cap can have `mem_used_percent` cut
    # while `mem_used_mb` survives, since the cap keeps keys in sorted order.
    test "memory used without a percentage", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      assert {:ok, stored} = Metrics.record(to_device_info(device), %{"mem_size_mb" => 7892, "mem_used_mb" => 100})
      assert map_size(stored) == 2

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("div", text: "Memory")
      |> assert_has("span", text: "100")
      |> refute_has("span.text-warning", text: "%")
    end
  end

  describe "engaged health metrics" do
    test "are pinned above the featured tiles with their reason, colored by level", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _} = Metrics.record(to_device_info(device), %{"cpu_usage_percent" => 93.0, "mem_used_percent" => 85.0})

      # Reasons as the evaluator writes them; they come back string-keyed.
      {:ok, _} =
        Fixtures.device_health_fixture(%{
          "device_id" => device.id,
          "data" => %{},
          "status" => :unhealthy,
          "status_reasons" => %{
            warning: %{"mem_used_percent" => %{value: 60, threshold: 70.0, period_seconds: 3600, aggregation: :share}},
            unhealthy: %{
              "cpu_usage_percent" => %{value: 80, threshold: 90.0, period_seconds: 3600, aggregation: :share}
            }
          }
        })

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("span.text-alert-content", text: "at or over 90 for 80% of 1h")
      |> assert_has("span.text-warning-content", text: "at or over 70 for 60% of 1h")
    end
  end

  describe "firmware selection" do
    test "updates when new firmware is available", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      conn =
        conn
        |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
        |> assert_has("h1", text: device.identifier)
        |> assert_has("option[value=\"#{firmware.uuid}\"]", text: firmware.version)

      new_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      conn
      |> assert_has("option[value=\"#{new_firmware.uuid}\"]", text: new_firmware.version)
      |> assert_has("p",
        text:
          "New firmware #{new_firmware.version} (#{String.slice(new_firmware.uuid, 0..7)}) is available for selection"
      )
    end

    test "updates when firmware is deleted", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      firmware_1 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      firmware_2 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      conn =
        conn
        |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
        |> assert_has("h1", text: device.identifier)
        |> assert_has("option[value=\"#{firmware_1.uuid}\"]", text: firmware_1.version)
        |> assert_has("option[value=\"#{firmware_2.uuid}\"]", text: firmware_2.version)

      Firmwares.delete_firmware(firmware_1)

      conn
      |> assert_has("option[value=\"#{firmware_2.uuid}\"]", text: firmware_2.version)
      |> refute_has("option[value=\"#{firmware_1.uuid}\"]", text: firmware_1.version)
      |> assert_has("p",
        text:
          "Firmware #{firmware_1.version} (#{String.slice(firmware_1.uuid, 0..7)}) has been deleted by another user."
      )
    end
  end

  describe "update mode picker" do
    setup %{device: device, deployment_group: deployment_group} do
      device =
        device
        |> Ecto.Changeset.change(%{deployment_id: deployment_group.id})
        |> Repo.update!()

      %{device: device}
    end

    test "offers all three modes, marking the one in force", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#update-mode-menu button", text: "Automatic")
      |> assert_has("#update-mode-menu button", text: "Device managed")
      |> assert_has("#update-mode-menu button", text: "Off")
      |> assert_has("#update-mode-toggle[aria-label='Firmware updates: Automatic']")
    end

    test "choosing a mode changes it and says so", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> within("#update-mode-menu", fn session -> click_button(session, "Device managed") end)
      |> assert_has("div", text: "Firmware updates set to device managed.")

      assert Repo.reload(device).update_mode == :device_managed
    end

    test "the change is audited against the user who made it", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> within("#update-mode-menu", fn session -> click_button(session, "Off") end)

      assert [audit_log | _] = AuditLogs.logs_for(Repo.reload(device))
      assert audit_log.description =~ "User #{user.name} set the update mode"
      assert audit_log.description =~ "off"
    end

    test "a device in the penalty box shows that instead of the picker", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      device =
        device
        |> Ecto.Changeset.change(%{
          updates_blocked_until: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)
        })
        |> Repo.update!()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("button[aria-label='Clear the penalty box']")
      |> refute_has("#update-mode-toggle")
    end
  end

  describe "available update" do
    test "no available update exists", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      deployment_group: deployment_group
    } do
      device =
        device
        |> Ecto.Changeset.change(%{deployment_id: deployment_group.id})
        |> Repo.update!()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> refute_has("span", text: "Update available")
    end

    test "available update exists", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      device: device,
      deployment_group: deployment_group,
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      device =
        device
        |> Ecto.Changeset.change(%{deployment_id: deployment_group.id, status: :provisioned})
        |> Repo.update!()

      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)

      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(deployment_group, firmware, nil, user, %{})

      {:ok, _deployment_group} =
        ManagedDeployments.update_deployment_group(deployment_group, %{is_active: true}, user)

      NervesHubWeb.Endpoint.subscribe("device:#{device.id}")

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("span", text: "Update available")
      |> click_button("Skip the queue")
      |> assert_has("div", text: "Pushing available firmware update")

      assert Repo.aggregate(DeviceUpdateAttempt, :count) == 1

      topic = "device:#{device.id}"

      assert_receive %Broadcast{
        topic: ^topic,
        event: "update"
      }
    end

    test "available update exists but deployment is not active", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      device: device,
      deployment_group: deployment_group,
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      device =
        device
        |> Ecto.Changeset.change(%{deployment_id: deployment_group.id})
        |> Repo.update!()

      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)

      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      NervesHub.ManagedDeployments.update_deployment_group(deployment_group, %{is_active: false}, user)
      NervesHub.ManagedDeployments.create_deployment_release(deployment_group, firmware, nil, user, %{})

      NervesHubWeb.Endpoint.subscribe("device:#{device.id}")

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> refute_has("span", text: "Update available")
      |> refute_has("button", text: "Skip the queue")
      |> refute_has("#firmware-updates-card span", text: "Device is up to date")
      |> assert_has("#firmware-updates-card span", text: "Group is paused")

      assert Repo.aggregate(DeviceUpdateAttempt, :count) == 0
    end

    test "a device in the penalty box isn't up to date", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      device: device,
      deployment_group: deployment_group,
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(deployment_group, firmware, nil, user, %{})

      {:ok, _deployment_group} =
        ManagedDeployments.update_deployment_group(deployment_group, %{is_active: true}, user)

      device
      |> Ecto.Changeset.change(%{
        deployment_id: deployment_group.id,
        updates_blocked_until: DateTime.add(DateTime.utc_now(:second), 3600)
      })
      |> Repo.update!()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#firmware-updates-card span", text: "Updates blocked for")
      |> refute_has("#firmware-updates-card span", text: "Device is up to date")
      |> refute_has("button", text: "Skip the queue")
    end

    test "a device with updates off isn't up to date", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      device: device,
      deployment_group: deployment_group,
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(deployment_group, firmware, nil, user, %{})

      {:ok, _deployment_group} =
        ManagedDeployments.update_deployment_group(deployment_group, %{is_active: true}, user)

      device
      |> Ecto.Changeset.change(%{deployment_id: deployment_group.id, update_mode: :off})
      |> Repo.update!()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#firmware-updates-card span", text: "Firmware updates are off")
      |> refute_has("#firmware-updates-card span", text: "Device is up to date")
      |> refute_has("button", text: "Skip the queue")
    end

    test "a device running the group's release is up to date", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      deployment_group: deployment_group
    } do
      device
      |> Ecto.Changeset.change(%{deployment_id: deployment_group.id})
      |> Repo.update!()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#firmware-updates-card span", text: "Device is up to date")
    end
  end

  describe "support scripts" do
    test "no scripts available", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> refute_has("h3", text: "Support Scripts")
    end

    test "list scripts", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      {:ok, script} =
        NervesHub.Scripts.create(product, user, %{name: "MOTD", text: "NervesMOTD.print()"})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#support-scripts-card", text: "Support scripts")
      |> assert_has("select#script_id option[value=\"#{script.id}\"]", text: "MOTD")
      # No script is selected by default, so a placeholder option is shown
      # and the run button stays disabled.
      |> assert_has("select#script_id option[value=\"\"]", text: "Select a support script")
      |> assert_has("button[disabled]", text: "Run script")
      # With a small number of scripts, the native dropdown is used (no search).
      |> refute_has("#script-autocomplete")
    end

    test "the picker shows which language each script is written in", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      {:ok, elixir_script} =
        NervesHub.Scripts.create(product, user, %{name: "MOTD", text: "NervesMOTD.print()"})

      {:ok, shell_script} =
        NervesHub.Scripts.create(product, user, %{
          name: "Disk usage",
          text: "df -h",
          language: :shell
        })

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("select#script_id option[value=\"#{elixir_script.id}\"]", text: "MOTD (Elixir)")
      |> assert_has("select#script_id option[value=\"#{shell_script.id}\"]", text: "Disk usage (Shell)")
    end

    test "the searchable picker is given each script's language", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      for i <- 1..10 do
        {:ok, _} = NervesHub.Scripts.create(product, user, %{name: "Script #{i}", text: "ignored"})
      end

      {:ok, _} =
        NervesHub.Scripts.create(product, user, %{
          name: "Disk usage",
          text: "df -h",
          language: :shell
        })

      # The hook renders the suggestion list from this attribute, so it is where
      # the language has to reach the browser.
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has(~s(#script-autocomplete[data-scripts*='"language":"Shell"']))
      |> assert_has(~s(#script-autocomplete[data-scripts*='"language":"Elixir"']))
      |> assert_has(~s(#script-autocomplete[data-scripts*='"name":"Disk usage"']))
    end

    test "more than 10 scripts switches to a searchable autocomplete", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      for i <- 1..11 do
        {:ok, _script} =
          NervesHub.Scripts.create(product, user, %{name: "Script #{i}", text: "ignored"})
      end

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#support-scripts-card", text: "Support scripts")
      # The native <select> is replaced by the searchable combobox.
      |> refute_has("select#script_id")
      |> assert_has("#script-autocomplete[phx-hook=\"ScriptAutocomplete\"]")
      |> assert_has("input#script_search")
      |> assert_has("button", text: "Run script")
    end
  end

  describe "deployment group" do
    test "eligible deployment groups are listed when device is provisioned", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user,
      deployment_group: deployment_group,
      fixture: %{firmware: firmware},
      tmp_dir: tmp_dir
    } do
      _ = Devices.set_as_provisioned!(device)
      org_key2 = Fixtures.org_key_fixture(org, user, tmp_dir)

      mismatched_firmware =
        Fixtures.firmware_fixture(org_key2, product, %{platform: "Vulture", architecture: "arm", dir: tmp_dir})

      mismatched_firmware_deployment_group =
        Fixtures.deployment_group_fixture(mismatched_firmware, %{
          name: "Vulture Deployment 2025",
          user: user
        })

      deployment_group2 =
        Fixtures.deployment_group_fixture(firmware, %{name: "Beta Deployment", user: user})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("option", text: deployment_group.name)
      |> assert_has("option", text: deployment_group2.name)
      |> refute_has("option", text: mismatched_firmware_deployment_group.name)
    end

    test "product's deployment groups are listed when device is registered", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user,
      deployment_group: deployment_group,
      fixture: %{firmware: firmware},
      tmp_dir: tmp_dir
    } do
      assert device.status == :registered
      org_key2 = Fixtures.org_key_fixture(org, user, tmp_dir)
      product2 = Fixtures.product_fixture(user, org, %{name: "Product 123"})
      firmware2 = Fixtures.firmware_fixture(org_key2, product2, %{dir: tmp_dir})

      deployment_group_from_product2 =
        Fixtures.deployment_group_fixture(firmware2, %{
          name: "Vulture Deployment 2025",
          user: user
        })

      deployment_group2 =
        Fixtures.deployment_group_fixture(firmware, %{name: "Beta Deployment", user: user})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("option", text: deployment_group.name)
      |> assert_has("option", text: deployment_group2.name)
      |> refute_has("option", text: deployment_group_from_product2.name)
    end

    test "clears deployment and eligible deployments list is refreshed", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      deployment_group: deployment_group
    } do
      device =
        device
        |> Ecto.Changeset.change(%{deployment_id: deployment_group.id, status: :provisioned})
        |> Repo.update!()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> unwrap(fn view ->
        render_change(view, "remove-from-deployment-group")
      end)
      |> assert_has("select#deployment_group option", text: "Select a deployment group")

      assert_receive %Broadcast{event: "deployment_updated"}

      refute Repo.reload(device) |> Map.get(:deployment_id)
    end

    test "cannot clear deployment if no deployment is set", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> refute_has("a", text: "Remove From Deployment")
    end

    test "displays and sets product deployments for unprovisioned device", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      deployment_group: deployment_group
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("select#deployment_group option", text: "Select a deployment group")
      |> unwrap(fn view ->
        render_change(view, "set-deployment-group", %{"deployment_id" => deployment_group.id})
      end)
      |> assert_has("p",
        text:
          "The device will be removed from the deployment group when it connects if its architecture and platform don't match."
      )
    end

    test "sets deployment, creates audit, and broadcasts to the devices channel", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      deployment_group: deployment_group
    } do
      # Set device status to :provisioned for deployment eligibility
      %{status: :provisioned} = Devices.set_as_provisioned!(device)

      assert Enum.empty?(AuditLogs.logs_for(device))

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("option", text: "Select a deployment group")
      |> select("Deployment group", exact_option: false, option: deployment_group.name)
      |> click_button("Assign")
      |> refute_has("div", text: "No assigned deployment group")

      assert Repo.reload(device) |> Map.get(:deployment_id)
      assert length(AuditLogs.logs_for(device)) == 1

      device_topic = "device:#{device.id}"
      assert_receive %Broadcast{topic: ^device_topic, event: "deployment_updated"}
    end

    test "'no eligible deployments' text displays properly", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      deployment_group: deployment_group
    } do
      # Set device status to :provisioned for deployment eligibility
      %{status: :provisioned} = Devices.set_as_provisioned!(device)
      _ = ManagedDeployments.delete_deployment_group(deployment_group)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("span",
        text: "No deployment groups match the device's platform and architecture."
      )
      |> refute_has("option", text: "Select a deployment group")
    end
  end

  describe "skip the queue when there is an available update" do
    test "only shows the button if an update is available", %{
      conn: conn,
      user: user,
      org: org,
      org_key: org_key,
      product: product,
      device: device,
      deployment_group: deployment_group,
      tmp_dir: tmp_dir
    } do
      assert device.update_mode == :automatic

      device = Deployments.update_deployment_group(device, deployment_group)
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)
      device = Devices.set_as_provisioned!(device)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> refute_has("button", text: "Skip the queue")

      new_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(deployment_group, new_firmware, nil, user, %{})

      {:ok, _deployment_group} =
        ManagedDeployments.update_deployment_group(deployment_group, %{is_active: true}, user)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("button", text: "Skip the queue")
    end

    test "allows a device to be sent the available update immediately, using the default url config", %{
      conn: conn,
      user: user,
      org: org,
      org_key: org_key,
      product: product,
      device: device,
      deployment_group: deployment_group,
      tmp_dir: tmp_dir
    } do
      assert device.update_mode == :automatic

      device = Deployments.update_deployment_group(device, deployment_group)
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)
      device = Devices.set_as_provisioned!(device)

      new_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(deployment_group, new_firmware, nil, user, %{})

      {:ok, _deployment_group} =
        ManagedDeployments.update_deployment_group(deployment_group, %{is_active: true}, user)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> click_button("Skip the queue")

      %{version: version, architecture: architecture, platform: platform} = new_firmware

      assert_receive %Broadcast{
        payload: %{
          firmware_url: firmware_url,
          firmware_meta: %{
            version: ^version,
            architecture: ^architecture,
            platform: ^platform
          }
        },
        event: "update"
      }

      assert String.starts_with?(firmware_url, "http://localhost:1234")

      assert Repo.reload(device).update_mode == :automatic
    end

    test "refuses to skip the queue while the device is already updating", %{
      conn: conn,
      user: user,
      org: org,
      org_key: org_key,
      product: product,
      device: device,
      deployment_group: deployment_group,
      tmp_dir: tmp_dir
    } do
      device = Deployments.update_deployment_group(device, deployment_group)
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)
      device = Devices.set_as_provisioned!(device)

      new_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(deployment_group, new_firmware, nil, user, %{})

      {:ok, _deployment_group} =
        ManagedDeployments.update_deployment_group(deployment_group, %{is_active: true}, user)

      device.id
      |> DeviceUpdateAttempt.manual_requested_changeset(new_firmware)
      |> Repo.insert!()

      # The button gives way to the update under way, so the event is sent
      # directly, as a page loaded before the update started would send it.
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#firmware-updates-card", text: "Installing on this device now")
      |> refute_has("button", text: "Skip the queue")
      |> unwrap(&render_click(&1, "push-available-update", %{}))
      |> assert_has("div",
        text: "The device is already updating. Wait for that update to finish before sending another."
      )

      refute_receive %Broadcast{event: "update"}, 200
    end

    test "allows a device to be sent the available update immediately, using the available Org `firmware_proxy_url` setting",
         %{
           conn: conn,
           user: user,
           org: org,
           org_key: org_key,
           product: product,
           device: device,
           deployment_group: deployment_group,
           tmp_dir: tmp_dir
         } do
      Org
      |> where(id: ^org.id)
      |> Repo.update_all(set: [settings: %Org.Settings{firmware_proxy_url: "https://files.customer.com/download"}])

      assert device.update_mode == :automatic

      device = Deployments.update_deployment_group(device, deployment_group)
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)
      device = Devices.set_as_provisioned!(device)

      new_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(deployment_group, new_firmware, nil, user, %{})

      {:ok, _} = ManagedDeployments.update_deployment_group(deployment_group, %{is_active: true}, user)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> click_button("Skip the queue")

      %{version: version, architecture: architecture, platform: platform} = new_firmware

      assert_receive %Broadcast{
        payload: %{
          firmware_url: firmware_url,
          firmware_meta: %{
            version: ^version,
            architecture: ^architecture,
            platform: ^platform
          }
        },
        event: "update"
      }

      assert String.starts_with?(firmware_url, "https://files.customer.com/download?")

      assert Repo.reload(device).update_mode == :automatic
    end

    test "allows a device to be sent the available delta update immediately, if a delta is available", %{
      conn: conn,
      user: user,
      org: org,
      org_key: org_key,
      product: product,
      device: device,
      deployment_group: deployment_group,
      tmp_dir: tmp_dir
    } do
      assert device.update_mode == :automatic

      metadata = Map.put(device.firmware_metadata, :fwup_version, "1.13.0") |> Map.from_struct()
      Devices.update_device(device, %{firmware_metadata: metadata})

      device = Deployments.update_deployment_group(device, deployment_group)
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)
      device = Devices.set_as_provisioned!(device)

      new_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      Firmware
      |> where(id: ^new_firmware.id)
      |> Repo.update_all(set: [delta_updatable: true, version: "2.0.0"])

      {:ok, firmware} = Firmwares.get_firmware_by_product_id_and_uuid(device.product_id, device.firmware_metadata.uuid)
      _ = Fixtures.firmware_delta_fixture(firmware, new_firmware)

      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(deployment_group, new_firmware, nil, user, %{})

      {:ok, _deployment_group} =
        ManagedDeployments.update_deployment_group(deployment_group, %{is_active: true, delta_updatable: true}, user)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> click_button("Skip the queue")

      %{architecture: architecture, platform: platform} = new_firmware

      assert_receive %Broadcast{
        payload: %{
          firmware_url: firmware_url,
          firmware_meta: %{
            version: "2.0.0",
            architecture: ^architecture,
            platform: ^platform
          }
        },
        event: "update"
      }

      assert String.ends_with?(firmware_url, ".delta.fw")

      assert Repo.reload(device).update_mode == :automatic
    end
  end

  describe "sending a manual full update" do
    test "lists only eligible firmwares for device", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user,
      fixture: %{firmware: firmware},
      tmp_dir: tmp_dir
    } do
      mismatched_architecture_firmware =
        Fixtures.org_key_fixture(org, user, tmp_dir)
        |> Fixtures.firmware_fixture(product, %{architecture: "arm", version: "1.5.0", dir: tmp_dir})

      mismatched_platform_firmware =
        Fixtures.org_key_fixture(org, user, tmp_dir)
        |> Fixtures.firmware_fixture(product, %{platform: "Vulture", version: "1.6.0", dir: tmp_dir})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("option", text: firmware.version)
      |> refute_has("option", text: mismatched_architecture_firmware.version)
      |> refute_has("option", text: mismatched_platform_firmware.version)
    end

    test "cannot send when device is disconnected", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      device = %{id: device_id} = Repo.preload(device, :latest_connection)
      refute device.latest_connection

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("button[disabled]", text: "Send update…")

      Ecto.Changeset.change(%DeviceConnection{}, %{
        device_id: device_id,
        established_at: DateTime.utc_now(),
        last_seen_at: DateTime.utc_now(),
        disconnected_at: DateTime.utc_now(),
        status: :disconnected
      })
      |> Repo.insert!()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("button[disabled]", text: "Send update…")
    end

    test "broadcasts the firmware update request, using the default url config", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      fixture: %{firmware: firmware}
    } do
      assert device.update_mode == :automatic

      Ecto.Changeset.change(%DeviceConnection{}, %{
        device_id: device.id,
        established_at: DateTime.utc_now(),
        last_seen_at: DateTime.utc_now(),
        status: :connected
      })
      |> Repo.insert!()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> select("Firmware", option: firmware.version, exact_option: false)
      |> click_button("Send update…")

      %{version: version, architecture: architecture, platform: platform} = firmware

      assert_receive %Broadcast{
        payload: %{
          firmware_url: firmware_url,
          firmware_meta: %{
            version: ^version,
            architecture: ^architecture,
            platform: ^platform
          }
        },
        event: "update"
      }

      assert String.starts_with?(firmware_url, "http://localhost:1234")

      assert Repo.reload(device).update_mode == :off
    end

    test "broadcasts the firmware update request, and includes the Orgs `firmware_proxy_url` setting", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      fixture: %{firmware: firmware}
    } do
      Org
      |> where(id: ^org.id)
      |> Repo.update_all(set: [settings: %Org.Settings{firmware_proxy_url: "https://files.customer.com/download"}])

      assert device.update_mode == :automatic

      Ecto.Changeset.change(%DeviceConnection{}, %{
        device_id: device.id,
        established_at: DateTime.utc_now(),
        last_seen_at: DateTime.utc_now(),
        status: :connected
      })
      |> Repo.insert!()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> select("Firmware", option: firmware.version, exact_option: false)
      |> click_button("Send update…")

      %{version: version, architecture: architecture, platform: platform} = firmware

      assert_receive %Broadcast{
        payload: %{
          firmware_url: firmware_url,
          firmware_meta: %{
            version: ^version,
            architecture: ^architecture,
            platform: ^platform
          }
        },
        event: "update"
      }

      assert String.starts_with?(firmware_url, "https://files.customer.com/download?firmware=")

      assert Repo.reload(device).update_mode == :off
    end

    test "broadcasts the firmware update request using the 'send delta' option", %{
      conn: conn,
      org: org,
      org_key: org_key,
      product: product,
      device: device,
      tmp_dir: tmp_dir
    } do
      assert device.update_mode == :automatic

      new_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      firmware_metadata = Map.put(device.firmware_metadata, :fwup_version, "1.13.0")

      Ecto.Changeset.change(%DeviceConnection{}, %{
        device_id: device.id,
        established_at: DateTime.utc_now(),
        last_seen_at: DateTime.utc_now(),
        status: :connected
      })
      |> Repo.insert!()

      Device
      |> where(id: ^device.id)
      |> Repo.update_all(set: [firmware_metadata: firmware_metadata])

      device = Repo.reload(device)

      Firmware
      |> where(id: ^new_firmware.id)
      |> Repo.update_all(set: [delta_updatable: true, version: "2.0.0"])

      new_firmware = Repo.reload(new_firmware)

      {:ok, firmware} = Firmwares.get_firmware_by_product_id_and_uuid(device.product_id, device.firmware_metadata.uuid)
      _ = Fixtures.firmware_delta_fixture(firmware, new_firmware)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> select("Firmware", option: new_firmware.version, exact_option: false)
      |> click_button("Send delta update")

      %{version: version, architecture: architecture, platform: platform} = new_firmware

      assert_receive %Broadcast{
        payload: %{
          firmware_url: firmware_url,
          firmware_meta: %{
            version: ^version,
            architecture: ^architecture,
            platform: ^platform
          }
        },
        event: "update"
      }

      assert String.ends_with?(firmware_url, ".delta.fw")

      assert Repo.reload(device).update_mode == :off
    end

    test "is refused while the device is already updating", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      fixture: %{firmware: firmware}
    } do
      Ecto.Changeset.change(%DeviceConnection{}, %{
        device_id: device.id,
        established_at: DateTime.utc_now(),
        last_seen_at: DateTime.utc_now(),
        status: :connected
      })
      |> Repo.insert!()

      device.id
      |> DeviceUpdateAttempt.manual_requested_changeset(firmware)
      |> Repo.insert!()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> select("Firmware", option: firmware.version, exact_option: false)
      |> click_button("Send update…")
      |> assert_has("div",
        text: "The device is already updating. Wait for that update to finish before sending another."
      )

      refute_receive %Broadcast{event: "update"}, 200

      assert Repo.reload(device).update_mode == :automatic
    end
  end

  describe "firmware validation and revert detection" do
    test "does not show the firmware box in the header if the firmware isn't reverted, or validated, or not validated",
         %{
           conn: conn,
           org: org,
           product: product,
           device: device
         } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> refute_has("span", text: "Firmware:")
    end

    test "shows if a firmware revert is detected", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      Device
      |> where(id: ^device.id)
      |> Repo.update_all(set: [firmware_auto_revert_detected: true])

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("span", text: "Revert detected")
    end

    test "shows if the firmware has been validated", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      Device
      |> where(id: ^device.id)
      |> Repo.update_all(set: [firmware_validation_status: :validated])

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("span", text: "Validated")
    end

    test "shows if the firmware has not been validated", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      Device
      |> where(id: ^device.id)
      |> Repo.update_all(set: [firmware_validation_status: :not_validated])

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("span", text: "Not validated")
    end

    test "does not show if the firmware validation is unknown", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      Device
      |> where(id: ^device.id)
      |> Repo.update_all(set: [firmware_validation_status: :unknown])

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> refute_has("span", text: "Firmware:")
    end

    test "updates the firmware validation box when a firmware validation message is received", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      Device
      |> where(id: ^device.id)
      |> Repo.update_all(set: [firmware_validation_status: :not_validated])

      conn =
        conn
        |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
        |> assert_has("span", text: "Not validated")

      metadata = Map.from_struct(device.firmware_metadata)

      Devices.update_firmware_metadata(device, metadata, :validated, false)

      Repo.reload(device)
      |> to_device_info()
      |> Updates.firmware_validated()

      assert_has(conn, "span", text: "Validated")
    end
  end

  describe "tag management" do
    test "adds a tag to the device", %{conn: conn, org: org, product: product, device: device} do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("span", text: "beta")
      |> fill_in("Add tag", with: "new-tag")
      |> within("#add-tag-form", &click_button(&1, "Add"))
      |> assert_has("div", text: "Tag \"new-tag\" added successfully.", timeout: 1_000)
      |> assert_has("span", text: "new-tag")
      |> assert_has("span", text: "beta")
    end

    test "a tag added via the UI is included in distinct_tags_for_product/1", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      refute "new-tag" in Devices.distinct_tags_for_product(product)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> fill_in("Add tag", with: "new-tag")
      |> within("#add-tag-form", &click_button(&1, "Add"))
      |> assert_has("div", text: "Tag \"new-tag\" added successfully.", timeout: 1_000)
      |> assert_has("span", text: "new-tag")

      assert "new-tag" in Devices.distinct_tags_for_product(product)
    end

    test "removes a tag from the device", %{conn: conn, org: org, product: product, device: device} do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("span", text: "beta")
      |> assert_has("span", text: "beta-edge")
      |> unwrap(fn view ->
        render_click(view, "remove-tag", %{"tag" => "beta"})
      end)
      |> assert_has("div", text: "Tag \"beta\" removed successfully.", timeout: 1_000)
      |> refute_has("span", text: "beta", exact: true)
      |> assert_has("span", text: "beta-edge")
    end

    test "rejects tags with spaces", %{conn: conn, org: org, product: product, device: device} do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> fill_in("Add tag", with: "bad tag")
      |> within("#add-tag-form", &click_button(&1, "Add"))
      |> assert_has("div", text: "Tags cannot be empty or contain spaces.", timeout: 1_000)
    end

    test "rejects duplicate tags", %{conn: conn, org: org, product: product, device: device} do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h1", text: device.identifier)
      |> assert_has("span", text: "beta")
      |> fill_in("Add tag", with: "beta")
      |> within("#add-tag-form", &click_button(&1, "Add"))
      |> assert_has("div", text: "Tag \"beta\" already exists on this device.", timeout: 1_000)
    end
  end

  describe "network identities" do
    test "explains an empty panel when the product hasn't enabled reporting", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("h2", text: "Network identities")
      |> assert_has("div", text: "External identity reporting is not enabled for your product.")
    end

    test "says nothing has been reported once the product opts in", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _product} = Products.enable_extension_setting(product, "network_identity")

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("div", text: "This device hasn't reported any network identities.")
    end

    test "shows a reported identity with its service and label", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _} =
        NetworkIdentities.report(device.id, "iroh", %{
          identifier: "e13b8a4c9f2d",
          details: %{"relay_url" => "https://iroh.nervescloud.com"}
        })

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("span", text: "iroh")
      |> assert_has("span", text: "Endpoint id")
      |> assert_has("span", text: "e13b8a4c9f2d")
      |> assert_has("span", text: "Relay URL")
      |> assert_has("span", text: "https://iroh.nervescloud.com")
    end

    test "labels a key correctly for a service that isn't iroh", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _} = NetworkIdentities.report(device.id, "tailscale", %{identifier: "nodekey-abc"})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("span", text: "Tailscale")
      |> assert_has("span", text: "Public key")
    end

    test "the copy button carries the full untruncated value", %{conn: conn, org: org, product: product, device: device} do
      # The value is truncated in the page, so what matters is that the button
      # holds the whole thing — an iroh ticket exists to be pasted elsewhere.
      ticket = String.duplicate("a", 170)

      {:ok, identity} =
        NetworkIdentities.report(device.id, "iroh", %{
          identifier: "short-id",
          details: %{"ticket" => ticket}
        })

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has(~s(button#copy-external-identity-#{identity.id}-ticket[data-copy-value="#{ticket}"]))
    end

    test "identities still show after the extension is switched off", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      # Turning reporting off stops new reports; it doesn't make what was already
      # recorded untrue, and hiding it would just look like data loss.
      {:ok, _} = NetworkIdentities.report(device.id, "iroh", %{identifier: "recorded-earlier"})
      {:ok, _product} = Products.disable_extension_setting(product, "network_identity")

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("span", text: "recorded-earlier")
    end

    test "shows both endpoints when a device runs two of one service", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _} =
        NetworkIdentities.report(device.id, "iroh", %{
          instance: "iroh_console",
          identifier: "console-endpoint-key"
        })

      {:ok, _} =
        NetworkIdentities.report(device.id, "iroh", %{
          instance: "kiosk_sync",
          identifier: "sync-endpoint-key"
        })

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("code", text: "iroh_console")
      |> assert_has("code", text: "kiosk_sync")
      |> assert_has("span", text: "console-endpoint-key")
      |> assert_has("span", text: "sync-endpoint-key")
    end

    test "doesn't label the instance when a service has only one endpoint", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      # Saying "default" on every row would be noise.
      {:ok, _} = NetworkIdentities.report(device.id, "netbird", %{identifier: "the-only-one"})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("span", text: "the-only-one")
      |> refute_has("span", text: "default")
    end

    test "marks an operator-recorded identity as such", %{conn: conn, org: org, product: product, device: device} do
      _identity =
        Fixtures.network_identity_fixture(device, %{
          identifier: "operator-set",
          source: :operator
        })

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("span", text: "set by operator")
    end

    test "updates live when a device reports a new identity", %{conn: conn, org: org, product: product, device: device} do
      {:ok, _product} = Products.enable_extension_setting(product, "network_identity")

      session =
        conn
        |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
        |> assert_has("div", text: "This device hasn't reported any network identities.")

      {:ok, _} = NetworkIdentities.report(device.id, "netbird", %{identifier: "peer-key-9000"})

      assert_has(session, "span", text: "peer-key-9000", timeout: 1_000)
    end
  end

  describe "pin and unpin device" do
    test "pin device success", %{conn: conn, org: org, product: product, device: device} do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("button[aria-label='Pin device']")
      |> unwrap(fn view ->
        render_click(view, "pin", %{})
      end)
      |> assert_has("button[aria-label='Unpin device']")
    end

    test "pin device error shows flash", %{conn: conn, org: org, product: product, device: device} do
      stub(Pinning, :pin_device, fn _user_id, _device_id ->
        {:error, :something}
      end)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> unwrap(fn view ->
        render_click(view, "pin", %{})
      end)
      |> assert_has("div", text: "Could not pin device.")
    end

    test "unpin device success", %{conn: conn, org: org, product: product, device: device, user: user} do
      {:ok, _} = Pinning.pin_device(user.id, device.id)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("button[aria-label='Unpin device']")
      |> unwrap(fn view ->
        render_click(view, "unpin", %{})
      end)
      |> assert_has("button[aria-label='Pin device']")
    end

    test "pinning a device another tab already pinned shows it pinned", context do
      %{conn: conn, org: org, product: product, device: device, user: user} = context

      session = visit(conn, "/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      {:ok, _} = Pinning.pin_device(user.id, device.id)

      session
      |> unwrap(fn view ->
        render_click(view, "pin", %{})
      end)
      |> assert_has("button[aria-label='Unpin device']")
      |> refute_has("div", text: "Could not pin device.")

      assert Pinning.device_pinned?(user.id, device.id)
    end

    test "unpinning a device another tab already unpinned shows it unpinned", context do
      %{conn: conn, org: org, product: product, device: device, user: user} = context
      {:ok, _} = Pinning.pin_device(user.id, device.id)

      session = visit(conn, "/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      :ok = Pinning.unpin_device(user.id, device.id)

      session
      |> unwrap(fn view ->
        render_click(view, "unpin", %{})
      end)
      |> assert_has("button[aria-label='Pin device']")

      refute Pinning.device_pinned?(user.id, device.id)
    end
  end

  describe "on a phone" do
    test "the header's actions are Identify, Reconnect and a More sheet", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("#device-actions-mobile button[aria-label='Identify device'][disabled]")
      |> assert_has("#device-actions-mobile button[aria-label='Reconnect device'][disabled]")
      |> assert_has("#device-actions-mobile button[aria-label='More actions'][aria-controls='device-more-sheet']")
    end

    test "the sidebar is a drawer the top bar's menu button opens", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> assert_has("button[aria-label='Open menu'][aria-controls='sidebar']")
      |> assert_has("#sidebar button[aria-label='Close menu']")
      |> assert_has("#sidebar #navigation a", text: "Devices")
    end

    test "the top bar names the device once the header scrolls away", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("#device-page[phx-hook='DevicePageScroll'][data-tab='health']")
      |> within("#device-compact-bar", fn session ->
        session
        |> assert_has(~s(a[aria-label="All Devices"][href="/org/#{org.name}/#{product.name}/devices"]))
        |> assert_has("span", text: device.identifier)
        |> assert_has("button[aria-label='More actions'][aria-controls='device-more-sheet']")
      end)
    end

    test "the More sheet holds pinning, copying, rebooting and the end tabs", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      base = "/org/#{org.name}/#{product.name}/devices/#{device.identifier}"

      conn
      |> visit(base)
      |> within("#device-more-sheet", fn session ->
        session
        |> assert_has("h2", text: device.identifier)
        |> assert_has("button", text: "Pin device")
        |> assert_has(~s(button#copy-device-identifier-sheet[data-copy-value="#{device.identifier}"]))
        # An offline device can't be rebooted.
        |> assert_has("button[disabled]", text: "Reboot…")
        |> assert_has("button", text: "Once the device is online")
        |> assert_has(~s(a[href="#{base}/data_history"]), text: "Data History")
        |> assert_has(~s(a[href="#{base}/settings"]), text: "Settings")
      end)
    end

    test "pinning from the More sheet", %{conn: conn, org: org, product: product, device: device, user: user} do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> unwrap(fn view ->
        view
        |> element("#device-more-sheet button", "Pin device")
        |> render_click()
      end)
      |> assert_has("#device-more-sheet button", text: "Unpin device")

      assert Pinning.device_pinned?(user.id, device.id)
    end

    test "the tab strip hides the end tabs, unless one is open", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      base = "/org/#{org.name}/#{product.name}/devices/#{device.identifier}"

      conn
      |> visit(base)
      |> assert_has(~s(#device-tabs a.max-sm\\:hidden[href="#{base}/data_history"]))
      |> within("#device-more-sheet", &click_link(&1, "Data History"))
      |> assert_path("#{base}/data_history")
      |> assert_has(~s(#device-tabs a[aria-current="page"][href="#{base}/data_history"]))
      |> refute_has(~s(#device-tabs a.max-sm\\:hidden[href="#{base}/data_history"]))
      |> assert_has(~s(#device-tabs a.max-sm\\:hidden[href="#{base}/settings"]))
    end
  end

  describe "device actions" do
    test "reconnect sends flash", %{conn: conn, fixture: fixture} do
      {:ok, view, _html} = live(conn, device_show_path(fixture))
      render_change(view, "reconnect", %{})
      assert render(view) =~ "Device reconnection requested"
    end

    test "identify sends flash", %{conn: conn, fixture: fixture} do
      {:ok, view, _html} = live(conn, device_show_path(fixture))
      render_change(view, "identify", %{})
      assert render(view) =~ "Device identification requested"
    end

    test "set-update-mode sends flash", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, view, _html} =
        live(conn, "/org/#{org.name}/#{product.name}/devices/#{device.identifier}")

      render_change(view, "set-update-mode", %{"mode" => "off"})
      assert render(view) =~ "Firmware updates set to off"
    end

    test "clear-penalty-box removes device from penalty box", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      future = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

      Device
      |> NervesHub.Repo.get!(device.id)
      |> Ecto.Changeset.change(%{updates_blocked_until: future})
      |> NervesHub.Repo.update!()

      {:ok, view, _html} =
        live(conn, "/org/#{org.name}/#{product.name}/devices/#{device.identifier}")

      render_click(view, "clear-penalty-box", %{})
      assert render(view) =~ "Device removed from the penalty box"
    end

    test "restore undeletes a deleted device", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, device} = NervesHub.Devices.delete_device(device)
      refute is_nil(device.deleted_at)

      {:ok, view, _html} =
        live(conn, "/org/#{org.name}/#{product.name}/devices/#{device.identifier}")

      render_change(view, "restore", %{})
      assert is_nil(NervesHub.Repo.reload(device).deleted_at)
    end

    test "destroy navigates to devices list", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> unwrap(fn view ->
        render_change(view, "destroy", %{})
      end)
      |> assert_has("div", text: "Device destroyed successfully.")
    end
  end

  describe "handle_info broadcasts" do
    test "connection:heartbeat refreshes device_connection", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, view, _html} =
        live(conn, "/org/#{org.name}/#{product.name}/devices/#{device.identifier}")

      send(view.pid, %Broadcast{
        topic: "internal:device:#{device.id}",
        event: "connection:heartbeat",
        payload: %{}
      })

      assert render(view)
    end

    test "location:updated reloads device", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, view, _html} =
        live(conn, "/org/#{org.name}/#{product.name}/devices/#{device.identifier}")

      send(view.pid, %Broadcast{
        topic: "internal:device:#{device.id}",
        event: "location:updated",
        payload: %{}
      })

      assert render(view) =~ device.identifier
    end

    test "unknown message is ignored and view stays alive", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, view, _html} =
        live(conn, "/org/#{org.name}/#{product.name}/devices/#{device.identifier}")

      send(view.pid, :some_unknown_message)
      assert render(view) =~ device.identifier
    end
  end

  describe "stepping to the previous and next device" do
    setup %{org: org, user: user, firmware: firmware} do
      product = Fixtures.product_fixture(user, org, %{name: "Stepping"})

      for {identifier, tags} <- [{"step-a", ["x"]}, {"step-b", ["y"]}, {"step-c", ["x"]}] do
        Fixtures.device_fixture(org, product, firmware, %{identifier: identifier, tags: tags})
      end

      %{base: "/org/#{org.name}/#{product.name}/devices"}
    end

    test "goes through the product's devices and round again, saying when it's at either end", %{conn: conn, base: base} do
      conn
      |> visit("#{base}/step-a")
      |> assert_has("#device-stepper-edge", text: "Start of list", timeout: 1000)
      |> assert_has("#device-stepper a[aria-label='Go to the last device'][href='#{base}/step-c']")
      |> click_link("Next device")
      |> assert_path("#{base}/step-b")
      |> assert_has("h1", text: "step-b")
      |> assert_has("#device-stepper a[aria-label='Next device']", timeout: 1000)
      |> refute_has("#device-stepper-edge")
      |> click_link("Next device")
      |> assert_has("h1", text: "step-c")
      |> assert_has("#device-stepper-edge", text: "End of list", timeout: 1000)
      |> refute_has("#device-stepper a[aria-label='Next device']")
      |> click_link("Back to the first device")
      |> assert_path("#{base}/step-a")
      |> assert_has("h1", text: "step-a")
    end

    test "follows the list the device was opened from, on the tab that's open", %{conn: conn, base: base} do
      conn
      |> visit("#{base}?tags=x&sort_direction=desc")
      |> assert_has("a[href^='#{base}/step-c?list']", timeout: 1000)
      |> click_link("step-c")
      |> click_link("#device-tabs a", "Settings")
      |> assert_has("#device-stepper a[aria-label='Next device']", timeout: 1000)
      |> click_link("Next device")
      |> assert_path("#{base}/step-a/settings", query_params: %{"list" => %{"tags" => "x", "sort_direction" => "desc"}})
      |> assert_has("h1", text: "step-a")
    end

    test "opens a device whose list is malformed", %{conn: conn, base: base} do
      conn
      |> visit("#{base}/step-a?list=nonsense")
      |> assert_has("#device-stepper a[href='#{base}/step-b']", timeout: 1000)
    end
  end

  def device_show_path(%{device: device, org: org, product: product}) do
    ~p"/org/#{org}/#{product}/devices/#{device}"
  end

  defp assert_unauthorized(view, event, params) do
    Process.flag(:trap_exit, true)

    assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} = catch_exit(render_click(view, event, params))
  end

  def to_device_info(device) do
    %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id
    }
  end

  defp connect(device) do
    {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
    :ok = Connections.device_connected(connection.id)
    connection
  end
end
