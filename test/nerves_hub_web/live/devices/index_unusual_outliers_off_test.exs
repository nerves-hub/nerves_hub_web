defmodule NervesHubWeb.Live.Devices.IndexUnusualOutliersOffTest do
  # Not async: it turns outliers off for the whole node.
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.PeersDetector
  alias NervesHub.Fixtures
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  # As in `IndexUnusualTest`: eleven devices that agree and one pinned at 80%
  # CPU, all on one firmware, for eight hours. The peers detector finds the
  # busy one, and one of the others has an anomaly of its own, confirmed.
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

    %{product: product, busy: busy, own: own}
  end

  test "with outliers off for the platform, Needs attention lists no outliers", %{
    conn: conn,
    org: org,
    product: product,
    busy: busy,
    own: own
  } do
    Application.put_env(:nerves_hub, :outliers_enabled, false)
    on_exit(fn -> Application.put_env(:nerves_hub, :outliers_enabled, true) end)

    conn
    |> visit("/org/#{org.name}/#{product.name}/devices?state=attention")
    |> assert_has("#device-row-#{own.id}", timeout: 2_000)
    |> refute_has("#reason-tab-peers")
    |> refute_has("#section-pending")
    |> refute_has("#device-row-#{busy.id}")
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
