defmodule NervesHubWeb.Live.Product.InsightsOutliersTest do
  # Not async: some describes turn analytics or outliers off for the whole node.
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Fixtures
  alias NervesHub.Products
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  # Three groups on one firmware, told apart by memory: twelve 2 GB devices,
  # one of them pinned at 80% CPU; ten 4 GB devices that agree; and three
  # 8 GB devices, too few to compare. Readings are kept to the test's own
  # product, so nothing needs clearing.
  setup %{org: org, product: product, firmware: firmware, device: busy} do
    now = DateTime.utc_now()
    small = for _ <- 1..11, do: Fixtures.device_fixture(org, product, firmware)
    large = for _ <- 1..10, do: Fixtures.device_fixture(org, product, firmware)
    few = for _ <- 1..3, do: Fixtures.device_fixture(org, product, firmware)

    for {device, i} <- Enum.with_index(small), do: record(device, firmware.uuid, now, 2048, 10.0 + i * 0.1)
    for {device, i} <- Enum.with_index(large), do: record(device, firmware.uuid, now, 4096, 5.0 + i * 0.1)
    for device <- few, do: record(device, firmware.uuid, now, 8192, 50.0)
    record(busy, firmware.uuid, now, 2048, 80.0)

    %{busy: busy}
  end

  defp insights_path(org, product), do: "/org/#{org.name}/#{product.name}/insights"

  test "shows each metric across the group with the most outliers, and links to them", %{
    conn: conn,
    org: org,
    product: product,
    firmware: firmware
  } do
    devices = "/org/#{org.name}/#{product.name}/devices"
    # The devices list's Needs attention tab lists them only while anomalies are on.
    product |> Product.anomalies_changeset(:on) |> Repo.update!()

    conn
    |> visit(insights_path(org, product))
    |> assert_has("#outliers-summary", text: "1 outlier in 1 of the 2 groups compared", timeout: 2_000)
    |> assert_has("#outlier-groups [aria-selected=true]", text: "#{firmware.version} · 2 GB")
    |> assert_has("#outlier-groups [role=tab]", text: "#{firmware.version} · 4 GB")
    |> assert_has("#outlier-strip-cpu_usage_percent", text: "typical 11%", timeout: 2_000)
    |> assert_has("#outlier-strip-cpu_usage_percent", text: "1 device")
    |> assert_has("#outlier-strip-cpu_usage_percent a[href='#{devices}?state=attention&reason=peers&family=cpu']",
      text: "View"
    )
    |> assert_has("#outlier-strip-mem_used_percent", text: "None")
    |> assert_has("#outliers",
      text: "Not compared: #{firmware.version} · 8 GB has 3 devices, under the 10 a group needs."
    )
    |> assert_has("#outliers a[href='#{devices}?state=attention&reason=peers']",
      text: "Unlike their peers in Needs attention"
    )
  end

  test "doesn't link to the devices list while the product's anomalies are off", %{
    conn: conn,
    org: org,
    product: product
  } do
    conn
    |> visit(insights_path(org, product))
    |> assert_has("#outlier-strip-cpu_usage_percent", text: "1 device", timeout: 2_000)
    |> refute_has("#outlier-strip-cpu_usage_percent a")
    |> refute_has("#outliers a", text: "Needs attention")
  end

  test "another group is picked from its tab", %{conn: conn, org: org, product: product, firmware: firmware} do
    conn
    |> visit(insights_path(org, product))
    |> assert_has("#outlier-strips", timeout: 2_000)
    |> click_button("#outlier-groups [role=tab]", "#{firmware.version} · 4 GB")
    |> assert_has("#outlier-groups [aria-selected=true]", text: "#{firmware.version} · 4 GB")
    |> assert_has("#outlier-strip-cpu_usage_percent", text: "typical 5.5%", timeout: 2_000)
    |> assert_has("#outlier-strip-cpu_usage_percent", text: "None")
  end

  test "a group picked while another's strips load is the one shown", %{
    conn: conn,
    org: org,
    product: product,
    firmware: firmware
  } do
    conn
    |> visit(insights_path(org, product))
    |> assert_has("#outlier-strips", timeout: 2_000)
    |> unwrap(fn view ->
      view |> element("#outlier-groups [role=tab]", "#{firmware.version} · 4 GB") |> render_click()
      view |> element("#outlier-groups [role=tab]", "#{firmware.version} · 2 GB") |> render_click()
    end)
    |> assert_has("#outlier-groups [aria-selected=true]", text: "#{firmware.version} · 2 GB")
    |> assert_has("#outlier-strip-cpu_usage_percent", text: "typical 11%", timeout: 2_000)
    |> assert_has("#outlier-strip-cpu_usage_percent", text: "1 device")
  end

  test "a device reporting a reading too large to draw doesn't stop the page", %{
    conn: conn,
    org: org,
    product: product,
    firmware: firmware
  } do
    huge = Fixtures.device_fixture(org, product, firmware)
    record(huge, firmware.uuid, DateTime.utc_now(), 2048, 1.7e308)

    conn
    |> visit(insights_path(org, product))
    |> assert_has("#outliers-summary", text: "1 outlier in 1 of the 2 groups compared", timeout: 2_000)
    |> assert_has("#outlier-strip-cpu_usage_percent", text: "typical 11%", timeout: 2_000)
  end

  test "opens on the group a device's Health tab links to", %{
    conn: conn,
    org: org,
    product: product,
    firmware: firmware
  } do
    conn
    |> visit(insights_path(org, product) <> "?firmware=#{firmware.uuid}&ram=4096")
    |> assert_has("#outlier-groups [aria-selected=true]", text: "#{firmware.version} · 4 GB", timeout: 2_000)
  end

  test "over 7 days, says so and leaves out the links to the 24 hour tab", %{conn: conn, org: org, product: product} do
    conn
    |> visit(insights_path(org, product))
    |> assert_has("#outlier-strips", timeout: 2_000)
    |> click_button("7 days")
    |> assert_has("#outliers-period [aria-pressed=true]", text: "7 days")
    |> assert_has("#outlier-strip-cpu_usage_percent", text: "1 device", timeout: 2_000)
    |> refute_has("#outlier-strip-cpu_usage_percent a")
    |> refute_has("#outliers a", text: "Needs attention")
  end

  describe "without analytics" do
    setup do
      Application.put_env(:nerves_hub, :analytics_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :analytics_enabled, true) end)
    end

    test "there's no outliers section", %{conn: conn, org: org, product: product} do
      conn
      |> visit(insights_path(org, product))
      |> assert_has("#insights-lists")
      |> refute_has("#outliers")
    end
  end

  # Each waits for every task the page started, so a search for outliers
  # that had been started would have drawn the section by then.
  describe "with outliers off for the product" do
    setup %{product: product} do
      {:ok, product} = Products.update_product(product, %{outliers_enabled: false})
      %{product: product}
    end

    test "there's no outliers section, even for a group a Health tab links to", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware
    } do
      conn
      |> visit(insights_path(org, product) <> "?firmware=#{firmware.uuid}&ram=2048")
      |> unwrap(&render_async/1)
      |> assert_has("#insights-lists")
      |> refute_has("#outliers")
    end

    test "a period or group sent anyway finds nothing", %{conn: conn, org: org, product: product, firmware: firmware} do
      conn
      |> visit(insights_path(org, product))
      |> unwrap(fn view ->
        render_click(view, "set-outliers-period", %{"value" => "7d"})
        render_click(view, "pick-outlier-group", %{"firmware" => firmware.uuid, "ram" => "4096"})
        render_async(view)
      end)
      |> refute_has("#outliers")
    end
  end

  describe "with outliers off for the platform" do
    setup do
      Application.put_env(:nerves_hub, :outliers_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :outliers_enabled, true) end)
    end

    test "there's no outliers section", %{conn: conn, org: org, product: product} do
      conn
      |> visit(insights_path(org, product))
      |> unwrap(&render_async/1)
      |> assert_has("#insights-lists")
      |> refute_has("#outliers")
    end
  end

  # A CPU and a memory reading in each of the eight hours before `until`,
  # beside the device's memory size, which puts it in its group.
  defp record(device, firmware_uuid, until, memory, cpu) do
    Fixtures.hourly_metrics_fixture(device, firmware_uuid, until, 8, %{
      "mem_size_mb" => memory,
      "cpu_usage_percent" => cpu,
      "mem_used_percent" => 30.0
    })
  end
end
