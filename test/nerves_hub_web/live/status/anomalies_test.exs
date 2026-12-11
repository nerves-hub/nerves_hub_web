defmodule NervesHubWeb.Live.Status.AnomaliesTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Accounts.Scope
  alias NervesHub.Accounts.User
  alias NervesHub.Anomalies
  alias NervesHub.Fixtures
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHubWeb.Mounts.RequireServerRole
  alias Phoenix.LiveView.Socket

  defp server_role(user, role), do: user |> Ecto.Changeset.change(server_role: role) |> Repo.update!()

  defp anomaly(product, device) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    {:ok, anomaly} =
      Anomalies.suspect(product.id, %{
        device_id: device.id,
        key: "cpu_usage_percent",
        detector: "basic",
        detector_version: "1",
        started_at: DateTime.add(now, -1, :hour),
        detected_at: now,
        usual_low: 8.0,
        typical: 10.0,
        usual_high: 12.0,
        latest: 41.0,
        latest_at: now,
        peak: 41.0,
        last_outside_at: now,
        firmware_uuid: nil
      })

    anomaly
  end

  describe "without a server role" do
    test "the request is refused", %{conn: conn} do
      conn = get(conn, "/status/anomalies")
      assert redirected_to(conn) == "/"
    end

    test "the socket is refused too" do
      socket = %Socket{
        assigns: %{__changed__: %{}, flash: %{}, current_scope: %Scope{user: %User{server_role: nil}}}
      }

      assert {:halt, %{redirected: {:redirect, %{to: "/"}}}} = RequireServerRole.on_mount(:default, %{}, %{}, socket)

      socket = %{socket | assigns: %{socket.assigns | current_scope: %Scope{user: %User{server_role: :view}}}}
      assert {:cont, _socket} = RequireServerRole.on_mount(:default, %{}, %{}, socket)
    end
  end

  describe "a server admin" do
    setup %{user: user} do
      %{user: server_role(user, :admin)}
    end

    test "finds a product in any organization and puts it in preview", %{conn: conn} do
      stranger = Fixtures.user_fixture()
      org = Fixtures.org_fixture(stranger, %{name: "elsewhere"})
      product = Fixtures.product_fixture(stranger, org, %{name: "Gateway"})

      conn
      |> visit("/status/anomalies")
      |> fill_in("Product ID or name", with: "#{product.id}")
      |> submit()
      |> assert_has("#anomalies-product h2", text: "elsewhere / Gateway")
      |> assert_has("#anomalies-mode", text: "Off")
      |> refute_has("#anomalies-open")
      |> click_button("Put in preview")
      |> assert_has("div", text: "Gateway is in preview.")
      |> assert_has("#anomalies-mode", text: "In preview")
      |> assert_has("#anomalies-counts", text: "Nothing raised yet.")

      assert Repo.reload(product).anomalies == :preview
    end

    test "takes a number too long for an ID as no product", %{conn: conn} do
      conn
      |> visit("/status/anomalies?product=99999999999999999999")
      |> assert_has("h1", text: "Anomalies")
      |> refute_has("#anomalies-product")
      |> fill_in("Product ID or name", with: "99999999999999999999")
      |> submit()
      |> assert_has("h1", text: "Anomalies")
      |> refute_has("#anomalies-product")
    end

    test "reads what the detector raised in a product in preview", %{conn: conn, product: product, device: device} do
      {:ok, product} = Anomalies.set_preview(product, :preview)
      anomaly(product, device)

      conn
      |> visit("/status/anomalies?product=#{product.id}")
      |> assert_has("#anomalies-open-table td", text: device.identifier)
      |> assert_has("#anomalies-open-table td", text: "41%, usually 8–12%")
      |> assert_has("#anomalies-counts-table td", text: "basic 1")
      |> click_button("Take out of preview")
      |> assert_has("div", text: "#{product.name} is out of preview.")
      |> assert_has("#anomalies-mode", text: "Off")
      |> refute_has("#anomalies-open")

      assert Repo.reload(product).anomalies == :off
    end

    test "can't change a product its members turned on", %{conn: conn, product: product} do
      {:ok, product} = Anomalies.switch(product, :on)

      session =
        conn
        |> visit("/status/anomalies?product=#{product.id}")
        |> assert_has("#anomalies-mode", text: "On")
        |> refute_has("#anomalies-off")

      session
      |> unwrap(&render_click(&1, "set-mode", %{"mode" => "off"}))
      |> assert_has("div", text: "it's theirs to turn off")

      assert Repo.reload(product).anomalies == :on
    end
  end

  describe "a server viewer" do
    setup %{user: user} do
      %{user: server_role(user, :view)}
    end

    test "reads the page but can't change a mode", %{conn: conn, product: product} do
      session =
        conn
        |> visit("/status/anomalies?product=#{product.id}")
        |> assert_has("#anomalies-mode", text: "Off")
        |> refute_has("#anomalies-preview")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(unwrap(session, &render_click(&1, "set-mode", %{"mode" => "preview"})))

      assert %Product{anomalies: :off} = Repo.reload(product)
    end
  end
end
