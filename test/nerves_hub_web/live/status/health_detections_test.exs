defmodule NervesHubWeb.Live.Status.HealthDetectionsTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Devices.Health
  alias NervesHub.HealthDetections.ThresholdDetector
  alias NervesHub.Repo

  defp server_role(user, role), do: user |> Ecto.Changeset.change(server_role: role) |> Repo.update!()

  test "is refused without a server role", %{conn: conn} do
    conn = get(conn, "/status/health-detections")
    assert redirected_to(conn) == "/"
  end

  describe "with a server role" do
    setup %{user: user} do
      %{user: server_role(user, :view)}
    end

    test "compares each device's status with its threshold detections", context do
      %{conn: conn, org: org, product: product, device: device} = context

      {:ok, _saved} =
        Health.save_device_health(%{
          "device_id" => device.id,
          "status" => :warning,
          "status_reasons" => %{warning: %{"cpu_usage_percent" => %{value: 100}}, unhealthy: %{}}
        })

      session =
        conn
        |> visit("/status/health-detections")
        |> unwrap(&render_async/1)
        |> assert_has("#health-detections-totals", text: "Different")
        |> assert_has("#health-detections-totals", text: "Raised by Disconnects")
        |> assert_has("#health-detections-products-table td", text: "#{org.name} / #{product.name}")
        |> assert_has("#health-detections-examples-table td", text: device.identifier)
        |> assert_has("#health-detections-examples-table td", text: "None")

      info = %{device_id: device.id, product_id: product.id, org_id: org.id}
      breach = %{level: :warning, direction: :up, warning: 80.0, alert: 90.0}

      :ok =
        ThresholdDetector.write(
          info,
          ThresholdDetector.changes(info, %{"cpu_usage_percent" => breach}),
          DateTime.utc_now(:second)
        )

      # Once the device has its detection, comparing again finds nothing apart.
      session
      |> click_button("Compare again")
      |> unwrap(&render_async/1)
      |> assert_has("#health-detections-examples", text: "None. Every device’s detections give it the status it has.")
    end
  end
end
