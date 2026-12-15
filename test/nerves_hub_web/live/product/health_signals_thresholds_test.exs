defmodule NervesHubWeb.Live.Product.HealthSignalsThresholdsTest do
  # Not async: the fleet's readings and the previews read the AnalyticsRepo
  # (ClickHouse).
  use NervesHubWeb.ConnCase.Browser, async: false
  use Mimic

  import Ecto.Query, only: [where: 2]

  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.OrgUser
  alias NervesHub.Analytics.Buffer
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Devices.Metrics
  alias NervesHub.Fixtures
  alias NervesHub.Products.HealthProfileMetric
  alias NervesHub.Products.HealthProfiles
  alias NervesHub.Repo

  setup %{user: user, org: org, tmp_dir: tmp_dir} do
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

    # The order the page writes its query in, so a patch can be matched.
    path = "/org/#{org.name}/#{product.name}/health?section=thresholds&tab=settings"

    {:ok, %{product: product, firmware: firmware, path: path}}
  end

  test "shows the default profile with its metrics", %{conn: conn, path: path} do
    conn
    |> visit(path)
    |> assert_has("#settings-section-thresholds", text: "Thresholds")
    |> assert_has("#profile-name", text: "Default")
    |> assert_has("#metric-cpu_usage_percent", text: "cpu_usage_percent")
    |> assert_has("#metric-mem_used_percent", text: "mem_used_percent")
    |> assert_has("#metric-disk_used_percentage", text: "disk_used_percentage")
    |> assert_has("#profile-impact", text: "Right now")
    |> refute_has("#unsaved-changes")
  end

  test "shows the fleet's median and p95 beside metrics it has reported", %{
    conn: conn,
    path: path,
    product: product,
    firmware: firmware
  } do
    device = Fixtures.device_fixture(Repo.get!(Org, product.org_id), product, firmware)

    for value <- [10.0, 20.0, 30.0] do
      {:ok, _} = Metrics.record(device_info(device), %{"cpu_usage_percent" => value})
    end

    :ok = Buffer.flush(DeviceMetric)

    conn
    |> visit(path)
    |> assert_has("#metric-cpu_usage_percent", text: "fleet median 20")
    |> assert_has("#metric-mem_used_percent", text: "No readings yet")
  end

  test "lists the profiles under Thresholds, with the devices each covers", %{
    conn: conn,
    path: path,
    product: product,
    firmware: firmware
  } do
    org = Repo.get!(Org, product.org_id)
    for _ <- 1..2, do: Fixtures.device_fixture(org, product, firmware)
    {:ok, platform_profile} = HealthProfiles.create_platform_profile(product, firmware.platform)
    default = HealthProfiles.resolve(product.id, nil)

    conn
    |> visit(path)
    |> assert_has("#settings-section-thresholds", text: "2 devices")
    |> assert_has("#health-profile-#{default.id}[aria-current=page]", text: "Default")
    |> assert_has("#health-profile-#{default.id}", text: "0")
    |> assert_has("#health-profile-#{platform_profile.id}", text: firmware.platform)
    |> assert_has("#health-profile-#{platform_profile.id}", text: "2")
  end

  test "the product settings' old Device health address opens it", %{
    conn: conn,
    org: org,
    product: product,
    firmware: firmware
  } do
    {:ok, profile} = HealthProfiles.create_platform_profile(product, firmware.platform)

    conn
    |> visit("/org/#{org.name}/#{product.name}/settings/health?profile=#{profile.id}")
    |> assert_path("/org/#{org.name}/#{product.name}/health",
      query_params: %{profile: "#{profile.id}", section: "thresholds", tab: "settings"}
    )
    |> assert_has("#profile-name", text: firmware.platform)
  end

  test "says how many of each metric's thresholds are open", %{
    conn: conn,
    path: path,
    product: product,
    firmware: firmware
  } do
    device = Fixtures.device_fixture(Repo.get!(Org, product.org_id), product, firmware)

    Fixtures.flapping_detection_fixture(device, %{
      kind: :threshold,
      key: "cpu_usage_percent",
      detector: "threshold",
      level: :warning,
      metadata: %{"warning" => 80.0, "alert" => 90.0}
    })

    conn
    |> visit(path)
    |> assert_has("#metric-cpu_usage_percent-open", text: "1 open")
    |> refute_has("#metric-mem_used_percent-open")
  end

  test "points at Health status for what the levels count as", %{conn: conn, path: path} do
    conn
    |> visit(path)
    |> assert_has("#counts-toward-health", text: "Warning at its warning level")
    |> assert_has("#counts-toward-health", text: "Unhealthy at its alert level")
    |> click_link("Change in Health status")
    |> assert_has("#settings-section-health_status[aria-current=page]")
  end

  describe "editing a profile" do
    test "keeps edits as a draft until saved", %{conn: conn, path: path, product: product} do
      {:ok, view, _html} = live(conn, path)
      cpu = index_of(view, "cpu_usage_percent")

      html =
        view
        |> form("#profile-metrics", %{
          "metrics" => %{
            "#{cpu}" => %{"warning_threshold" => "60", "warning_period_seconds" => "1800", "alert_threshold" => "75"}
          }
        })
        |> render_change()

      assert html =~ "1 unsaved change"
      assert html =~ "If you save"
      assert default_metric(product, "cpu_usage_percent").warning_threshold == 80.0

      view |> form("#profile-metrics") |> render_submit()

      assert render(view) =~ "The Default profile was saved."
      refute has_element?(view, "#unsaved-changes")

      metric = default_metric(product, "cpu_usage_percent")
      assert metric.warning_threshold == 60.0
      assert metric.warning_period_seconds == 1800
      assert metric.alert_threshold == 75.0
    end

    test "the same number written another way isn't a change", %{conn: conn, path: path} do
      {:ok, view, _html} = live(conn, path)
      cpu = index_of(view, "cpu_usage_percent")

      view
      |> form("#profile-metrics", %{"metrics" => %{"#{cpu}" => %{"warning_threshold" => "80.0"}}})
      |> render_change()

      refute has_element?(view, "#unsaved-changes")
    end

    test "discard puts the saved profile back", %{conn: conn, path: path, product: product} do
      {:ok, view, _html} = live(conn, path)
      cpu = index_of(view, "cpu_usage_percent")

      view
      |> form("#profile-metrics", %{"metrics" => %{"#{cpu}" => %{"warning_threshold" => "10"}}})
      |> render_change()

      render_click(editor(view), "remove-metric", %{"index" => "#{index_of(view, "mem_used_percent")}"})
      assert has_element?(view, "#unsaved-changes", "2 unsaved changes")

      render_click(editor(view), "discard")

      refute has_element?(view, "#unsaved-changes")
      assert has_element?(view, "#metric-mem_used_percent")
      assert has_element?(view, ~s(input[name="metrics[#{cpu}][warning_threshold]"][value="80"]))
      assert default_metric(product, "cpu_usage_percent").warning_threshold == 80.0
    end

    test "adds a reported metric, flipped to low-is-unhealthy", %{
      conn: conn,
      path: path,
      product: product,
      firmware: firmware
    } do
      device = Fixtures.device_fixture(Repo.get!(Org, product.org_id), product, firmware)
      {:ok, _} = Metrics.record(device_info(device), %{"fps" => 60.0})
      :ok = Buffer.flush(DeviceMetric)

      {:ok, view, _html} = live(conn, path)

      view |> form("#profile-metrics", %{"add_key" => "fps"}) |> render_change()
      assert has_element?(view, "#metric-fps", "new")

      fps = index_of(view, "fps")
      render_click(editor(view), "flip-operator", %{"index" => "#{fps}"})

      view
      |> form("#profile-metrics", %{
        "metrics" => %{"#{fps}" => %{"warning_threshold" => "25", "alert_threshold" => "15"}}
      })
      |> render_change()

      render_click(editor(view), "toggle-featured", %{"index" => "#{fps}"})
      view |> form("#profile-metrics") |> render_submit()

      metric = default_metric(product, "fps")
      assert metric.operator == :lte
      assert metric.warning_threshold == 25.0
      assert metric.alert_threshold == 15.0
      assert metric.featured
      refute has_element?(view, "#metric-fps", "new")
    end

    test "saving keeps other metrics' thresholds exactly", %{conn: conn, path: path, product: product} do
      mem = default_metric(product, "mem_used_percent")
      {:ok, _} = HealthProfiles.update_metric(mem, %{"warning_threshold" => 0.00005, "alert_threshold" => 0.00007})

      {:ok, view, _html} = live(conn, path)

      view
      |> form("#profile-metrics", %{
        "metrics" => %{"#{index_of(view, "cpu_usage_percent")}" => %{"warning_threshold" => "60"}}
      })
      |> render_change()

      view |> form("#profile-metrics") |> render_submit()

      mem = default_metric(product, "mem_used_percent")
      assert {mem.warning_threshold, mem.alert_threshold} == {0.00005, 0.00007}
    end

    test "the narrow profile select won't switch away from unsaved changes", %{
      conn: conn,
      path: path,
      product: product,
      firmware: firmware
    } do
      {:ok, platform_profile} = HealthProfiles.create_platform_profile(product, firmware.platform)
      {:ok, view, _html} = live(conn, path)

      render_click(editor(view), "remove-metric", %{"index" => "#{index_of(view, "cpu_usage_percent")}"})
      html = render_change(view, "select-profile", %{"profile" => "#{platform_profile.id}"})

      assert html =~ "Save or discard your changes before switching profiles."
      assert has_element?(view, "#profile-name", "Default")
      assert has_element?(view, "#unsaved-changes", "1 unsaved change")
      assert has_element?(view, "#select-health-profile-1")

      render_click(editor(view), "discard")
      render_change(view, "select-profile", %{"profile" => "#{platform_profile.id}"})
      assert_patch(view, profile_path(path, platform_profile.id))
    end

    test "the current profile's own link keeps unsaved changes", %{conn: conn, path: path, product: product} do
      default = HealthProfiles.resolve(product.id, nil)
      {:ok, view, _html} = live(conn, path)

      render_click(editor(view), "remove-metric", %{"index" => "#{index_of(view, "cpu_usage_percent")}"})
      view |> element("#health-profile-#{default.id}") |> render_click()

      assert_patch(view, profile_path(path, default.id))
      assert has_element?(view, "#unsaved-changes", "1 unsaved change")
      refute has_element?(view, "#metric-cpu_usage_percent")
    end

    test "the Thresholds link keeps the open profile and its unsaved changes", %{
      conn: conn,
      path: path,
      product: product,
      firmware: firmware
    } do
      {:ok, profile} = HealthProfiles.create_platform_profile(product, firmware.platform)
      {:ok, view, _html} = live(conn, profile_path(path, profile.id))

      render_click(editor(view), "remove-metric", %{"index" => "#{index_of(view, "cpu_usage_percent")}"})
      view |> element("#settings-section-thresholds") |> render_click()

      assert_patch(view, profile_path(path, profile.id))
      assert has_element?(view, "#profile-name", firmware.platform)
      assert has_element?(view, "#unsaved-changes", "1 unsaved change")
    end

    test "adds only a metric the picker offers", %{conn: conn, path: path} do
      {:ok, view, _html} = live(conn, path)

      render_change(editor(view), "edit", %{"add_key" => "not_reported_by_anything"})

      refute has_element?(view, "#metric-not_reported_by_anything")
      refute has_element?(view, "#unsaved-changes")
    end

    test "a profile deleted by someone else while it's edited isn't saved", %{
      conn: conn,
      path: path,
      product: product,
      firmware: firmware
    } do
      {:ok, profile} = HealthProfiles.create_platform_profile(product, firmware.platform)
      {:ok, view, _html} = live(conn, profile_path(path, profile.id))

      render_click(editor(view), "remove-metric", %{"index" => "#{index_of(view, "cpu_usage_percent")}"})
      {:ok, _} = HealthProfiles.delete_profile(profile)

      view |> form("#profile-metrics") |> render_submit()

      assert render(view) =~ "The #{firmware.platform} profile was deleted by someone else"
      assert_patch(view, path)
      assert has_element?(view, "#profile-name", "Default")
    end

    test "a profile deleted by someone else is left when the page refreshes", %{
      conn: conn,
      path: path,
      product: product,
      firmware: firmware
    } do
      {:ok, profile} = HealthProfiles.create_platform_profile(product, firmware.platform)
      {:ok, view, _html} = live(conn, profile_path(path, profile.id))

      render_click(editor(view), "remove-metric", %{"index" => "#{index_of(view, "cpu_usage_percent")}"})
      {:ok, _} = HealthProfiles.delete_profile(profile)
      send(view.pid, :refresh)

      assert_patch(view, path)
      assert render(view) =~ "The #{firmware.platform} profile was deleted by someone else."
      assert has_element?(view, "#profile-name", "Default")
      refute has_element?(view, "#unsaved-changes")
    end

    # Flapping connections replaced it. A row a node on an earlier release
    # added isn't shown or offered, and saving drops it.
    test "leaves out Disconnects", %{conn: conn, path: path, product: product} do
      profile = HealthProfiles.resolve(product.id, nil)

      Repo.insert!(%HealthProfileMetric{
        health_profile_id: profile.id,
        key: "disconnects",
        built_in: true,
        operator: :gte,
        warning_threshold: 3.0,
        warning_period_seconds: 86_400,
        alert_threshold: 10.0,
        alert_period_seconds: 86_400
      })

      {:ok, view, _html} = live(conn, path)

      refute has_element?(view, "#metric-disconnects")
      refute has_element?(view, "#profile-metrics option[value='disconnects']")

      view |> form("#profile-metrics") |> render_submit()

      refute default_metric(product, "disconnects")
    end

    test "removing a metric takes effect on save", %{conn: conn, path: path, product: product} do
      {:ok, view, _html} = live(conn, path)

      render_click(editor(view), "remove-metric", %{"index" => "#{index_of(view, "disk_used_percentage")}"})
      refute has_element?(view, "#metric-disk_used_percentage")
      assert default_metric(product, "disk_used_percentage")

      view |> form("#profile-metrics") |> render_submit()

      refute default_metric(product, "disk_used_percentage")
    end

    test "an alert threshold short of the warning saves nothing", %{conn: conn, path: path, product: product} do
      {:ok, view, _html} = live(conn, path)
      cpu = index_of(view, "cpu_usage_percent")
      mem = index_of(view, "mem_used_percent")

      view
      |> form("#profile-metrics", %{
        "metrics" => %{
          "#{cpu}" => %{"warning_threshold" => "80", "alert_threshold" => "70"},
          "#{mem}" => %{"warning_threshold" => "50"}
        }
      })
      |> render_change()

      view |> form("#profile-metrics") |> render_submit()

      assert render(view) =~ "The profile wasn&#39;t saved. Check cpu_usage_percent."

      assert has_element?(
               view,
               "#metric-cpu_usage_percent",
               "The alert level must be at or above the warning level."
             )

      assert has_element?(view, "#unsaved-changes", "2 unsaved changes")
      assert default_metric(product, "cpu_usage_percent").alert_threshold == 90.0
      assert default_metric(product, "mem_used_percent").warning_threshold == 70.0
    end
  end

  describe "platform profiles" do
    test "are created from the Default profile and deleted", %{
      conn: conn,
      path: path,
      product: product,
      firmware: firmware
    } do
      {:ok, view, _html} = live(conn, path)

      view |> form("#add-platform-profile", %{"platform" => firmware.platform}) |> render_change()

      profile = HealthProfiles.resolve(product.id, firmware.platform)
      assert profile.platform == firmware.platform
      assert_patch(view, profile_path(path, profile.id))
      assert has_element?(view, "#profile-name", firmware.platform)
      assert has_element?(view, "#metric-cpu_usage_percent")

      view |> element("#delete-profile") |> render_click()

      assert_patch(view, path)
      assert has_element?(view, "#profile-name", "Default")
      assert HealthProfiles.resolve(product.id, firmware.platform).platform == nil
    end

    test "say why one wasn't created", %{conn: conn, path: path, product: product, firmware: firmware} do
      {:ok, view, _html} = live(conn, path)
      {:ok, _profile} = HealthProfiles.create_platform_profile(product, firmware.platform)

      html = render_change(view, "create-platform-profile", %{"platform" => firmware.platform})

      assert html =~ "The profile wasn&#39;t created: Platform already has a health profile."
      assert has_element?(view, "#add-platform-profile-platform-1")
    end

    test "aren't added over unsaved changes", %{conn: conn, path: path, product: product, firmware: firmware} do
      {:ok, view, _html} = live(conn, path)

      render_click(editor(view), "remove-metric", %{"index" => "#{index_of(view, "cpu_usage_percent")}"})
      html = view |> form("#add-platform-profile", %{"platform" => firmware.platform}) |> render_change()

      assert html =~ "Save or discard your changes before adding a profile."
      assert HealthProfiles.resolve(product.id, firmware.platform).platform == nil
      assert has_element?(view, "#profile-name", "Default")
      assert has_element?(view, "#unsaved-changes", "1 unsaved change")
      assert has_element?(view, "#add-platform-profile-platform-1")
    end

    test "can't be added until firmware reports a platform", %{conn: conn, user: user, org: org} do
      product = Fixtures.product_fixture(user, org, %{name: "NoFirmware"})

      conn
      |> visit("/org/#{org.name}/#{product.name}/health?tab=settings&section=thresholds")
      |> refute_has("#add-platform-profile select")
      |> assert_has(~s(#add-platform-profile [title="No firmware uploaded to this product reports a platform yet."]),
        text: "Add a platform profile"
      )
    end

    test "can be added where the Settings list is narrow", %{
      conn: conn,
      path: path,
      product: product,
      firmware: firmware
    } do
      {:ok, view, _html} = live(conn, path)

      view |> form("#add-platform-profile-narrow", %{"platform" => firmware.platform}) |> render_change()

      assert HealthProfiles.resolve(product.id, firmware.platform).platform == firmware.platform
    end

    test "each list the devices they cover", %{conn: conn, path: path, product: product, firmware: firmware} do
      org = Repo.get!(Org, product.org_id)
      Fixtures.device_fixture(org, product, firmware)
      Fixtures.device_fixture(org, product, firmware)
      {:ok, platform_profile} = HealthProfiles.create_platform_profile(product, firmware.platform)

      conn
      |> visit(path)
      |> assert_has("#profile-name", text: "Default")
      |> assert_has("#health-profile-#{platform_profile.id}", text: "2")
      |> visit(profile_path(path, platform_profile.id))
      |> assert_has("#profile-name", text: firmware.platform)
      |> assert_has("p", text: "For the 2 devices whose firmware reports the #{firmware.platform} platform.")
      |> assert_has("#impact-unknown", text: "2 no data")
    end
  end

  describe "a member who can't change the profile" do
    setup %{user: user, org: org} do
      OrgUser
      |> where(user_id: ^user.id, org_id: ^org.id)
      |> Repo.update_all(set: [role: :view])

      :ok
    end

    test "sees it read-only", %{conn: conn, path: path} do
      conn
      |> visit(path)
      |> assert_has("#read-only-notice")
      |> assert_has("#metric-cpu_usage_percent")
      |> refute_has("#save-profile")
      |> refute_has("#add-platform-profile")
      |> refute_has("#add-platform-profile-narrow")
    end

    test "can't save", %{conn: conn, path: path, product: product} do
      {:ok, view, _html} = live(conn, path)
      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(render_submit(editor(view), "save", %{"metrics" => %{"0" => %{"warning_threshold" => "1"}}}))

      assert default_metric(product, "cpu_usage_percent").warning_threshold == 80.0
    end
  end

  describe "threshold suggestions" do
    # Quartiles land inside flat runs of the distribution (80 tens, 80
    # twenties, 40 thirties: q1 = 10, q3 = 20, IQR = 10), so the suggestion
    # is deterministic whatever interpolation ClickHouse uses. Tukey's
    # fences: gte 35 / 50, lte -5 / -20.
    defp seed_fps_history(product, firmware, days_ago) do
      device = Fixtures.device_fixture(Repo.get!(Org, product.org_id), product, firmware)
      at = DateTime.add(DateTime.utc_now(), -days_ago, :day)

      for value <- List.duplicate(10.0, 80) ++ List.duplicate(20.0, 80) ++ List.duplicate(30.0, 40) do
        {:ok, %{"fps" => _}} = Metrics.record(device_info(device), %{"fps" => value}, at)
      end

      :ok = Buffer.flush(DeviceMetric)
    end

    test "a week of history fills a new metric with the suggestion", %{
      conn: conn,
      path: path,
      product: product,
      firmware: firmware
    } do
      seed_fps_history(product, firmware, 8)
      {:ok, view, _html} = live(conn, path)

      view |> form("#profile-metrics", %{"add_key" => "fps"}) |> render_change()
      fps = index_of(view, "fps")

      assert has_element?(view, ~s(input[name="metrics[#{fps}][warning_threshold]"][value="35"]))
      assert has_element?(view, ~s(input[name="metrics[#{fps}][alert_threshold]"][value="50"]))
      refute has_element?(view, "#metric-fps button", "Use suggested")

      # Flipped, the suggestion is the low-side fences, offered to use.
      render_click(editor(view), "flip-operator", %{"index" => "#{fps}"})
      assert has_element?(view, "#metric-fps button", "Use suggested -5 / -20")

      view |> element("#metric-fps button", "Use suggested") |> render_click()

      assert has_element?(view, ~s(input[name="metrics[#{fps}][warning_threshold]"][value="-5"]))
      assert has_element?(view, ~s(input[name="metrics[#{fps}][alert_threshold]"][value="-20"]))
    end

    test "no suggestion before a full week has been seen", %{
      conn: conn,
      path: path,
      product: product,
      firmware: firmware
    } do
      seed_fps_history(product, firmware, 2)
      {:ok, view, _html} = live(conn, path)

      view |> form("#profile-metrics", %{"add_key" => "fps"}) |> render_change()
      fps = index_of(view, "fps")

      assert has_element?(view, "#metric-fps", "fleet median")
      assert has_element?(view, ~s(input[name="metrics[#{fps}][warning_threshold]"][value=""]))
      refute has_element?(view, "#metric-fps button", "Use suggested")
    end
  end

  describe "the impact of unsaved changes" do
    test "moves today's counts by what the edit would change", %{
      conn: conn,
      path: path,
      product: product,
      firmware: firmware
    } do
      org = Repo.get!(Org, product.org_id)
      [calm, busy] = for _ <- 1..2, do: Fixtures.device_fixture(org, product, firmware)
      {:ok, _} = Metrics.record(device_info(calm), %{"cpu_usage_percent" => 30.0})
      {:ok, _} = Metrics.record(device_info(busy), %{"cpu_usage_percent" => 60.0})
      :ok = Buffer.flush(DeviceMetric)

      # Today both are healthy.
      for device <- [calm, busy] do
        Repo.insert!(DeviceHealth.save(%{device_id: device.id, status: :healthy}))
      end

      {:ok, view, _html} = live(conn, path)
      render_async(view)
      assert has_element?(view, "#impact-healthy", "2 healthy")
      refute has_element?(view, "#impact-unknown")

      view
      |> form("#profile-metrics", %{
        "metrics" => %{"#{index_of(view, "cpu_usage_percent")}" => %{"warning_threshold" => "50"}}
      })
      |> render_change()

      render_async(view)

      # The edit would put the busy device at warning.
      assert has_element?(view, "#profile-impact", "If you save")
      assert has_element?(view, "#impact-healthy", "1 healthy")
      assert has_element?(view, "#impact-healthy", "−1")
      assert has_element?(view, "#impact-warning", "1 warning")
      assert has_element?(view, "#impact-warning", "+1")
    end

    # Stopping a preview while it holds a connection drops that connection,
    # which in tests is the sandbox's only one, and the save after it fails.
    test "edits while a preview runs wait for it, and only the last is previewed", %{
      conn: conn,
      path: path,
      product: product
    } do
      test = self()

      # The preview of the first edit holds a connection until the test has
      # made the others.
      stub(HealthProfiles, :preview_counts, fn product, user, profile, profiles, metrics ->
        %{warning_threshold: cpu} = Enum.find(metrics, &(&1.key == "cpu_usage_percent"))

        if cpu == 60.0 do
          Repo.checkout(fn ->
            send(test, {:previewing, 60.0, self()})

            receive do
              :edited_again -> :ok
            after
              1_000 -> :ok
            end
          end)
        else
          send(test, {:previewing, cpu, self()})
        end

        call_original(HealthProfiles, :preview_counts, [product, user, profile, profiles, metrics])
      end)

      {:ok, view, _html} = live(conn, path)
      render_async(view)
      cpu = index_of(view, "cpu_usage_percent")

      edit = fn threshold ->
        view
        |> form("#profile-metrics", %{"metrics" => %{"#{cpu}" => %{"warning_threshold" => threshold}}})
        |> render_change()
      end

      edit.("60")
      assert_receive {:previewing, 60.0, preview}, 1_000
      edit.("65")
      edit.("70")
      assert Process.alive?(preview)
      send(preview, :edited_again)

      assert_receive {:previewing, 70.0, _preview}, 1_000
      refute_received {:previewing, 65.0, _preview}

      view |> form("#profile-metrics") |> render_submit()
      render_async(view)

      assert default_metric(product, "cpu_usage_percent").warning_threshold == 70.0
    end
  end

  test "doesn't show the preview working while a threshold isn't a number", %{conn: conn, path: path} do
    {:ok, view, _html} = live(conn, path)
    render_async(view)

    # cpu_temp has no readings, so it's added with empty thresholds.
    view |> form("#profile-metrics", %{"add_key" => "cpu_temp"}) |> render_change()

    assert has_element?(view, "#profile-impact", "If you save")
    refute has_element?(view, ~s(#profile-impact [title="Working out what the changes would do"]))
  end

  defp editor(view), do: with_target(view, "#threshold-settings")

  defp profile_path(path, id), do: String.replace(path, "?", "?profile=#{id}&")

  # The position of a metric's row in the draft, which its inputs and buttons
  # are named by.
  defp index_of(view, key) do
    html = view |> element("#metric-#{key} input[name$='[warning_threshold]']") |> render()
    [_, index] = Regex.run(~r/metrics\[(\d+)\]/, html)
    String.to_integer(index)
  end

  defp default_metric(product, key) do
    product.id
    |> HealthProfiles.resolve(nil)
    |> Map.fetch!(:metrics)
    |> Enum.find(&(&1.key == key))
  end

  defp device_info(device) do
    %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id
    }
  end
end
