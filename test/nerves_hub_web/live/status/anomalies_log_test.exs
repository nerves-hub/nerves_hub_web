defmodule NervesHubWeb.Live.Status.AnomaliesLogTest do
  # Not async: it raises the log level for every process while it runs.
  use NervesHubWeb.ConnCase.Browser, async: false

  import ExUnit.CaptureLog

  alias NervesHub.Repo

  setup %{user: user} do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    %{user: user |> Ecto.Changeset.change(server_role: :admin) |> Repo.update!()}
  end

  test "logs which server admin changed a product's mode", %{conn: conn, user: user, product: product} do
    log =
      capture_log([level: :info, metadata: [:user_id, :product_id, :anomalies]], fn ->
        conn
        |> visit("/status/anomalies?product=#{product.id}")
        |> click_button("Put in preview")
        |> assert_has("#anomalies-mode", text: "In preview")
      end)

    assert log =~ "A server admin changed a product's anomalies mode"
    assert log =~ "user_id=#{user.id}"
    assert log =~ "product_id=#{product.id}"
    assert log =~ "anomalies=preview"
  end
end
