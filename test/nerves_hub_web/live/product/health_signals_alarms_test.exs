defmodule NervesHubWeb.Live.Product.HealthSignalsAlarmsTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Accounts
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.AlarmRule
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.Repo

  defp page_path(org, product, query), do: "/org/#{org.name}/#{product.name}/health#{query}"

  defp settings_path(org, product), do: page_path(org, product, "?tab=settings&section=alarms")

  defp member(org, attrs) do
    user = Fixtures.user_fixture()
    {:ok, _} = Accounts.add_org_user(org, user, attrs)
    user
  end

  defp change(session, form, attrs) do
    unwrap(session, &(&1 |> form(form, %{"alarms" => attrs}) |> render_change()))
  end

  # The section reads the names raised in one task, then counts what each
  # rule covers in another started once the first is done, so a fresh page
  # waits for both.
  defp settle(session) do
    unwrap(session, fn view ->
      render_async(view)
      render_async(view)
    end)
  end

  defp add_rule(session, pattern, counts_as) do
    session
    |> click_button("#alarm-rule-add", "Add a rule")
    |> unwrap(
      &(&1
        |> form("#alarm-rule-new", %{"rule" => %{"pattern" => pattern, "counts_as" => counts_as}})
        |> render_submit())
    )
  end

  describe "the settings" do
    test "are listed with a count of their rules", %{conn: conn, org: org, product: product} do
      conn
      |> visit(page_path(org, product, "?tab=settings"))
      |> assert_has("#settings-section-alarms-count", text: "0 rules")
      |> click_link("#settings-section-alarms", "Alarms")
      |> assert_has("#alarm-settings", text: "Keeps each alarm a device raises as a detection")
      |> assert_has("#alarm-rule-default", text: "Any other alarm")
      |> assert_has("#alarm-settings", text: "Defaults: 10 minutes · 15 minutes")
      |> assert_has("#alarms-dismissing", text: "Dismissing one doesn’t clear the alarm")
    end

    test "a member who may adds a rule for the start of a name and saves it", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      Fixtures.device_alarms_fixture(device, %{"Probe.BatteryLow" => "3.4 V", "disk_full" => "/data"})

      conn
      |> visit(settings_path(org, product))
      |> settle()
      |> assert_has("#alarm-rule-default", text: "2 names raised")
      |> assert_has("#alarm-rule-default", text: "1 device")
      |> add_rule("Probe.*", "unhealthy")
      |> unwrap(&render_async/1)
      |> assert_has("#alarm-rule-0 .font-mono", text: "Probe.*")
      |> assert_has("#alarm-rule-0", text: "every other name starting")
      |> assert_has("#alarm-rule-0", text: "1 raised")
      |> assert_has("#alarm-rule-0", text: "new")
      |> assert_has("#alarm-rule-default", text: "1 name raised that no rule matches")
      |> assert_has("#alarms-unsaved", text: "1 unsaved change")
      |> click_button("#alarms-save", "Save")
      |> assert_has("div", text: "Saved. Each device's alarms count as these rules say from now on.")
      |> refute_has("#alarms-unsaved")
      |> assert_has("#settings-section-alarms-count", text: "1 rule")

      assert %AlarmSettings{rules: [%AlarmRule{pattern: "Probe.*", counts_as: :unhealthy}]} =
               Repo.reload!(product).alarms
    end

    test "refuses a rule with nothing before its * or one it has already", %{
      conn: conn,
      user: user,
      org: org,
      product: product
    } do
      {:ok, _} = HealthDetections.save_alarms(product, %{rules: [%{pattern: "disk_full", counts_as: :warning}]}, user)

      conn
      |> visit(settings_path(org, product))
      |> add_rule("*", "warning")
      |> assert_has("#alarm-rule-new-error", text: "Put the start of a name before the *.")
      |> unwrap(
        &(&1
          |> form("#alarm-rule-new", %{"rule" => %{"pattern" => "disk_full", "counts_as" => "warning"}})
          |> render_submit())
      )
      |> assert_has("#alarm-rule-new-error", text: "There's a rule for that already.")
      |> refute_has("#alarms-unsaved")
    end

    test "changes what a rule counts as, the minutes, and removes a rule", %{
      conn: conn,
      user: user,
      org: org,
      product: product
    } do
      {:ok, _} =
        HealthDetections.save_alarms(
          product,
          %{
            rules: [
              %{pattern: "disk_full", counts_as: :warning},
              %{pattern: "Probe.*", counts_as: :warning}
            ]
          },
          user
        )

      conn
      |> visit(settings_path(org, product))
      |> change("#alarm-rules-form", %{"rules" => %{"1" => %{"counts_as" => "unhealthy"}}, "default" => "warning"})
      |> assert_has("#alarm-rule-1", text: "was Warning")
      |> assert_has("#alarm-rule-default", text: "was Doesn't count")
      |> change("#alarm-minutes-form", %{"confirm_minutes" => "0", "clear_minutes" => "30"})
      |> assert_has("#alarm-confirm_minutes", text: "was 10")
      |> unwrap(&(&1 |> element("#alarm-rule-0-remove") |> render_click()))
      |> assert_has("#alarms-unsaved", text: "5 unsaved changes")
      |> click_button("#alarms-save", "Save")
      |> assert_has("div", text: "Saved.")

      assert %AlarmSettings{
               default: :warning,
               confirm_minutes: 0,
               clear_minutes: 30,
               rules: [%AlarmRule{pattern: "Probe.*", counts_as: :unhealthy}]
             } = Repo.reload!(product).alarms
    end

    test "list the built-in rule after the product's own, which can be changed but not removed", context do
      %{conn: conn, user: user, org: org, product: product, device: device} = context
      {:ok, _} = HealthDetections.save_alarms(product, %{rules: [%{pattern: "disk_full", counts_as: :warning}]}, user)
      Fixtures.device_alarms_fixture(device, %{"NervesHubLink.UpdateInProgress" => nil})

      conn
      |> visit(settings_path(org, product))
      |> settle()
      |> assert_has("#alarm-rule-1 .font-mono", text: "NervesHubLink.UpdateInProgress")
      |> assert_has("#alarm-rule-1-built-in", text: "Built in")
      |> assert_has("#alarm-rule-1", text: "raised when a device is updating its firmware")
      |> assert_has("#alarm-rule-1", text: "1 device raised now")
      |> assert_has("#alarm-rule-1-level option[selected][value=ignore]")
      |> refute_has("#alarm-rule-1-remove")
      |> assert_has("#alarm-rule-0-remove")
      |> assert_has("#alarm-rule-default-level")
      |> refute_has("#alarm-rule-default-level option[value=ignore]")
      |> assert_has("#alarms-ignoring", text: "An ignored alarm opens no detection")
      |> assert_has("#settings-section-alarms-count", text: "1 rule")
      |> change("#alarm-rules-form", %{"rules" => %{"1" => %{"counts_as" => "warning"}}})
      |> assert_has("#alarm-rule-1", text: "was ignored")
      |> click_button("#alarms-save", "Save")
      |> assert_has("div", text: "Saved.")

      assert %AlarmSettings{
               rules: [
                 %AlarmRule{pattern: "disk_full", counts_as: :warning},
                 %AlarmRule{pattern: "NervesHubLink.UpdateInProgress", counts_as: :warning, ignore: false}
               ]
             } = Repo.reload!(product).alarms
    end

    test "a member who may ignores a name, told what saving ends", context do
      %{conn: conn, user: user, org: org, product: product, firmware: firmware, device: device} = context
      rules = [%{pattern: "disk_full", counts_as: :warning}]
      {:ok, _} = HealthDetections.save_alarms(product, %{confirm_minutes: 0, rules: rules}, user)
      second = Fixtures.device_fixture(org, product, firmware)
      Fixtures.device_alarms_fixture(device, %{"disk_full" => "/data"})
      Fixtures.device_alarms_fixture(second, %{"disk_full" => "/data"})

      conn
      |> visit(settings_path(org, product))
      |> settle()
      |> assert_has("#alarm-rule-0", text: "2 devices")
      |> refute_has("#alarm-rule-0-ending")
      |> change("#alarm-rules-form", %{"rules" => %{"0" => %{"counts_as" => "ignore"}}})
      |> unwrap(&render_async/1)
      |> assert_has("#alarm-rule-0-ending", text: "its 2 open detections end when you save")
      |> assert_has("#alarm-rule-0", text: "2 devices raised now")
      |> assert_has("#alarm-rule-0", text: "was Warning")
      |> assert_has("#alarms-last-week-confirmed", text: "was 2")
      |> click_button("#alarms-save", "Save")
      |> assert_has("div", text: "Saved.")
      |> refute_has("#alarm-rule-0-ending")

      assert [:switched_off, :switched_off] =
               [device, second]
               |> Enum.map(&Repo.get_by!(Detection, device_id: &1.id, kind: :alarm))
               |> Enum.map(& &1.end_reason)
    end

    test "refuses minutes out of their range", %{conn: conn, org: org, product: product} do
      conn
      |> visit(settings_path(org, product))
      |> change("#alarm-minutes-form", %{"clear_minutes" => "0"})
      |> assert_has("#alarm-clear_minutes", text: "must be greater than or equal to 1")
      |> assert_has("#alarms-save[disabled]")

      assert %AlarmSettings{clear_minutes: 15} = HealthDetections.alarm_settings(Repo.reload!(product))
    end

    test "count what last week's alarms would have made devices under the edited rules", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      device: device
    } do
      {:ok, _} = HealthDetections.save_alarms(product, %{confirm_minutes: 0}, user)
      Fixtures.device_alarms_fixture(device, %{"disk_full" => "/data"})

      conn
      |> visit(settings_path(org, product))
      |> settle()
      |> assert_has("#alarms-last-week-confirmed", text: "1")
      |> assert_has("#alarms-last-week-warning", text: "0")
      |> change("#alarm-rules-form", %{"default" => "warning"})
      |> unwrap(&render_async/1)
      |> assert_has("#alarms-last-week-warning", text: "1")
      |> assert_has("#alarms-last-week-warning", text: "was 0")
    end

    test "a viewer only reads them", %{org: org, product: product} do
      viewer = member(org, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit(settings_path(org, product))
        |> assert_has("#alarm-rule-default-level[disabled]")
        |> refute_has("#alarms-save")
        |> refute_has("#alarm-rule-add")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(
                 unwrap(
                   session,
                   &(&1 |> element("#alarm-minutes-form") |> render_submit(%{"alarms" => %{"confirm_minutes" => "0"}}))
                 )
               )

      assert %AlarmSettings{confirm_minutes: 10} = HealthDetections.alarm_settings(Repo.reload!(product))
    end

    test "a member limited to tagged devices gets no counts", %{org: org, product: product, device: device} do
      Fixtures.device_alarms_fixture(device, %{"disk_full" => "/data"})
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      limited = member(org, %{org_role_id: role.id})

      limited
      |> signed_in_conn()
      |> visit(settings_path(org, product))
      |> assert_has("#alarm-rule-default", text: "every name no rule matches")
      |> refute_has("#alarms-last-week")
    end
  end

  describe "the Health status settings" do
    test "sum up the alarm rules and link to them", %{conn: conn, user: user, org: org, product: product} do
      {:ok, _} =
        HealthDetections.save_alarms(
          product,
          %{
            rules: [
              %{pattern: "Probe.Timeout", counts_as: :unhealthy},
              %{pattern: "Probe.*", counts_as: :warning},
              %{pattern: "disk_full", counts_as: :warning}
            ]
          },
          user
        )

      conn
      |> visit(page_path(org, product, "?tab=settings&section=health_status"))
      |> assert_has("#health-status-alarm", text: "1 rule")
      |> assert_has("#health-status-alarm", text: "2 rules")
      |> assert_has("#health-status-alarm", text: "any other doesn't count")
      |> click_link("#health-status-alarm-edit", "Edit in Alarms")
      |> assert_has("#settings-section-alarms[aria-current=page]")
    end
  end
end
