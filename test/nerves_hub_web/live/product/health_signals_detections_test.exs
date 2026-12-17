defmodule NervesHubWeb.Live.Product.HealthSignalsDetectionsTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Accounts
  alias NervesHub.Anomalies
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Status
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  defp page_path(org, product, query \\ ""), do: "/org/#{org.name}/#{product.name}/health#{query}"

  defp member(org, attrs) do
    user = Fixtures.user_fixture()
    {:ok, _} = Accounts.add_org_user(org, user, attrs)
    user
  end

  defp detection(device, attrs), do: Fixtures.flapping_detection_fixture(device, attrs)

  defp threshold(device, attrs \\ %{}) do
    detection(
      device,
      Map.merge(
        %{
          kind: :threshold,
          key: "cpu_usage_percent",
          detector: "threshold",
          level: :unhealthy,
          latest: 96.0,
          metadata: %{"warning" => 80.0, "alert" => 90.0}
        },
        attrs
      )
    )
  end

  defp alarm(device, name, attrs \\ %{}) do
    detection(
      device,
      Map.merge(
        %{kind: :alarm, key: name, detector: "alarm", latest: 1.0, metadata: %{"raised" => true}},
        attrs
      )
    )
  end

  defp finish(detection, reason, attrs) do
    detection
    |> Ecto.Changeset.change(Map.merge(%{ended_at: ago(60), end_reason: reason}, attrs))
    |> Repo.update!()
  end

  defp ago(minutes), do: DateTime.add(DateTime.utc_now(:second), -minutes, :minute)

  defp device(org, product, firmware, name, attrs \\ %{}),
    do:
      Fixtures.device_fixture(
        org,
        product,
        firmware,
        Map.put(attrs, :identifier, "#{name}-#{System.unique_integer([:positive])}")
      )

  # A CPU threshold making one device Unhealthy, a flapping connection
  # making another Warning, an alarm that doesn't count (no rule counts one
  # until the product adds it) and a flapping connection not confirmed yet.
  defp open_of_each(%{org: org, product: product, firmware: firmware, device: hot}) do
    flapping = device(org, product, firmware, "flapping")
    alarmed = device(org, product, firmware, "alarmed")
    quiet = device(org, product, firmware, "quiet")

    over = threshold(hot)
    confirmed = detection(flapping, %{})

    raised =
      alarm(alarmed, "SoilProbe.SensorTimeout", %{
        metadata: %{"raised" => true, "description" => "probe 2 not answering"}
      })

    suspected = detection(quiet, %{stage: :suspected, confirmed_at: nil, metadata: %{"interface" => "cellular"}})

    Status.update([hot.id, flapping.id, alarmed.id, quiet.id])

    %{
      flapping_device: flapping,
      alarmed: alarmed,
      quiet: quiet,
      over: over,
      confirmed: confirmed,
      raised: raised,
      suspected: suspected
    }
  end

  describe "the Detections tab" do
    setup :open_of_each

    test "lists every kind's open ones by what they do to health", context do
      %{conn: conn, org: org, product: product, device: hot} = context
      %{over: over, confirmed: confirmed, raised: raised, suspected: suspected} = context

      conn
      |> visit(page_path(org, product, "?tab=detections"))
      |> assert_has("#signal-tab-detections[aria-current=page]", text: "4")
      |> assert_has("#detections-summary", text: "4 open on 4 devices")
      |> assert_has("#detections-summary", text: "making 1 Unhealthy and 1 Warning")
      |> assert_has("#detections-summary", text: "1 not confirmed yet")
      |> assert_has("#detection-section-unhealthy #detection-#{over.id}", text: hot.identifier)
      |> assert_has("#detection-#{over.id}", text: "CPU over 90%")
      |> assert_has("#detection-#{over.id}", text: "Alert level")
      |> assert_has("#detection-section-warning #detection-#{confirmed.id}", text: "Flapping connection")
      |> assert_has("#detection-section-none #detection-#{raised.id}", text: "SoilProbe.SensorTimeout")
      |> assert_has("#detection-#{raised.id}", text: "probe 2 not answering")
      |> assert_has("#detection-section-suspected #detection-#{suspected.id}", text: "Suspected")
      |> assert_has("#detection-kind-threshold", text: "1")
      |> assert_has("#detection-kind-flapping", text: "2")
      |> assert_has("#detection-kind-alarm", text: "1")
    end

    test "sits between History and Settings, and says when nothing is open", %{conn: conn, user: user, org: org} do
      product = Fixtures.product_fixture(user, org, %{name: "Quiet"})

      conn
      |> visit(page_path(org, product))
      |> assert_has("#signal-tab-history + #signal-tab-detections + #signal-tab-settings")
      |> click_link("#signal-tab-detections", "Detections")
      |> assert_path(page_path(org, product), query_params: %{tab: "detections"})
      |> assert_has("#detections-none-open", text: "Nothing detected right now")
      |> visit(page_path(org, product, "?tab=detections&kind=threshold,alarm"))
      |> assert_has("#detections-none-open", text: "No thresholds or alarms open")
    end

    test "narrows to one kind from the rail, then by its own detail", context do
      %{conn: conn, org: org, product: product, over: over, confirmed: confirmed, suspected: suspected} = context

      conn
      |> visit(page_path(org, product, "?tab=detections"))
      |> click_link("#detection-kind-flapping", "Flapping connections")
      |> assert_path(page_path(org, product), query_params: %{tab: "detections", kind: "flapping"})
      |> assert_has("#detections-summary", text: "2 flapping connections open on 2 devices")
      |> assert_has("#detection-#{confirmed.id}")
      |> assert_has("#detection-#{suspected.id}")
      |> refute_has("#detection-#{over.id}")
      |> assert_has("#flapping-footnote")
      |> within("#detection-filters", &select(&1, "Network", option: "Cellular (1)"))
      |> assert_has("#detection-#{suspected.id}")
      |> refute_has("#detection-#{confirmed.id}")
      |> assert_path(page_path(org, product),
        query_params: %{tab: "detections", kind: "flapping", detail: "cellular"}
      )
    end

    test "picks several kinds from the rail, and unpicks them", context do
      %{conn: conn, org: org, product: product, over: over, confirmed: confirmed, raised: raised} = context

      conn
      |> visit(page_path(org, product, "?tab=detections"))
      |> refute_has("#detection-kinds [aria-pressed=true]")
      |> click_link("#detection-kind-flapping", "Flapping connections")
      |> click_link("#detection-kind-threshold", "Thresholds")
      |> assert_path(page_path(org, product), query_params: %{tab: "detections", kind: "threshold,flapping"})
      |> assert_has("#detection-kind-threshold[aria-pressed=true]")
      |> assert_has("#detection-kind-flapping[aria-pressed=true]")
      |> refute_has("#detection-kind-alarm[aria-pressed=true]")
      |> assert_has("h2", text: "Detections")
      |> assert_has("#detections-summary", text: "3 open on 3 devices")
      |> assert_has("#detection-#{over.id}")
      |> assert_has("#detection-#{confirmed.id}")
      |> refute_has("#detection-#{raised.id}")
      |> refute_has("#flapping-footnote")
      |> click_link("#detection-kind-threshold", "Thresholds")
      |> assert_path(page_path(org, product), query_params: %{tab: "detections", kind: "flapping"})
      |> assert_has("#flapping-footnote")
      |> click_link("#detection-kind-flapping", "Flapping connections")
      |> assert_path(page_path(org, product), query_params: %{tab: "detections"})
      |> refute_has("#detection-kinds [aria-pressed=true]")
      |> assert_has("#detection-#{raised.id}")
    end

    test "keeps By device while kinds are picked", context do
      %{conn: conn, org: org, product: product} = context

      conn
      |> visit(page_path(org, product, "?tab=detections&group=device"))
      |> click_link("#detection-kind-alarm", "Alarms")
      |> assert_path(page_path(org, product), query_params: %{tab: "detections", kind: "alarm", group: "device"})
      |> assert_has("#detections-group-device[aria-current]")
    end

    test "narrows by health, firmware and device, and says when nothing matches", context do
      %{conn: conn, org: org, product: product, firmware: firmware, device: hot} = context
      %{over: over, confirmed: confirmed, quiet: quiet, suspected: suspected} = context

      conn
      |> visit(page_path(org, product, "?tab=detections"))
      |> within("#detection-filters", &select(&1, "Health", option: "Making devices Unhealthy (1)"))
      |> assert_has("#detection-#{over.id}")
      |> refute_has("#detection-#{confirmed.id}")
      |> within("#detection-filters", &select(&1, "Health", option: "Any health"))
      |> within("#detection-filters", &select(&1, "Firmware", option: "#{firmware.version} (4)"))
      |> assert_has("#detection-#{confirmed.id}")
      |> within("#detection-filters", &fill_in(&1, "Search devices", with: quiet.identifier))
      |> assert_has("#detection-#{suspected.id}")
      |> refute_has("#detection-#{over.id}")
      |> within("#detection-filters", &fill_in(&1, "Search devices", with: "nothing-like-#{hot.identifier}"))
      |> assert_has("#detections-no-matches")
    end

    test "lists five of a section until asked for the rest", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware
    } do
      more =
        for n <- 1..6 do
          device = device(org, product, firmware, "burst#{n}")
          detection(device, %{stage: :suspected, confirmed_at: nil, started_at: ago(n)})
        end

      session =
        conn
        |> visit(page_path(org, product, "?tab=detections&health=suspected"))
        |> assert_has("#detection-section-suspected [role=row][id^=detection-]", count: 5)

      session
      |> click_button("#detections-show-more-suspected", "Show 2 more")
      |> assert_has("#detection-#{List.last(more).id}")
      |> refute_has("#detections-show-more-suspected")
    end

    test "groups the open ones by device, with what else each has open", context do
      %{conn: conn, org: org, product: product, device: hot, over: over} = context

      also =
        threshold(hot, %{
          key: "mem_used_percent",
          level: :warning,
          latest: 86.0,
          metadata: %{"warning" => 80.0, "alert" => 95.0}
        })

      Status.update([hot.id])

      conn
      |> visit(page_path(org, product, "?tab=detections&kind=threshold"))
      |> click_link("#detections-group-device", "By device")
      |> assert_path(page_path(org, product), query_params: %{tab: "detections", kind: "threshold", group: "device"})
      |> assert_has("#detection-status-unhealthy #detection-device-#{hot.id}", text: hot.identifier)
      |> assert_has("#detection-device-#{hot.id}", text: "CPU over 90%")
      |> assert_has("#detection-device-#{hot.id}", text: "Memory over 80%")
      |> refute_has("#detection-#{over.id}-dismiss[disabled]")
      |> refute_has("#detection-#{also.id}-dismiss[disabled]")
    end

    test "lists the ones that ended in the last 30 days by the day they ended", context do
      %{conn: conn, org: org, product: product, over: over, confirmed: confirmed, raised: raised} = context
      recovered = finish(over, :recovered, %{latest: 40.0})
      dismissed = finish(confirmed, :dismissed, %{feedback: :expected, note: "moved to a new site"})
      long_ago = finish(raised, :recovered, %{ended_at: ago(60 * 24 * 40)})

      conn
      |> visit(page_path(org, product, "?tab=detections"))
      |> click_link("#detections-ended", "Ended")
      |> assert_path(page_path(org, product), query_params: %{tab: "detections", view: "ended"})
      |> assert_has("#detections-summary", text: "2 ended in the last 30 days on 2 devices")
      |> assert_has("#detections-summary", text: "1 recovered")
      |> assert_has("#detections-summary", text: "1 dismissed")
      |> refute_has("#detections-summary", text: "another way")
      |> assert_has("#detection-ended #detection-#{recovered.id}", text: "Recovered")
      |> assert_has("#detection-#{recovered.id}", text: "back to 40%")
      |> assert_has("#detection-#{recovered.id}", text: "Unhealthy for")
      |> assert_has("#detection-#{dismissed.id}", text: "Dismissed")
      |> assert_has("#detection-#{dismissed.id}", text: "Expected change")
      |> refute_has("#detection-#{long_ago.id}")
      |> click_link("#detections-group-device", "By device")
      |> assert_has("#detection-ended-devices #detection-ended-device-#{recovered.device_id}")
    end

    test "keeps one whose device moved to another product, linking the device there", context do
      %{conn: conn, org: org, product: product, user: user, confirmed: confirmed, flapping_device: flapping} = context
      moved = finish(confirmed, :moved, %{})
      elsewhere = Fixtures.product_fixture(user, org, %{name: "Elsewhere"})
      flapping |> Ecto.Changeset.change(product_id: elsewhere.id) |> Repo.update!()

      conn
      |> visit(page_path(org, product, "?tab=detections&view=ended"))
      |> assert_has("#detection-#{moved.id}", text: "Moved")
      |> assert_has("#detection-#{moved.id} a[href='/org/#{org.name}/Elsewhere/devices/#{flapping.identifier}/health']")
      |> visit(page_path(org, elsewhere, "?tab=detections&view=ended"))
      |> refute_has("#detection-#{moved.id}")
    end

    test "dismisses one of any kind, saying what its device's status becomes", context do
      %{conn: conn, org: org, product: product, device: hot, over: over} = context

      conn
      |> visit(page_path(org, product, "?tab=detections"))
      |> unwrap(&(&1 |> element("#detection-#{over.id}-dismiss") |> render_click()))
      |> assert_has("#detection-dismiss", text: "Dismiss CPU over 90%?")
      |> assert_has("#detection-dismiss", text: hot.identifier)
      |> assert_has("#detection-dismiss", text: "Nothing else on this device counts")
      |> within("#detection-dismiss-form", fn session ->
        session
        |> choose("Not a problem", exact: false)
        |> fill_in("Note", with: "fan replaced")
      end)
      |> click_button("#detection-dismiss button[form=detection-dismiss-form]", "Dismiss")
      |> assert_has("div", text: "CPU over 90% dismissed.")
      |> refute_has("#detection-#{over.id}")

      assert %Detection{end_reason: :dismissed, feedback: :not_a_problem, note: "fan replaced"} =
               Repo.get!(Detection, over.id)
    end

    test "says an alarm dismissed is still raised on the device", %{
      conn: conn,
      org: org,
      product: product,
      raised: raised
    } do
      conn
      |> visit(page_path(org, product, "?tab=detections&kind=alarm"))
      |> unwrap(&(&1 |> element("#detection-#{raised.id}-dismiss") |> render_click()))
      |> click_button("#detection-dismiss button[form=detection-dismiss-form]", "Dismiss")
      |> assert_has("div", text: "SoilProbe.SensorTimeout dismissed. It isn't cleared on the device.")
    end

    test "a viewer reads them but can't dismiss one", %{org: org, product: product, over: over} do
      viewer = member(org, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit(page_path(org, product, "?tab=detections"))
        |> assert_has("#detection-#{over.id}")
        |> refute_has("#detection-#{over.id}-dismiss")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(unwrap(session, &render_click(&1, "detection-dismiss-open", %{"id" => "#{over.id}"})))
    end

    test "a member limited to tagged devices sees only theirs, and no outliers", context do
      %{org: org, product: product, firmware: firmware, over: over} = context
      tagged = device(org, product, firmware, "tagged", %{tags: ["support"]})
      shown = threshold(tagged)
      Status.update([tagged.id])
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      limited = member(org, %{org_role_id: role.id})

      limited
      |> signed_in_conn()
      |> visit(page_path(org, product, "?tab=detections"))
      |> assert_has("#detection-#{shown.id}")
      |> refute_has("#detection-#{over.id}")
      |> assert_has("#detection-kind-threshold", text: "1")
      |> refute_has("#detection-kind-outlier")
    end

    test "leaves out a kind its product turned off", context do
      %{conn: conn, user: user, org: org, product: product} = context
      {:ok, product} = HealthDetections.save_flapping(product, %{enabled: false}, user)

      conn
      |> visit(page_path(org, product, "?tab=detections"))
      |> refute_has("#detection-kind-flapping")
      |> assert_has("#detection-kinds", text: "Kinds switched off aren’t listed.")
    end
  end

  describe "dismissing several" do
    setup :open_of_each

    defp tick(session, selector), do: unwrap(session, &(&1 |> element(selector) |> render_click()))

    defp dismiss_button(count),
      do: {"#detections-bulk-dismiss button[form=detections-bulk-dismiss-form]", "Dismiss #{count}"}

    test "selects them across kinds and dismisses them with one answer and note", context do
      %{conn: conn, org: org, product: product, device: hot, alarmed: alarmed, over: over, raised: raised} = context
      {button, text} = dismiss_button(2)

      conn
      |> visit(page_path(org, product, "?tab=detections"))
      |> refute_has("#detections-bulk-bar")
      |> tick("#detection-#{over.id}-select")
      |> tick("#detection-#{raised.id}-select")
      |> assert_has("#detections-selected", text: "2 selected")
      |> assert_has("#detections-bulk-bar", text: "Select all 4")
      |> assert_has("#detection-#{over.id}[aria-selected=true]")
      |> click_button("#detections-bulk-dismiss-open", "Dismiss")
      |> assert_has("#detections-bulk-dismiss", text: "Dismiss 2 detections?")
      |> assert_has("#detections-bulk-dismiss-detection-#{over.id}", text: hot.identifier)
      |> assert_has("#detections-bulk-dismiss-detection-#{over.id}", text: "Unhealthy")
      |> assert_has("#detections-bulk-dismiss-detection-#{raised.id}", text: alarmed.identifier)
      |> assert_has("#detections-bulk-dismiss-detection-#{raised.id}", text: "The alarm stays raised on the device")
      |> within("#detections-bulk-dismiss-form", fn session ->
        session
        |> choose("Not a problem", exact: false)
        |> fill_in("Note", with: "bench units")
      end)
      |> click_button(button, text)
      |> assert_has("div", text: "Dismissed 2. The alarms aren’t cleared on the devices.")
      |> refute_has("#detection-#{over.id}")
      |> refute_has("#detection-#{raised.id}")
      |> refute_has("#detections-bulk-bar")

      for detection <- [over, raised] do
        assert %Detection{end_reason: :dismissed, feedback: :not_a_problem, note: "bench units"} =
                 Repo.reload!(detection)
      end
    end

    test "a section's checkbox takes all of it, past Show more, and many are counted by kind", context do
      %{conn: conn, org: org, product: product, firmware: firmware, suspected: suspected} = context

      more =
        for n <- 1..6 do
          device = device(org, product, firmware, "burst#{n}")
          detection(device, %{stage: :suspected, confirmed_at: nil, started_at: ago(n)})
        end

      {button, text} = dismiss_button(7)

      conn
      |> visit(page_path(org, product, "?tab=detections"))
      |> tick("#detection-section-suspected-select")
      |> assert_has("#detections-selected", text: "7 selected")
      |> click_button("#detections-bulk-dismiss-open", "Dismiss")
      |> assert_has("#detections-bulk-dismiss", text: "Dismiss 7 detections on 7 devices?")
      |> assert_has("#detections-bulk-dismiss-kind-flapping", text: "7")
      |> assert_has("#detections-bulk-dismiss-effect", text: "7 devices have nothing picked that counts toward health")
      |> click_button(button, text)
      |> assert_has("div", text: "Dismissed 7.")
      |> refute_has("#detection-section-suspected")

      for detection <- [suspected | more], do: assert(%Detection{end_reason: :dismissed} = Repo.reload!(detection))
    end

    test "leaves one that ended meanwhile as it ended", context do
      %{conn: conn, org: org, product: product, over: over, confirmed: confirmed} = context
      {button, text} = dismiss_button(2)

      session =
        conn
        |> visit(page_path(org, product, "?tab=detections"))
        |> tick("#detection-#{over.id}-select")
        |> tick("#detection-#{confirmed.id}-select")
        |> click_button("#detections-bulk-dismiss-open", "Dismiss")

      finish(confirmed, :recovered, %{})

      session
      |> click_button(button, text)
      |> assert_has("div", text: "Dismissed 1. 1 had already ended, so they’re left as they ended.")

      assert %Detection{end_reason: :recovered} = Repo.reload!(confirmed)
      assert %Detection{end_reason: :dismissed} = Repo.reload!(over)
    end

    test "clears what's selected when the list changes", context do
      %{conn: conn, org: org, product: product, over: over} = context

      conn
      |> visit(page_path(org, product, "?tab=detections"))
      |> tick("#detection-#{over.id}-select")
      |> assert_has("#detections-bulk-bar")
      |> click_link("#detection-kind-threshold", "Thresholds")
      |> refute_has("#detections-bulk-bar")
      |> refute_has("#detection-#{over.id}[aria-selected=true]")
    end

    test "on a phone, Select lets a tap on a card select it until Done", context do
      %{conn: conn, org: org, product: product, over: over} = context

      conn
      |> visit(page_path(org, product, "?tab=detections"))
      |> refute_has("#detection-#{over.id} label.pointer-events-none")
      |> click_button("#detections-select", "Select")
      |> assert_has("#detections-selection", text: "0 selected")
      # The card takes the tap, so its checkbox lets one through to it
      # rather than ticking itself as well.
      |> assert_has("#detection-#{over.id} label.pointer-events-none")
      |> tick("#detection-#{over.id}")
      |> assert_has("#detections-selection", text: "1 selected")
      |> assert_has("#detections-bulk-dismiss-open", text: "Dismiss 1")
      |> click_button("#detections-select", "Done")
      |> refute_has("#detections-selection")
      |> refute_has("#detections-bulk-bar")
    end

    test "leaves the ones past the most a selection takes without a checkbox", context do
      %{conn: conn, org: org, product: product, alarmed: alarmed, over: over, suspected: suspected} = context
      now = DateTime.utc_now(:second)
      inserted = NaiveDateTime.utc_now(:second)

      Repo.insert_all(
        Detection,
        for i <- 1..500 do
          %{
            org_id: org.id,
            product_id: product.id,
            device_id: alarmed.id,
            kind: :alarm,
            key: "Bulk.Alarm#{i}",
            direction: :up,
            detector: "alarm",
            detector_version: "1",
            stage: :confirmed,
            started_at: DateTime.add(now, -i, :minute),
            detected_at: DateTime.add(now, -i, :minute),
            confirmed_at: now,
            usual_low: 0.0,
            typical: 0.0,
            usual_high: 0.0,
            latest: 1.0,
            latest_at: now,
            peak: 1.0,
            last_outside_at: now,
            metadata: %{"raised" => true},
            inserted_at: inserted,
            updated_at: inserted
          }
        end
      )

      conn
      |> visit(page_path(org, product, "?tab=detections"))
      |> assert_has("#detection-#{over.id}-select")
      |> assert_has("#detection-section-suspected #detection-#{suspected.id}")
      |> refute_has("#detection-#{suspected.id}-select")
      |> tick("#detection-#{over.id}-select")
      |> assert_has("#detections-bulk-bar", text: "Select the first 500")
      |> refute_has("#detection-#{suspected.id}-select")
      |> tick("#detections-deselect")
      |> refute_has("#detection-#{suspected.id}-select")
    end

    test "only those the member may dismiss can be selected", context do
      %{org: org, product: product, device: hot, over: over} = context
      product = product |> Product.anomalies_changeset(:on) |> Repo.update!()

      {:ok, anomaly} =
        Anomalies.suspect(product.id, %{
          device_id: hot.id,
          key: "mem_used_mb",
          detector: "basic",
          detector_version: "1",
          started_at: ago(120),
          detected_at: ago(0),
          usual_low: 1150.0,
          typical: 1180.0,
          usual_high: 1210.0,
          latest: 1288.0,
          latest_at: ago(0),
          peak: 1302.0,
          last_outside_at: ago(0)
        })

      role = Fixtures.org_role_fixture(org, %{permissions: ["health_detection:dismiss"]})
      member = member(org, %{org_role_id: role.id})

      member
      |> signed_in_conn()
      |> visit(page_path(org, product, "?tab=detections"))
      |> assert_has("#detection-#{anomaly.id}")
      |> refute_has("#detection-#{anomaly.id}-select")
      |> tick("#detection-#{over.id}-select")
      |> unwrap(&render_click(&1, "detection-select", %{"id" => "#{anomaly.id}"}))
      |> assert_has("#detections-selected", text: "1 selected")
      |> assert_has("#detections-bulk-bar", text: "Select all 4 you may dismiss")
    end

    test "a viewer gets no checkboxes, and can't dismiss a group by sending the event", context do
      %{org: org, product: product, over: over} = context
      viewer = member(org, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit(page_path(org, product, "?tab=detections"))
        |> refute_has("#detection-#{over.id}-select")
        |> refute_has("#detections-select-all")
        |> refute_has("#detections-select")
        |> visit(page_path(org, product, "?tab=detections&kind=alarm&group=alarm"))
        |> refute_has("#alarms-name-0-dismiss-all")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(
                 unwrap(session, &render_click(&1, "alarm-dismiss-all", %{"name" => "SoilProbe.SensorTimeout"}))
               )
    end

    test "Dismiss all on an alarm's card takes every device raising it", context do
      %{conn: conn, org: org, product: product, firmware: firmware, raised: raised} = context
      second = alarm(device(org, product, firmware, "second"), "SoilProbe.SensorTimeout")
      {button, text} = dismiss_button(2)

      conn
      |> visit(page_path(org, product, "?tab=detections&kind=alarm&group=alarm"))
      |> click_button("#alarms-name-0-dismiss-all", "Dismiss all 2")
      |> assert_has("#detections-bulk-dismiss", text: "Dismiss 2 detections?")
      |> click_button(button, text)
      |> assert_has("div", text: "Dismissed 2. The alarms aren’t cleared on the devices.")

      for detection <- [raised, second], do: assert(%Detection{end_reason: :dismissed} = Repo.reload!(detection))
    end
  end

  describe "an old tab's address" do
    test "opens the Detections tab on its kind", %{conn: conn, org: org, product: product} do
      conn
      |> visit(page_path(org, product, "?tab=flapping"))
      |> assert_has("#signal-tab-detections[aria-current=page]")
      |> assert_has("#detection-kind-flapping[aria-pressed=true]")
      |> visit(page_path(org, product, "?tab=failing&group=firmware"))
      |> assert_has("#detection-kind-update_failure[aria-pressed=true]")
      |> assert_has("#detections-group-firmware[aria-current]")
      |> visit(page_path(org, product, "?tab=alarms_ended"))
      |> assert_has("#detection-kind-alarm[aria-pressed=true]")
      |> assert_has("#detections-ended[aria-current]")
    end
  end

  describe "alarms" do
    defp rules(product, user, rules) do
      {:ok, product} = HealthDetections.save_alarms(product, %{rules: rules}, user)
      product
    end

    test "group by name, the worst first, and back", context do
      %{conn: conn, user: user, org: org, product: product, firmware: firmware, device: device} = context
      second = device(org, product, firmware, "second")
      third = device(org, product, firmware, "third")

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
      Status.update([device.id, second.id, third.id])

      conn
      |> visit(page_path(org, product, "?tab=detections&kind=alarm"))
      |> refute_has("#alarms-by-name")
      |> click_link("#detections-group-alarm", "By name")
      |> assert_path(page_path(org, product), query_params: %{tab: "detections", kind: "alarm", group: "alarm"})
      |> assert_has("#detections-group-alarm[aria-current]")
      |> refute_has("#detection-list")
      |> within("#alarms-name-0", fn session ->
        session
        |> assert_has("section", text: "pump_stalled")
        |> assert_has("section", text: "its own rule")
        |> assert_has("section", text: "1 device raising it")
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
      end)
      |> within("#alarms-name-2", &assert_has(&1, "section", text: "kept, but changes no device’s health"))
      |> click_link("#detections-group-detection", "By detection")
      |> assert_has("#detection-#{battery.id}")
      |> refute_has("#alarms-by-name")
    end

    test "list five of each stage in a name's card until asked for the rest", context do
      %{conn: conn, org: org, product: product, firmware: firmware} = context

      for n <- 1..7, do: alarm(device(org, product, firmware, "disk#{n}"), "disk_full")
      alarm(device(org, product, firmware, "other"), "other")

      conn
      |> visit(page_path(org, product, "?tab=detections&kind=alarm&group=alarm"))
      |> assert_has("#alarms-name-0 [role=row][id^=alarm-]", count: 5)
      |> click_button("#alarms-name-0-show-more-confirmed", "Show 2 more confirmed")
      |> assert_has("#alarms-name-0 [role=row][id^=alarm-]", count: 7)
      |> refute_has("#alarms-name-0-show-more-confirmed")
      |> assert_has("#alarms-name-1 [role=row][id^=alarm-]", count: 1)
    end

    test "say how often each was raised, and when one has cleared", context do
      %{conn: conn, org: org, product: product, firmware: firmware, device: device} = context

      cleared =
        alarm(device, "Probe.PumpStalled", %{
          latest: 4.0,
          metadata: %{"raised" => false, "description" => "pump drew 0 mA"}
        })

      twice = alarm(device(org, product, firmware, "twice"), "Probe.PumpStalled", %{latest: 2.0})

      conn
      |> visit(page_path(org, product, "?tab=detections&kind=alarm"))
      |> assert_has("#detection-#{cleared.id}", text: "pump drew 0 mA, raised 4 times, cleared")
      |> assert_has("#detection-#{twice.id}", text: "raised twice")
      |> refute_has("#detection-#{twice.id}", text: "cleared")
    end

    test "say how many rules ignore alarms, and that one ended as its name is ignored", context do
      %{conn: conn, user: user, org: org, product: product, device: device} = context
      rules(product, user, [%{pattern: "disk_almost_full", counts_as: :warning}])
      ignored = alarm(device, "disk_almost_full", %{confirmed_at: ago(60)})
      rules(product, user, [%{pattern: "disk_almost_full", counts_as: "ignore"}])

      conn
      |> visit(page_path(org, product, "?tab=detections&kind=alarm&view=ended"))
      |> assert_has("#detection-#{ignored.id}", text: "Ignored")
      |> assert_has("#alarms-ignored-link", text: "2 rules ignore alarms")
      |> click_link("#alarms-ignored-link", "2 rules ignore alarms")
      |> assert_has("#alarm-settings")
    end

    test "leave the grouping out of the Ended view", %{conn: conn, org: org, product: product, device: device} do
      alarm(device, "disk_full")

      conn
      |> visit(page_path(org, product, "?tab=detections&kind=alarm&group=alarm"))
      |> assert_has("#alarms-by-name")
      |> click_link("#detections-ended", "Ended")
      |> assert_path(page_path(org, product), query_params: %{tab: "detections", kind: "alarm", view: "ended"})
      |> refute_has("#alarms-by-name")
      |> click_link("#detections-open", "Open")
      |> assert_has("#detection-list")
    end

    test "narrow to a name over 255 bytes but not over 255 characters", context do
      %{conn: conn, org: org, product: product, device: device} = context
      name = String.duplicate("é", 200)
      long = alarm(device, name)

      conn
      |> visit(page_path(org, product, "?tab=detections&kind=alarm&detail=#{URI.encode_www_form(name)}"))
      |> assert_has("#detection-#{long.id}")
    end
  end
end
