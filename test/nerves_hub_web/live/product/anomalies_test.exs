defmodule NervesHubWeb.Live.Product.AnomaliesTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  import Ecto.Query, only: [where: 2]

  alias NervesHub.Accounts
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.Fixtures
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  defp set_mode(product, mode), do: product |> Product.anomalies_changeset(mode) |> Repo.update!()

  defp anomaly(product, device, overrides \\ %{}) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    {:ok, anomaly} =
      Anomalies.suspect(
        product.id,
        Map.merge(
          %{
            device_id: device.id,
            key: "mem_used_mb",
            detector: "basic",
            detector_version: "1",
            started_at: DateTime.add(now, -2, :hour),
            detected_at: now,
            usual_low: 1150.0,
            typical: 1180.0,
            usual_high: 1210.0,
            latest: 1288.0,
            latest_at: now,
            peak: 1302.0,
            last_outside_at: now,
            firmware_uuid: nil
          },
          overrides
        )
      )

    anomaly
  end

  defp ended(product, device, reason, overrides \\ %{}) do
    %{id: id} = anomaly(product, device, overrides)
    {:ok, anomaly} = Anomalies.finish(id, reason, %{ended_at: DateTime.add(DateTime.utc_now(), -1, :hour)})
    anomaly
  end

  defp page_path(org, product), do: "/org/#{org.name}/#{product.name}/anomalies"

  defp member(org, attrs) do
    user = Fixtures.user_fixture()
    {:ok, _} = Accounts.add_org_user(org, user, attrs)
    user
  end

  describe "where anomalies are off" do
    test "there's no page and no link to it", %{conn: conn, org: org, product: product} do
      assert_raise NervesHubWeb.NotFoundError, fn -> visit(conn, page_path(org, product)) end

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices")
      |> refute_has("#nav-anomalies")
    end
  end

  describe "in preview" do
    setup %{product: product, device: device} do
      product = set_mode(product, :preview)
      anomaly(product, device)
      %{product: product}
    end

    test "members don't see it", %{conn: conn, org: org, product: product} do
      assert_raise NervesHubWeb.NotFoundError, fn -> visit(conn, page_path(org, product)) end
    end

    test "a server admin does, marked as a preview", %{conn: conn, user: user, org: org, product: product} do
      user |> Ecto.Changeset.change(server_role: :admin) |> Repo.update!()

      conn
      |> visit(page_path(org, product))
      |> assert_has("#anomalies-preview", text: "only server admins see anomalies for this product")
      |> assert_has("#nav-anomalies", text: "1 open")
      |> assert_has("#anomaly-list [role=row]", text: "Memory")
    end
  end

  describe "where anomalies are on" do
    setup %{product: product} do
      %{product: set_mode(product, :on)}
    end

    test "is marked as an early release", %{conn: conn, org: org, product: product} do
      conn
      |> visit(page_path(org, product))
      |> assert_has("#anomalies-early-release a[href='https://github.com/nerves-hub/nerves_hub_web/issues']",
        text: "Early release"
      )
      |> assert_has("#anomalies-early-release [role=tooltip]", text: "Please leave all feedback in a GitHub issue.")
    end

    test "lists only the open ones, and counts the ones that ended in the last 7 days", context do
      %{conn: conn, org: org, product: product, device: device} = context
      open = anomaly(product, device)
      recovered = ended(product, device, :recovered, %{key: "cpu_usage_percent", peak: 70.0})

      conn
      |> visit(page_path(org, product))
      |> assert_has("#anomalies-summary", text: "1 open · 1 ended in 7 days")
      |> assert_has("#nav-anomalies", text: "1 open")
      |> assert_has("#anomaly-#{open.id}", text: device.identifier)
      |> assert_has("#anomaly-#{open.id}", text: "1,288 MB now, usually 1,150–1,210 MB")
      |> assert_has("#anomaly-#{open.id}", text: "Suspected")
      |> refute_has("#anomaly-#{recovered.id}")
      |> assert_has("#anomalies-how", text: "An anomaly is suspected after 45 minutes")
      |> click_link("#anomaly-tab-ended", "Ended")
      |> assert_has("#anomaly-#{recovered.id}", text: "Back in its usual range")
      |> assert_has("#anomaly-#{recovered.id}", text: "70% at its peak")
      |> refute_has("#anomaly-#{open.id}")
    end

    test "says when nothing is open, even with some that ended", context do
      %{conn: conn, org: org, product: product, device: device} = context
      recovered = ended(product, device, :recovered)

      conn
      |> visit(page_path(org, product))
      |> assert_has("#anomalies-none-open", text: "Nothing out of its usual range")
      |> refute_has("#anomaly-#{recovered.id}")
    end

    test "filters by metric and device, and says when nothing matches", context do
      %{conn: conn, org: org, product: product, firmware: firmware, device: device} = context
      other = Fixtures.device_fixture(org, product, firmware, %{identifier: "kiosk-load"})
      memory = anomaly(product, device)
      load = anomaly(product, other, %{key: "load_1min", latest: 3.6, usual_low: 0.3, usual_high: 0.6})

      conn
      |> visit(page_path(org, product))
      |> click_link("#anomaly-metric-load", "Load")
      |> assert_has("#anomaly-#{load.id}")
      |> refute_has("#anomaly-#{memory.id}")
      |> assert_path(page_path(org, product), query_params: %{metric: "load"})
      |> click_link("#anomaly-metric-all", "All metrics")
      |> fill_in("Search devices", with: "kiosk")
      |> assert_has("#anomaly-#{load.id}")
      |> refute_has("#anomaly-#{memory.id}")
      |> fill_in("Search devices", with: "nothing-like-it")
      |> assert_has("#anomalies-no-matches")
    end

    test "lists the ended ones on their own tab, by how they ended", context do
      %{conn: conn, org: org, product: product, device: device} = context
      recovered = ended(product, device, :recovered)
      offline = ended(product, device, :offline, %{key: "disk_used_percentage", peak: 51.0})

      conn
      |> visit(page_path(org, product))
      |> click_link("#anomaly-tab-ended", "Ended")
      |> assert_has("#anomaly-#{offline.id}", text: "Device went offline")
      |> assert_has("#anomaly-#{recovered.id}", text: "Back in its usual range")
      |> select("How it ended", option: "Went offline")
      |> assert_has("#anomaly-#{offline.id}")
      |> refute_has("#anomaly-#{recovered.id}")
    end

    test "dismisses one with a note", %{conn: conn, org: org, product: product, device: device} do
      %{id: id} = anomaly(product, device)

      conn
      |> visit(page_path(org, product))
      |> unwrap(&render_click(&1, "dismiss-open", %{"id" => id, "feedback" => "not_a_problem"}))
      |> assert_has("#anomaly-dismiss", text: "Memory on #{device.identifier}")
      |> within("#anomaly-dismiss-form", fn session ->
        session
        |> choose("Expected change", exact: false)
        |> fill_in("Note", with: "New cache size")
      end)
      |> click_button("Dismiss")
      |> assert_has("div", text: "Anomaly dismissed.")
      |> refute_has("#anomaly-#{id}")
      |> click_link("#anomaly-tab-ended", "Ended")
      |> assert_has("#anomaly-#{id}", text: "Marked as an expected change")
      |> assert_has("#anomaly-#{id}", text: "“New cache size”")
      |> assert_has("#anomaly-#{id}", text: "Expected · Jeff")

      assert %Anomaly{end_reason: :dismissed, feedback: :expected, note: "New cache size"} = Repo.get!(Anomaly, id)
    end

    test "says whether one was useful, once", %{conn: conn, org: org, product: product, device: device} do
      %{id: id} = ended(product, device, :recovered)

      conn
      |> visit(page_path(org, product))
      |> click_link("#anomaly-tab-ended", "Ended")
      |> within("#anomaly-#{id}", &click_button(&1, "Useful"))
      |> assert_has("#anomaly-#{id}", text: "Useful · Jeff")
      |> refute_has("#anomaly-#{id} button", text: "Not useful")

      assert %Anomaly{rating: :useful} = Repo.get!(Anomaly, id)

      assert AuditLog
             |> where(resource_id: ^device.id, kind: :anomaly_useful)
             |> Repo.exists?()
    end

    test "a viewer can read them but neither dismiss nor rate one", context do
      %{org: org, product: product, device: device} = context
      open = anomaly(product, device)
      recovered = ended(product, device, :recovered, %{key: "cpu_usage_percent"})
      viewer = member(org, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit(page_path(org, product))
        |> assert_has("#anomaly-#{open.id}")
        |> refute_has("#anomaly-#{open.id} [role=menuitem]", text: "Expected change")
        |> click_link("#anomaly-tab-ended", "Ended")
        |> assert_has("#anomaly-#{recovered.id}")
        |> refute_has("#anomaly-#{recovered.id} button", text: "Useful")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(
                 unwrap(session, &render_click(&1, "rate", %{"id" => "#{recovered.id}", "rating" => "useful"}))
               )

      assert %Anomaly{rating: nil} = Repo.get!(Anomaly, recovered.id)
    end

    test "a member limited to tagged devices sees only theirs", context do
      %{org: org, product: product, firmware: firmware, device: untagged} = context
      tagged = Fixtures.device_fixture(org, product, firmware, %{tags: ["support"]})
      hidden = anomaly(product, untagged)
      shown = anomaly(product, tagged)
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      limited = member(org, %{org_role_id: role.id})

      limited
      |> signed_in_conn()
      |> visit(page_path(org, product))
      |> assert_has("#nav-anomalies", text: "1 open")
      |> assert_has("#anomaly-#{shown.id}")
      |> refute_has("#anomaly-#{hidden.id}")
    end
  end

  describe "the ranges line" do
    alias NervesHubWeb.Live.Product.Anomalies, as: Page

    test "is read again at the next run, or each minute while a run is late" do
      # Worked out at 03:04 today, read at 14:00: the next run is at 15:00.
      assert Page.ranges_due_at(~U[2026-12-01 03:04:00Z], ~U[2026-12-01 14:00:00Z]) == ~U[2026-12-01 15:00:00Z]

      # Read at 15:01, before the 15:00 run has landed: read again at once.
      assert Page.ranges_due_at(~U[2026-12-01 03:04:00Z], ~U[2026-12-01 15:01:00Z]) == ~U[2026-12-01 15:01:00Z]
      assert Page.ranges_due_at(nil, ~U[2026-12-01 15:01:00Z]) == ~U[2026-12-01 15:01:00Z]

      # Once it has, not until the next.
      assert Page.ranges_due_at(~U[2026-12-01 15:04:00Z], ~U[2026-12-01 15:05:00Z]) == ~U[2026-12-02 03:00:00Z]

      # A run over an hour late is waited for at the next one.
      assert Page.ranges_due_at(~U[2026-12-01 03:04:00Z], ~U[2026-12-01 16:00:00Z]) == ~U[2026-12-02 03:00:00Z]
      assert Page.ranges_due_at(nil, ~U[2026-12-01 16:00:00Z]) == ~U[2026-12-02 03:00:00Z]
    end
  end
end
