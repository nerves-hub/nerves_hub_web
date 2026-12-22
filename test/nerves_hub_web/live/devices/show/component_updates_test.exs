defmodule NervesHubWeb.Live.Devices.Show.ComponentUpdatesTest do
  # What the device page shows of its components' updates: the Components tab,
  # the Details tab's Components card, and the dot on the Components tab.
  #
  # Component snapshots write ClickHouse history, which every test shares.
  use NervesHubWeb.ConnCase.Browser, async: false

  import Ecto.Query

  alias NervesHub.Accounts
  alias NervesHub.Accounts.OrgUser
  alias NervesHub.AnalyticsRepo
  alias NervesHub.ComponentUpdates
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Components
  alias NervesHub.Devices.DeviceComponent
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @controller %{
    "namespace" => "mcu",
    "vendor" => "raspberrypi",
    "model" => "rp2350",
    "serial" => "e6614c311b4a2c2f",
    "name" => "Display controller",
    "versions" => %{"firmware" => "0.9.1"}
  }

  @lock %{
    "namespace" => "zwave",
    "vendor" => "0129",
    "model" => "yrd256",
    "serial" => "34028-23669",
    "name" => "Office lock",
    "versions" => %{"firmware" => "2.5.9", "keypad_config" => "7"}
  }

  @door %{
    "namespace" => "zwave",
    "vendor" => "0129",
    "model" => "dwz25",
    "serial" => "34028-11872",
    "name" => "Back door",
    "versions" => %{"firmware" => "1.2.0"},
    "reachable" => false
  }

  setup %{org: org, product: product, user: user, firmware: firmware, deployment_group: deployment_group} do
    AnalyticsRepo.query!("TRUNCATE TABLE device_component_history")
    on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_component_history") end)

    {:ok, product} = product |> Product.changeset(%{"extensions" => %{"components" => true}}) |> Repo.update()

    deployment_group = deployment_group |> Ecto.Changeset.change(is_active: true) |> Repo.update!()
    device = Fixtures.device_fixture(org, product, firmware, %{deployment_id: deployment_group.id})
    connection = Fixtures.device_connection_fixture(device)
    snapshot(device, [@controller, @lock, @door])

    artifacts =
      for {component, key, version} <- [
            {@controller, "firmware", "0.9.2"},
            {@lock, "firmware", "2.6.1"},
            {@lock, "keypad_config", "8"}
          ] do
        model = %{namespace: component["namespace"], vendor: component["vendor"], model: component["model"]}
        Fixtures.component_artifact_fixture(product, user, model, %{"key" => key, "version" => version})
      end

    {:ok, _} =
      deployment_group
      |> ManagedDeployments.load_current_release()
      |> ManagedDeployments.create_deployment_release(firmware, nil, user, %{}, component_artifacts: artifacts)

    {:ok, sent} = ComponentUpdates.target_versions(device.id)

    ids =
      for component <- Components.list_for_device(device), into: %{}, do: {component.serial, component.id}

    %{
      product: product,
      deployment_group: deployment_group,
      device: device,
      connection: connection,
      path: "/org/#{org.name}/#{product.name}/devices/#{device.identifier}",
      update_ids: Map.new(sent, &{{&1["model"], &1["key"]}, &1["update_id"]}),
      controller: ids[@controller["serial"]],
      lock: ids[@lock["serial"]],
      door: ids[@door["serial"]]
    }
  end

  defp device_info(device) do
    %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id
    }
  end

  # The device lists its components, as the extension takes it.
  defp snapshot(device, components) do
    {:ok, entries} = Components.parse(components)
    :ok = Components.sync_snapshot(device_info(device), entries)
    :ok = ComponentUpdates.settle(device_info(device), entries)
  end

  # The device says how the release's update to `component`'s `key` is going.
  defp report(%{device: device, update_ids: update_ids}, {component, key}, status, extra \\ %{}) do
    report = %{
      "update_id" => Map.fetch!(update_ids, {component["model"], key}),
      "serial" => component["serial"],
      "status" => status
    }

    :ok = ComponentUpdates.record_status(device_info(device), Map.merge(report, extra))
  end

  defp offline!(connection) do
    connection |> Ecto.Changeset.change(status: :disconnected, disconnected_at: DateTime.utc_now()) |> Repo.update!()
  end

  describe "the Components tab" do
    test "shows how each component's update is going, and why one needs attention", context do
      %{conn: conn, path: path, controller: controller, lock: lock, door: door} = context
      report(context, {@controller, "firmware"}, "downloading", %{"progress" => 38})
      report(context, {@lock, "firmware"}, "failed", %{"reason" => "rejected"})

      session =
        conn
        |> visit(path <> "/components")
        |> assert_has("#component-#{controller}", text: "Downloading")
        |> assert_has("#component-#{controller} [role=progressbar][aria-valuenow='38']")
        |> assert_has("#component-#{controller} td", text: "0.9.2")
        |> assert_has("#component-#{lock}", text: "Update failed")
        |> assert_has("#component-#{lock} td", text: "The component refused it")
        |> assert_has("#component-#{lock} td", text: "2.6.1 not installed")
        |> assert_has("#component-#{door}", text: "Missing")
        |> assert_has("#component-#{door} td", text: "Can't reach it since")
        |> refute_has("#components-away")

      session
      |> unwrap(&render_click(&1, "set-component-view", %{"view" => "grid"}))
      |> assert_has("#component-card-#{controller}", text: "Started just now")
      |> assert_has("#component-card-#{controller} [role=progressbar]")
      |> assert_has("#component-card-#{lock}", text: "The component refused it")
    end

    test "filters to what's updating or needs attention", %{conn: conn, path: path} = context do
      report(context, {@controller, "firmware"}, "queued")
      report(context, {@lock, "firmware"}, "failed", %{"reason" => "rejected"})

      conn
      |> visit(path <> "/components")
      |> click_button("Updating")
      |> assert_has("#components-list", text: "Display controller")
      |> refute_has("#components-list", text: "Office lock")
      |> refute_has("#components-list", text: "Back door")
      |> click_button("Needs attention")
      |> assert_has("#components-list", text: "Office lock")
      |> assert_has("#components-list", text: "Back door")
      |> refute_has("#components-list", text: "Display controller")
      |> click_button("All")
      |> assert_has("#components-list", text: "Display controller")
    end

    test "says when there's nothing in a filter", %{conn: conn, path: path, device: device} do
      snapshot(device, [@controller, @lock, Map.delete(@door, "reachable")])

      conn
      |> visit(path <> "/components")
      |> click_button("Updating")
      |> assert_has("span", text: "Nothing is updating.")
      |> click_button("Needs attention")
      |> assert_has("span", text: "Nothing needs attention.")
    end

    test "the panel says where an update has got to, and what sent it", context do
      report(context, {@controller, "firmware"}, "downloading", %{"progress" => 38})

      context.conn
      |> visit(context.path <> "/components?component=#{context.controller}")
      |> assert_has("#component-panel header", text: "Downloading 0.9.2")
      |> assert_has("#component-update p", text: "Sent by release #{context.firmware.version}")
      |> assert_has("#component-update", text: context.deployment_group.name)
      |> assert_has("#component-update", text: "Downloading · 38%")
      |> assert_has("#component-panel dd", text: "release #{context.firmware.version} sends 0.9.2")
      |> refute_has("#component-update-failed")
      |> refute_has("#component-why")
    end

    test "the panel says why an update failed, and links to where it's retried", context do
      %{conn: conn, org: org, product: product, path: path, lock: lock} = context
      report(context, {@lock, "firmware"}, "failed", %{"reason" => "rolled_back", "detail" => "it didn't start"})
      model_page = "/org/#{org.name}/#{product.name}/components/zwave/0129/yrd256"

      conn
      |> visit(path <> "/components?component=#{lock}")
      |> assert_has("#component-panel header", text: "Update failed")
      |> assert_has("#component-update-failed dd", text: "Rolled back")
      |> assert_has("#component-update-failed dd", text: "it didn't start")
      |> assert_has("#component-update-failed a[href='#{model_page}#model-failures']")
      |> refute_has("#component-update")

      # The link is to what's there.
      conn |> visit(model_page) |> assert_has("#model-failures", text: @lock["serial"])
    end

    test "someone who can't retry an update has no link to", %{conn: conn, path: path, lock: lock} = context do
      report(context, {@lock, "firmware"}, "failed", %{"reason" => "rejected"})
      Repo.update_all(OrgUser, set: [role: :view])

      conn
      |> visit(path <> "/components?component=#{lock}")
      |> assert_has("#component-update-failed dd", text: "The component refused it")
      |> refute_has("#component-update-failed a")
    end

    test "an update moves on without a reload, in the list and the open panel", context do
      %{conn: conn, path: path, device: device, controller: controller} = context
      row = "#component-#{controller}"

      session =
        conn
        |> visit(path <> "/components?component=#{controller}")
        |> assert_has(row, text: "Working")
        |> refute_has("#component-update")

      report(context, {@controller, "firmware"}, "downloading", %{"progress" => 10})
      assert_has(session, row, text: "Downloading", timeout: 2000)
      assert_has(session, "#component-update", text: "Downloading · 10%")

      report(context, {@controller, "firmware"}, "installed")
      assert_has(session, row, text: "Checking that it runs 0.9.2", timeout: 2000)

      snapshot(device, [%{@controller | "versions" => %{"firmware" => "0.9.2"}}, @lock, @door])
      assert_has(session, row, text: "Working", timeout: 2000)
      refute_has(session, "#component-update")
    end

    test "says when the device last reported, even if nothing had changed", context do
      %{conn: conn, path: path, device: device} = context
      earlier = DateTime.add(DateTime.utc_now(), -10, :minute)
      Repo.update_all(where(DeviceConnection, device_id: ^device.id), set: [components_reported_at: earlier])
      Repo.update_all(where(DeviceComponent, device_id: ^device.id), set: [updated_at: earlier])

      session =
        conn
        |> visit(path <> "/components")
        |> assert_has("#components-reported time", text: "10 minutes ago")

      snapshot(device, [@controller, @lock, @door])
      assert_has(session, "#components-reported time", text: "just now", timeout: 2000)
    end

    test "says a device that's away isn't getting on with its updates", context do
      %{conn: conn, path: path, connection: connection, controller: controller} = context
      report(context, {@controller, "firmware"}, "installed")
      offline!(connection)

      conn
      |> visit(path <> "/components")
      |> assert_has("#components-away", text: "The device is offline. This is what it last reported.")
      |> assert_has("#component-#{controller}", text: "Done once the component reports 0.9.2")
    end
  end

  describe "the Details tab's Components card" do
    test "lists every component with what it runs, how its update is going and what needs attention", context do
      %{conn: conn, path: path, controller: controller, lock: lock, door: door} = context
      report(context, {@controller, "firmware"}, "downloading", %{"progress" => 38})
      report(context, {@lock, "keypad_config"}, "waiting", %{"detail" => "Asleep, starts when it next wakes"})

      conn
      |> visit(path)
      |> assert_has("#components-card-summary span", text: "1 needs attention")
      |> assert_has("#components-card-summary span", text: "2 updating")
      |> assert_has("#components-card-reported time", text: "just now")
      |> assert_has("#components-card-#{controller}", text: "Downloading")
      |> assert_has("#components-card-#{controller} span", text: "0.9.2")
      |> assert_has("#components-card-#{controller} span", text: "38%")
      |> assert_has("#components-card-#{lock}", text: "Waiting")
      |> assert_has("#components-card-#{lock} span", text: "2.5.9")
      |> assert_has("#components-card-#{lock}", text: "keypad_config 8 · Asleep, starts when it next wakes")
      |> assert_has("#components-card-#{door}", text: "Can't reach it since")
      |> assert_has("#components-card-count", text: "3 components")
      |> assert_has("#components-card-count span", text: "1 MCU and 2 Z-Wave")
      |> refute_has("#components-card-away")
    end

    test "a row opens the component on the Components tab", %{conn: conn, path: path, lock: lock} do
      conn
      |> visit(path)
      |> click_link("#components-card-#{lock}", "Office lock")
      |> assert_path(path <> "/components", query_params: %{component: lock})
      |> assert_has("#component-panel h2", text: "Office lock")
      |> visit(path)
      |> click_link("View components")
      |> assert_path(path <> "/components")
    end

    test "says all of them are working when they are", %{conn: conn, path: path, device: device} do
      snapshot(device, [@controller, @lock, Map.delete(@door, "reachable")])

      conn |> visit(path) |> assert_has("#components-card-summary span", text: "All working")
    end

    test "keeps up with the device without a reload", context do
      %{conn: conn, path: path, device: device, controller: controller, door: door} = context
      session = conn |> visit(path) |> assert_has("#components-card-#{controller}", text: "Working")

      report(context, {@controller, "firmware"}, "installing")
      assert_has(session, "#components-card-#{controller}", text: "Installing", timeout: 2000)

      snapshot(device, [
        %{@controller | "versions" => %{"firmware" => "0.9.2"}},
        @lock,
        Map.delete(@door, "reachable")
      ])

      assert_has(session, "#components-card-summary span", text: "All working", timeout: 2000)
      assert_has(session, "#components-card-#{door}", text: "Working")
    end

    test "leaves a group's updates behind when the device leaves it", context do
      %{conn: conn, path: path, controller: controller} = context
      report(context, {@controller, "firmware"}, "downloading")

      conn
      |> visit(path)
      |> assert_has("#components-card-#{controller}", text: "Downloading")
      |> unwrap(&render_click(&1, "remove-from-deployment-group", %{}))
      |> assert_has("#components-card-#{controller}", text: "Working")
      |> refute_has("#components-card-summary span", text: "updating")
    end

    test "with more than eight, keeps a row for what isn't working and counts the rest", context do
      %{conn: conn, path: path, device: device, controller: controller, lock: lock, door: door} = context

      containers =
        for n <- 1..9 do
          %{
            "namespace" => "container",
            "vendor" => "docker.io",
            "model" => "library/nginx",
            "serial" => "web-#{n}",
            "name" => "Web #{n}"
          }
        end

      snapshot(device, containers ++ [@controller, @lock, @door])
      report(context, {@lock, "firmware"}, "queued")

      session =
        conn
        |> visit(path)
        |> assert_has("#components-card a[href*='component=']", count: 8)
        |> assert_has("#components-card-#{lock}", text: "Queued")
        |> assert_has("#components-card-#{door}", text: "Missing")
        |> refute_has("#components-card-#{controller}")
        |> assert_has("#components-card-count", text: "4 more")
        |> assert_has("#components-card-count span", text: "4 working")

      # Still in the Components tab's order, containers first.
      assert_has(session, "#components-card a[href*='component=']", text: "Web 1", at: 1)
      assert_has(session, "#components-card a[href*='component=']", text: "Back door", at: 7)
      assert_has(session, "#components-card a[href*='component=']", text: "Office lock", at: 8)
    end

    test "says a device that's away isn't getting on with its updates", context do
      %{conn: conn, path: path, connection: connection} = context
      report(context, {@controller, "firmware"}, "downloading", %{"progress" => 38})
      offline!(connection)

      conn
      |> visit(path)
      |> assert_has("#components-card-away", text: "The device is offline. This is what it last reported.")
      |> assert_has("#components-card-summary span", text: "1 unfinished")
    end

    test "isn't there for a device that has reported none, or with components off", context do
      %{conn: conn, org: org, product: product, firmware: firmware, path: path} = context
      other = Fixtures.device_fixture(org, product, firmware)

      session =
        conn
        |> visit("/org/#{org.name}/#{product.name}/devices/#{other.identifier}")
        |> assert_has("#device-details-box-deployment")
        |> refute_has("#components-card")
        |> visit(path)
        |> assert_has("#components-card")

      {:ok, _product} = product |> Product.changeset(%{"extensions" => %{"components" => false}}) |> Repo.update()

      session |> visit(path) |> assert_has("#device-details-box-deployment") |> refute_has("#components-card")
    end

    test "sits under Firmware updates until it's moved, wherever they go", context do
      %{conn: conn, org: org, product: product, firmware: firmware, path: path, user: user} = context
      other = Fixtures.device_fixture(org, product, firmware)

      arrange = fn session, left, right ->
        unwrap(session, fn view ->
          view
          |> element("#device-details-left")
          |> render_hook("arrange-device-details", %{"left" => left, "right" => right})
        end)
      end

      conn
      |> visit(path)
      |> assert_has("#device-details-left > #device-details-box-deployment + #device-details-box-components")
      # Arranged on a device with no components, where the card isn't there to
      # be placed.
      |> visit("/org/#{org.name}/#{product.name}/devices/#{other.identifier}")
      |> arrange.(["general_info", "health"], ["deployment", "location", "network_identities", "support_scripts"])
      |> visit(path)
      |> assert_has("#device-details-right > #device-details-box-deployment + #device-details-box-components")
      |> arrange.(["components", "general_info", "health"], ["deployment", "network_identities", "support_scripts"])
      |> assert_has("#device-details-left > #device-details-box-components:first-child")
      # Placed now, so a device without it no longer loses its place.
      |> visit("/org/#{org.name}/#{product.name}/devices/#{other.identifier}")
      |> arrange.(["health", "general_info"], ["deployment", "network_identities", "support_scripts"])
      |> visit(path)
      |> assert_has("#device-details-left > #device-details-box-components")

      assert :components in Accounts.get_user!(user.id).display_preferences.device_details_left
    end
  end

  test "the Components tab's dot follows its components from any other tab", context do
    %{conn: conn, path: path, device: device} = context
    dot = "#device-tabs a[href$='/components'] span[aria-label]"
    all = [@controller, @lock, Map.delete(@door, "reachable")]
    snapshot(device, all)

    session = conn |> visit(path <> "/activity") |> refute_has(dot)

    report(context, {@controller, "firmware"}, "downloading")
    assert_has(session, dot <> "[aria-label='Updating']", timeout: 2000)

    report(context, {@controller, "firmware"}, "failed", %{"reason" => "rejected"})
    assert_has(session, dot <> "[aria-label='Needs attention']", timeout: 2000)

    # It got there some other way, but another can't be reached.
    updated = %{@controller | "versions" => %{"firmware" => "0.9.2"}}
    snapshot(device, [updated, @lock, @door])
    assert_has(session, dot <> "[aria-label='Needs attention']", timeout: 2000)

    snapshot(device, [updated | tl(all)])
    refute_has(session, dot, timeout: 2000)
  end
end
