defmodule NervesHubWeb.Live.Devices.IndexUnusualTest do
  # The Needs attention tab's unusual devices: anomalies of their own, and
  # devices unlike their peers (the peers detector's episodes). Outliers off
  # for the platform is in `IndexUnusualOutliersOffTest`, which can't be async.
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Accounts
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.PeersDetector
  alias NervesHub.Devices
  alias NervesHub.Fixtures
  alias NervesHub.Products
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  # Eleven devices that agree and one pinned at 80% CPU, all on one firmware,
  # for eight hours. The peers detector finds the busy one, and one of the
  # others has an anomaly of its own, confirmed.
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

    product = product |> Product.anomalies_changeset(:on) |> Repo.update!()
    {:ok, %{raised: 1}} = PeersDetector.check(product.id)

    own = hd(peers)
    {:ok, %{id: id}} = Anomalies.suspect(product.id, episode(own))
    {:ok, _} = Anomalies.confirm(id, %{confirmed_at: DateTime.utc_now()})

    %{product: product, peers: peers, busy: busy, own: own}
  end

  defp devices_path(org, product), do: "/org/#{org.name}/#{product.name}/devices"

  test "Needs attention lists unusual devices under their own header, confirmed ones first", %{
    conn: conn,
    org: org,
    product: product,
    busy: busy,
    own: own
  } do
    conn
    |> visit(devices_path(org, product) <> "?state=attention")
    |> assert_has("#section-unusual", text: "Unusual", timeout: 2_000)
    |> assert_has("#section-unusual", text: "Anomalies, outliers")
    |> refute_has("#section-problems")
    # The tab, the sidebar and All count both, confirmed or not.
    |> assert_has("#state-tab-attention", text: "2")
    |> assert_has("#nav-devices", text: "2 need attention")
    |> assert_has("#reason-tab-all", text: "2")
    |> assert_has("#device-row-#{own.id}", text: "Anomaly · CPU 41% for 1 h, usually 3–6%")
    |> assert_has("#section-pending", text: "Not confirmed yet 1")
    # The group's median takes in every device, the busy one too: 10.55%.
    |> assert_has("#device-row-#{busy.id}", text: "Outlier · CPU 80% vs 11% typical")
    |> assert_has("#reason-tab-anomaly", text: "1")
    |> assert_has("#reason-tab-peers", text: "1")
  end

  test "a device with a problem is listed under Problems, with a chip when it's also an outlier", %{
    conn: conn,
    org: org,
    product: product,
    busy: busy
  } do
    {:ok, _} = Fixtures.device_health_fixture(%{device_id: busy.id, status: :unhealthy})

    conn
    |> visit(devices_path(org, product) <> "?state=attention")
    |> assert_has("#section-problems", text: "Problems", timeout: 2_000)
    |> assert_has("#device-row-#{busy.id}", text: "Unhealthy")
    |> assert_has("#device-row-#{busy.id}", text: "Outlier")
    # The busy device's problem, and the other device's anomaly.
    |> assert_has("#state-tab-attention", text: "2")
  end

  test "a device opened from a section steps through that section", %{
    conn: conn,
    org: org,
    product: product,
    busy: busy,
    own: own
  } do
    conn
    |> visit(devices_path(org, product) <> "?state=attention")
    |> assert_has("#device-row-#{own.id}", timeout: 2_000)
    |> click_link("#device-row-#{own.id} a", own.identifier)
    |> assert_has("h1", text: own.identifier)
    # Confirmed first, as the section lists them.
    |> assert_has("#device-stepper-edge", text: "Start of list", timeout: 2_000)
    |> click_link("Next device")
    |> assert_has("h1", text: busy.identifier)
  end

  test "a section opens whole once it has more than its first few", %{
    conn: conn,
    org: org,
    product: product,
    peers: peers
  } do
    for peer <- Enum.slice(peers, 1, 5), do: {:ok, _} = Anomalies.suspect(product.id, episode(peer))

    conn
    |> visit(devices_path(org, product) <> "?state=attention")
    |> assert_has("#show-more-unusual", text: "Show 2 more", timeout: 2_000)
    |> click_link("#show-more-unusual a", "Show 2 more")
    # The list loads again after the patch, and the section's heading already
    # says 7 before it does, so wait for the rows.
    |> assert_has("#attention-list li[id^='device-row-']", count: 7, timeout: 2_000)
    |> assert_has("#section-unusual", text: "7")
    |> refute_has("#show-more-unusual", timeout: 2_000)
  end

  test "an opened section with nothing left goes back to what else needs attention", %{
    conn: conn,
    org: org,
    product: product,
    busy: busy
  } do
    for detector <- ["peers", "basic"], %{id: id} <- Anomalies.open_for_product(product.id, detector) do
      {:ok, _} = Anomalies.finish(id, :recovered, %{ended_at: DateTime.utc_now()})
    end

    # After the anomalies end: ending one works the device's status out again
    # from its detections, which would undo a status set before.
    {:ok, _} = Fixtures.device_health_fixture(%{device_id: busy.id, status: :unhealthy})

    conn
    |> visit(devices_path(org, product) <> "?state=attention&section=unusual")
    |> unwrap(fn view ->
      assert assert_patch(view, 2_000) == devices_path(org, product) <> "?state=attention"
      render(view)
    end)
    |> assert_has("#device-row-#{busy.id}", text: "Unhealthy", timeout: 2_000)
    |> refute_has("#empty-tab")
  end

  test "the overview keeps the list's page size for what's opened from it", %{
    conn: conn,
    org: org,
    product: product
  } do
    conn
    |> visit(devices_path(org, product) <> "?state=attention")
    |> assert_has("#section-unusual", timeout: 2_000)
    |> unwrap(fn view ->
      render_click(view, "reset-filters", %{})
      # The default page size, which the URL leaves out.
      refute assert_patch(view) =~ "page_size="
      render(view)
    end)
  end

  test "Outliers narrows to a family of metrics", %{conn: conn, org: org, product: product, busy: busy} do
    conn
    |> visit(devices_path(org, product) <> "?state=attention&reason=peers&family=cpu")
    |> assert_has("#device-row-#{busy.id}", timeout: 2_000)
    |> assert_has("#reason-tab-peers[aria-current='page']", text: ": CPU")
    |> assert_has("#peers-family-cpu", text: "1")
    |> visit(devices_path(org, product) <> "?state=attention&reason=peers&family=memory")
    |> assert_has("#empty-tab", text: "No devices are unlike their peers on memory", timeout: 2_000)
  end

  test "an old link to the Outliers tab opens the Outliers reason", %{
    conn: conn,
    org: org,
    product: product,
    busy: busy
  } do
    conn
    |> visit(devices_path(org, product) <> "?state=outliers&reason=cpu")
    |> assert_has("#device-row-#{busy.id}", timeout: 2_000)
    |> assert_has("#reason-tab-peers[aria-current='page']", text: "CPU")
  end

  test "the peek of a device unlike its peers compares it with them", %{
    conn: conn,
    org: org,
    product: product,
    busy: busy
  } do
    conn
    |> visit(devices_path(org, product) <> "?state=attention&reason=peers")
    |> assert_has("#device-row-#{busy.id}", timeout: 2_000)
    |> unwrap(fn view -> view |> element("#device-row-#{busy.id}") |> render_click() end)
    |> assert_has("#peek-title", text: busy.identifier)
    |> assert_has("#peek-why", text: "Outlier · 11 others on")
    |> assert_has("#peek-why", text: "CPU has run 69 points above the others in every hour it reported")
    |> assert_has("#peek-peer-metrics", text: "typical 11%", timeout: 2_000)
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

    {:ok, %{raised: 1}} = PeersDetector.check(product.id)

    conn
    |> visit(devices_path(org, product) <> "?state=attention&reason=peers")
    |> assert_has("#device-row-#{hot.id}", timeout: 2_000)
    |> unwrap(fn view ->
      view |> element("#device-row-#{busy.id}") |> render_click()
      view |> element("#device-row-#{hot.id}") |> render_click()
    end)
    |> assert_has("#peek-title", text: hot.identifier)
    |> assert_has("#peek-peer-metrics", text: "90", timeout: 2_000)
    |> refute_has("#peek-peer-metrics", text: "80")
  end

  test "the peek of an anomaly dismisses it, and says what else needs attention", %{
    conn: conn,
    org: org,
    product: product,
    busy: busy,
    own: own
  } do
    {:ok, %{id: id}} = Anomalies.suspect(product.id, episode(busy))
    {:ok, _} = Anomalies.confirm(id, %{confirmed_at: DateTime.utc_now()})

    conn
    |> visit(devices_path(org, product) <> "?state=attention&reason=anomaly")
    |> assert_has("#device-row-#{busy.id}", timeout: 2_000)
    |> unwrap(fn view -> view |> element("#device-row-#{busy.id}") |> render_click() end)
    |> assert_has("#peek-why", text: "Anomaly · Confirmed")
    |> assert_has("#peek-why", text: "CPU has been climbing for 1 h")
    |> assert_has("#peek-also", text: "Outlier for")
    |> unwrap(fn view -> view |> element("#peek-anomaly-not-a-problem") |> render_click() end)
    |> assert_has("#flash-info", text: "Anomaly dismissed.")
    |> refute_has("#device-row-#{busy.id}", timeout: 2_000)
    |> assert_has("#device-row-#{own.id}")
  end

  test "the peek says a metric below its usual range has been falling", %{
    conn: conn,
    org: org,
    user: user,
    product: product,
    busy: busy
  } do
    cpu_falls = %{key: "cpu_usage_percent", direction: :down, resolution: 1.0, min_change: 1.0}
    {:ok, product} = Anomalies.save_metrics(product, [cpu_falls], user)

    attrs = %{episode(busy) | latest: 0.5, peak: 0.2}
    {:ok, _} = Anomalies.suspect(product.id, Map.put(attrs, :direction, :down))

    conn
    |> visit(devices_path(org, product) <> "?state=attention&reason=anomaly")
    |> assert_has("#device-row-#{busy.id}", timeout: 2_000)
    |> unwrap(fn view -> view |> element("#device-row-#{busy.id}") |> render_click() end)
    |> assert_has("#peek-why", text: "CPU has been falling for 1 h")
  end

  test "the peek says an anomaly has ended only when it has", %{
    conn: conn,
    org: org,
    product: product,
    busy: busy
  } do
    {:ok, %{id: id}} = Anomalies.suspect(product.id, episode(busy))

    session =
      conn
      |> visit(devices_path(org, product) <> "?state=attention&reason=anomaly")
      |> assert_has("#device-row-#{busy.id}", timeout: 2_000)
      |> unwrap(fn view -> view |> element("#device-row-#{busy.id}") |> render_click() end)

    session
    |> unwrap(fn view ->
      render_click(view, "peek-anomaly-dismiss", %{"id" => to_string(id), "feedback" => "unheard_of"})
    end)
    |> assert_has("#flash-error", text: "Couldn't dismiss that anomaly.")

    {:ok, _} = Anomalies.finish(id, :recovered, %{ended_at: DateTime.utc_now()})

    session
    |> unwrap(fn view -> view |> element("#peek-anomaly-not-a-problem") |> render_click() end)
    |> assert_has("#flash-error", text: "That anomaly has already ended.")
  end

  test "dismissing a device's own anomaly turns the peek to how it's an outlier, with its comparison", %{
    conn: conn,
    org: org,
    product: product,
    busy: busy
  } do
    {:ok, %{id: id}} = Anomalies.suspect(product.id, episode(busy))
    {:ok, _} = Anomalies.confirm(id, %{confirmed_at: DateTime.utc_now()})

    conn
    |> visit(devices_path(org, product) <> "?state=attention")
    |> assert_has("#device-row-#{busy.id}", timeout: 2_000)
    |> unwrap(fn view -> view |> element("#device-row-#{busy.id}") |> render_click() end)
    |> assert_has("#peek-why", text: "Anomaly · Confirmed")
    |> unwrap(fn view -> view |> element("#peek-anomaly-not-a-problem") |> render_click() end)
    |> assert_has("#flash-info", text: "Anomaly dismissed.")
    |> refute_has("#peek-why", text: "Anomaly", timeout: 2_000)
    |> assert_has("#peek-peer-metrics", text: "80", timeout: 2_000)
  end

  test "the peek of an anomaly keeps the device's problem under what else needs attention", %{
    conn: conn,
    org: org,
    product: product,
    own: own
  } do
    {:ok, _} = Fixtures.device_health_fixture(%{device_id: own.id, status: :unhealthy})

    conn
    |> visit(devices_path(org, product) <> "?state=attention&reason=anomaly")
    |> assert_has("#device-row-#{own.id}", timeout: 2_000)
    |> unwrap(fn view -> view |> element("#device-row-#{own.id}") |> render_click() end)
    |> assert_has("#peek-why", text: "Anomaly · Confirmed")
    |> assert_has("#peek-also-problem", text: "Unhealthy")
  end

  test "a member who sees only some devices isn't shown devices unlike their peers", %{
    conn: conn,
    org: org,
    product: product,
    user: user,
    busy: busy
  } do
    role = Fixtures.org_role_fixture(org, %{name: "Support", device_tags: ["support"], permissions: ["device:update"]})
    {:ok, org_user} = Accounts.get_org_user(org, user)
    {:ok, _} = Accounts.change_org_user_role(org_user, role)
    {:ok, _} = Devices.update_device(busy, %{tags: ["support"]})

    conn
    |> visit(devices_path(org, product) <> "?state=attention")
    |> assert_has("#reason-tab-anomaly", timeout: 2_000)
    |> refute_has("#reason-tab-peers")
    |> refute_has("#device-row-#{busy.id}")
  end

  test "with anomalies off, Needs attention is its problems alone", %{
    conn: conn,
    org: org,
    product: product,
    busy: busy
  } do
    product |> Product.anomalies_changeset(:off) |> Repo.update!()

    conn
    |> visit(devices_path(org, product) <> "?state=attention")
    |> assert_has("#empty-tab", text: "Nothing needs attention", timeout: 2_000)
    |> refute_has("#reason-tab-anomaly")
    |> refute_has("#device-row-#{busy.id}")
  end

  describe "with outliers off" do
    test "for the product, there's no Outliers reason, chip or count", %{
      conn: conn,
      org: org,
      product: product,
      busy: busy
    } do
      {:ok, product} = Products.update_product(product, %{outliers_enabled: false})
      {:ok, _} = Fixtures.device_health_fixture(%{device_id: busy.id, status: :unhealthy})

      conn
      |> visit(devices_path(org, product) <> "?state=attention")
      |> assert_has("#reason-tab-anomaly", text: "1", timeout: 2_000)
      |> refute_has("#reason-tab-peers")
      |> assert_has("#device-row-#{busy.id}", text: "Unhealthy")
      |> refute_has("#device-row-#{busy.id}", text: "Outlier")
      |> visit(devices_path(org, product) <> "?state=attention&reason=peers")
      |> refute_has("#device-row-#{busy.id}", timeout: 2_000)
    end
  end

  defp episode(device) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    %{
      device_id: device.id,
      key: "cpu_usage_percent",
      detector: "basic",
      detector_version: "1",
      started_at: DateTime.add(now, -1, :hour),
      detected_at: now,
      usual_low: 3.0,
      typical: 4.5,
      usual_high: 6.0,
      latest: 41.0,
      latest_at: now,
      peak: 44.0,
      last_outside_at: now,
      firmware_uuid: nil,
      metadata: %{}
    }
  end
end
