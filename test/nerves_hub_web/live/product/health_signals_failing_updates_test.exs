defmodule NervesHubWeb.Live.Product.HealthSignalsFailingUpdatesTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Accounts
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.UpdateFailureSettings
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  defp page_path(org, product, query \\ ""), do: "/org/#{org.name}/#{product.name}/health#{query}"

  defp member(org, attrs) do
    user = Fixtures.user_fixture()
    {:ok, _} = Accounts.add_org_user(org, user, attrs)
    user
  end

  # A failing updates detection on `device`, failing to reach `firmware`
  # from `group`, its last failure `how` it ended.
  defp failing(device, firmware, group, attrs \\ %{}) do
    {last, attrs} = Map.pop(attrs, :last, %{"how" => "failed"})

    Fixtures.update_failure_detection_fixture(
      device,
      Map.merge(
        %{
          metadata:
            Map.merge(
              %{
                "failures" => [[DateTime.to_unix(DateTime.utc_now()) - 300, last["how"]]],
                "counts" => %{"failed" => 4},
                "target" => %{"uuid" => firmware.uuid, "version" => firmware.version},
                "deployment_id" => group && group.id
              },
              last
            )
        },
        attrs
      )
    )
  end

  defp suspected(device, firmware, group, attrs \\ %{}),
    do: failing(device, firmware, group, Map.merge(%{stage: :suspected, confirmed_at: nil, latest: 1.0}, attrs))

  defp ended(device, firmware, group, attrs) do
    failing(device, firmware, group, Map.merge(%{ended_at: DateTime.add(DateTime.utc_now(:second), -3_600)}, attrs))
  end

  describe "the Failing updates tab" do
    test "lists the open ones, confirmed first", context do
      %{conn: conn, org: org, product: product, firmware: firmware, device: device, deployment_group: group} = context
      second = Fixtures.device_fixture(org, product, firmware)
      confirmed = failing(device, firmware, group, %{last: %{"how" => "expired", "progress" => 62}})
      not_yet = suspected(second, firmware, group)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices")
      |> assert_has("#nav-health-signals", text: "2 open")
      |> visit(page_path(org, product, "?tab=failing"))
      |> assert_has("#signal-tab-failing[aria-current=page]", text: "2")
      |> assert_has("#failing-summary",
        text: "1 confirmed, making 1 device Warning · 1 suspected · all updating to #{firmware.version}"
      )
      |> assert_has("#failing-#{confirmed.id}", text: device.identifier)
      |> assert_has("#failing-#{confirmed.id}", text: "Confirmed")
      |> assert_has("#failing-#{confirmed.id}", text: "4 in a row")
      |> assert_has("#failing-#{confirmed.id}", text: "last: timed out at 62%")
      |> assert_has("#failing-#{confirmed.id}", text: firmware.version)
      |> assert_has("#failing-#{confirmed.id}", text: group.name)
      |> assert_has("#failing-#{confirmed.id}", text: "Warning")
      |> assert_has("#failing-not-confirmed", text: "confirmed at the third failure in a row. A success ends it.")
      |> assert_has("#failing-#{not_yet.id}", text: "Suspected")
      |> assert_has("#failing-#{not_yet.id}", text: "two more confirm it")
      |> assert_has("#failing-#{not_yet.id}", text: "Failed once")
      |> assert_has("#failing-#{not_yet.id}", text: "Not yet")
    end

    test "is there with analytics off and nothing open", %{conn: conn, org: org, product: product} do
      conn
      |> visit(page_path(org, product))
      |> click_link("#signal-tab-failing", "Failing updates")
      |> assert_has("#failing-none-open", text: "No device is failing updates")
    end

    test "narrows to one firmware", context do
      %{conn: conn, org: org, product: product, firmware: firmware, device: device, deployment_group: group} = context
      other = %{uuid: Ecto.UUID.generate(), version: "9.9.9"}
      shown = failing(device, firmware, group)
      hidden = failing(Fixtures.device_fixture(org, product, firmware), other, nil)

      conn
      |> visit(page_path(org, product, "?tab=failing"))
      |> select("Firmware", option: "9.9.9 (1)", exact: false)
      |> assert_path(page_path(org, product), query_params: %{tab: "failing", firmware: other.uuid})
      |> assert_has("#failing-#{hidden.id}", text: "Sent by hand")
      |> refute_has("#failing-#{shown.id}")
    end

    test "groups the open ones by firmware, with how it went in its group", context do
      %{conn: conn, org: org, product: product, firmware: firmware, device: device, deployment_group: group} = context
      second = Fixtures.device_fixture(org, product, firmware)
      third = Fixtures.device_fixture(org, product, firmware)

      fwup =
        failing(device, firmware, group, %{last: %{"how" => "failed", "reason" => "fwup: Unexpected end of input"}})

      reverted = failing(second, firmware, group, %{last: %{"how" => "reverted"}})
      other = failing(third, %{uuid: Ecto.UUID.generate(), version: "9.9.9"}, nil)

      Fixtures.update_attempt(device, :failed, firmware: firmware, deployment_group: group)
      Fixtures.update_attempt(third, :succeeded, firmware: firmware, deployment_group: group)

      conn
      |> visit(page_path(org, product, "?tab=failing"))
      |> assert_has("#failing-group[aria-pressed=false]")
      |> unwrap(&(&1 |> element("#failing-group") |> render_click()))
      |> assert_path(page_path(org, product), query_params: %{tab: "failing", group: "firmware"})
      |> assert_has("#failing-group[aria-pressed=true]")
      |> assert_has("#failing-summary", text: "3 devices failing to reach 2 firmware versions · 3 confirmed")
      |> within("#failing-firmware-0", fn session ->
        session
        |> assert_has("section", text: "Updating to #{firmware.version}")
        |> assert_has("section", text: group.name)
        |> assert_has("section", text: "2 devices failing")
        |> assert_has("section", text: "1 of 2 attempts to send it failed")
        |> assert_has("section", text: "1 device took it, these 2 haven’t")
        |> assert_has("a", text: "Release stats")
        |> assert_has("#failing-#{fwup.id}")
        |> assert_has("#failing-#{reverted.id}", text: "last: reverted")
      end)
      |> assert_has("#failing-firmware-1 #failing-#{other.id}")
      |> unwrap(&(&1 |> element("#failing-firmware-0 button", "Reverted after booting") |> render_click()))
      |> assert_path(page_path(org, product),
        query_params: %{tab: "failing", group: "firmware", last: "#{firmware.uuid}:reverted"}
      )
      |> assert_has("#failing-firmware-0 #failing-#{reverted.id}")
      |> refute_has("#failing-firmware-0 #failing-#{fwup.id}")
      |> assert_has("#failing-firmware-1 #failing-#{other.id}")
      |> unwrap(&(&1 |> element("#failing-firmware-0 button", "Reverted after booting") |> render_click()))
      |> assert_has("#failing-firmware-0 #failing-#{fwup.id}")
    end

    test "shows the ones that ended in the last day, and every one in 30 days in Ended", context do
      %{conn: conn, org: org, product: product, firmware: firmware, device: device, deployment_group: group} = context
      recovered = ended(device, firmware, group, %{end_reason: :recovered})

      last_week =
        ended(Fixtures.device_fixture(org, product, firmware), firmware, group, %{
          end_reason: :dismissed,
          feedback: :expected,
          note: "Bench unit, flashed by hand",
          ended_at: DateTime.add(DateTime.utc_now(:second), -5, :day)
        })

      conn
      |> visit(page_path(org, product, "?tab=failing"))
      |> assert_has("#failing-recent", text: "1 of 2 in 30 days")
      |> assert_has("#failing-#{recovered.id}", text: "Recovered")
      |> assert_has("#failing-#{recovered.id}", text: "took it on the fifth try")
      |> assert_has("#failing-#{recovered.id}", text: "Warning")
      |> refute_has("#failing-#{last_week.id}")
      |> click_link("#failing-all-ended", "All ended")
      |> assert_path(page_path(org, product), query_params: %{tab: "failing_ended"})
      |> assert_has("#failing-view-ended[aria-current]")
      |> assert_has("#failing-#{last_week.id}", text: "Dismissed")
      |> assert_has("#failing-#{last_week.id}", text: "Expected change")
      |> assert_has("#failing-#{last_week.id}", text: "“Bench unit, flashed by hand”")
    end

    test "dismisses one with a note", context do
      %{conn: conn, user: user, org: org, product: product, firmware: firmware, device: device} = context
      group = context.deployment_group

      detection = failing(device, firmware, group)

      conn
      |> visit(page_path(org, product, "?tab=failing"))
      |> click_button("#failing-#{detection.id}-dismiss", "Dismiss")
      |> assert_has("#failing-dismiss", text: "Failing updates on #{device.identifier}")
      |> assert_has("#failing-dismiss", text: "Not looked at again while it’s sent #{firmware.version}.")
      |> assert_has("#failing-dismiss", text: "a sign it may take too few failures in a row to confirm one")
      |> within("#failing-dismiss-form", fn session ->
        session
        |> choose("Expected change", exact: false)
        |> fill_in("Note", with: "Bench unit")
      end)
      |> click_button("#failing-dismiss button[type=submit]", "Dismiss")
      |> assert_has("div", text: "Failing updates dismissed.")
      |> refute_has("#failing-open #failing-#{detection.id}")
      |> assert_has("#failing-recent #failing-#{detection.id}", text: "Expected change")

      assert %Detection{end_reason: :dismissed, feedback: :expected, note: "Bench unit", feedback_by_id: user_id} =
               Repo.reload!(detection)

      assert user_id == user.id
    end

    test "a viewer reads them but can't dismiss one", context do
      %{org: org, product: product, firmware: firmware, device: device, deployment_group: group} = context
      detection = failing(device, firmware, group)
      viewer = member(org, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit(page_path(org, product, "?tab=failing"))
        |> assert_has("#failing-#{detection.id}")
        |> refute_has("#failing-#{detection.id}-dismiss")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(unwrap(session, &render_click(&1, "failing-dismiss-open", %{"id" => "#{detection.id}"})))

      assert %Detection{ended_at: nil} = Repo.reload!(detection)
    end

    test "a member limited to tagged devices sees only theirs, and no release stats", context do
      %{org: org, product: product, firmware: firmware, device: untagged, deployment_group: group} = context
      tagged = Fixtures.device_fixture(org, product, firmware, %{tags: ["support"]})
      hidden = failing(untagged, firmware, group)
      shown = failing(tagged, firmware, group)
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      limited = member(org, %{org_role_id: role.id})

      limited
      |> signed_in_conn()
      |> visit(page_path(org, product, "?tab=failing&group=firmware"))
      |> assert_has("#failing-#{shown.id}")
      |> refute_has("#failing-#{hidden.id}")
      |> assert_has("#failing-summary", text: "1 confirmed")
      |> assert_has("#failing-firmware-0", text: "1 device failing")
      |> refute_has("#failing-firmware-0", text: "attempts to send it failed")
      |> refute_has("#failing-firmware-0-stats")
    end

    test "says when failing updates are off", %{conn: conn, user: user, org: org, product: product} do
      {:ok, product} = HealthDetections.save_update_failures(product, %{enabled: false}, user)

      conn
      |> visit(page_path(org, product, "?tab=failing"))
      |> assert_has("#failing-off", text: "Failing updates are off for this product")
      |> click_link("#failing-off a", "Go to Settings")
      |> assert_path(page_path(org, product), query_params: %{tab: "settings", section: "update_failures"})
    end
  end

  describe "the settings" do
    defp settings_path(org, product), do: page_path(org, product, "?tab=settings&section=update_failures")

    defp change(session, attrs) do
      unwrap(session, &(&1 |> form("#update-failures-settings-form", %{"update_failures" => attrs}) |> render_change()))
    end

    defp save(session), do: unwrap(session, &(&1 |> form("#update-failures-settings-form") |> render_submit()))

    test "are where the Settings link opens", %{conn: conn, org: org, product: product} do
      conn
      |> visit(page_path(org, product, "?tab=failing"))
      |> click_link("#failing-settings-link", "Settings")
      |> assert_has("#settings-section-update_failures[aria-current=page]", text: "On")
      |> assert_has("#update-failures-settings", text: "Look for failing updates")
    end

    test "a member who may changes the number", %{conn: conn, org: org, product: product} do
      conn
      |> visit(settings_path(org, product))
      |> change(%{"confirm_after" => "5"})
      |> assert_has("#update-failures-unsaved", text: "1 unsaved change")
      |> save()
      |> assert_has("div", text: "Saved. Devices are judged with the new number from their next update.")
      |> refute_has("#update-failures-unsaved")

      assert %UpdateFailureSettings{enabled: true, confirm_after: 5} = Repo.reload!(product).update_failures
    end

    test "refuses a number out of its range", %{conn: conn, org: org, product: product} do
      conn
      |> visit(settings_path(org, product))
      |> change(%{"confirm_after" => "1"})
      |> assert_has("#update-failures-rule-confirm_after", text: "must be greater than or equal to 2")
      |> save()

      assert %UpdateFailureSettings{confirm_after: 3} = Repo.reload!(product).update_failures
    end

    test "turning them off asks first and ends the open ones", context do
      %{conn: conn, org: org, product: product, firmware: firmware, device: device, deployment_group: group} = context
      open = failing(device, firmware, group)

      conn
      |> visit(settings_path(org, product))
      |> change(%{"enabled" => "false"})
      |> save()
      |> assert_has("#update-failures-off-confirm")
      |> click_button("#update-failures-off-confirm-save", "Turn off")
      |> assert_has("div", text: "Saved. Failing updates are off for this product.")
      |> assert_has("#settings-section-update_failures", text: "Off")

      assert %Product{update_failures: %UpdateFailureSettings{enabled: false}} = Repo.reload!(product)
      assert %Detection{end_reason: :switched_off} = Repo.reload!(open)
    end

    test "a viewer only reads them", %{org: org, product: product} do
      viewer = member(org, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit(settings_path(org, product))
        |> assert_has("#update-failures-confirm_after[disabled]")
        |> refute_has("#update-failures-save")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(
                 unwrap(
                   session,
                   &(&1
                     |> element("#update-failures-settings-form")
                     |> render_submit(%{"update_failures" => %{"confirm_after" => "5"}}))
                 )
               )

      assert %UpdateFailureSettings{confirm_after: 3} = Repo.reload!(product).update_failures
    end

    test "count what the number would have caught in the last 30 days", context do
      %{conn: conn, org: org, product: product, firmware: firmware, device: device} = context
      now = DateTime.utc_now()

      # Three failures in a row a day ago, and no success since.
      for minutes <- [1_500, 1_480, 1_460],
          do:
            Fixtures.update_attempt(device, :failed, firmware: firmware, ended_at: DateTime.add(now, -minutes, :minute))

      conn
      |> visit(settings_path(org, product))
      |> unwrap(&render_async/1)
      |> assert_has("#update-failures-last-month-suspected", text: "0")
      |> assert_has("#update-failures-last-month-confirmed", text: "1")
      |> assert_has("#update-failures-last-month-open", text: "1")
      |> change(%{"confirm_after" => "4"})
      |> assert_has("#update-failures-last-month-confirmed", text: "was 1")
      |> assert_has("#update-failures-last-month-suspected", text: "1")
    end

    test "a member limited to tagged devices gets no counts", %{org: org, product: product} do
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      limited = member(org, %{org_role_id: role.id})

      limited
      |> signed_in_conn()
      |> visit(settings_path(org, product))
      |> assert_has("#update-failures-settings", text: "Look for failing updates")
      |> refute_has("#update-failures-last-month")
    end
  end
end
