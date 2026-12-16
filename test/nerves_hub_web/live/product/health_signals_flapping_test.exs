defmodule NervesHubWeb.Live.Product.HealthSignalsFlappingTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Accounts
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.FlappingSettings
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  defp page_path(org, product, query \\ ""), do: "/org/#{org.name}/#{product.name}/health#{query}"

  defp member(org, attrs) do
    user = Fixtures.user_fixture()
    {:ok, _} = Accounts.add_org_user(org, user, attrs)
    user
  end

  defp suspected(device, attrs) do
    Fixtures.flapping_detection_fixture(
      device,
      Map.merge(
        %{stage: :suspected, confirmed_at: nil, detected_at: DateTime.add(DateTime.utc_now(:second), -600)},
        attrs
      )
    )
  end

  defp ended(device, attrs) do
    Fixtures.flapping_detection_fixture(
      device,
      Map.merge(%{ended_at: DateTime.add(DateTime.utc_now(:second), -3_600)}, attrs)
    )
  end

  describe "the Flapping connections tab" do
    test "lists the open ones, confirmed first", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware,
      device: device
    } do
      second = Fixtures.device_fixture(org, product, firmware)
      confirmed = Fixtures.flapping_detection_fixture(device)
      not_yet = suspected(second, %{metadata: %{"drops" => [], "interface" => "cellular"}})

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices")
      |> assert_has("#nav-health-signals", text: "2 open")
      |> visit(page_path(org, product, "?tab=flapping"))
      |> assert_has("#signal-tab-flapping[aria-current=page]", text: "2")
      |> assert_has("#flapping-summary", text: "1 confirmed · 1 suspected")
      |> assert_has("#flapping-#{confirmed.id}", text: device.identifier)
      |> assert_has("#flapping-#{confirmed.id}", text: "Confirmed")
      |> assert_has("#flapping-#{confirmed.id}", text: "5 drops in 2 h")
      |> assert_has("#flapping-#{confirmed.id}", text: "usually 1 a day")
      |> assert_has("#flapping-#{confirmed.id}", text: "Wi-Fi")
      |> assert_has("#flapping-not-confirmed", text: "confirmed if still dropping 90 minutes after the third drop")
      |> assert_has("#flapping-#{not_yet.id}", text: "Suspected")
      |> assert_has("#flapping-#{not_yet.id}", text: "confirms at")
      |> assert_has("#flapping-#{not_yet.id}", text: "Cellular")
      |> assert_has("#signal-tab-flapping", text: "2")
    end

    test "sits after the Overview and History with anomalies and outliers off", %{
      conn: conn,
      org: org,
      product: product
    } do
      product = product |> Ecto.Changeset.change(outliers_enabled: false) |> Repo.update!()

      conn
      |> visit(page_path(org, product))
      |> assert_has("#signal-tab-overview[aria-current=page]")
      |> assert_has("#signal-tab-history")
      |> refute_has("#signal-tab-anomalies")
      |> refute_has("#signal-tab-outliers")
      |> click_link("#signal-tab-flapping", "Flapping connections")
      |> assert_has("#flapping-none-open", text: "No device is flapping")
    end

    test "narrows to one connection type", %{conn: conn, org: org, product: product, firmware: firmware, device: device} do
      on_wifi = Fixtures.flapping_detection_fixture(device)

      on_cellular =
        Fixtures.flapping_detection_fixture(Fixtures.device_fixture(org, product, firmware), %{
          metadata: %{"drops" => [], "interface" => "cellular"}
        })

      conn
      |> visit(page_path(org, product, "?tab=flapping"))
      |> select("Connection type", option: "Cellular (1)", exact: false)
      |> assert_path(page_path(org, product), query_params: %{tab: "flapping", interface: "cellular"})
      |> assert_has("#flapping-#{on_cellular.id}")
      |> refute_has("#flapping-#{on_wifi.id}")
    end

    test "shows the ones that ended in the last day, and every one in 30 days in Ended", context do
      %{conn: conn, org: org, product: product, firmware: firmware, device: device} = context
      recovered = ended(device, %{end_reason: :recovered})
      never = ended(Fixtures.device_fixture(org, product, firmware), %{end_reason: :recovered, stage: :suspected})

      last_week =
        ended(Fixtures.device_fixture(org, product, firmware), %{
          end_reason: :dismissed,
          feedback: :expected,
          note: "Swapping the antenna",
          ended_at: DateTime.add(DateTime.utc_now(:second), -5, :day)
        })

      conn
      |> visit(page_path(org, product, "?tab=flapping"))
      |> assert_has("#flapping-recent", text: "2 of 3 in 30 days")
      |> assert_has("#flapping-#{recovered.id}", text: "Recovered")
      |> assert_has("#flapping-#{recovered.id}", text: "held on 2 h")
      |> assert_has("#flapping-#{never.id}", text: "Ended, suspected")
      |> assert_has("#flapping-#{never.id}", text: "never confirmed")
      |> refute_has("#flapping-#{last_week.id}")
      |> click_link("#flapping-all-ended", "All ended")
      |> assert_path(page_path(org, product), query_params: %{tab: "flapping_ended"})
      |> assert_has("#flapping-view-ended[aria-current]")
      |> assert_has("#flapping-#{last_week.id}", text: "Dismissed")
      |> assert_has("#flapping-#{last_week.id}", text: "Expected change")
      |> assert_has("#flapping-#{last_week.id}", text: "“Swapping the antenna”")
      |> assert_has("#flapping-#{recovered.id}")
    end

    test "dismisses one with a note", %{conn: conn, user: user, org: org, product: product, device: device} do
      detection = Fixtures.flapping_detection_fixture(device)

      conn
      |> visit(page_path(org, product, "?tab=flapping"))
      |> click_button("#flapping-#{detection.id}-dismiss", "Dismiss")
      |> assert_has("#flapping-dismiss", text: "Flapping connection on #{device.identifier}")
      |> assert_has("#flapping-dismiss", text: "Not looked at again until it holds a connection for 2 hours.")
      |> within("#flapping-dismiss-form", fn session ->
        session
        |> choose("Not a problem", exact: false)
        |> fill_in("Note", with: "Router rebooting")
      end)
      |> click_button("#flapping-dismiss button[type=submit]", "Dismiss")
      |> assert_has("div", text: "Flapping connection dismissed.")
      |> refute_has("#flapping-open #flapping-#{detection.id}")
      |> assert_has("#flapping-recent #flapping-#{detection.id}", text: "Not a problem")

      assert %Detection{
               end_reason: :dismissed,
               feedback: :not_a_problem,
               note: "Router rebooting",
               feedback_by_id: user_id
             } =
               Repo.reload!(detection)

      assert user_id == user.id
    end

    test "a viewer reads them but can't dismiss one", %{org: org, product: product, device: device} do
      detection = Fixtures.flapping_detection_fixture(device)
      viewer = member(org, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit(page_path(org, product, "?tab=flapping"))
        |> assert_has("#flapping-#{detection.id}")
        |> refute_has("#flapping-#{detection.id}-dismiss")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(unwrap(session, &render_click(&1, "flapping-dismiss-open", %{"id" => "#{detection.id}"})))

      assert %Detection{ended_at: nil} = Repo.reload!(detection)
    end

    test "a member limited to tagged devices sees only theirs", context do
      %{org: org, product: product, firmware: firmware, device: untagged} = context
      tagged = Fixtures.device_fixture(org, product, firmware, %{tags: ["support"]})
      hidden = Fixtures.flapping_detection_fixture(untagged)
      shown = Fixtures.flapping_detection_fixture(tagged)
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      limited = member(org, %{org_role_id: role.id})

      limited
      |> signed_in_conn()
      |> visit(page_path(org, product, "?tab=flapping"))
      |> assert_has("#flapping-#{shown.id}")
      |> refute_has("#flapping-#{hidden.id}")
      |> assert_has("#flapping-summary", text: "1 confirmed")
    end

    test "says when flapping connections are off", %{conn: conn, user: user, org: org, product: product} do
      {:ok, product} = HealthDetections.save_flapping(product, %{enabled: false}, user)

      conn
      |> visit(page_path(org, product, "?tab=flapping"))
      |> assert_has("#flapping-off", text: "Flapping connections are off for this product")
      |> click_link("#flapping-off a", "Go to Settings")
      |> assert_path(page_path(org, product), query_params: %{tab: "settings", section: "flapping"})
    end
  end

  describe "the settings" do
    defp settings_path(org, product), do: page_path(org, product, "?tab=settings&section=flapping")

    defp change(session, attrs) do
      unwrap(session, &(&1 |> form("#flapping-settings-form", %{"flapping" => attrs}) |> render_change()))
    end

    defp save(session), do: unwrap(session, &(&1 |> form("#flapping-settings-form") |> render_submit()))

    test "are where the Settings tab opens", %{conn: conn, org: org, product: product} do
      conn
      |> visit(page_path(org, product, "?tab=flapping"))
      |> click_link("#flapping-settings-link", "Settings")
      |> assert_has("#settings-section-flapping[aria-current=page]", text: "On")
      |> assert_has("#flapping-settings", text: "Look for flapping connections")
      |> assert_has("#flapping-settings", text: "Defaults: 3 in 1 hour · 90 minutes · 2 hours")
      |> refute_has("#flapping-settings", text: "Turning it off ends")
    end

    test "a member who may changes the numbers", %{conn: conn, org: org, product: product} do
      conn
      |> visit(settings_path(org, product))
      |> change(%{"drops" => "4", "window_minutes" => "30"})
      |> assert_has("#flapping-unsaved", text: "2 unsaved changes")
      |> assert_has("#flapping-rule-drops", text: "was 3, 1 hour")
      |> save()
      |> assert_has("div", text: "Saved. Devices are judged with the new numbers from the next check.")
      |> refute_has("#flapping-unsaved")

      assert %FlappingSettings{drops: 4, window_minutes: 30, confirm_minutes: 90} = Repo.reload!(product).flapping
    end

    test "refuses a number out of its range", %{conn: conn, org: org, product: product} do
      conn
      |> visit(settings_path(org, product))
      |> change(%{"hold_hours" => "100"})
      |> assert_has("#flapping-rule-hold_hours", text: "must be less than or equal to 48")
      |> save()

      assert %FlappingSettings{hold_hours: 2} = Repo.reload!(product).flapping
    end

    test "turning them off asks first and ends the open ones", %{conn: conn, org: org, product: product, device: device} do
      open = Fixtures.flapping_detection_fixture(device)

      conn
      |> visit(settings_path(org, product))
      |> assert_has("#flapping-settings", text: "Turning it off ends the open detection.")
      |> change(%{"enabled" => "false"})
      |> save()
      |> assert_has("#flapping-off-confirm", text: "and the open detection ends")
      |> click_button("#flapping-off-confirm-save", "Turn off")
      |> assert_has("div", text: "Saved. Flapping connections are off for this product.")
      |> assert_has("#settings-section-flapping", text: "Off")

      assert %Product{flapping: %FlappingSettings{enabled: false}} = Repo.reload!(product)
      assert %Detection{end_reason: :switched_off} = Repo.reload!(open)
    end

    test "a viewer only reads them", %{org: org, product: product} do
      viewer = member(org, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit(settings_path(org, product))
        |> assert_has("#flapping-drops[disabled]")
        |> refute_has("#flapping-save")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(
                 unwrap(
                   session,
                   &(&1 |> element("#flapping-settings-form") |> render_submit(%{"flapping" => %{"drops" => "5"}}))
                 )
               )

      assert %FlappingSettings{drops: 3} = Repo.reload!(product).flapping
    end

    test "count what the numbers would have caught last week", %{conn: conn, org: org, product: product, device: device} do
      now = DateTime.utc_now()

      # Three drops within an hour a day ago, and no more.
      for minutes <- [1_500, 1_480, 1_460] do
        at = now |> DateTime.add(-minutes, :minute) |> DateTime.truncate(:second) |> Map.put(:microsecond, {0, 6})
        Fixtures.connection_history_fixture(device, DateTime.add(at, -1, :minute), at, network_interface: "wifi")
      end

      conn
      |> visit(settings_path(org, product))
      |> unwrap(&render_async/1)
      |> assert_has("#flapping-last-week-suspected", text: "1")
      |> assert_has("#flapping-last-week-confirmed", text: "0")
      |> change(%{"drops" => "4"})
      |> unwrap(&render_async/1)
      |> assert_has("#flapping-last-week-suspected", text: "was 1")
    end

    # Turning it off ends the open ones on every device, not only theirs.
    test "a member limited to tagged devices gets no counts", %{org: org, product: product, device: device} do
      Fixtures.flapping_detection_fixture(device)
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      limited = member(org, %{org_role_id: role.id})

      limited
      |> signed_in_conn()
      |> visit(settings_path(org, product))
      |> assert_has("#flapping-settings", text: "Turning it off ends every open detection.")
      |> refute_has("#flapping-last-week")
    end
  end
end
