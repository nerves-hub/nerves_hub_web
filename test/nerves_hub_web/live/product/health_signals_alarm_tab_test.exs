defmodule NervesHubWeb.Live.Product.HealthSignalsAlarmTabTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Accounts
  alias NervesHub.Devices.Alarms
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.Repo

  defp page_path(org, product, query \\ ""), do: "/org/#{org.name}/#{product.name}/health#{query}"

  defp member(org, attrs) do
    user = Fixtures.user_fixture()
    {:ok, _} = Accounts.add_org_user(org, user, attrs)
    user
  end

  defp alarm(device, name, attrs \\ %{}) do
    Fixtures.flapping_detection_fixture(
      device,
      Map.merge(
        %{
          kind: :alarm,
          detector: "alarm",
          key: name,
          latest: 1.0,
          metadata: %{"raised" => true, "description" => "something's up"}
        },
        attrs
      )
    )
  end

  defp ago(minutes), do: DateTime.add(DateTime.utc_now(:second), -minutes, :minute)

  defp rules(product, user, rules) do
    {:ok, product} = HealthDetections.save_alarms(product, %{rules: rules}, user)
    product
  end

  describe "the Alarms tab" do
    test "lists the open ones, confirmed first, and what each does to health", context do
      %{conn: conn, user: user, org: org, product: product, firmware: firmware, device: device} = context
      second = Fixtures.device_fixture(org, product, firmware)
      rules(product, user, [%{pattern: "SoilProbe.*", counts_as: :unhealthy}])

      Fixtures.device_alarms_fixture(device, %{"SoilProbe.SensorTimeout" => "moisture sensor not answering"})
      confirmed = Repo.get_by!(Detection, device_id: device.id, kind: :alarm)

      confirmed =
        confirmed
        |> Ecto.Changeset.change(stage: :confirmed, confirmed_at: ago(5))
        |> Repo.update!()

      not_yet = alarm(second, "disk_almost_full", %{stage: :suspected, confirmed_at: nil, last_outside_at: ago(2)})

      conn
      |> visit(page_path(org, product, "?tab=alarms"))
      |> assert_has("#signal-tab-alarms[aria-current=page]", text: "2")
      |> assert_has("#alarms-summary", text: "1 confirmed, making 1 device Unhealthy")
      |> assert_has("#alarms-summary", text: "1 suspected · raised by 2 devices")
      |> assert_has("#alarm-#{confirmed.id}", text: device.identifier)
      |> assert_has("#alarm-#{confirmed.id} .font-mono", text: "SoilProbe.SensorTimeout")
      |> assert_has("#alarm-#{confirmed.id}", text: "moisture sensor not answering")
      |> assert_has("#alarm-#{confirmed.id}", text: "Confirmed")
      |> assert_has("#alarm-#{confirmed.id}", text: "Unhealthy")
      |> assert_has("#alarms-not-confirmed", text: "confirmed if still raised 10 minutes after it was raised")
      |> assert_has("#alarm-#{not_yet.id}", text: "Suspected")
      |> assert_has("#alarm-#{not_yet.id}", text: "confirms at")
      |> assert_has("#alarm-#{not_yet.id}", text: "Doesn’t count")
      |> assert_has("#alarms-recent", text: "0 of 0 in 30 days")
      |> refute_has("#alarms-open-more")
    end

    test "sits before Settings, and says when no alarm is raised", %{conn: conn, org: org, product: product} do
      conn
      |> visit(page_path(org, product))
      |> assert_has("#signal-tab-alarms + #signal-tab-settings")
      |> click_link("#signal-tab-alarms", "Alarms")
      |> assert_path(page_path(org, product), query_params: %{tab: "alarms"})
      |> assert_has("#alarms-none-open", text: "No device has an alarm raised")
    end

    test "says how often one was raised, and when a cleared one ends", context do
      %{conn: conn, org: org, product: product, device: device} = context
      started_at = ago(120)

      cleared =
        alarm(device, "Probe.PumpStalled", %{
          started_at: started_at,
          latest: 4.0,
          latest_at: DateTime.add(started_at, 117, :minute),
          metadata: %{"raised" => false, "description" => "pump drew 0 mA"}
        })

      conn
      |> visit(page_path(org, product, "?tab=alarms"))
      |> assert_has("#alarm-#{cleared.id}", text: "Confirmed, cleared")
      |> assert_has("#alarm-#{cleared.id}", text: "if still clear")
      |> assert_has("#alarm-#{cleared.id}", text: "4 times in 1 hr 57 min")
      |> assert_has("#alarm-#{cleared.id}", text: "cleared")
    end

    test "draws no bar before the first raise it kept", %{conn: conn, org: org, product: product, device: device} do
      # The raises before this clear were dropped, so when it was raised is gone.
      edges = [[DateTime.to_unix(ago(60)), "cleared"], [DateTime.to_unix(ago(30)), "raised"]]

      flapping =
        alarm(device, "Probe.PumpStalled", %{
          started_at: ago(600),
          latest: 150.0,
          latest_at: ago(30),
          metadata: %{"raised" => true, "edges" => edges}
        })

      conn
      |> visit(page_path(org, product, "?tab=alarms"))
      |> assert_has("#alarm-#{flapping.id} span.absolute", count: 1)
    end

    test "says twice for one raised twice", %{conn: conn, org: org, product: product, device: device} do
      twice = alarm(device, "Probe.PumpStalled", %{latest: 2.0, latest_at: ago(3)})

      conn
      |> visit(page_path(org, product, "?tab=alarms"))
      |> assert_has("#alarm-#{twice.id}", text: "Twice in")
      |> refute_has("#alarm-#{twice.id}", text: "2 times")
    end

    test "says how many rules ignore alarms, and lists one ended because its name is ignored", context do
      %{conn: conn, user: user, org: org, product: product, device: device} = context
      rules(product, user, [%{pattern: "disk_almost_full", counts_as: :warning}])
      alarm(device, "disk_almost_full", %{confirmed_at: ago(60)})
      rules(product, user, [%{pattern: "disk_almost_full", counts_as: "ignore"}])

      conn
      |> visit(page_path(org, product, "?tab=alarms"))
      |> assert_has("#alarms-ignored-link", text: "2 rules ignore alarms")
      |> assert_has("#alarms-recent [role=row]", text: "Ignored")
      |> assert_has("#alarms-recent [role=row]", text: "its name is now ignored")
      |> assert_has("#alarms-recent [role=row]", text: "Didn’t count")
      |> click_link("#alarms-ignored-link", "2 rules ignore alarms")
      |> assert_has("#alarm-settings")
    end

    test "groups the open ones by name, the worst first, and back", context do
      %{conn: conn, user: user, org: org, product: product, firmware: firmware, device: device} = context
      second = Fixtures.device_fixture(org, product, firmware)
      third = Fixtures.device_fixture(org, product, firmware)

      rules(product, user, [
        %{pattern: "SoilProbe.*", counts_as: :warning},
        %{pattern: "pump_stalled", counts_as: :unhealthy}
      ])

      battery =
        alarm(device, "SoilProbe.BatteryLow", %{metadata: %{"raised" => true, "description" => "battery at 3.41 V"}})

      alarm(second, "SoilProbe.BatteryLow", %{stage: :suspected, confirmed_at: nil})
      alarm(third, "SoilProbe.BatteryLow")
      pump = alarm(second, "pump_stalled", %{stage: :suspected, confirmed_at: nil, metadata: %{"raised" => true}})
      alarm(third, "memory_high")

      conn
      |> visit(page_path(org, product, "?tab=alarms"))
      |> assert_has("#alarms-group[aria-pressed=false]")
      |> refute_has("#alarms-by-name")
      |> unwrap(&(&1 |> element("#alarms-group") |> render_click()))
      |> assert_path(page_path(org, product), query_params: %{tab: "alarms", group: "alarm"})
      |> assert_has("#alarms-group[aria-pressed=true]")
      |> refute_has("#alarms-open")
      |> within("#alarms-name-0", fn session ->
        session
        |> assert_has("section", text: "pump_stalled")
        |> assert_has("section", text: "its own rule")
        |> assert_has("section", text: "1 device raising it")
        |> assert_has("section", text: "1 suspected")
        |> assert_has("section", text: "Unhealthy")
        |> assert_has("section", text: "makes no device anything until one is confirmed")
        |> assert_has("#alarm-#{pump.id}", text: "—")
      end)
      |> within("#alarms-name-1", fn session ->
        session
        |> assert_has("section", text: "SoilProbe.BatteryLow")
        |> assert_has("section", text: "by SoilProbe.*")
        |> assert_has("section", text: "3 devices raising it")
        |> assert_has("section", text: "2 confirmed · 1 suspected")
        |> assert_has("section", text: "makes 2 devices Warning now")
        |> assert_has("#alarm-#{battery.id}", text: "battery at 3.41 V")
        |> assert_has("[role=columnheader]", text: "Said")
        |> assert_has("#alarms-name-1-rule", text: "Its rule")
      end)
      |> within("#alarms-name-2", fn session ->
        session
        |> assert_has("section", text: "memory_high")
        |> assert_has("section", text: "by Any other alarm")
        |> assert_has("section", text: "Doesn’t count")
        |> assert_has("section", text: "kept, but changes no device’s health")
      end)
      |> unwrap(&(&1 |> element("#alarms-group") |> render_click()))
      |> assert_has("#alarms-group[aria-pressed=false]")
      |> assert_has("#alarms-open")
      |> refute_has("#alarms-by-name")
    end

    test "lists five of each stage in a name's card until asked for the rest", context do
      %{conn: conn, org: org, product: product, firmware: firmware} = context

      for _index <- 1..7 do
        alarm(Fixtures.device_fixture(org, product, firmware), "disk_full")
      end

      alarm(Fixtures.device_fixture(org, product, firmware), "other")

      conn
      |> visit(page_path(org, product, "?tab=alarms&group=alarm"))
      |> assert_has("#alarms-name-0 [role=row][id^=alarm-]", count: 5)
      |> assert_has("#alarms-name-0-show-more-confirmed", text: "2")
      |> unwrap(&(&1 |> element("#alarms-name-0-show-more-confirmed") |> render_click()))
      |> assert_has("#alarms-name-0 [role=row][id^=alarm-]", count: 7)
      |> refute_has("#alarms-name-0-show-more-confirmed")
      |> assert_has("#alarms-name-1 [role=row][id^=alarm-]", count: 1)
    end

    test "keeps the grouping out of the Ended view", %{conn: conn, org: org, product: product, device: device} do
      alarm(device, "disk_full")

      conn
      |> visit(page_path(org, product, "?tab=alarms&group=alarm"))
      |> assert_has("#alarms-by-name")
      |> unwrap(&(&1 |> element("#alarms-view-ended") |> render_click()))
      |> assert_path(page_path(org, product), query_params: %{tab: "alarms_ended"})
      |> refute_has("#alarms-group")
      |> refute_has("#alarms-by-name")
      |> unwrap(&(&1 |> element("#alarms-view-open") |> render_click()))
      |> assert_has("#alarms-open")
    end

    test "narrows to one alarm", %{conn: conn, org: org, product: product, firmware: firmware, device: device} do
      disk = alarm(device, "disk_full")
      probe = alarm(Fixtures.device_fixture(org, product, firmware), "Probe.Timeout")

      conn
      |> visit(page_path(org, product, "?tab=alarms"))
      |> select("Alarm", option: "Probe.Timeout (1)", exact: false)
      |> assert_path(page_path(org, product), query_params: %{tab: "alarms", alarm: "Probe.Timeout"})
      |> assert_has("#alarm-#{probe.id}")
      |> refute_has("#alarm-#{disk.id}")
    end

    test "narrows to a name over 255 bytes but not over 255 characters", context do
      %{conn: conn, org: org, product: product, firmware: firmware, device: device} = context
      name = String.duplicate("é", 200)
      long = alarm(device, name)
      other = alarm(Fixtures.device_fixture(org, product, firmware), "Probe.Timeout")

      conn
      |> visit(page_path(org, product, "?" <> URI.encode_query(%{tab: "alarms", alarm: name})))
      |> assert_has("#alarm-#{long.id}")
      |> refute_has("#alarm-#{other.id}")
    end

    test "lists ten confirmed and five suspected until asked for the rest", context do
      %{conn: conn, org: org, product: product, firmware: firmware} = context

      for index <- 1..12 do
        alarm(Fixtures.device_fixture(org, product, firmware), "confirmed_#{index}")
      end

      for index <- 1..7 do
        alarm(Fixtures.device_fixture(org, product, firmware), "suspected_#{index}", %{
          stage: :suspected,
          confirmed_at: nil
        })
      end

      conn
      |> visit(page_path(org, product, "?tab=alarms"))
      |> assert_has("#alarms-open [role=row][id^=alarm-]", count: 15)
      |> click_button("#alarms-show-more-confirmed", "Show 2 more confirmed")
      |> assert_has("#alarms-open [role=row][id^=alarm-]", count: 17)
      |> click_button("#alarms-show-more-suspected", "Show 2 more suspected")
      |> assert_has("#alarms-open [role=row][id^=alarm-]", count: 19)
    end

    test "shows the ones that ended in the last day, and every one in 30 days in Ended", context do
      %{conn: conn, user: user, org: org, product: product, firmware: firmware, device: device} = context
      product = rules(product, user, [%{pattern: "Probe.Timeout", counts_as: :unhealthy}])

      recovered = alarm(device, "disk_full", %{ended_at: ago(30), end_reason: :recovered, latest_at: ago(45)})

      counted =
        alarm(Fixtures.device_fixture(org, product, firmware), "Probe.Timeout", %{
          confirmed_at: ago(15 + 195),
          ended_at: ago(15),
          end_reason: :recovered
        })

      never =
        alarm(Fixtures.device_fixture(org, product, firmware), "mem_high", %{
          ended_at: ago(60),
          end_reason: :recovered,
          stage: :suspected,
          confirmed_at: nil
        })

      last_week =
        alarm(Fixtures.device_fixture(org, product, firmware), "Probe.BatteryLow", %{
          end_reason: :dismissed,
          feedback: :expected,
          note: "Swapping the battery",
          ended_at: ago(5 * 24 * 60)
        })

      conn
      |> visit(page_path(org, product, "?tab=alarms"))
      |> assert_has("#alarms-recent", text: "3 of 4 in 30 days")
      |> refute_has("#alarms-recent-more")
      |> assert_has("#alarm-#{counted.id}", text: "Unhealthy 3 hr")
      |> refute_has("#alarm-#{counted.id}", text: "15 min")
      |> assert_has("#alarm-#{recovered.id}", text: "Recovered")
      |> assert_has("#alarm-#{recovered.id}", text: "stayed clear")
      |> assert_has("#alarm-#{recovered.id}", text: "Didn’t count")
      |> assert_has("#alarm-#{never.id}", text: "Ended, suspected")
      |> assert_has("#alarm-#{never.id}", text: "never confirmed")
      |> refute_has("#alarm-#{last_week.id}")
      |> click_link("#alarms-all-ended", "All ended")
      |> assert_path(page_path(org, product), query_params: %{tab: "alarms_ended"})
      |> assert_has("#alarms-view-ended[aria-current]")
      |> assert_has("#alarm-#{last_week.id}", text: "Dismissed")
      |> assert_has("#alarm-#{last_week.id}", text: "Expected change")
      |> assert_has("#alarm-#{last_week.id}", text: "“Swapping the battery”")
      |> assert_has("#alarm-#{recovered.id}")
    end

    test "counts every open one when it lists only the first 500", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      now = NaiveDateTime.utc_now(:second)

      row = fn key, stage ->
        %{
          org_id: device.org_id,
          product_id: device.product_id,
          device_id: device.id,
          kind: :alarm,
          key: key,
          direction: :up,
          detector: "alarm",
          detector_version: "1",
          stage: stage,
          started_at: ago(120),
          detected_at: ago(120),
          confirmed_at: if(stage == :confirmed, do: ago(110)),
          latest: 1.0,
          latest_at: ago(5),
          last_outside_at: ago(5),
          metadata: %{"raised" => true},
          inserted_at: now,
          updated_at: now
        }
      end

      rows =
        for(index <- 1..500, do: row.("disk.#{index}", :confirmed)) ++
          for(index <- 1..3, do: row.("probe.#{index}", :suspected))

      {503, _rows} = Repo.insert_all(Detection, rows)

      conn
      |> visit(page_path(org, product, "?tab=alarms"))
      |> assert_has("#alarms-show-more-confirmed", text: "Show 490 more confirmed")
      |> assert_has("#alarms-not-confirmed", text: "3 ·")
      |> assert_has("#alarms-open-more", text: "The list holds the first 500 of 503 open.")
    end

    test "says when more ended in the last day than it lists", %{conn: conn, org: org, product: product, device: device} do
      now = NaiveDateTime.utc_now(:second)
      ended_at = ago(60)

      rows =
        for index <- 1..101 do
          %{
            org_id: device.org_id,
            product_id: device.product_id,
            device_id: device.id,
            kind: :alarm,
            key: "disk.#{index}",
            direction: :up,
            detector: "alarm",
            detector_version: "1",
            stage: :confirmed,
            started_at: ago(120),
            detected_at: ago(120),
            confirmed_at: ago(110),
            latest: 1.0,
            latest_at: ago(75),
            last_outside_at: ago(75),
            ended_at: ended_at,
            end_reason: :recovered,
            metadata: %{"raised" => false},
            inserted_at: now,
            updated_at: now
          }
        end

      {101, _rows} = Repo.insert_all(Detection, rows)

      conn
      |> visit(page_path(org, product, "?tab=alarms"))
      |> assert_has("#alarms-recent-more", text: "Showing the latest 100 of 101.")
      |> click_link("#alarms-recent-more a", "All ended")
      |> assert_path(page_path(org, product), query_params: %{tab: "alarms_ended"})
    end

    test "dismisses one, leaving the alarm raised", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      device: device
    } do
      Fixtures.device_alarms_fixture(device, %{"disk_full" => "/data"})
      detection = Repo.get_by!(Detection, device_id: device.id, kind: :alarm)

      conn
      |> visit(page_path(org, product, "?tab=alarms"))
      |> click_button("#alarm-#{detection.id}-dismiss", "Dismiss")
      |> assert_has("#alarm-dismiss", text: "disk_full")
      |> assert_has("#alarm-dismiss", text: "doesn’t clear the alarm on the device")
      |> assert_has("#alarm-dismiss", text: "Not looked at again until it has been clear for 15 minutes.")
      |> within("#alarm-dismiss-form", fn session ->
        session
        |> choose("Not a problem", exact: false)
        |> fill_in("Note", with: "Known full disk")
      end)
      |> click_button("#alarm-dismiss button[type=submit]", "Dismiss")
      |> assert_has("div", text: "Alarm dismissed. It isn't cleared on the device.")
      |> refute_has("#alarms-open #alarm-#{detection.id}")
      |> assert_has("#alarms-recent #alarm-#{detection.id}", text: "Not a problem")

      assert %Detection{
               end_reason: :dismissed,
               feedback: :not_a_problem,
               note: "Known full disk",
               feedback_by_id: user_id
             } =
               Repo.reload!(detection)

      assert user_id == user.id
      assert [{"disk_full", "/data", _raised_at}] = Alarms.current_alarms_for_device(device)
    end

    test "a viewer reads them but can't dismiss one", %{org: org, product: product, device: device} do
      detection = alarm(device, "disk_full")
      viewer = member(org, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit(page_path(org, product, "?tab=alarms"))
        |> assert_has("#alarm-#{detection.id}")
        |> refute_has("#alarm-#{detection.id}-dismiss")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(unwrap(session, &render_click(&1, "alarm-dismiss-open", %{"id" => "#{detection.id}"})))

      assert %Detection{ended_at: nil} = Repo.reload!(detection)
    end

    test "a member limited to tagged devices sees only theirs", context do
      %{org: org, product: product, firmware: firmware, device: untagged} = context
      tagged = Fixtures.device_fixture(org, product, firmware, %{tags: ["support"]})
      hidden = alarm(untagged, "disk_full")
      shown = alarm(tagged, "disk_full")
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      limited = member(org, %{org_role_id: role.id})

      limited
      |> signed_in_conn()
      |> visit(page_path(org, product, "?tab=alarms"))
      |> assert_has("#alarm-#{shown.id}")
      |> refute_has("#alarm-#{hidden.id}")
      |> assert_has("#alarms-summary", text: "1 confirmed")
      |> assert_has("#signal-tab-alarms", text: "1")
    end
  end
end
