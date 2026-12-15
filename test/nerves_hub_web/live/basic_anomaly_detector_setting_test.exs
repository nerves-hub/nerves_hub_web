defmodule NervesHubWeb.Live.BasicAnomalyDetectorSettingTest do
  # Changes `:basic_anomaly_detector`, which the whole node reads, so it can't
  # run beside other tests.
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Anomalies

  setup do
    previous = Application.fetch_env(:nerves_hub, :basic_anomaly_detector)

    on_exit(fn ->
      case previous do
        {:ok, setting} -> Application.put_env(:nerves_hub, :basic_anomaly_detector, setting)
        :error -> Application.delete_env(:nerves_hub, :basic_anomaly_detector)
      end
    end)
  end

  describe "a product's Anomalies Settings tab" do
    test "gives the basic detector's timings where it raises anomalies", %{conn: conn, org: org, product: product} do
      {:ok, product} = Anomalies.switch(product, :on)
      Application.put_env(:nerves_hub, :basic_anomaly_detector, true)

      conn
      |> visit("/org/#{org.name}/#{product.name}/health?tab=settings&section=anomalies")
      |> unwrap(&render_async/1)
      |> assert_has("#anomaly-settings", text: "learned from its last 7 days")
      |> assert_has("#anomalies-how", text: "suspected after 45 minutes")
      |> assert_has("#anomalies-how", text: "confirmed after 12 hours")
      |> assert_has("#anomaly-settings", text: "Saving works out new usual ranges straight away")
      |> unwrap(&(&1 |> element("#anomaly-metric-4 button[aria-label='Remove Disk']") |> render_click()))
      |> unwrap(&(&1 |> form("#anomaly-metrics") |> render_submit()))
      |> assert_has("#anomaly-metrics-confirm",
        text: "Nothing new is suspected until they’re ready, usually within a few minutes."
      )
    end

    # Another detector in the cluster raises them there, with timings of its own.
    test "gives no timings where the basic detector is off", %{conn: conn, org: org, product: product} do
      {:ok, product} = Anomalies.switch(product, :on)
      Application.put_env(:nerves_hub, :basic_anomaly_detector, false)

      conn
      |> visit("/org/#{org.name}/#{product.name}/health?tab=settings&section=anomalies")
      |> unwrap(&render_async/1)
      |> assert_has("#anomaly-settings",
        text: "Each device is judged against its own usual range of each metric below."
      )
      |> refute_has("#anomaly-settings", text: "learned from its last")
      |> assert_has("#anomalies-how", text: "suspected after a short time past its usual range")
      |> assert_has("#anomalies-how", text: "confirmed once it has stayed out long enough")
      |> assert_has("#anomalies-how", text: "A metric a device doesn’t report isn’t judged on that device.")
      |> refute_has("#anomalies-how", text: "minutes")
      |> refute_has("#anomalies-how", text: "hours")
      |> refute_has("#anomalies-how", text: "days")
      |> assert_has("#anomaly-settings",
        text: "Saving has new usual ranges worked out, and nothing is judged until they’re ready."
      )
      |> refute_has("#anomaly-settings", text: "straight away")
      |> unwrap(&(&1 |> element("#anomaly-metric-4 button[aria-label='Remove Disk']") |> render_click()))
      |> unwrap(&(&1 |> form("#anomaly-metrics") |> render_submit()))
      |> assert_has("#anomaly-metrics-confirm", text: "Nothing new is suspected until they’re ready.")
      |> refute_has("#anomaly-metrics-confirm", text: "minutes")
    end
  end
end
