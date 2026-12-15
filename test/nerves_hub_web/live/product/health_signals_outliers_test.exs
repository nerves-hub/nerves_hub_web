defmodule NervesHubWeb.Live.Product.HealthSignalsOutliersTest do
  # Not async: some describes turn analytics or outliers off for the whole node.
  use NervesHubWeb.ConnCase.Browser, async: false
  use Mimic

  alias NervesHub.Accounts
  alias NervesHub.Anomalies
  alias NervesHub.Fixtures
  alias NervesHub.Insights.Outliers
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

    %{busy: busy, calm: hd(small)}
  end

  defp page_path(org, product), do: "/org/#{org.name}/#{product.name}/health"
  defp outliers_path(org, product), do: page_path(org, product) <> "?tab=outliers"
  defp insights_path(org, product), do: "/org/#{org.name}/#{product.name}/insights"

  describe "the Outliers tab" do
    test "opens on the group with the most outliers, with its strips and its outliers", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware,
      busy: busy
    } do
      conn
      |> visit(page_path(org, product))
      |> assert_has("#signal-tab-outliers[aria-current=page]", text: "1", timeout: 2_000)
      |> assert_has("#health-signals-summary", text: "1 open on 1 device")
      |> assert_has("#peer-group-picker", text: "#{firmware.version} · 2 GB")
      |> assert_has("#peer-group-picker", text: "12 devices")
      |> assert_has("#peer-group-menu a", text: "#{firmware.version} · 4 GB")
      |> refute_has("#peer-group-menu a", text: "8 GB")
      |> assert_has("#peers-summary", text: "The only outlier.")
      |> assert_has("#peer-strip-cpu_usage_percent", text: "CPU · 11%", timeout: 2_000)
      |> assert_has("#peer-strip-cpu_usage_percent", text: "1")
      |> assert_has("#peer-strip-mem_used_percent", text: "None")
      |> assert_has("#outlier-#{busy.id}", text: busy.identifier)
      |> assert_has("#outlier-#{busy.id}", text: "CPU 80% vs 11% typical")
      |> assert_has("#outlier-#{busy.id}", text: "8 of 8 h")
      |> assert_has("#outlier-#{busy.id} a[href='/org/#{org.name}/#{product.name}/devices/#{busy.identifier}/health']")
      |> assert_has("#outlier-#{busy.id} svg path", timeout: 2_000)
      |> assert_has("#outliers-compared-at", text: "Compared at")
      |> assert_has("#outliers-footnote",
        text: "Not compared: #{firmware.version} · 8 GB has 3 devices, under the 10 a group needs."
      )
    end

    test "another group is picked from the picker, and filters the list", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware
    } do
      conn
      |> visit(outliers_path(org, product))
      |> assert_has("#peer-strips", timeout: 2_000)
      |> click_link("#peer-group-menu a", "#{firmware.version} · 4 GB")
      |> assert_path(page_path(org, product), query_params: %{tab: "outliers", firmware: firmware.uuid, ram: "4096"})
      |> assert_has("#peer-group-picker", text: "#{firmware.version} · 4 GB")
      |> assert_has("#peers-summary", text: "None of the 1 outlier.")
      |> assert_has("#outliers-none-in-group")
      |> assert_has("#peer-strip-cpu_usage_percent", text: "CPU · 5.5%", timeout: 2_000)
      |> assert_has("#peer-strip-cpu_usage_percent", text: "None")
    end

    test "a group picked while another's strips load is the one shown", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware
    } do
      conn
      |> visit(outliers_path(org, product))
      |> assert_has("#peer-strips", timeout: 2_000)
      |> unwrap(fn view ->
        view |> element("#peer-group-menu a", "#{firmware.version} · 4 GB") |> render_click()
        view |> element("#peer-group-menu a", "#{firmware.version} · 2 GB") |> render_click()
      end)
      |> assert_has("#peer-group-picker", text: "#{firmware.version} · 2 GB")
      |> assert_has("#peer-strip-cpu_usage_percent", text: "CPU · 11%", timeout: 2_000)
      |> assert_has("#peer-strip-cpu_usage_percent", text: "1")
    end

    test "opens on the group a device's Health tab links to", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware
    } do
      conn
      |> visit(outliers_path(org, product) <> "&firmware=#{firmware.uuid}&ram=4096")
      |> assert_has("#peer-group-picker", text: "#{firmware.version} · 4 GB", timeout: 2_000)
    end

    test "a device reporting a reading too large to draw doesn't stop the page", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware,
      busy: busy
    } do
      huge = Fixtures.device_fixture(org, product, firmware)
      record(huge, firmware.uuid, DateTime.utc_now(), 2048, 1.7e308)

      conn
      |> visit(outliers_path(org, product))
      |> assert_has("#outlier-#{busy.id}", timeout: 2_000)
      |> assert_has("#peer-strip-cpu_usage_percent", text: "CPU · 11%", timeout: 2_000)
    end

    test "narrows to a metric or a search, and clears them", %{conn: conn, org: org, product: product, busy: busy} do
      conn
      |> visit(outliers_path(org, product))
      |> assert_has("#outlier-metric-all", text: "All 1", timeout: 2_000)
      |> assert_has("#outlier-metric-cpu", text: "CPU 1")
      |> click_link("#outlier-metric-memory", "Memory")
      |> assert_has("#outliers-no-matches", text: "No outlier matches these filters")
      |> click_link("Clear filters")
      |> assert_has("#outlier-#{busy.id}")
      |> fill_in("Search outliers", with: "no-such-device")
      |> assert_has("#outliers-no-matches")
      |> fill_in("Search outliers", with: String.slice(busy.identifier, -6, 6))
      |> assert_has("#outlier-#{busy.id}")
    end

    test "over 7 days, keeping the group", %{conn: conn, org: org, product: product, firmware: firmware, busy: busy} do
      conn
      |> visit(outliers_path(org, product))
      |> assert_has("#outlier-#{busy.id}", timeout: 2_000)
      |> select("Period", option: "Last 7 days")
      |> assert_path(page_path(org, product),
        query_params: %{tab: "outliers", period: "7d", firmware: firmware.uuid, ram: "2048"}
      )
      |> assert_has("#outlier-list [role=columnheader]", text: "Last 7 days", timeout: 2_000)
      |> assert_has("#outlier-#{busy.id}")
    end

    @tag :capture_log
    test "a period that can't be searched goes back to the one shown, and says so", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware,
      busy: busy
    } do
      stub(Outliers, :find, fn
        _product, "7d" -> raise "ClickHouse didn't answer"
        product, period -> call_original(Outliers, :find, [product, period])
      end)

      conn
      |> visit(outliers_path(org, product))
      |> assert_has("#outlier-#{busy.id}", timeout: 2_000)
      |> select("Period", option: "Last 7 days")
      |> assert_has("#flash-error",
        text: "The devices couldn't be compared over the last 7 days just now.",
        timeout: 2_000
      )
      |> unwrap(fn view ->
        # Back to the default 24 hours, which the URL leaves out.
        path = assert_patch(view)
        refute path =~ "period="
        assert path =~ "firmware=#{firmware.uuid}"
        render(view)
      end)
      |> assert_has("select[name=period] option[selected]", text: "Last 24 hours")
      |> assert_has("#outlier-list [role=columnheader]", text: "Last 24 h")
      |> assert_has("#outlier-#{busy.id}")
    end

    @tag :capture_log
    test "a period picked while the first search runs is searched once that one fails", %{
      conn: conn,
      org: org,
      product: product,
      busy: busy
    } do
      test = self()

      stub(Outliers, :find, fn
        _product, "24h" ->
          send(test, {:searching, self()})

          receive do
            :fail -> raise "ClickHouse didn't answer"
          after
            5_000 -> raise "never told to fail"
          end

        product, period ->
          call_original(Outliers, :find, [product, period])
      end)

      session = visit(conn, outliers_path(org, product))
      assert_receive {:searching, search}, 2_000

      session
      |> select("Period", option: "Last 7 days")
      |> tap(fn _session -> send(search, :fail) end)
      |> assert_has("#outlier-list [role=columnheader]", text: "Last 7 days", timeout: 2_000)
      |> assert_has("#outlier-#{busy.id}")
      |> refute_has("#outliers-failed")
      |> refute_has("#flash-error")
    end

    @tag :capture_log
    test "strips that can't be read over a new period say so, rather than show the last period's", %{
      conn: conn,
      org: org,
      product: product,
      busy: busy
    } do
      stub(Outliers, :spread, fn
        _product, _group, "7d", _keys -> raise "ClickHouse didn't answer"
        product, group, period, keys -> call_original(Outliers, :spread, [product, group, period, keys])
      end)

      conn
      |> visit(outliers_path(org, product))
      |> assert_has("#peer-strips", timeout: 2_000)
      |> select("Period", option: "Last 7 days")
      |> assert_has("#peers-reads-failed", text: "Open the page again to try once more.", timeout: 2_000)
      |> refute_has("#peer-strips")
      |> assert_has("#outlier-list [role=columnheader]", text: "Last 7 days")
      |> assert_has("#outlier-#{busy.id}")
    end

    test "the strips stay hidden once hidden", %{conn: conn, user: user, org: org, product: product} do
      conn
      |> visit(outliers_path(org, product))
      |> assert_has("#peer-strips", timeout: 2_000)
      |> click_button("#peer-strips-toggle", "Hide")
      |> refute_has("#peer-strips")
      |> assert_has("#peer-strips-toggle", text: "Show")

      assert Accounts.get_user!(user.id).display_preferences.peer_strips == :hidden

      conn
      |> visit(outliers_path(org, product))
      |> assert_has("#peer-group-picker", timeout: 2_000)
      |> refute_has("#peer-strips")
      |> click_button("#peer-strips-toggle", "Show")
      |> assert_has("#peer-strips", timeout: 2_000)
    end

    test "reads a group's strips and lines only once the Outliers tab opens", %{
      conn: conn,
      org: org,
      product: product
    } do
      product = product |> Product.anomalies_changeset(:on) |> Repo.update!()

      conn
      |> visit(page_path(org, product))
      |> assert_has("#anomaly-tab-open[aria-current]")
      |> assert_has("#signal-tab-outliers", text: "1", timeout: 2_000)
      |> unwrap(fn view ->
        assigns = :sys.get_state(view.pid).socket.assigns
        assert assigns.group_reading == nil
        refute assigns.group_reads.ok?
        render(view)
      end)
      |> click_link("#signal-tab-outliers", "Outliers")
      |> assert_has("#peer-strip-cpu_usage_percent", text: "CPU · 11%", timeout: 2_000)
    end

    test "a device with an anomaly open too says so on both tabs", %{
      conn: conn,
      org: org,
      product: product,
      busy: busy
    } do
      product = product |> Product.anomalies_changeset(:on) |> Repo.update!()
      anomaly = anomaly(product, busy)

      conn
      |> visit(page_path(org, product))
      |> assert_has("#health-signals-summary", text: "2 open on 1 device", timeout: 2_000)
      |> assert_has("#anomaly-#{anomaly.id}", text: "Also an outlier")
      |> click_link("#signal-tab-outliers", "Outliers")
      |> assert_has("#outlier-#{busy.id}", text: "Also an anomaly", timeout: 2_000)
    end

    test "isn't shown to a member who sees only some devices", %{org: org, product: product} do
      product = product |> Product.anomalies_changeset(:on) |> Repo.update!()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      limited = Fixtures.user_fixture()
      {:ok, _} = Accounts.add_org_user(org, limited, %{org_role_id: role.id})

      limited
      |> signed_in_conn()
      |> visit(outliers_path(org, product))
      |> assert_has("#signal-tab-anomalies[aria-current=page]")
      |> refute_has("#signal-tab-outliers")
      |> refute_has("#peers-banner")

      product |> Product.anomalies_changeset(:off) |> Repo.update!()

      # Flapping connections would still show the page.
      stub(NervesHub.HealthDetections, :available?, fn -> false end)
      assert_raise NervesHubWeb.NotFoundError, fn -> limited |> signed_in_conn() |> visit(page_path(org, product)) end
    end
  end

  describe "the Insights page's Device health signals card" do
    test "lists the devices with both signals first", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware,
      busy: busy,
      calm: calm
    } do
      product = product |> Product.anomalies_changeset(:on) |> Repo.update!()
      anomaly(product, calm, %{started_at: DateTime.add(DateTime.utc_now(), -5, :hour)})
      anomaly(product, busy)

      conn
      |> visit(insights_path(org, product))
      |> refute_has("#outliers")
      |> assert_has("#health-signals",
        text: "Devices with both signals, then the anomaly open longest, then the outliers."
      )
      |> assert_has("#health-signals-all[href='#{page_path(org, product)}']", text: "All 2 devices", timeout: 2_000)
      |> assert_has("#health-signals > div:nth-child(2)#health-signal-#{busy.id}")
      |> assert_has("#health-signal-#{busy.id}", text: "Anomaly · Memory · suspected")
      |> assert_has("#health-signal-#{busy.id}", text: "Outlier · CPU")
      |> assert_has("#health-signal-#{busy.id}",
        text:
          "Memory 1,288 MB now, usually 1,150–1,210 MB, and CPU 80% where others on #{firmware.version} · 2 GB read 11%"
      )
      |> assert_has("#health-signal-#{calm.id}", text: "Anomaly · Memory · suspected")
      |> refute_has("#health-signal-#{calm.id}", text: "Outlier")
    end

    test "holds the outliers alone where anomalies are off", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware,
      busy: busy
    } do
      conn
      |> visit(insights_path(org, product))
      |> assert_has("#health-signal-#{busy.id}", text: "Outlier · CPU", timeout: 2_000)
      |> assert_has("#health-signal-#{busy.id}", text: "CPU 80% where others on #{firmware.version} · 2 GB read 11%")
      |> assert_has("#health-signal-#{busy.id}", text: "8 of 8 h")
      |> refute_has("#health-signal-#{busy.id}", text: "Anomaly")
    end

    @tag :capture_log
    test "says the devices couldn't be compared when outliers can't be found", %{conn: conn, org: org, product: product} do
      stub(Outliers, :find, fn _product, _period -> raise "ClickHouse didn't answer" end)

      conn
      |> visit(insights_path(org, product))
      |> assert_has("#health-signals-none",
        text: "The devices couldn't be compared with their peers just now. Open the page again to try once more.",
        timeout: 2_000
      )
      |> refute_has("#health-signals-all")
    end

    @tag :capture_log
    test "with anomalies on and none open, says that too when outliers can't be found", %{
      conn: conn,
      org: org,
      product: product
    } do
      product = product |> Product.anomalies_changeset(:on) |> Repo.update!()
      stub(Outliers, :find, fn _product, _period -> raise "ClickHouse didn't answer" end)

      conn
      |> visit(insights_path(org, product))
      |> assert_has("#health-signals-none",
        text: "No device has an anomaly open, and the devices couldn't be compared with their peers just now.",
        timeout: 2_000
      )
    end

    test "isn't there while anomalies and outliers are both off", %{conn: conn, org: org, product: product} do
      {:ok, product} = Products.update_product(product, %{outliers_enabled: false})

      conn
      |> visit(insights_path(org, product))
      |> unwrap(&render_async/1)
      |> assert_has("#insights-lists")
      |> refute_has("#health-signals")
    end
  end

  describe "without analytics" do
    setup do
      Application.put_env(:nerves_hub, :analytics_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :analytics_enabled, true) end)
    end

    test "there's no Outliers tab, no page and no card", %{conn: conn, org: org, product: product} do
      assert_raise NervesHubWeb.NotFoundError, fn -> visit(conn, page_path(org, product)) end

      conn
      |> visit(insights_path(org, product))
      |> assert_has("#insights-lists")
      |> refute_has("#health-signals")
      |> refute_has("#nav-health-signals")
    end
  end

  # Each waits for every task the page started, so a search for outliers
  # that had been started would have drawn the tab by then.
  describe "with outliers off for the product" do
    setup %{product: product} do
      {:ok, product} = Products.update_product(product, %{outliers_enabled: false})
      %{product: product |> Product.anomalies_changeset(:on) |> Repo.update!()}
    end

    test "there's no Outliers tab, even for a group a Health tab links to", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware
    } do
      conn
      |> visit(outliers_path(org, product) <> "&firmware=#{firmware.uuid}&ram=2048")
      |> unwrap(&render_async/1)
      |> assert_has("#signal-tab-anomalies[aria-current=page]")
      |> refute_has("#signal-tab-outliers")
      |> refute_has("#peers-banner")
    end

    test "a period or search sent anyway finds nothing", %{conn: conn, org: org, product: product} do
      conn
      |> visit(page_path(org, product))
      |> unwrap(fn view ->
        render_click(view, "outlier-filter", %{"period" => "7d", "search" => "x"})
        render_async(view)
      end)
      |> refute_has("#signal-tab-outliers")
      |> refute_has("#outlier-list")
    end
  end

  describe "with outliers off for the platform" do
    setup do
      Application.put_env(:nerves_hub, :outliers_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :outliers_enabled, true) end)
    end

    test "there's no page while anomalies and flapping connections are off", %{conn: conn, org: org, product: product} do
      stub(NervesHub.HealthDetections, :available?, fn -> false end)
      assert_raise NervesHubWeb.NotFoundError, fn -> visit(conn, page_path(org, product)) end
    end
  end

  defp anomaly(product, device, overrides \\ %{}) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    {:ok, anomaly} =
      Anomalies.suspect(
        product.id,
        Map.merge(
          %{
            device_id: device.id,
            key: "mem_used_mb",
            detector: "basic",
            detector_version: "1",
            started_at: DateTime.add(now, -2, :hour),
            detected_at: now,
            usual_low: 1150.0,
            typical: 1180.0,
            usual_high: 1210.0,
            latest: 1288.0,
            latest_at: now,
            peak: 1302.0,
            last_outside_at: now,
            firmware_uuid: nil
          },
          overrides
        )
      )

    anomaly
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
