defmodule NervesHubWeb.Live.Product.HealthSignalsStatusTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Accounts
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.HealthStatusSettings
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  defp settings_path(org, product), do: "/org/#{org.name}/#{product.name}/health?tab=settings"

  defp change(session, attrs) do
    unwrap(session, &(&1 |> form("#health-status-form", %{"health_status" => attrs}) |> render_change()))
  end

  defp save(session), do: unwrap(session, &(&1 |> form("#health-status-form") |> render_submit()))

  test "is where the Settings tab opens, with how many of each are open", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    Fixtures.flapping_detection_fixture(device)

    conn
    |> visit(settings_path(org, product))
    |> assert_has("#settings-section-health_status[aria-current=page]", text: "Health status")
    |> assert_has("#settings-section-thresholds[href='/org/#{org.name}/#{product.name}/settings/health']")
    |> assert_has("#health-status-example", text: "Warning · Memory over 85%")
    |> assert_has("#health-status-threshold_warning", text: "A threshold at its warning level makes a device")
    |> assert_has("#health-status-flapping", text: "A flapping connection, once confirmed, makes a device")
    |> assert_has("#health-status-flapping", text: "1")
    |> assert_has("#health-status-flapping-level option[selected]", text: "Warning")
  end

  test "a member who may changes what counts", %{conn: conn, org: org, product: product} do
    conn
    |> visit(settings_path(org, product))
    |> change(%{"flapping" => "unhealthy", "threshold_warning" => "unhealthy"})
    |> assert_has("#health-status-unsaved", text: "2 unsaved changes")
    |> assert_has("#health-status-flapping", text: "was Warning")
    |> assert_has("#health-status-example", text: "Unhealthy · Memory over 85%")
    |> save()
    |> assert_has("div", text: "Saved. Each device's status is being worked out again.")
    |> refute_has("#health-status-unsaved")

    assert %HealthStatusSettings{flapping: :unhealthy, threshold_warning: :unhealthy} =
             HealthDetections.health_status(Repo.reload!(product))
  end

  test "drops a choice a kind can't be", %{conn: conn, org: org, product: product} do
    conn
    |> visit(settings_path(org, product))
    # A browser can send what the select doesn't offer.
    |> unwrap(
      &(&1
        |> element("#health-status-form")
        |> render_change(%{"health_status" => %{"threshold_alert" => "none"}}))
    )
    |> refute_has("#health-status-unsaved")

    assert %Product{health_status: %HealthStatusSettings{threshold_alert: :unhealthy}} = Repo.reload!(product)
  end

  test "a viewer only reads it", %{org: org, product: product} do
    viewer = Fixtures.user_fixture()
    {:ok, _} = Accounts.add_org_user(org, viewer, %{role: :view})

    session =
      viewer
      |> signed_in_conn()
      |> visit(settings_path(org, product))
      |> assert_has("#health-status-flapping-level[disabled]")
      |> refute_has("#health-status-save")

    Process.flag(:trap_exit, true)

    assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
             catch_exit(
               unwrap(
                 session,
                 &(&1 |> element("#health-status-form") |> render_submit(%{"health_status" => %{"flapping" => "none"}}))
               )
             )

    assert HealthDetections.health_status(Repo.reload!(product)) == %HealthStatusSettings{}
  end
end
