defmodule NervesHubWeb.Live.Product.AnomaliesOtherDetectorTest do
  # Changes `:basic_anomaly_detector`, which the whole node reads, so it can't
  # run beside other tests.
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Products.Product
  alias NervesHub.Repo

  setup %{product: product} do
    previous = Application.fetch_env(:nerves_hub, :basic_anomaly_detector)

    on_exit(fn ->
      case previous do
        {:ok, setting} -> Application.put_env(:nerves_hub, :basic_anomaly_detector, setting)
        :error -> Application.delete_env(:nerves_hub, :basic_anomaly_detector)
      end
    end)

    Application.put_env(:nerves_hub, :basic_anomaly_detector, false)

    %{product: product |> Product.anomalies_changeset(:on) |> Repo.update!()}
  end

  test "the Settings tab gives no timings when another detector raises the product's anomalies", context do
    %{conn: conn, org: org, product: product} = context

    conn
    |> visit("/org/#{org.name}/#{product.name}/anomalies?tab=settings")
    |> unwrap(&render_async/1)
    |> assert_has("#anomaly-settings", text: "Each device is judged against its own usual range of each metric below.")
    |> refute_has("#anomaly-settings", text: "learned from its last")
    |> assert_has("#anomalies-how", text: "suspected after a short time past its usual range")
    |> assert_has("#anomalies-how", text: "confirmed once it has stayed out long enough")
    |> assert_has("#anomalies-how", text: "A metric a device doesn’t report isn’t judged on that device.")
    |> refute_has("#anomalies-how", text: "minutes")
    |> refute_has("#anomalies-how", text: "hours")
  end
end
