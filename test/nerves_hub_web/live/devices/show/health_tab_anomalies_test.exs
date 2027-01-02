defmodule NervesHubWeb.Live.Devices.Show.HealthTabAnomaliesTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  import Ecto.Query

  alias NervesHub.Accounts
  alias NervesHub.Analytics.Buffer
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Devices.Metrics
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Status
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias Phoenix.Socket.Broadcast

  @metrics %{"mem_used_mb" => 1302, "mem_size_mb" => 2000, "mem_used_percent" => 65.1, "cpu_usage_percent" => 12}

  setup %{device: device} do
    info = %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id
    }

    {:ok, _stored} = Metrics.record(info, @metrics)
    :ok = Buffer.flush(DeviceMetric)

    :ok
  end

  defp health_path(org, product, device), do: "/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health"

  defp set_mode(product, mode), do: product |> Product.anomalies_changeset(mode) |> Repo.update!()

  # A memory anomaly that began two hours ago and is confirmed.
  defp memory_anomaly(product, device) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    {:ok, %{id: id}} =
      Anomalies.suspect(product.id, %{
        device_id: device.id,
        key: "mem_used_mb",
        detector: "basic",
        detector_version: "1",
        started_at: DateTime.add(now, -2, :hour),
        detected_at: DateTime.add(now, -75, :minute),
        usual_low: 1180.0,
        typical: 1210.0,
        usual_high: 1240.0,
        latest: 1302.0,
        latest_at: DateTime.add(now, -15, :minute),
        peak: 1302.0,
        last_outside_at: DateTime.add(now, -15, :minute),
        firmware_uuid: nil
      })

    {:ok, _} = Anomalies.confirm(id, %{confirmed_at: DateTime.add(now, -10, :minute)})
    id
  end

  describe "with the product on" do
    test "shows the callout, the chip, the usual line, its row and the chart's mark", context do
      %{conn: conn, org: org, product: product, device: device} = context
      product = set_mode(product, :on)
      id = memory_anomaly(product, device)

      conn
      |> visit(health_path(org, product, device))
      |> assert_has("#anomaly-#{id} h2", text: "Memory has been climbing for 2 h")
      |> assert_has("#anomaly-#{id}", text: "Confirmed")
      |> assert_has("#anomaly-#{id}", text: "1,302 MB now, up from a usual 1,180–1,240 MB.")
      |> assert_has("#anomaly-#{id}", text: "with no update before it")
      |> assert_has("#anomaly-#{id} button", text: "Expected change")
      |> assert_has("#health-anomaly-chip", text: "Anomaly · Memory")
      |> assert_has("#health-tile-memory", text: "Usual 59–62%")
      |> assert_has("#health-detection-#{id}", text: "Memory climbing", timeout: 2000)
      |> assert_has("#health-detection-#{id}", text: "Anomaly · since")
      |> assert_has("#health-detection-#{id}", text: "Confirmed")
      |> assert_has("#health-detection-#{id}", text: "Doesn't count")
      |> assert_has("#health-chart-mem_used_percent", text: "Anomaly")
      |> assert_has("#health-chart-legend", text: "Usual range")
    end

    test "with nothing found, the table says so and nothing else shows", context do
      %{conn: conn, org: org, product: product, device: device} = context
      product = set_mode(product, :on)

      conn
      |> visit(health_path(org, product, device))
      |> assert_has("#health-timeline-detections", text: "Nothing was detected over this period.", timeout: 2000)
      |> refute_has("#health-anomaly-chip")
      |> refute_has("section[id^=anomaly-]")
    end

    test "reloads when the device's anomalies change", context do
      %{conn: conn, org: org, product: product, device: device} = context
      product = set_mode(product, :on)

      session =
        conn
        |> visit(health_path(org, product, device))
        |> refute_has("#health-anomaly-chip")

      id = memory_anomaly(product, device)

      session
      |> unwrap(fn view ->
        send(view.pid, %Broadcast{topic: "device:#{device.id}:extensions", event: "anomalies:updated", payload: %{}})
        render(view)
      end)
      |> assert_has("#anomaly-#{id}")
      |> assert_has("#health-anomaly-chip", text: "Anomaly · Memory")
    end

    test "Expected change asks what it was, then dismisses it with the note", context do
      %{conn: conn, org: org, product: product, device: device} = context
      product = set_mode(product, :on)
      id = memory_anomaly(product, device)

      conn
      |> visit(health_path(org, product, device))
      |> within("#anomaly-#{id}", &click_button(&1, "Expected change"))
      |> assert_has("#health-detection-dismiss h2", text: "Dismiss Memory anomaly?")
      |> assert_has("#health-detection-dismiss", text: "the usual range of memory is relearned")
      |> assert_has("#health-detection-dismiss input[value=expected][checked]")
      |> within("#health-detection-dismiss-form", &fill_in(&1, "Note", with: "Bigger cache in 2.4.1", exact: false))
      |> click_button("#health-detection-dismiss button[type=submit]", "Dismiss")
      |> assert_has("div", text: "Memory anomaly dismissed.")
      |> refute_has("#anomaly-#{id}")
      |> assert_has("#health-detection-#{id}", text: "Dismissed", timeout: 2000)
      |> assert_has("#health-detection-#{id}", text: "Expected change")

      assert %Anomaly{end_reason: :dismissed, feedback: :expected, note: "Bigger cache in 2.4.1"} =
               Repo.get!(Anomaly, id)

      assert Repo.exists?(where(AuditLog, resource_id: ^device.id, kind: :anomaly_dismissed))
    end

    test "one that counts toward the status has Dismiss on the Now card", context do
      %{conn: conn, org: org, product: product, device: device, user: user} = context
      product = set_mode(product, :on)
      {:ok, product} = HealthDetections.save_health_status(product, %{"anomaly" => "warning"}, user)
      id = memory_anomaly(product, device)
      Status.refresh([device.id])

      conn
      |> visit(health_path(org, product, device))
      |> assert_has("#health-why-cause-#{id}", text: "Counts as Warning.")
      |> within("#health-why-cause-#{id}", &click_button(&1, "Dismiss"))
      |> assert_has("#health-detection-dismiss h2", text: "Dismiss Memory anomaly?")
    end

    test "a narrow range, and the reading beside it, get the decimals that tell them apart", context do
      %{conn: conn, org: org, product: product, device: device} = context
      product = set_mode(product, :on)
      now = DateTime.truncate(DateTime.utc_now(), :second)

      {:ok, %{id: id}} =
        Anomalies.suspect(product.id, %{
          device_id: device.id,
          key: "cpu_usage_percent",
          detector: "basic",
          detector_version: "2",
          started_at: DateTime.add(now, -2, :hour),
          detected_at: now,
          usual_low: 2.577,
          typical: 2.59,
          usual_high: 2.608,
          latest: 2.74,
          latest_at: now,
          peak: 7.9,
          last_outside_at: now,
          firmware_uuid: nil
        })

      conn
      |> visit(health_path(org, product, device))
      |> assert_has("#anomaly-#{id}", text: "2.74% now, up from a usual 2.58–2.61%.")
    end

    test "a metric watched for a fall is written as falling below its range", context do
      %{conn: conn, org: org, product: product, device: device, user: user} = context
      product = set_mode(product, :on)
      now = DateTime.truncate(DateTime.utc_now(), :second)

      signal = %{key: "wifi_rssi", direction: :down, resolution: 1.0, min_change: 6.0}
      {:ok, product} = Anomalies.save_metrics(product, [signal], user)

      {:ok, %{id: id}} =
        Anomalies.suspect(product.id, %{
          device_id: device.id,
          key: "wifi_rssi",
          direction: :down,
          detector: "basic",
          detector_version: "1",
          started_at: DateTime.add(now, -2, :hour),
          detected_at: now,
          usual_low: -62.0,
          typical: -58.0,
          usual_high: -55.0,
          latest: -74.0,
          latest_at: now,
          peak: -78.0,
          last_outside_at: now,
          firmware_uuid: nil
        })

      conn
      |> visit(health_path(org, product, device))
      |> assert_has("#anomaly-#{id} h2", text: "wifi_rssi has been falling for 2 h")
      |> assert_has("#anomaly-#{id}", text: "-74 now, down from a usual -62–-55.")
      |> assert_has("#anomaly-#{id} .lucide-trending-down")
      |> assert_has("#health-detection-#{id}", text: "wifi_rssi falling", timeout: 2000)
      |> assert_has("#health-detection-#{id}", text: "Suspected")
    end

    test "the dismiss dialog keeps its answer and note when the anomaly changes", context do
      %{conn: conn, org: org, product: product, device: device} = context
      product = set_mode(product, :on)
      id = memory_anomaly(product, device)

      conn
      |> visit(health_path(org, product, device))
      |> within("#anomaly-#{id}", &click_button(&1, "Expected change"))
      |> unwrap(fn view ->
        view
        |> form("#health-detection-dismiss-form", %{"feedback" => "not_a_problem", "note" => "Load test"})
        |> render_change()

        # A check records a new reading, and the tab reads its anomalies again.
        {:ok, _} = Anomalies.record_check(id, %{latest: 1340.0, latest_at: DateTime.utc_now(:second)})
        send(view.pid, %Broadcast{topic: "device:#{device.id}:extensions", event: "anomalies:updated", payload: %{}})
        render(view)
      end)
      |> assert_has("#anomaly-#{id}", text: "1,340 MB now")
      |> assert_has("#health-detection-dismiss input[value=not_a_problem][checked]")
      |> refute_has("#health-detection-dismiss input[value=expected][checked]")
      |> assert_has("#health-detection-dismiss textarea", text: "Load test")
    end

    test "a member without anomaly:dismiss sees no buttons, and the event is refused", context do
      %{conn: conn, org: org, user: user, product: product, device: device} = context
      {:ok, _} = Accounts.change_org_user_role(Accounts.get_org_user!(org, user.id), :view)
      product = set_mode(product, :on)
      id = memory_anomaly(product, device)

      session =
        conn
        |> visit(health_path(org, product, device))
        |> assert_has("#anomaly-#{id}")
        |> refute_has("#anomaly-#{id} button")
        # The refused event crashes the page, and with it any load still
        # querying, which would take the test's connection down too.
        |> unwrap(&render_async(&1, 2000))

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(
                 unwrap(session, fn view ->
                   render_click(view, "health-detection-dismiss", %{"detection_id" => "#{id}", "feedback" => "expected"})
                 end)
               )

      assert %Anomaly{ended_at: nil} = Repo.get!(Anomaly, id)
    end
  end

  describe "in preview" do
    test "a member sees none of it, and a server admin all of it", context do
      %{conn: conn, org: org, user: user, product: product, device: device} = context
      product = set_mode(product, :preview)
      id = memory_anomaly(product, device)

      conn
      |> visit(health_path(org, product, device))
      |> assert_has("#health-timeline-detections", timeout: 2000)
      |> refute_has("#anomaly-#{id}")
      |> refute_has("#health-anomaly-chip")
      |> refute_has("#health-detection-#{id}")

      user |> Ecto.Changeset.change(server_role: :admin) |> Repo.update!()

      user
      |> signed_in_conn()
      |> visit(health_path(org, product, device))
      |> assert_has("#anomaly-#{id}")
      |> assert_has("#health-anomaly-chip", text: "Anomaly · Memory")
      |> assert_has("#health-detection-#{id}", text: "Memory climbing", timeout: 2000)
    end
  end

  test "with the product off, nothing shows", %{conn: conn, org: org, product: product, device: device} do
    product = set_mode(product, :on)
    id = memory_anomaly(product, device)
    {:ok, product} = Anomalies.switch(product, :off)

    conn
    |> visit(health_path(org, product, device))
    |> assert_has("#health-timeline-detections", timeout: 2000)
    |> refute_has("#anomaly-#{id}")
    |> refute_has("#health-detection-#{id}")
  end
end
