defmodule NervesHubWeb.Live.Devices.Show.HealthTabTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  import Phoenix.HTML

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Analytics.Buffer
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices
  alias NervesHub.Devices.Alarms
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Devices.Metrics
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Status
  alias NervesHub.Products
  alias NervesHub.Repo
  alias NervesHubWeb.Endpoint
  alias Phoenix.Socket.Broadcast

  @metrics %{
    "cpu_temp" => 41.381,
    "load_15min" => 0.06,
    "load_1min" => 0.55,
    "load_5min" => 0.15,
    "mem_size_mb" => 7892,
    "mem_used_mb" => 172,
    "mem_used_percent" => 2
  }

  # The charts drawn for `@metrics`: the 1 and 5 minute load averages give way
  # to the 15 minute one, and memory in megabytes to memory as a share.
  @charted_keys ["cpu_temp", "load_15min", "mem_used_percent"]

  setup %{device: device} = context do
    Endpoint.subscribe("device:#{device.id}")
    context
  end

  test "tab shows message when no health exist for device", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    conn
    |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
    |> assert_has("#health-now", text: "No health metrics have been received from the device")
    |> refute_has("#health-history")
  end

  test "graph sections are displayed when metrics data exists", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    assert {:ok, 7} = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

    conn
    |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
    |> assert_has("canvas", count: length(@charted_keys), timeout: 100)
    # Charts should be displayed for all time frames
    |> click_button("1 day")
    |> assert_has("canvas", count: length(@charted_keys), timeout: 100)
    |> click_button("7 days")
    |> assert_has("canvas", count: length(@charted_keys), timeout: 100)
    |> tap(fn session ->
      for metric <- @charted_keys, do: assert_has(session, "##{metric}-chart")
      for metric <- ["load_1min", "load_5min", "mem_used_mb"], do: refute_has(session, "##{metric}-chart")
    end)
  end

  describe "time frame selectors" do
    test "within 1 day", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      timestamp =
        DateTime.now!("Etc/UTC")
        |> DateTime.add(-4, :hour)
        |> DateTime.truncate(:millisecond)

      _ = save_metrics_with_timestamp(device, timestamp)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      # Default time frame is 1 hour, so no charts are expected.
      |> assert_has("span", text: "No metrics for cpu_temp found for the selected period.", timeout: 100)
      |> then(fn socket ->
        @charted_keys
        |> Enum.reject(&(&1 == "cpu_temp"))
        |> Enum.reduce(socket, fn key, socket ->
          assert_has(socket, "span", text: "No metrics for #{key} found for the selected period.")
        end)
      end)
      |> click_button("1 day")
      |> refute_has("span", text: "No metrics for cpu_temp found for the selected period.", timeout: 100)
      |> then(fn socket ->
        @charted_keys
        |> Enum.reject(&(&1 == "cpu_temp"))
        |> Enum.reduce(socket, fn key, socket ->
          refute_has(socket, "span", text: "No metrics for #{key} found for the selected period.")
        end)
      end)
      |> click_button("7 days")
      |> refute_has("span", text: "No metrics for cpu_temp found for the selected period.", timeout: 100)
      |> then(fn socket ->
        @charted_keys
        |> Enum.reject(&(&1 == "cpu_temp"))
        |> Enum.reduce(socket, fn key, socket ->
          refute_has(socket, "span", text: "No metrics for #{key} found for the selected period.")
        end)
      end)
      # Makes sure "3 hours" button is working
      |> click_button("3 hours")
      |> assert_has("span", text: "No metrics for cpu_temp found for the selected period.", timeout: 100)
      |> then(fn socket ->
        @charted_keys
        |> Enum.reject(&(&1 == "cpu_temp"))
        |> Enum.reduce(socket, fn key, socket ->
          assert_has(socket, "span", text: "No metrics for #{key} found for the selected period.")
        end)
      end)
    end

    test "within 7 days", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      timestamp =
        DateTime.now!("Etc/UTC")
        # Just outside span for 7 days
        |> DateTime.add(-7, :day)
        |> DateTime.truncate(:millisecond)

      _ = save_metrics_with_timestamp(device, timestamp)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("span", text: "No metrics for cpu_temp found for the selected period.", timeout: 100)
      |> then(fn socket ->
        @charted_keys
        |> Enum.reject(&(&1 == "cpu_temp"))
        |> Enum.reduce(socket, fn key, socket ->
          assert_has(socket, "span", text: "No metrics for #{key} found for the selected period.")
        end)
      end)
      |> click_button("1 day")
      |> assert_has("span", text: "No metrics for cpu_temp found for the selected period.", timeout: 100)
      |> then(fn socket ->
        @charted_keys
        |> Enum.reject(&(&1 == "cpu_temp"))
        |> Enum.reduce(socket, fn key, socket ->
          assert_has(socket, "span", text: "No metrics for #{key} found for the selected period.")
        end)
      end)
      |> click_button("7 days")
      |> assert_has("span", text: "No metrics for cpu_temp found for the selected period.", timeout: 100)
      |> then(fn socket ->
        @charted_keys
        |> Enum.reject(&(&1 == "cpu_temp"))
        |> Enum.reduce(socket, fn key, socket ->
          assert_has(socket, "span", text: "No metrics for #{key} found for the selected period.")
        end)
      end)

      timestamp =
        DateTime.now!("Etc/UTC")
        # Outside span for 1 day, but within 7 days
        |> DateTime.add(-1, :day)
        |> DateTime.truncate(:millisecond)

      _ = save_metrics_with_timestamp(device, timestamp)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("span", text: "No metrics for cpu_temp found for the selected period.", timeout: 100)
      |> then(fn socket ->
        @charted_keys
        |> Enum.reject(&(&1 == "cpu_temp"))
        |> Enum.reduce(socket, fn key, socket ->
          assert_has(socket, "span", text: "No metrics for #{key} found for the selected period.")
        end)
      end)
      |> click_button("1 day")
      |> assert_has("span", text: "No metrics for cpu_temp found for the selected period.", timeout: 100)
      |> then(fn socket ->
        @charted_keys
        |> Enum.reject(&(&1 == "cpu_temp"))
        |> Enum.reduce(socket, fn key, socket ->
          assert_has(socket, "span", text: "No metrics for #{key} found for the selected period.")
        end)
      end)
      |> click_button("7 days")
      |> refute_has("span", text: "No metrics for cpu_temp found for the selected period.", timeout: 100)
      |> then(fn socket ->
        @charted_keys
        |> Enum.reject(&(&1 == "cpu_temp"))
        |> Enum.reduce(socket, fn key, socket ->
          refute_has(socket, "span", text: "No metrics for #{key} found for the selected period.")
        end)
      end)
    end
  end

  test "charts are updating when metrics are reported", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    conn
    |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
    |> assert_has("#health-now", text: "No health metrics have been received from the device")
    |> unwrap(fn view ->
      assert {:ok, 7} = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

      send(view.pid, %Broadcast{
        topic: "internal:device:#{device.id}",
        event: "health_check_report",
        payload: %{}
      })

      render(view)
    end)
    |> then(fn socket ->
      Enum.reduce(@charted_keys, socket, fn key, socket ->
        socket
        |> assert_has("##{key}-chart", timeout: 100)
        |> refute_has("span", text: "No metrics for #{key} found for the selected period.")
      end)
    end)
  end

  test "a report with a metric the page loaded without adds its chart", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    assert {:ok, 7} = save_metrics_with_timestamp(device, DateTime.add(DateTime.now!("Etc/UTC"), -60))
    reported_at = DateTime.now!("Etc/UTC")

    reading =
      ~s([{"x":#{DateTime.to_unix(reported_at, :millisecond)},"y":1200}])
      |> html_escape()
      |> safe_to_string()

    conn
    |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
    |> assert_has("canvas", count: length(@charted_keys), timeout: 100)
    |> unwrap(fn view ->
      assert {:ok, 8} = record_metrics(device, Map.put(@metrics, "fan_rpm", 1200), reported_at)
      send_health_report(view, device)

      html = render(view)
      assert html =~ ~s(data-metrics="#{reading}")
      html
    end)
    |> assert_has("#fan_rpm-chart")
    |> assert_has("canvas", count: length(@charted_keys) + 1)
    |> refute_has("span", text: "No metrics for fan_rpm found for the selected period.")
  end

  test "a metric that comes back is charted from the report that brings it back", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    now = DateTime.now!("Etc/UTC")
    assert {:ok, 8} = record_metrics(device, Map.put(@metrics, "fan_rpm", 1000), DateTime.add(now, -120))

    # Just the returning reading: not the history the page loaded with, which
    # stops where the chart was first drawn.
    reading =
      ~s([{"x":#{DateTime.to_unix(now, :millisecond)},"y":1200}])
      |> html_escape()
      |> safe_to_string()

    conn
    |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
    |> assert_has("#fan_rpm-chart", timeout: 100)
    |> unwrap(fn view ->
      assert {:ok, 7} = record_metrics(device, @metrics, DateTime.add(now, -60))
      send_health_report(view, device)
      refute render(view) =~ "fan_rpm-chart"

      assert {:ok, 8} = record_metrics(device, Map.put(@metrics, "fan_rpm", 1200), now)
      send_health_report(view, device)

      html = render(view)
      assert html =~ ~s(data-metrics="#{reading}")
      html
    end)
    |> assert_has("#fan_rpm-chart")
  end

  test "memory used is shown without a percentage", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    assert {:ok, 1} = record_metrics(device, %{"mem_used_mb" => 100}, DateTime.now!("Etc/UTC"))

    conn
    |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
    |> assert_has("#health-tile-memory", text: "100")
    |> assert_has("#health-tile-memory", text: "MB")
    |> refute_has("#health-tile-memory", text: "%")
    |> assert_has("#mem_used_mb-chart", timeout: 100)
  end

  test "metrics data is correctly structured for js graphs", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    now = DateTime.now!("Etc/UTC")
    value = 0.55

    assert {:ok, 1} = record_metrics(device, %{"load_1min" => value}, now)

    {:ok, lv, _html} =
      live(conn, "/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")

    organized_metrics =
      ~s([{"x":#{DateTime.to_unix(now, :millisecond)},"y":#{value}}])
      |> html_escape()
      |> safe_to_string()

    assert render_async(lv, 1000) =~ ~s(data-metrics="#{organized_metrics}")
  end

  describe "custom graph labels" do
    test "default labels are shown above charts with an edit affordance", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      _ = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("#health-chart-load_15min h3", text: "Load average")
      |> assert_has("#health-chart-load_15min", text: "15 min")
      |> assert_has("button[phx-click=edit-health-label][phx-value-key=load_15min]")
    end

    test "a label can be edited and saved", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      _ = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

      {:ok, view, _html} =
        live(conn, "/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")

      # entering edit mode shows the input
      html = render_click(view, "edit-health-label", %{"key" => "load_15min"})
      assert html =~ ~s(name="label")

      # saving persists the custom label and renders it
      html = render_submit(view, "save-health-label", %{"key" => "load_15min", "label" => "15 Minute Load"})

      assert html =~ "15 Minute Load"
      assert Products.custom_health_metrics_labels(product) == %{"load_15min" => "15 Minute Load"}
    end

    test "saving a blank label reverts to the default", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _} = Products.set_custom_health_metrics_label(product, "load_15min", "15 Minute Load")

      _ = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

      {:ok, view, html} =
        live(conn, "/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")

      assert html =~ "15 Minute Load"

      html = render_submit(view, "save-health-label", %{"key" => "load_15min", "label" => ""})

      refute html =~ "15 Minute Load"
      assert html =~ "Load average"
      assert Products.custom_health_metrics_labels(product) == %{}
    end

    test "users without the manage role cannot edit labels", %{
      conn: conn,
      org: org,
      user: user,
      product: product,
      device: device
    } do
      scope = Scope.for_user(user) |> Scope.put_org(org)
      org_user = Accounts.get_org_user!(scope, user)
      Accounts.change_org_user_role(org_user, :view)

      _ = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("#health-chart-load_15min h3", text: "Load average")
      |> refute_has("button[phx-click=edit-health-label]")
    end
  end

  describe "the Now card" do
    test "marks each reading against the thresholds of the device's profile", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _} =
        record_metrics(
          device,
          %{
            "cpu_usage_percent" => 3,
            "mem_used_percent" => 88,
            "mem_used_mb" => 1612,
            "mem_size_mb" => 1832,
            "disk_used_percentage" => 78,
            "disk_total_kb" => 31_457_280,
            "disk_available_kb" => 6_815_744,
            "cpu_temp" => 46,
            "load_1min" => 0.39,
            "load_5min" => 0.26,
            "load_15min" => 0.19
          },
          DateTime.now!("Etc/UTC")
        )

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("#health-now a", text: "Default profile")
      |> assert_has("#health-tile-cpu", text: "Warning 80% · Alert 90%")
      |> assert_has("#health-tile-memory", text: "1,612 of 1,832 MB")
      |> assert_has("#health-tile-memory", text: "Warning 70% · Alert 80%")
      |> assert_has("#health-tile-disk", text: "23.5 of 30 GB")
      |> assert_has("#health-tile-cpu-temperature", text: "No thresholds set")
      |> assert_has("#health-tile-load", text: "0.39")
      |> assert_has("#health-tile-load", text: "15 min: Warning 8 · Alert 10")
      # The charts judge the latest reading against the same thresholds.
      |> assert_has("#health-chart-mem_used_percent", text: "Above alert")
      |> assert_has("#health-chart-cpu_temp", text: "No thresholds set")
      |> assert_has("#health-chart-load_15min", text: "Thresholds 8 and 10 are above this scale")
    end

    test "says why a metric engaged its level", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _} = record_metrics(device, %{"mem_used_percent" => 88}, DateTime.now!("Etc/UTC"))

      {:ok, _} =
        Fixtures.device_health_fixture(%{
          "device_id" => device.id,
          "data" => %{"metrics" => %{"mem_used_percent" => 88}},
          "status" => :warning,
          "status_reasons" => %{
            "warning" => %{
              "mem_used_percent" => %{
                "aggregation" => "share",
                "operator" => "gte",
                "threshold" => 70,
                "value" => 62,
                "period_seconds" => 3600
              }
            }
          }
        })

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("#health-tile-memory .text-warning-content", text: "≥ 70% for 62% of the last hour")
    end

    test "says why it's Warning, and dismisses a threshold from there", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      device: device
    } do
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id, "198.51.100.2")
      :ok = Connections.device_connected(connection.id)
      {:ok, _} = record_metrics(device, %{"mem_used_percent" => 75}, DateTime.now!("Etc/UTC"))
      detection = threshold(device, "mem_used_percent")
      flapping = Fixtures.flapping_detection_fixture(device, %{stage: :suspected, confirmed_at: nil})
      Status.refresh([device.id])

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("#health-status", text: "Warning · Memory over 70%")
      |> assert_has("#health-status-since", text: "since")
      |> assert_has("#health-why", text: "Why it's Warning")
      |> assert_has("#health-why-cause-#{detection.id}", text: "Memory over its Warning threshold, 70%")
      |> assert_has("#health-why-cause-#{detection.id}", text: "Counts as Warning.")
      |> assert_has("#health-why-detection-#{flapping.id}", text: "Flapping connections")
      |> assert_has("#health-why-detection-#{flapping.id}", text: "Not confirmed yet.")
      |> click_button("#health-why-cause-#{detection.id} button", "Dismiss")
      |> assert_has("#health-detection-dismiss", text: "Dismiss Memory over 70%?")
      |> assert_has("#health-detection-dismiss",
        text: "It stops counting toward this device's health until memory is back under 70%."
      )
      |> assert_has("#health-detection-dismiss-effect", text: "Warning")
      |> assert_has("#health-detection-dismiss-effect", text: "Nothing else on this device counts")
      |> assert_has("#health-detection-dismiss-form", text: "a sign 70% may be too low")
      |> within("#health-detection-dismiss-form", &choose(&1, "Not a problem", exact: false))
      |> click_button("#health-detection-dismiss button[type=submit]", "Dismiss")
      |> assert_has("div", text: "Memory over 70% dismissed.")
      |> assert_has("#health-status", text: "Unknown")
      |> assert_has("#health-why", text: "Open, not counting toward its status")
      |> refute_has("#health-why-cause-#{detection.id}")

      assert %Detection{end_reason: :dismissed, feedback: :not_a_problem, feedback_by_id: user_id} =
               Repo.reload!(detection)

      assert user_id == user.id
    end

    test "lists a threshold once when the device's row has no causes yet", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      detection = threshold(device, "mem_used_percent")

      {:ok, _} =
        Fixtures.device_health_fixture(%{
          "device_id" => device.id,
          "status" => :warning,
          "status_reasons" => %{"warning" => %{"mem_used_percent" => %{"operator" => "gt", "threshold" => 70}}}
        })

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("#health-why-cause-#{detection.id}", text: "Counts as Warning.")
      |> assert_has("#health-why-cause-#{detection.id} button", text: "Dismiss")
      |> refute_has("#health-why-detection-#{detection.id}")
    end

    test "a viewer reads why but can't dismiss", %{org: org, product: product, device: device} do
      detection = threshold(device, "mem_used_percent")
      Status.refresh([device.id])
      viewer = Fixtures.user_fixture()
      {:ok, _} = Accounts.add_org_user(org, viewer, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
        |> assert_has("#health-why-cause-#{detection.id}", text: "Counts as Warning.")
        |> refute_has("#health-why button", text: "Dismiss")
        # The refused click crashes the page, and with it any load still
        # querying, which would take the test's connection down too.
        |> unwrap(&render_async(&1, 2000))

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(
                 unwrap(session, &render_click(&1, "health-detection-dismiss-open", %{"id" => "#{detection.id}"}))
               )

      assert %Detection{ended_at: nil} = Repo.reload!(detection)
    end

    test "lists an alarm with the device's other detections, and dismisses it", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      device: device
    } do
      session =
        conn
        |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
        |> refute_has("#health-alarms")

      :ok = Alarms.raise_alarm(to_device_info(device), "DiskAlmostFull", "/data")
      detection = Repo.get_by!(Detection, device_id: device.id, kind: :alarm)

      session
      |> assert_has("#health-why-detection-#{detection.id} .font-mono", text: "DiskAlmostFull", timeout: 1000)
      |> assert_has("#health-why-detection-#{detection.id}", text: "raised, /data")
      |> assert_has("#health-why-detection-#{detection.id}", text: "Not confirmed yet.")
      |> click_button("#health-why-detection-#{detection.id} button", "Dismiss")
      |> assert_has("#health-detection-dismiss", text: "Dismiss DiskAlmostFull?")
      |> assert_has("#health-detection-dismiss", text: "Dismissing doesn't clear the alarm on the device")
      |> assert_has("#health-detection-dismiss-form", text: "It's raised on purpose for now.")
      |> within("#health-detection-dismiss-form", &choose(&1, "Expected change", exact: false))
      |> click_button("#health-detection-dismiss button[type=submit]", "Dismiss")
      |> refute_has("#health-why-detection-#{detection.id}")

      assert %Detection{end_reason: :dismissed, feedback: :expected, feedback_by_id: user_id} = Repo.reload!(detection)
      assert user_id == user.id
      assert [{"DiskAlmostFull", "/data", _raised_at}] = Alarms.current_alarms_for_device(device)
    end

    test "names an alarm its rule counts as the device's status", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _product} =
        HealthDetections.save_alarms(
          product,
          %{confirm_minutes: 0, rules: [%{pattern: "Probe.*", counts_as: :warning}]},
          user
        )

      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id, "198.51.100.2")
      :ok = Connections.device_connected(connection.id)
      {:ok, _} = record_metrics(device, %{"mem_used_percent" => 20}, DateTime.now!("Etc/UTC"))
      :ok = Alarms.raise_alarm(to_device_info(device), "Probe.DiskAlmostFull", "/data")
      detection = Repo.get_by!(Detection, device_id: device.id, kind: :alarm)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("#health-status", text: "Warning · DiskAlmostFull alarm")
      |> assert_has("#health-why-cause-#{detection.id} .font-mono", text: "Probe.DiskAlmostFull")
      |> assert_has("#health-why-cause-#{detection.id}", text: "Counts as Warning.")
    end
  end

  test "rendering a device-reported metric key mints no atoms", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    # Metric keys are whatever the device put in its health report, and atoms
    # are never reclaimed -- so deriving assign keys from them used to make the
    # node permanently heavier for every novel key a fleet reported.
    key = "totally_novel_metric_#{System.unique_integer([:positive])}"

    {:ok, 1} = record_metrics(device, %{key => 12.5}, DateTime.now!("Etc/UTC"))

    conn
    |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
    |> assert_has("##{key}-chart", timeout: 100)

    # Asserted on the specific atoms rather than on `:erlang.system_info(:atom_count)`,
    # which is global and moves under any other test running alongside this one.
    # These two are what the tab used to derive from the metric name.
    for never_an_atom <- [key <> "_chart_data", key <> "_has_chart_data"] do
      assert_raise ArgumentError, fn -> String.to_existing_atom(never_an_atom) end
    end
  end

  describe "chart style" do
    test "draws lines until the user picks scatter, and remembers it", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      user: user
    } do
      assert {:ok, 7} = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("canvas[data-chart-style=line]", count: length(@charted_keys), timeout: 100)
      |> assert_has("[aria-label='Chart style'] button[aria-label=Line][aria-pressed=true]")
      |> click_button("Scatter")
      |> assert_has("[aria-label='Chart style'] button[aria-label=Scatter][aria-pressed=true]")

      assert Accounts.get_user!(user.id).display_preferences.health_chart_style == :scatter

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("canvas[data-chart-style=scatter]", count: length(@charted_keys), timeout: 100)
    end
  end

  test "a time frame the card doesn't offer falls back to the default", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    assert {:ok, 7} = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

    conn
    |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
    |> click_button("1 day")
    |> assert_has("button[aria-pressed=true]", text: "1 day")
    |> unwrap(fn view -> render_click(view, "set-time-frame", %{"unit" => "day", "amount" => "100000"}) end)
    |> assert_has("button[aria-pressed=true]", text: "3 hours")
  end

  describe "zoom" do
    test "names the zoomed span and offers to reset it", %{conn: conn, org: org, product: product, device: device} do
      assert {:ok, 7} = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

      from = DateTime.add(DateTime.utc_now(), -90, :minute)
      until = DateTime.add(DateTime.utc_now(), -30, :minute)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("#health-history", text: "Drag across a chart to zoom")
      |> refute_has("button", text: "Reset zoom")
      |> unwrap(fn view ->
        render_hook(view, "charts-zoomed", %{
          "from" => DateTime.to_unix(from, :millisecond),
          "until" => DateTime.to_unix(until, :millisecond)
        })
      end)
      |> refute_has("#health-history", text: "Drag across a chart to zoom")
      |> click_button("Reset zoom")
      |> refute_has("button", text: "Reset zoom")
      |> assert_has("#health-history", text: "Drag across a chart to zoom")
    end

    test "zooming again reaches back to where the charts were left", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      assert {:ok, 7} = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

      # Before the time frame, so the first zoom starts where the frame did.
      early = DateTime.to_unix(DateTime.add(DateTime.utc_now(), -4, :hour), :millisecond)
      until = DateTime.to_unix(DateTime.add(DateTime.utc_now(), -2, :hour), :millisecond)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> unwrap(fn view ->
        render_hook(view, "charts-zoomed", %{"from" => early, "until" => until})
        {first_from, _until} = :sys.get_state(view.pid).socket.assigns.zoom

        # The frame moves on while the charts stay where the zoom put them.
        Process.sleep(5)
        send(view.pid, :tick)
        render_hook(view, "charts-zoomed", %{"from" => early, "until" => until})
        assigns = :sys.get_state(view.pid).socket.assigns

        assert DateTime.after?(assigns.charts_from_timestamp, first_from)
        assert {^first_from, _until} = assigns.zoom

        render(view)
      end)
    end
  end

  describe "connection lane" do
    test "shows when the device was offline, why, and where it came back", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      assert {:ok, 7} = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

      now = DateTime.utc_now()
      ago = fn minutes -> DateTime.add(now, -minutes, :minute) end

      Fixtures.connection_history_fixture(device, ago.(240), ago.(60), reason: "Stale connection")
      Fixtures.connection_history_fixture(device, ago.(46), ago.(20), network_interface: :wifi, ip_address: "10.0.4.17")

      Fixtures.connection_history_fixture(device, DateTime.add(ago.(20), 10, :second), nil)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("#health-timeline-connection", text: "Online 92%", timeout: 2000)
      |> assert_has("#health-timeline-connection", text: "1 disconnect")
      |> assert_has("#health-timeline-connection", text: "1 reconnect")
      |> assert_has("#health-timeline-connection [role=tooltip]", text: "Offline for 14 min")
      |> assert_has("#health-timeline-connection [role=tooltip]", text: "Stopped sending heartbeats")
      |> assert_has("#health-timeline-connection [role=tooltip]", text: "Came back on Wi-Fi · 10.0.4.17")
      |> assert_has("#health-timeline-connection [data-lane-detail]",
        text: "Stopped sending heartbeats · came back on Wi-Fi"
      )
    end

    test "gives no reason for offline time with no connection known before it", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      assert {:ok, 7} = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

      Fixtures.connection_history_fixture(device, DateTime.add(DateTime.utc_now(), -30, :minute), nil)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("#health-timeline-connection [role=tooltip]", text: "Came back", timeout: 2000)
      |> refute_has("#health-timeline-connection", text: "Closed the connection")
      |> assert_has("#health-timeline-connection [data-lane-detail]", text: "Came back")
    end

    test "follows the zoom", %{conn: conn, org: org, product: product, device: device} do
      assert {:ok, 7} = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

      now = DateTime.utc_now()
      ago = fn minutes -> DateTime.add(now, -minutes, :minute) end

      Fixtures.connection_history_fixture(device, ago.(240), ago.(60), reason: "Stale connection")
      Fixtures.connection_history_fixture(device, ago.(46), nil)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
      |> assert_has("#health-timeline-connection", text: "1 disconnect", timeout: 2000)
      |> unwrap(fn view ->
        render_hook(view, "charts-zoomed", %{
          "from" => DateTime.to_unix(ago.(40), :millisecond),
          "until" => DateTime.to_unix(ago.(10), :millisecond)
        })
      end)
      |> assert_has("#health-timeline-connection", text: "Online 100%")
      |> assert_has("#health-timeline-connection", text: "0 disconnects")
      |> refute_has("#health-timeline-connection [data-lane-span]")
    end
  end

  describe "refused connections" do
    setup do
      now = DateTime.utc_now()
      %{ago: fn minutes -> DateTime.add(now, -minutes, :minute) end}
    end

    defp health_path(org, product, device), do: "/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health"

    test "show in the Connection row, in the time shown", context do
      %{conn: conn, org: org, product: product, device: device, ago: ago} = context
      assert {:ok, 7} = save_metrics_with_timestamp(device, DateTime.now!("Etc/UTC"))

      Fixtures.connection_history_fixture(device, ago.(240), ago.(100), reason: "Stale connection")
      Fixtures.connection_history_fixture(device, ago.(40), nil, network_interface: :ethernet)
      :ok = Fixtures.refused_attempts_fixture(device, Enum.map(80..41//-1, ago))

      conn
      |> visit(health_path(org, product, device))
      |> assert_has("#health-timeline-connection", text: "40 refused, clock 7 min behind", timeout: 2000)
      |> assert_has("#health-timeline-connection [role=tooltip]", text: "40 refused from")
      |> assert_has("#health-timeline", text: "Refused")
      |> unwrap(fn view ->
        render_hook(view, "charts-zoomed", %{
          "from" => DateTime.to_unix(ago.(30), :millisecond),
          "until" => DateTime.to_unix(ago.(10), :millisecond)
        })
      end)
      |> refute_has("#health-timeline-connection [data-refused-summary]")
    end

    test "give a device that has never connected a History card of its own", context do
      %{conn: conn, org: org, product: product, ago: ago} = context
      {:ok, device} = Devices.create_device(product, %{org_id: org.id, identifier: "never-connected"})

      attrs = %{kind: "deactivated_shared_secret", key: "nhp_8fKq2LxA…"}
      :ok = Fixtures.refused_attempts_fixture(device, Enum.map(400..350//-1, ago), attrs)

      conn
      |> visit(health_path(org, product, device))
      |> assert_has("#health-history", text: "Never connected", timeout: 2000)
      # Clipped, the card would cut off the row's tooltip.
      |> refute_has("#health-history.overflow-clip")
      |> refute_has("#health-history [data-refused-fill]")
      |> refute_has("#health-history [aria-label='Chart style']")
      |> refute_has("#health-history canvas")
      |> refute_has("#health-history", text: "Drag across a chart to zoom")
      |> click_button("1 day")
      |> assert_has("#health-history", text: "51 refused, secret deactivated", timeout: 2000)
      |> assert_has("#health-history [role=tooltip]", text: "Has never connected")
    end

    test "don't give a device refused only once a History card", context do
      %{conn: conn, org: org, product: product, device: device, ago: ago} = context
      :ok = Fixtures.refused_attempts_fixture(device, [ago.(20)])

      conn
      |> visit(health_path(org, product, device))
      |> unwrap(&render_async(&1, 2000))
      |> refute_has("#health-history")
    end

    test "name the device a secret belongs to only to a member who can see it", context do
      %{conn: conn, user: user, org: org, product: product, firmware: firmware, ago: ago} = context

      device = Fixtures.device_fixture(org, product, firmware, %{tags: ["support"]})
      seen = Fixtures.device_fixture(org, product, firmware, %{tags: ["support"]})
      unseen = Fixtures.device_fixture(org, product, firmware, %{tags: ["lab"]})

      for {owner, minutes} <- [{seen, 80..61//-1}, {unseen, 60..41//-1}] do
        attrs = %{kind: "device_key_reused", key_identifier: owner.identifier}
        :ok = Fixtures.refused_attempts_fixture(device, Enum.map(minutes, ago), attrs)
      end

      conn
      |> visit(health_path(org, product, device))
      |> assert_has("#health-history [role=tooltip]", text: "Secret belongs to #{seen.identifier}", timeout: 2000)
      |> assert_has("#health-history [role=tooltip]", text: "Secret belongs to #{unseen.identifier}")

      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      {:ok, org_user} = Accounts.get_org_user(org, user)
      {:ok, _org_user} = Accounts.change_org_user_role(org_user, role)

      conn
      |> visit(health_path(org, product, device))
      |> assert_has("#health-history [role=tooltip]", text: "Secret belongs to #{seen.identifier}", timeout: 2000)
      |> assert_has("#health-history [role=tooltip]", text: "Secret belongs to another device")
      |> refute_has("#health-history", text: unseen.identifier)
    end
  end

  defp save_metrics_with_timestamp(device, timestamp), do: record_metrics(device, @metrics, timestamp)

  # What `NervesHub.Devices.HealthEvaluation` broadcasts once it has recorded a
  # device's report.
  defp send_health_report(view, device) do
    send(view.pid, %Broadcast{
      topic: "device:#{device.id}:extensions",
      event: "health_check_report",
      payload: %{}
    })
  end

  defp to_device_info(device) do
    %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id
    }
  end

  defp record_metrics(device, metrics, timestamp) do
    {:ok, stored} = Metrics.record(to_device_info(device), metrics, timestamp)

    # The charts read ClickHouse, and the write is buffered. Without this the
    # assertions race the flush.
    :ok = Buffer.flush(DeviceMetric)

    # How many readings were stored, which is what these tests check.
    {:ok, map_size(stored)}
  end

  defp threshold(device, key) do
    Fixtures.flapping_detection_fixture(device, %{
      kind: :threshold,
      key: key,
      detector: "threshold",
      level: :warning,
      metadata: %{"warning" => 70, "alert" => 80}
    })
  end
end
