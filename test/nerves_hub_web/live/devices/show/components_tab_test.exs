defmodule NervesHubWeb.Live.Devices.Show.ComponentsTabTest do
  use NervesHubWeb.ConnCase.Browser, async: false

  import Ecto.Query

  alias NervesHub.Accounts.OrgUser
  alias NervesHub.Analytics.Buffer
  alias NervesHub.AnalyticsRepo
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Components
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceComponent
  alias NervesHub.Devices.DeviceComponentHistory
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Extensions.PubSub
  alias NervesHub.Fixtures
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  setup %{product: product, device: device} do
    AnalyticsRepo.query!("TRUNCATE TABLE device_component_history")
    AnalyticsRepo.query!("TRUNCATE TABLE device_component_readings")

    on_exit(fn ->
      AnalyticsRepo.query!("TRUNCATE TABLE device_component_history")
      AnalyticsRepo.query!("TRUNCATE TABLE device_component_readings")
    end)

    {:ok, product} = product |> Product.changeset(%{"extensions" => %{"components" => true}}) |> Repo.update()

    %{product: product, device: %{device | product: product}}
  end

  # Sent to the test for each read of a device's component list, the query
  # `Components.list_for_device/1` makes, from any process but the test's own.
  def count_list_read(_event, _measurements, %{source: "device_components", query: query}, test_pid) do
    if self() != test_pid and query =~ "ORDER BY", do: send(test_pid, :list_read)
  end

  def count_list_read(_event, _measurements, _metadata, _test_pid), do: :ok

  defp list_reads(count \\ 0) do
    receive do
      :list_read -> list_reads(count + 1)
    after
      0 -> count
    end
  end

  defp components_path(org, product, device),
    do: "/org/#{org.name}/#{product.name}/devices/#{device.identifier}/components"

  defp sync(device, components) do
    info = %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id
    }

    now = DateTime.utc_now()
    {:ok, entries} = Components.parse(components, now)
    :ok = Components.sync_snapshot(info, entries, now)
  end

  @mcu %{
    "namespace" => "mcu",
    "vendor" => "raspberrypi",
    "model" => "rp2350",
    "serial" => "e6614c311b4a2c2f",
    "name" => "Sensor board",
    "versions" => %{"firmware" => "1.4.2"}
  }

  @door %{
    "namespace" => "zigbee",
    "vendor" => "1286",
    "model" => "SNZB-04P",
    "serial" => "00:12:4b:00:2a:3f:91:c7",
    "name" => "Dock door",
    "vendor_name" => "Sonoff",
    "reachable" => false
  }

  test "isn't a tab for a product without components", %{conn: conn, org: org, device: device} = context do
    {:ok, product} = context.product |> Product.changeset(%{"extensions" => %{"components" => false}}) |> Repo.update()

    conn
    |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
    |> refute_has("a", text: "Components")
    |> visit(components_path(org, product, device))
    |> assert_has("div", text: "Components aren't enabled for this product.")
  end

  test "says when the device has turned components off", %{conn: conn, org: org, product: product, device: device} do
    {:ok, _device} = device |> Device.changeset(%{"extensions" => %{"components" => false}}) |> Repo.update()
    assert %{extensions: %{components: false}} = Repo.reload!(device)

    conn
    |> visit(components_path(org, product, device))
    |> assert_has("div", text: "Components aren't enabled for this device.")
  end

  test "before the first snapshot", %{conn: conn, org: org, product: product, device: device} do
    conn
    |> visit(components_path(org, product, device))
    |> assert_has("span", text: "No components yet.")
  end

  test "lists components by namespace, with why one is missing", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    sync(device, [@mcu, @door])

    conn
    |> visit(components_path(org, product, device))
    |> assert_has("a", text: "Components")
    |> assert_has("#components-list td", text: "MCU")
    |> assert_has("#components-list td", text: "Zigbee")
    |> assert_has("#components-list", text: "Sensor board")
    |> assert_has("#components-list", text: "Sonoff SNZB-04P")
    |> assert_has("#components-list", text: "Can't reach it since")
    |> assert_has("#components-list span", text: "Working")
    |> assert_has("#components-list span", text: "Missing")
  end

  test "without a time from the device, a missing component shows when it went missing", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    sync(device, [@door])

    conn
    |> visit(components_path(org, product, device))
    |> assert_has("#components-list td", text: "Just now")
  end

  test "without a time from the device, a working component shows when the device was last seen", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    {:ok, _connection} = Connections.device_connecting(device.org_id, device.product_id, device.id, "198.51.100.2")
    sync(device, [@mcu])

    conn
    |> visit(components_path(org, product, device))
    |> assert_has("#components-list td", text: "Just now")
  end

  test "without a time from the device, a working component on a connected device is seen now", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id, "198.51.100.2")
    :ok = Connections.device_connected(connection.id)

    # A connection's last_seen_at only moves on a heartbeat.
    {1, _} =
      DeviceConnection
      |> where(id: ^connection.id)
      |> Repo.update_all(set: [last_seen_at: DateTime.add(DateTime.utc_now(), -10, :minute)])

    sync(device, [@mcu])

    conn
    |> visit(components_path(org, product, device))
    |> assert_has("#components-list td", text: "Now")
    |> refute_has("#components-list td", text: "10 minutes ago")
  end

  test "Needs attention shows only what's missing", %{conn: conn, org: org, product: product, device: device} do
    sync(device, [@mcu, @door])

    conn
    |> visit(components_path(org, product, device))
    |> click_button("Needs attention")
    |> assert_has("#components-list", text: "Dock door")
    |> refute_has("#components-list", text: "Sensor board")
  end

  test "remembers the grid view", %{conn: conn, org: org, product: product, device: device} do
    sync(device, [@mcu])

    conn
    |> visit(components_path(org, product, device))
    |> unwrap(&render_click(&1, "set-component-view", %{"view" => "grid"}))
    |> assert_has("#components-grid", text: "Sensor board")
    |> visit(components_path(org, product, device))
    |> assert_has("#components-grid")
  end

  test "opens a component in the side panel", %{conn: conn, org: org, product: product, device: device} do
    sync(device, [@door])
    [door] = Components.list_for_device(device)

    conn
    |> visit(components_path(org, product, device) <> "?component=#{door.id}")
    |> assert_has("#component-panel h2", text: "Dock door")
    |> assert_has("#component-why", text: "The device can't reach this component.")
    |> assert_has("#component-panel dd", text: "00:12:4b:00:2a:3f:91:c7")
  end

  test "the panel shows every version a component holds, and when one changed", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    sync(device, [%{@mcu | "versions" => %{"firmware" => "1.4.2", "sensor_model" => "2026.10"}}])
    sync(device, [%{@mcu | "versions" => %{"firmware" => "1.4.2", "sensor_model" => "2026.11"}}])
    :ok = Buffer.flush(DeviceComponentHistory)
    [mcu] = Components.list_for_device(device)

    conn
    |> visit(components_path(org, product, device) <> "?component=#{mcu.id}")
    |> assert_has("#component-panel dd", text: "1.4.2")
    |> assert_has("#component-version-sensor_model dd", text: "2026.11")
    |> assert_has("#component-history", text: "sensor_model 2026.10 → 2026.11", timeout: 2000)
  end

  test "a container shows its image as its version, with its digests in the panel", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    container = fn image, digest ->
      %{
        "namespace" => "container",
        "vendor" => "ghcr.io",
        "model" => "nerves-hub/nerves-hub",
        "serial" => "shop/web",
        "name" => "Web",
        "versions" => %{
          "image" => image,
          "image_digest" => "sha256:" <> String.duplicate(digest, 64),
          "image_id" => "sha256:" <> String.duplicate(digest, 64)
        }
      }
    end

    sync(device, [container.("2.5.3", "a")])
    sync(device, [container.("2.6.0", "b")])
    sync(device, [container.("2.6.0", "c")])
    :ok = Buffer.flush(DeviceComponentHistory)
    [web] = Components.list_for_device(device)

    conn
    |> visit(components_path(org, product, device))
    |> assert_has("#components-list th", text: "Version")
    |> assert_has("#components-list td", text: "Container")
    |> assert_has("#component-#{web.id} td", text: "2.6.0")
    |> unwrap(&render_click(&1, "set-component-view", %{"view" => "grid"}))
    |> assert_has("#component-card-#{web.id}", text: "2.6.0")
    |> visit(components_path(org, product, device) <> "?component=#{web.id}")
    |> assert_has("#component-panel header p", text: "2.6.0")
    |> assert_has("#component-panel dt", text: "Image")
    |> refute_has("#component-panel dt", text: "Firmware")
    |> refute_has("#component-version-image")
    |> assert_has("#component-version-image_digest dd", text: "sha256:" <> String.duplicate("c", 64))
    |> assert_has("#component-version-image_id dd", text: "sha256:" <> String.duplicate("c", 64))
    |> assert_has("#component-history span", text: "Image 2.5.3 → 2.6.0", exact: true, timeout: 2000)
    |> assert_has("#component-history li",
      text: "image_digest sha256:#{String.duplicate("b", 64)} → sha256:#{String.duplicate("c", 64)}"
    )
  end

  test "forgets a component once asked", %{conn: conn, org: org, product: product, device: device} do
    sync(device, [@door])
    [door] = Components.list_for_device(device)

    conn
    |> visit(components_path(org, product, device) <> "?component=#{door.id}")
    |> click_button("#component-panel button", "Forget component")
    |> assert_has("#forget-component-dialog", text: "Forget Dock door?")
    |> click_button("#forget-component-dialog button", "Forget component")
    |> assert_has("span", text: "No components yet.")
    |> refute_has("#forget-component-dialog")

    assert Components.list_for_device(device) == []
  end

  test "Cancel keeps the component", %{conn: conn, org: org, product: product, device: device} do
    sync(device, [@door])
    [door] = Components.list_for_device(device)

    conn
    |> visit(components_path(org, product, device) <> "?component=#{door.id}")
    |> click_button("#component-panel button", "Forget component")
    |> unwrap(&render_click(&1, "cancel-forget-component", %{}))
    |> refute_has("#forget-component-dialog")

    assert [_] = Components.list_for_device(device)
  end

  test "won't open or forget another device's component",
       %{conn: conn, org: org, product: product, device: device} = context do
    other = Fixtures.device_fixture(context.org, product, context.firmware)
    sync(other, [@door])
    [theirs] = Components.list_for_device(other)

    conn
    |> visit(components_path(org, product, device) <> "?component=#{theirs.id}")
    |> refute_has("#component-panel")
    |> unwrap(fn view -> render_click(view, "forget-component", %{"id" => theirs.id}) end)
    |> assert_has("#flash-error", text: "That component has already gone.")

    assert [_] = Components.list_for_device(other)
  end

  test "asks a connected device to look again, once in a while", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id, "198.51.100.2")
    :ok = Connections.device_connected(connection.id)
    :ok = PubSub.subscribe_device(device.id)
    sync(device, [@door])
    [door] = Components.list_for_device(device)

    session =
      conn
      |> visit(components_path(org, product, device) <> "?component=#{door.id}")
      |> click_button("Ask the device to look again")
      |> assert_has("#flash-info", text: "Asked the device to look again.")

    assert_receive {NervesHub.Extensions.Components, :refresh}

    session
    |> click_button("Ask the device to look again")
    |> assert_has("#flash-info", text: "Already asked the device to look again.")

    refute_receive {NervesHub.Extensions.Components, :refresh}, 100
  end

  test "says an offline device can't look again", %{conn: conn, org: org, product: product, device: device} do
    :ok = PubSub.subscribe_device(device.id)
    sync(device, [@door])
    [door] = Components.list_for_device(device)

    conn
    |> visit(components_path(org, product, device) <> "?component=#{door.id}")
    |> click_button("Ask the device to look again")
    |> assert_has("#flash-error", text: "isn't connected")

    refute_receive {NervesHub.Extensions.Components, :refresh}, 100
  end

  test "a new snapshot shows without a reload", %{conn: conn, org: org, product: product, device: device} do
    session = visit(conn, components_path(org, product, device))

    sync(device, [@mcu])

    assert_has(session, "#components-list", text: "Sensor board")
  end

  describe "readings and state" do
    @lock %{
      "namespace" => "zwave",
      "vendor" => "0129",
      "model" => "8002:0600",
      "serial" => "34028-23669",
      "name" => "Office lock",
      "state" => %{"lock" => "unlocked"}
    }

    defp record_readings(device, serial, metrics) do
      info = %DeviceInfo{device_id: device.id, org_id: device.org_id, product_id: device.product_id}
      now = DateTime.utc_now()

      report = %{
        "namespace" => "zigbee",
        "serial" => serial,
        "timestamp" => DateTime.to_iso8601(now),
        "metrics" => metrics
      }

      Components.record_readings(info, Components.parse_readings([report], now))
    end

    test "the list shows a component's state, or its readings", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      sync(device, [@lock, %{@door | "reachable" => true}])
      record_readings(device, @door["serial"], %{"temperature" => -18.4, "battery" => 87})

      conn
      |> visit(components_path(org, product, device))
      |> assert_has("#components-list td", text: "Unlocked")
      |> assert_has("#components-list td", text: "-18.4")
      |> assert_has("#components-list td", text: "°C")
    end

    test "the panel shows state and readings", %{conn: conn, org: org, product: product, device: device} do
      sync(device, [%{@lock | "namespace" => "zigbee"}])
      record_readings(device, @lock["serial"], %{"battery" => 18})
      [lock] = Components.list_for_device(device)

      conn
      |> visit(components_path(org, product, device) <> "?component=#{lock.id}")
      |> assert_has("#component-state", text: "Unlocked")
      |> assert_has("#component-readings #component-reading-battery", text: "18")
    end

    test "a reading with nothing in ClickHouse says so rather than loading for good", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      sync(device, [%{@door | "reachable" => true}])
      [door] = Components.list_for_device(device)

      # The latest value is on the row, but no reading reached ClickHouse.
      {1, _} =
        Repo.update_all(where(DeviceComponent, id: ^door.id),
          set: [readings: %{"battery" => %{"value" => 87.0, "at" => DateTime.to_iso8601(DateTime.utc_now())}}]
        )

      conn
      |> visit(components_path(org, product, device) <> "?component=#{door.id}")
      |> assert_has("#component-reading-battery", text: "Not enough to draw yet", timeout: 2000)
    end

    test "changes close together are one re-read, and the last still shows", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      sync(device, [@lock])
      session = visit(conn, components_path(org, product, device))
      info = %DeviceInfo{device_id: device.id, org_id: device.org_id, product_id: device.product_id}

      test_pid = self()
      handler = "count-list-reads-#{inspect(test_pid)}"
      :ok = :telemetry.attach(handler, [:nerves_hub, :repo, :query], &__MODULE__.count_list_read/4, test_pid)
      on_exit(fn -> :telemetry.detach(handler) end)

      for value <- ["jammed", "locked", "unlocked", "open"] do
        :ok =
          Components.record_state(info, %{
            "namespace" => "zwave",
            "serial" => "34028-23669",
            "state" => "lock",
            "value" => value
          })
      end

      assert_has(session, "#components-list td", text: "Open", timeout: 2000)

      # One re-read straight away and one at the end of the second it holds,
      # rather than one per change.
      assert list_reads() in 1..2
    end

    test "a state change shows without a reload", %{conn: conn, org: org, product: product, device: device} do
      sync(device, [@lock])
      session = visit(conn, components_path(org, product, device))

      info = %DeviceInfo{device_id: device.id, org_id: device.org_id, product_id: device.product_id}

      :ok =
        Components.record_state(info, %{
          "namespace" => "zwave",
          "serial" => "34028-23669",
          "state" => "lock",
          "value" => "jammed"
        })

      assert_has(session, "#components-list td", text: "Jammed")
    end

    test "an open panel shows a state change once it has been written", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      sync(device, [@lock])
      [lock] = Components.list_for_device(device)
      session = visit(conn, components_path(org, product, device) <> "?component=#{lock.id}")

      info = %DeviceInfo{device_id: device.id, org_id: device.org_id, product_id: device.product_id}

      :ok =
        Components.record_state(info, %{
          "namespace" => "zwave",
          "serial" => "34028-23669",
          "state" => "lock",
          "value" => "jammed",
          "detail" => "by keypad, user 3"
        })

      assert_has(session, "#component-history", text: "Jammed by keypad, user 3", timeout: 3000)
    end
  end

  test "sends a version by hand once asked", %{conn: conn, org: org, product: product, device: device} = context do
    sync(device, [@mcu])
    [mcu] = Components.list_for_device(device)
    model = %{namespace: "mcu", vendor: "raspberrypi", model: "rp2350"}
    Fixtures.component_artifact_fixture(product, context.user, model, %{"version" => "1.5.0-rc.1"})

    conn
    |> visit(components_path(org, product, device) <> "?component=#{mcu.id}")
    |> click_button("#component-actions button", "Send a version")
    |> assert_has("#send-version-dialog", text: "Send a version to Sensor board")
    |> assert_has("#send-version-dialog option", text: "firmware 1.5.0-rc.1")
    |> click_button("#send-version-dialog button", "Send version")
    |> assert_has("#flash-info",
      text: "Sent 1.5.0-rc.1 to Sensor board. This device's updates are off until you turn them back on."
    )
    |> refute_has("#send-version-dialog")

    assert Repo.reload!(device).update_mode == :off
    assert {:ok, [%{"version" => "1.5.0-rc.1"}]} = NervesHub.ComponentUpdates.target_versions(device.id)
  end

  test "says when the component has gone since the dialog opened",
       %{conn: conn, org: org, product: product} = context do
    sync(context.device, [@mcu])
    [mcu] = Components.list_for_device(context.device)
    model = %{namespace: "mcu", vendor: "raspberrypi", model: "rp2350"}
    Fixtures.component_artifact_fixture(product, context.user, model, %{"version" => "1.5.0-rc.1"})

    session =
      conn
      |> visit(components_path(org, product, context.device) <> "?component=#{mcu.id}")
      |> click_button("#component-actions button", "Send a version")

    Repo.delete!(mcu)

    session
    |> click_button("#send-version-dialog button", "Send version")
    |> assert_has("#flash-error", text: "That component has already gone.")
  end

  test "can't send a version to a deleted device",
       %{conn: conn, org: org, product: product, device: device} = context do
    sync(device, [@mcu])
    [mcu] = Components.list_for_device(device)
    model = %{namespace: "mcu", vendor: "raspberrypi", model: "rp2350"}
    artifact = Fixtures.component_artifact_fixture(product, context.user, model, %{"version" => "1.5.0-rc.1"})

    session =
      conn
      |> visit(components_path(org, product, device) <> "?component=#{mcu.id}")
      |> click_button("#component-actions button", "Send a version")
      |> unwrap(&render_click(&1, "delete", %{}))
      |> refute_has("#component-actions button", text: "Send a version")

    Process.flag(:trap_exit, true)

    assert {{:function_clause, _}, _} =
             catch_exit(unwrap(session, &render_click(&1, "send-version", %{"uuid" => artifact.uuid})))

    assert Repo.reload!(device).update_mode == :automatic
  end

  test "says when no version of the model has been uploaded", %{conn: conn, org: org, product: product, device: device} do
    sync(device, [@mcu])
    [mcu] = Components.list_for_device(device)

    conn
    |> visit(components_path(org, product, device) <> "?component=#{mcu.id}")
    |> click_button("#component-actions button", "Send a version")
    |> assert_has("#send-version-dialog", text: "No version of this model has been uploaded.")
    |> refute_has("#send-version-dialog button", text: "Send version")
  end

  describe "a member with the view role" do
    setup do
      Repo.update_all(OrgUser, set: [role: :view])

      :ok
    end

    test "sees the panel but can't forget or ask again", %{conn: conn, org: org, product: product, device: device} do
      sync(device, [@door])
      [door] = Components.list_for_device(device)

      session =
        conn
        |> visit(components_path(org, product, device) <> "?component=#{door.id}")
        |> assert_has("#component-panel h2", text: "Dock door")
        |> refute_has("button", text: "Forget component")
        |> refute_has("button", text: "look again")
        |> refute_has("button", text: "Send a version")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(unwrap(session, fn view -> render_click(view, "forget-component", %{"id" => door.id}) end))

      assert [_] = Components.list_for_device(device)
    end

    test "can't send a version", %{conn: conn, org: org, product: product, device: device} do
      session = visit(conn, components_path(org, product, device))
      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(unwrap(session, &render_click(&1, "send-version", %{"uuid" => Ecto.UUID.generate()})))
    end

    test "can't ask the device to look again", %{conn: conn, org: org, product: product, device: device} do
      :ok = PubSub.subscribe_device(device.id)
      sync(device, [@door])
      [door] = Components.list_for_device(device)

      session = visit(conn, components_path(org, product, device) <> "?component=#{door.id}")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(unwrap(session, fn view -> render_click(view, "refresh-components", %{}) end))

      refute_receive {NervesHub.Extensions.Components, :refresh}, 100
    end
  end
end
