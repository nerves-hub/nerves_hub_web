defmodule NervesHubWeb.Live.Devices.Show.FirmwareHistoryTabTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Accounts
  alias NervesHub.Devices.DeviceFirmwares
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.Repo
  alias Phoenix.Socket.Broadcast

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

  defp in_progress(device, firmware, status, progress) do
    Repo.insert!(%DeviceUpdateAttempt{
      device_id: device.id,
      product_id: device.product_id,
      firmware_id: firmware.id,
      firmware_uuid: firmware.uuid,
      status: status,
      progress: progress
    })
  end

  defp end_attempt(attempt, outcome, opts \\ []) do
    Repo.update!(Ecto.Changeset.change(attempt, DeviceUpdateAttempt.end_changes(outcome, opts)))
  end

  defp broadcast(view, device, event, payload) do
    send(view.pid, %Broadcast{topic: "device:#{device.id}", event: event, payload: payload})
  end

  # Traces the messages the page receives, so a test can wait for the timeline
  # to be read again rather than send the message itself.
  defp trace_refreshes(view) do
    _ = :erlang.trace(view.pid, true, [:receive])
    view
  end

  defp refresh_scheduled?(view), do: :sys.get_state(view.pid).socket.assigns.history_refresh_scheduled

  test "shows an empty state for a device with no history", %{conn: conn, org: org, product: product, device: device} do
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
    attempt = in_progress(device, firmware, :downloading, 42)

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
    attempt = in_progress(device, firmware, :downloading, 42)
    {:ok, view, _html} = live(conn, tab(org, product, device))
    trace_refreshes(view)

    end_attempt(attempt, :failed, reason: "disk full")

    broadcast(view, device, "firmware_update_progress", %{"stage" => "failed"})

    assert_receive {:trace, _pid, :receive, :refresh_firmware_history}, 2_000
    assert has_element?(view, "#attempt-#{attempt.id}", "Couldn't update to")
    assert render(view) =~ "disk full"
  end

  test "reads the timeline again once the device comes back online, as an update it took ends then", %{
    conn: conn,
    org: org,
    product: product,
    device: device,
    firmware: firmware
  } do
    attempt = in_progress(device, firmware, :completed, 100)
    {:ok, view, _html} = live(conn, tab(org, product, device))
    trace_refreshes(view)

    end_attempt(attempt, :succeeded)

    broadcast(view, device, "connection:change", %{status: "online"})

    assert_receive {:trace, _pid, :receive, :refresh_firmware_history}, 2_000
    assert has_element?(view, "#attempt-#{attempt.id}", "Updated to #{firmware.version}")
  end

  test "progress the timeline shows only moves its bar, and a burst of stages reads it once", %{
    conn: conn,
    org: org,
    product: product,
    device: device,
    firmware: firmware
  } do
    attempt = in_progress(device, firmware, :downloading, 10)
    {:ok, view, _html} = live(conn, tab(org, product, device))
    trace_refreshes(view)

    broadcast(view, device, "firmware_update_progress", %{"stage" => "downloading", "progress" => 20})
    refute refresh_scheduled?(view)
    assert has_element?(view, "#attempt-#{attempt.id}", "Downloading · 20%")

    for stage <- ~w(completed failed ignored) do
      broadcast(view, device, "firmware_update_progress", %{"stage" => stage})
    end

    assert refresh_scheduled?(view)
    assert_receive {:trace, _pid, :receive, :refresh_firmware_history}, 2_000
    refute_receive {:trace, _pid, :receive, :refresh_firmware_history}, 200
    refute refresh_scheduled?(view)
  end

  test "reads the timeline again for progress on an update it doesn't show yet", %{
    conn: conn,
    org: org,
    product: product,
    device: device,
    firmware: firmware
  } do
    {:ok, view, _html} = live(conn, tab(org, product, device))
    trace_refreshes(view)

    attempt = in_progress(device, firmware, :downloading, 10)
    broadcast(view, device, "firmware_update_progress", %{"stage" => "downloading", "progress" => 10})

    assert_receive {:trace, _pid, :receive, :refresh_firmware_history}, 2_000
    assert has_element?(view, "#attempt-#{attempt.id}", "Updating to #{firmware.version}")
  end

  describe "runs" do
    test "sums up failures in a row and lists them on request", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      [first, _, _] = failures(device, 3, firmware: firmware, reason: "disk full")
      Repo.update!(Ecto.Changeset.change(device, consecutive_failed_updates: 3))

      conn
      |> visit(tab(org, product, device))
      |> assert_has("span", text: "3 failures in a row")
      |> assert_has("#run-#{first.id}", text: "Couldn't update to #{firmware.version}, 3 times")
      |> assert_has("#run-#{first.id}", text: "Failed 3")
      |> assert_has("#run-#{first.id} button[phx-click=filter-run]", text: "disk full")
      |> refute_has("[data-run-attempt]")
      |> click_button("Show all 3 attempts")
      |> assert_has("#run-#{first.id}-attempts [data-run-attempt]", count: 3)
      |> assert_has("#run-#{first.id}-attempts", text: "Showing 3 of 3")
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
      [first, _] = failures(device, 2, firmware: firmware, reason: "disk full")
      failures(device, 2, firmware: firmware)

      conn
      |> visit(tab(org, product, device))
      |> unwrap(fn view ->
        view
        |> element(~s(#run-#{first.id} button[phx-click="filter-run"]), "disk full")
        |> render_click()
      end)
      |> assert_has("#run-#{first.id}-attempts [data-run-attempt]", count: 2)
      |> assert_has("#run-#{first.id}-attempts", text: "Showing 2 of 2")
      |> assert_has(~s(#run-#{first.id} button[aria-pressed="true"]), text: "disk full")
      |> click_button("Show every attempt")
      |> assert_has("#run-#{first.id}-attempts [data-run-attempt]", count: 4)
    end

    test "an open run stays open and filtered as new failures join it", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      failed = fn minutes_ago, opts ->
        at = DateTime.add(DateTime.utc_now(), -minutes_ago, :minute)

        Fixtures.update_attempt(
          device,
          :failed,
          Keyword.merge([firmware: firmware, started_at: at, ended_at: at], opts)
        )
      end

      first = failed.(60, reason: "disk full")
      failed.(50, reason: "disk full")
      for minutes_ago <- [40, 30, 20], do: failed.(minutes_ago, [])

      {:ok, view, _html} = live(conn, tab(org, product, device))

      view
      |> element(~s(#run-#{first.id} button[phx-click="filter-run"]), "disk full")
      |> render_click()

      assert has_element?(view, "#run-#{first.id}-attempts", "Showing 2 of 2")

      # Two more make "disk full" the run's most common reason, which moves it
      # to the top of the list.
      for minutes_ago <- [10, 5], do: failed.(minutes_ago, reason: "disk full")
      send(view.pid, :refresh_firmware_history)

      assert has_element?(view, "#run-#{first.id}-attempts", "Showing 4 of 4")
      assert has_element?(view, ~s(#run-#{first.id} button[aria-pressed="true"]), "disk full")
    end

    test "lists a long run 25 attempts at a time", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      [first | _] = failures(device, 30, firmware: firmware)

      conn
      |> visit(tab(org, product, device))
      |> click_button("Show all 30 attempts")
      |> assert_has("#run-#{first.id}-attempts [data-run-attempt]", count: 25)
      |> click_button("Show 5 more")
      |> assert_has("#run-#{first.id}-attempts [data-run-attempt]", count: 30)
      |> assert_has("#run-#{first.id}-attempts", text: "Showing 30 of 30")
    end
  end

  describe "failing updates" do
    # Three failures to `firmware` an hour ago, and the failing updates
    # detection they confirmed, as the device's Firmware History run shows it.
    defp failing_run(device, firmware, attrs \\ %{}) do
      [first | _] = failures(device, 3, firmware: firmware, reason: "disk full")
      detection = Fixtures.update_failure_detection_fixture(device, Map.put(attrs, :started_at, first.ended_at))

      detection =
        detection
        |> Ecto.Changeset.change(
          metadata: Map.put(detection.metadata, "target", %{"uuid" => firmware.uuid, "version" => firmware.version})
        )
        |> Repo.update!()

      {first, detection}
    end

    test "a confirmed run carries a strip, and Dismiss asks what it was", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      {first, detection} = failing_run(device, firmware)

      conn
      |> visit(tab(org, product, device))
      |> assert_has("#run-#{first.id} #failing-strip-#{detection.id}", text: "Failing updates")
      |> assert_has("#failing-strip-#{detection.id}", text: "confirmed at the 3rd")
      |> assert_has("#failing-strip-#{detection.id}", text: "counting as Warning")
      |> click_button("#failing-strip-#{detection.id}-dismiss", "Dismiss")
      |> assert_has("#failing-dismiss", text: "Failing updates on #{device.identifier}")
      |> assert_has("#failing-dismiss", text: "a sign 3 in a row may be too few")
      |> within("#failing-dismiss-form", fn session ->
        session
        |> choose("Expected change", exact: false)
        |> fill_in("Note", with: "Bench unit")
      end)
      |> click_button("#failing-dismiss button[type=submit]", "Dismiss")
      |> assert_has("[role=alert]", text: "Failing updates dismissed.")
      |> refute_has("#failing-dismiss")
      |> assert_has("#failing-strip-#{detection.id}", text: "dismissed by #{user.name}")
      |> assert_has("#failing-strip-#{detection.id}", text: "Expected change · “Bench unit”")
      |> refute_has("#failing-strip-#{detection.id}-dismiss")

      assert %Detection{end_reason: :dismissed, feedback: :expected, note: "Bench unit"} = Repo.reload!(detection)
    end

    test "an ended one says how it ended", %{conn: conn, org: org, product: product, device: device, firmware: firmware} do
      {_first, detection} = failing_run(device, firmware, %{ended_at: DateTime.utc_now(:second), end_reason: :reset})

      conn
      |> visit(tab(org, product, device))
      |> assert_has("#failing-strip-#{detection.id}", text: "with nothing left to take")
      |> refute_has("#failing-strip-#{detection.id}-dismiss")
    end

    test "a suspected one has no strip", %{conn: conn, org: org, product: product, device: device, firmware: firmware} do
      {first, _detection} = failing_run(device, firmware, %{stage: :suspected, confirmed_at: nil})

      conn
      |> visit(tab(org, product, device))
      |> assert_has("#run-#{first.id}")
      |> refute_has("[id^=failing-strip]")
    end

    test "a viewer sees the strip but can't dismiss it", %{
      org: org,
      product: product,
      device: device,
      firmware: firmware
    } do
      {_first, detection} = failing_run(device, firmware)
      viewer = Fixtures.user_fixture()
      {:ok, _} = Accounts.add_org_user(org, viewer, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit(tab(org, product, device))
        |> assert_has("#failing-strip-#{detection.id}")
        |> refute_has("#failing-strip-#{detection.id}-dismiss")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(unwrap(session, &render_click(&1, "failing-dismiss-open", %{"id" => "#{detection.id}"})))

      assert %Detection{ended_at: nil} = Repo.reload!(detection)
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
