defmodule NervesHubWeb.Live.AnomaliesEnabledSettingTest do
  # Changes `:anomalies_enabled`, which the whole node reads, so it can't run
  # beside other tests.
  use NervesHubWeb.ConnCase.Browser, async: false
  use Mimic

  alias NervesHub.Anomalies
  alias NervesHub.Repo

  setup do
    previous = Application.fetch_env(:nerves_hub, :anomalies_enabled)

    on_exit(fn ->
      case previous do
        {:ok, setting} -> Application.put_env(:nerves_hub, :anomalies_enabled, setting)
        :error -> Application.delete_env(:nerves_hub, :anomalies_enabled)
      end
    end)
  end

  defp turn_off(), do: Application.put_env(:nerves_hub, :anomalies_enabled, false)

  describe "a product's pages, with anomalies off for the instance" do
    test "list no anomalies, and no outliers once those are off too", %{
      conn: conn,
      org: org,
      product: product
    } do
      {:ok, product} = Anomalies.switch(product, :on)
      turn_off()
      # Flapping connections would show a section of the Settings tab.
      stub(NervesHub.HealthDetections, :available?, fn -> false end)

      conn
      |> visit("/org/#{org.name}/#{product.name}/health?tab=detections")
      |> assert_has("#detection-kind-outlier")
      |> refute_has("#detection-kind-anomaly")
      |> visit("/org/#{org.name}/#{product.name}/health?tab=settings&section=anomalies")
      |> assert_has("#settings-section-health_status[aria-current=page]")
      |> refute_has("#settings-section-anomalies")
      |> refute_has("#settings-section-flapping")
      |> refute_has("#anomaly-settings")

      product |> Ecto.Changeset.change(outliers_enabled: false) |> Repo.update!()

      conn
      |> visit("/org/#{org.name}/#{product.name}/health?tab=open")
      |> assert_has("#signal-tab-detections[aria-current=page]")
      |> refute_has("#detection-kinds [aria-pressed=true]")
      |> refute_has("#detection-kind-anomaly")
      |> refute_has("#detection-kind-outlier")
      |> visit("/org/#{org.name}/#{product.name}/devices")
      |> refute_has("#nav-health-signals", text: "open")
    end
  end

  describe "the Anomalies section's switch, without analytics" do
    setup do
      previous = Application.fetch_env(:nerves_hub, :analytics_enabled)

      on_exit(fn ->
        case previous do
          {:ok, setting} -> Application.put_env(:nerves_hub, :analytics_enabled, setting)
          :error -> Application.delete_env(:nerves_hub, :analytics_enabled)
        end
      end)
    end

    test "is turned off, says why, and ignores a change", %{conn: conn, org: org, product: product} do
      Application.put_env(:nerves_hub, :analytics_enabled, false)

      conn
      |> visit("/org/#{org.name}/#{product.name}/health?tab=settings&section=anomalies")
      |> assert_has("#anomalies-needs-analytics", text: "Needs analytics, which isn't enabled for your platform.")
      |> assert_has("#anomalies-on[disabled]")
      |> refute_has("#anomalies-watch")
      # A browser can send the event anyway.
      |> unwrap(&(&1 |> element("#anomalies-switch-form") |> render_change(%{"anomalies" => %{"on" => "true"}})))
      |> refute_has("#anomalies-on[checked]")
      |> refute_has("#anomaly-metrics-save")

      assert Repo.reload!(product).anomalies == :off
    end
  end

  describe "/status/anomalies, with anomalies off for the instance" do
    setup %{user: user} do
      %{user: user |> Ecto.Changeset.change(server_role: :admin) |> Repo.update!()}
    end

    test "says so, and puts nothing in preview", %{conn: conn, product: product} do
      turn_off()

      conn
      |> visit("/status/anomalies?product=#{product.id}")
      |> assert_has("#anomalies-disabled", text: "Anomalies are off for this platform")
      |> assert_has("#anomalies-mode", text: "Off")
      |> refute_has("#anomalies-preview")
      |> unwrap(&render_click(&1, "set-mode", %{"mode" => "preview"}))
      |> assert_has("div", text: "Anomalies are off for this platform, so nothing can be put in preview.")

      assert Repo.reload(product).anomalies == :off
    end

    test "still takes a product out of preview", %{conn: conn, product: product} do
      {:ok, product} = Anomalies.set_preview(product, :preview)
      turn_off()

      conn
      |> visit("/status/anomalies?product=#{product.id}")
      |> click_button("Take out of preview")
      |> assert_has("#anomalies-mode", text: "Off")

      assert Repo.reload(product).anomalies == :off
    end
  end
end
