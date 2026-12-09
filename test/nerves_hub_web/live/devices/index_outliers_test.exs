defmodule NervesHubWeb.Live.Devices.IndexOutliersTest do
  # Not async: one describe turns analytics off for the whole node.
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Accounts
  alias NervesHub.AnalyticsRepo
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Fixtures

  # Eleven devices that agree and one pinned at 80% CPU, all on one firmware,
  # for eight hours.
  # Readings are kept to the test's own product, so nothing needs clearing.
  setup %{org: org, product: product, firmware: firmware, device: busy} do
    peers = for _ <- 1..11, do: Fixtures.device_fixture(org, product, firmware)
    now = DateTime.utc_now()

    for {peer, i} <- Enum.with_index(peers) do
      record(peer, firmware.uuid, now, %{"cpu_usage_percent" => 10.0 + i * 0.1, "mem_used_percent" => 30.0})
    end

    record(busy, firmware.uuid, now, %{"cpu_usage_percent" => 80.0, "mem_used_percent" => 30.0})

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

  test "the Outliers tab sits beside the others, counted", %{conn: conn, org: org, product: product} do
    conn
    |> visit(devices_path(org, product))
    |> assert_has("#state-tab-outliers", text: "1", timeout: 2_000)
  end

  test "a member who sees only some devices has no Outliers tab", %{
    conn: conn,
    org: org,
    product: product,
    user: user
  } do
    role = Fixtures.org_role_fixture(org, %{name: "Support", device_tags: ["support"], permissions: ["device:update"]})
    {:ok, org_user} = Accounts.get_org_user(org, user)
    {:ok, _} = Accounts.change_org_user_role(org_user, role)

    conn
    |> visit(devices_path(org, product))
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

  # One reading of each of `values` in each of the eight hours before `until`.
  defp record(device, firmware_uuid, until, values) do
    rows =
      for hour <- 1..8, {key, value} <- values do
        %{
          timestamp: until |> DateTime.add(-hour, :hour) |> DateTime.add(5, :minute),
          org_id: device.org_id,
          product_id: device.product_id,
          device_id: device.id,
          key: key,
          value: value,
          firmware_uuid: firmware_uuid
        }
      end

    {_count, _} = AnalyticsRepo.insert_all(DeviceMetric, rows)
  end
end
