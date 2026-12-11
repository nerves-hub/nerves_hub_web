defmodule NervesHubWeb.Live.Devices.IndexOutliersTest do
  # Not async: some describes turn analytics or outliers off for the whole node.
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Accounts
  alias NervesHub.Devices
  alias NervesHub.Fixtures
  alias NervesHub.Products

  # Eleven devices that agree and one pinned at 80% CPU, all on one firmware,
  # for eight hours.
  # Readings are kept to the test's own product, so nothing needs clearing.
  setup %{org: org, product: product, firmware: firmware, device: busy} do
    peers = for _ <- 1..11, do: Fixtures.device_fixture(org, product, firmware)
    now = DateTime.utc_now()

    for {peer, i} <- Enum.with_index(peers) do
      Fixtures.hourly_metrics_fixture(peer, firmware.uuid, now, 8, %{
        "cpu_usage_percent" => 10.0 + i * 0.1,
        "mem_used_percent" => 30.0
      })
    end

    Fixtures.hourly_metrics_fixture(busy, firmware.uuid, now, 8, %{
      "cpu_usage_percent" => 80.0,
      "mem_used_percent" => 30.0
    })

    %{peers: peers, busy: busy}
  end

  defp devices_path(org, product), do: "/org/#{org.name}/#{product.name}/devices"

  test "the Outliers tab lists the devices unlike their peers, by metric", %{
    conn: conn,
    org: org,
    product: product,
    busy: busy,
    peers: peers
  } do
    conn
    |> visit(devices_path(org, product) <> "?state=outliers")
    |> assert_has("#state-tab-outliers", text: "1", timeout: 2_000)
    |> assert_has("#device-row-#{busy.id}", text: busy.identifier)
    # The group's median takes in every device, the outlier too: 10.55%.
    |> assert_has("#device-row-#{busy.id}", text: "CPU 80% vs 11% typical")
    |> refute_has("#device-row-#{hd(peers).id}")
    |> assert_has("#reason-tab-cpu", text: "1")
    |> refute_has("#reason-tab-memory")
    |> assert_has("#outliers-method", text: "same firmware and memory size")
  end

  test "a metric no device is out on lists none of them", %{conn: conn, org: org, product: product, busy: busy} do
    # As Insights' View link can, from a search of its own.
    conn
    |> visit(devices_path(org, product) <> "?state=outliers&reason=memory")
    |> assert_has("#empty-tab", text: "No devices are unlike their peers on memory", timeout: 2_000)
    |> refute_has("#device-row-#{busy.id}")
  end

  test "the Other family's empty tab says other metrics", %{conn: conn, org: org, product: product} do
    conn
    |> visit(devices_path(org, product) <> "?state=outliers&reason=other")
    |> assert_has("#empty-tab", text: "No devices are unlike their peers on other metrics", timeout: 2_000)
  end

  test "a metric family it doesn't know lists every outlier", %{conn: conn, org: org, product: product, busy: busy} do
    conn
    |> visit(devices_path(org, product) <> "?state=outliers&reason=fan_speed")
    |> assert_has("#device-row-#{busy.id}", timeout: 2_000)
  end

  test "an outlier's peek says how it's unlike its peers", %{conn: conn, org: org, product: product, busy: busy} do
    conn
    |> visit(devices_path(org, product) <> "?state=outliers")
    |> assert_has("#device-row-#{busy.id}", timeout: 2_000)
    |> unwrap(fn view -> view |> element("#device-row-#{busy.id}") |> render_click() end)
    |> assert_has("#peek-title", text: busy.identifier)
    |> assert_has("#peek-why", text: "Unlike its peers · 11 others on")
    |> assert_has("#peek-why", text: "CPU has run 69 points above the others in every hour it reported")
    |> assert_has("#peek-peer-metrics", text: "typical 11%", timeout: 2_000)
    |> assert_has("#peek-peer-metrics", text: "typical 30%")
  end

  test "a peek moved on while a comparison loads compares the device it moved to", %{
    conn: conn,
    org: org,
    product: product,
    firmware: firmware,
    busy: busy
  } do
    hot = Fixtures.device_fixture(org, product, firmware)

    Fixtures.hourly_metrics_fixture(hot, firmware.uuid, DateTime.utc_now(), 8, %{
      "cpu_usage_percent" => 90.0,
      "mem_used_percent" => 30.0
    })

    conn
    |> visit(devices_path(org, product) <> "?state=outliers")
    |> assert_has("#device-row-#{hot.id}", timeout: 2_000)
    |> unwrap(fn view ->
      view |> element("#device-row-#{busy.id}") |> render_click()
      view |> element("#device-row-#{hot.id}") |> render_click()
    end)
    |> assert_has("#peek-title", text: hot.identifier)
    |> assert_has("#peek-peer-metrics", text: "90", timeout: 2_000)
    |> refute_has("#peek-peer-metrics", text: "80")
  end

  test "the Filters panel counts only the outliers on the Outliers tab", %{
    conn: conn,
    org: org,
    product: product,
    busy: busy
  } do
    conn
    |> visit(devices_path(org, product) <> "?state=outliers")
    |> assert_has("#device-row-#{busy.id}", timeout: 2_000)
    |> click_button("#sidebar-filter-button", "Filters")
    |> assert_has("#filter-health_status label", text: "Unknown 1", exact: true, timeout: 2_000)
  end

  test "the Outliers tab sits beside the others, counted", %{conn: conn, org: org, product: product} do
    conn
    |> visit(devices_path(org, product))
    |> assert_has("#state-tab-outliers", text: "1", timeout: 2_000)
  end

  test "a member who sees only some devices has no Outliers tab", %{
    conn: conn,
    org: org,
    product: product,
    user: user,
    busy: busy
  } do
    role = Fixtures.org_role_fixture(org, %{name: "Support", device_tags: ["support"], permissions: ["device:update"]})
    {:ok, org_user} = Accounts.get_org_user(org, user)
    {:ok, _} = Accounts.change_org_user_role(org_user, role)
    # A device they can see, so the tabs stay once the list loads.
    {:ok, _} = Devices.update_device(busy, %{tags: ["support"]})

    conn
    |> visit(devices_path(org, product))
    |> assert_has("#device-row-#{busy.id}", timeout: 2_000)
    |> assert_has("#state-tabs")
    |> refute_has("#state-tab-outliers")
  end

  describe "without analytics" do
    setup do
      Application.put_env(:nerves_hub, :analytics_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :analytics_enabled, true) end)
    end

    test "there's no Outliers tab", %{conn: conn, org: org, product: product} do
      conn
      |> visit(devices_path(org, product))
      |> assert_has("#state-tabs")
      |> refute_has("#state-tab-outliers")
    end
  end

  # Each waits for every task the list started, so a search for outliers
  # that had been started would have shown its tab by then.
  describe "with outliers off for the product" do
    setup %{product: product} do
      {:ok, product} = Products.update_product(product, %{outliers_enabled: false})
      %{product: product}
    end

    test "there's no Outliers tab", %{conn: conn, org: org, product: product, busy: busy} do
      conn
      |> visit(devices_path(org, product))
      |> assert_has("#device-row-#{busy.id}", timeout: 2_000)
      |> unwrap(&render_async/1)
      |> assert_has("#state-tabs")
      |> refute_has("#state-tab-outliers")
    end

    test "a link to the Outliers tab says they're off, and lists and peeks nothing", %{
      conn: conn,
      org: org,
      product: product,
      busy: busy
    } do
      conn
      |> visit(devices_path(org, product) <> "?state=outliers")
      |> unwrap(&render_async/1)
      |> assert_has("#empty-tab", text: "They're turned off in this product's settings.")
      |> refute_has("#device-row-#{busy.id}")
      |> unwrap(&render_click(&1, "peek", %{"id" => busy.id}))
      |> refute_has("#peek-why")
      |> refute_has("#peek-peer-metrics")
    end
  end

  describe "with outliers off for the platform" do
    setup do
      Application.put_env(:nerves_hub, :outliers_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :outliers_enabled, true) end)
    end

    test "there's no Outliers tab", %{conn: conn, org: org, product: product, busy: busy} do
      conn
      |> visit(devices_path(org, product))
      |> assert_has("#device-row-#{busy.id}", timeout: 2_000)
      |> unwrap(&render_async/1)
      |> assert_has("#state-tabs")
      |> refute_has("#state-tab-outliers")
    end

    test "a link to the Outliers tab says they're off for the platform", %{
      conn: conn,
      org: org,
      product: product,
      busy: busy
    } do
      conn
      |> visit(devices_path(org, product) <> "?state=outliers")
      |> unwrap(&render_async/1)
      |> assert_has("#empty-tab", text: "They're turned off for this platform.")
      |> refute_has("#device-row-#{busy.id}")
    end
  end
end
