defmodule NervesHubWeb.Live.Devices.Show.FirmwareHistoryTabTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Devices.DeviceFirmwares
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Fixtures
  alias NervesHub.Repo

  defp install(device, attrs \\ %{}) do
    metadata = Map.merge(Map.from_struct(device.firmware_metadata), attrs)
    {:ok, install} = DeviceFirmwares.add_reported_firmware(device, metadata, :validated, false)
    install
  end

  defp failures(device, count, opts) do
    for minutes <- 1..count do
      at = DateTime.add(DateTime.utc_now(), minutes - count - 60, :minute)
      Fixtures.update_attempt(device, :failed, Keyword.merge([started_at: at, ended_at: at], opts))
    end
  end

  defp tab(org, product, device), do: ~p"/org/#{org}/#{product}/devices/#{device}/firmware_history"

  test "a device with no history", %{conn: conn, org: org, product: product, device: device} do
    conn
    |> visit(tab(org, product, device))
    |> assert_has("span", text: "No firmware reported and no updates sent yet.")
    |> assert_has("span", text: "No failures in a row")
  end

  test "lists the firmware the device reported", %{conn: conn, org: org, product: product, device: device} do
    first = install(device)
    other = install(device, %{uuid: Ecto.UUID.generate(), version: "0.2.0"})

    conn
    |> visit(tab(org, product, device))
    |> assert_has("#install-#{first.id}", text: "First reported #{device.firmware_metadata.version}")
    |> assert_has("#install-#{first.id} a", text: String.slice(device.firmware_metadata.uuid, 0..7))
    |> assert_has("#install-#{first.id}", text: "Validated")
    |> assert_has("#install-#{other.id}", text: "Started running 0.2.0")
    |> assert_has("#install-#{other.id} span[title$=\"isn't uploaded to this product\"]")
  end

  test "shows the firmware an update installed inside it", %{
    conn: conn,
    org: org,
    product: product,
    device: device,
    firmware: firmware,
    deployment_group: deployment_group
  } do
    attempt = Fixtures.update_attempt(device, :succeeded, firmware: firmware, deployment_group: deployment_group)
    install = install(device)
    Repo.update!(Ecto.Changeset.change(install, update_id: attempt.uuid))

    conn
    |> visit(tab(org, product, device))
    |> assert_has("#attempt-#{attempt.id}", text: "Updated to #{firmware.version}")
    |> assert_has("#attempt-#{attempt.id} a", text: deployment_group.name)
    |> assert_has("#attempt-#{attempt.id}", text: "Installed")
    |> assert_has("#attempt-#{attempt.id}", text: "Running now")
    |> refute_has("#install-#{install.id}")
  end

  test "shows how far an update in progress has got", %{
    conn: conn,
    org: org,
    product: product,
    device: device,
    firmware: firmware
  } do
    attempt =
      Repo.insert!(%DeviceUpdateAttempt{
        device_id: device.id,
        product_id: device.product_id,
        firmware_id: firmware.id,
        firmware_uuid: firmware.uuid,
        status: :downloading,
        progress: 42
      })

    conn
    |> visit(tab(org, product, device))
    |> assert_has("#attempt-#{attempt.id}", text: "Updating to #{firmware.version}")
    |> assert_has("#attempt-#{attempt.id}", text: "Downloading · 42%")
  end

  test "reads the timeline again once an update moves on", %{
    conn: conn,
    org: org,
    product: product,
    device: device,
    firmware: firmware
  } do
    {:ok, view, _html} = live(conn, tab(org, product, device))

    attempt = Fixtures.update_attempt(device, :failed, firmware: firmware, reason: "disk full")
    send(view.pid, :refresh_firmware_history)

    assert render(view) =~ "disk full"
    assert has_element?(view, "#attempt-#{attempt.id}", "Couldn't update to")
  end

  describe "runs" do
    test "sums up failures in a row and lists them on request", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      [_, _, last] = failures(device, 3, firmware: firmware, reason: "disk full")
      Repo.update!(Ecto.Changeset.change(device, consecutive_failed_updates: 3))

      conn
      |> visit(tab(org, product, device))
      |> assert_has("span", text: "3 failures in a row")
      |> assert_has("#run-#{last.id}", text: "Couldn't update to #{firmware.version}, 3 times")
      |> assert_has("#run-#{last.id}", text: "Failed 3")
      |> assert_has("#run-#{last.id} button[phx-click=filter-run]", text: "disk full")
      |> refute_has("[data-run-attempt]")
      |> click_button("Show all 3 attempts")
      |> assert_has("#run-#{last.id}-attempts [data-run-attempt]", count: 3)
      |> assert_has("#run-#{last.id}-attempts", text: "Showing 3 of 3")
      |> click_button("Hide attempts")
      |> refute_has("[data-run-attempt]")
    end

    test "filters a run's attempts by why they ended", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      failures(device, 2, firmware: firmware, reason: "disk full")
      [_, last] = failures(device, 2, firmware: firmware)

      conn
      |> visit(tab(org, product, device))
      |> unwrap(fn view ->
        view
        |> element(~s(#run-#{last.id} button[phx-click="filter-run"]), "disk full")
        |> render_click()
      end)
      |> assert_has("#run-#{last.id}-attempts [data-run-attempt]", count: 2)
      |> assert_has("#run-#{last.id}-attempts", text: "Showing 2 of 2")
      |> assert_has(~s(#run-#{last.id} button[aria-pressed="true"]), text: "disk full")
      |> click_button("Show every attempt")
      |> assert_has("#run-#{last.id}-attempts [data-run-attempt]", count: 4)
    end

    test "lists a long run 25 attempts at a time", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      attempts = failures(device, 30, firmware: firmware)
      last = List.last(attempts)

      conn
      |> visit(tab(org, product, device))
      |> click_button("Show all 30 attempts")
      |> assert_has("#run-#{last.id}-attempts [data-run-attempt]", count: 25)
      |> click_button("Show 5 more")
      |> assert_has("#run-#{last.id}-attempts [data-run-attempt]", count: 30)
      |> assert_has("#run-#{last.id}-attempts", text: "Showing 30 of 30")
    end
  end

  describe "pagination" do
    setup %{device: device} do
      for _ <- 1..30, do: install(device, %{uuid: Ecto.UUID.generate()})
      :ok
    end

    test "pages with URL parameters", %{conn: conn, org: org, product: product, device: device} do
      conn
      |> visit(tab(org, product, device))
      |> assert_has("li[id^=install-]", count: 25)
      |> assert_has("button[phx-value-page=\"2\"]")

      conn
      |> visit(~p"/org/#{org}/#{product}/devices/#{device}/firmware_history?page_number=2&page_size=25")
      |> assert_has("li[id^=install-]", count: 5)
      |> assert_has("button[phx-value-page=\"1\"]")

      conn
      |> visit(~p"/org/#{org}/#{product}/devices/#{device}/firmware_history?page_number=1&page_size=10")
      |> assert_has("li[id^=install-]", count: 10)
      |> assert_has("button[phx-value-page=\"3\"]")
    end

    test "changing page puts it in the URL", %{conn: conn, org: org, product: product, device: device} do
      {:ok, view, _html} = live(conn, tab(org, product, device))

      view
      |> element(~s(button[phx-click="paginate"][phx-value-page="2"]), "2")
      |> render_click()

      assert_patch(view, ~p"/org/#{org}/#{product}/devices/#{device}/firmware_history?page_number=2&page_size=25")
    end

    test "changing page size puts it in the URL", %{conn: conn, org: org, product: product, device: device} do
      {:ok, view, _html} = live(conn, tab(org, product, device))

      view
      |> form("#firmware-history-pager-page-size", %{"page-size" => "50"})
      |> render_change()

      assert_patch(view, ~p"/org/#{org}/#{product}/devices/#{device}/firmware_history?page_number=1&page_size=50")
    end
  end
end
