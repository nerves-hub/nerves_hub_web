defmodule NervesHubWeb.Components.DevicePage.HealthTimelineTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias NervesHub.Accounts.Permissions
  alias NervesHub.Accounts.Scope
  alias NervesHub.Devices.ConnectionTimeline
  alias NervesHub.HealthDetections.AlarmRule
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.HealthStatusSettings
  alias NervesHubWeb.Components.DevicePage.HealthTimeline

  @from ~U[2025-12-07 00:00:00Z]
  @until ~U[2025-12-14 00:00:00Z]

  defp at(day, hour), do: DateTime.new!(Date.new!(2025, 12, day), Time.new!(hour, 0, 0), "Etc/UTC")

  defp draw(attrs) do
    assigns =
      Map.merge(
        %{
          id: "timeline",
          statuses: [],
          connection: %ConnectionTimeline{},
          detections: [],
          counting: %HealthStatusSettings{},
          from: @from,
          until: @until,
          now: @until,
          time_zone: "Etc/UTC",
          labels: %{},
          current_scope: %Scope{permissions: Permissions.for_role(:admin)}
        },
        attrs
      )

    html = render_component(&HealthTimeline.timeline/1, assigns)
    {String.replace(html, ~r/\s+/, " "), LazyHTML.from_fragment(html)}
  end

  defp text(node), do: node |> LazyHTML.text() |> String.replace(~r/\s+/, " ")

  defp threshold() do
    %Detection{
      id: 1,
      kind: :threshold,
      key: "mem_used_percent",
      direction: :up,
      stage: :confirmed,
      level: :warning,
      started_at: at(12, 6),
      confirmed_at: at(12, 6),
      latest: 92.0,
      metadata: %{
        "warning" => 85,
        "alert" => 95,
        "levels" => [
          [DateTime.to_unix(at(12, 6)), "warning"],
          [DateTime.to_unix(at(13, 6)), "unhealthy"],
          [DateTime.to_unix(at(13, 11)), "warning"]
        ]
      }
    }
  end

  test "draws the status, says why each stretch was that status, and what's still on now" do
    statuses = [
      %{from: at(1, 0), until: at(12, 6), status: :healthy},
      %{from: at(12, 6), until: at(13, 6), status: :warning},
      %{from: at(13, 6), until: at(13, 11), status: :unhealthy},
      %{from: at(13, 11), until: @until, status: :warning}
    ]

    {html, document} = draw(%{statuses: statuses, detections: [threshold()]})

    assert html =~ "Warning "

    assert document |> LazyHTML.query("#timeline-band p") |> text() =~
             "Warning now · Unhealthy for 5 hr · Warning for 1 day 13 hr"

    unhealthy = LazyHTML.query(document, "[data-band-span][data-level=unhealthy]")
    assert LazyHTML.attribute(unhealthy, "data-causes") == ["1"]
    assert html =~ "Because memory was over its Alert threshold, 95%"
    assert html =~ "Because memory was over its Warning threshold, 85%"
    assert LazyHTML.attribute(LazyHTML.query(document, "[data-band-span][data-level=healthy]"), "data-causes") == [""]
  end

  test "keeps the last status through time asleep, and hatches time offline" do
    connection = %ConnectionTimeline{
      offline: [
        %{from: at(8, 0), until: at(8, 12), reason: "deep_sleep", interface: nil, ip_address: nil},
        %{from: at(10, 0), until: at(10, 6), reason: "Stale connection", interface: nil, ip_address: nil}
      ]
    }

    {html, _document} =
      draw(%{statuses: [%{from: at(1, 0), until: @until, status: :healthy}], connection: connection})

    assert html =~ "zz"
    assert html =~ "inset-ring-status-asleep bg-success-soft"
    assert html =~ "offline-hatch"
    assert html =~ "Asleep for 12 hr"
    assert html =~ "asleep <span class=\"font-medium text-content-strong\">12 hr</span>"
  end

  test "draws stretches too narrow to tell apart as one, at the worst status among them" do
    # A status that changes every five minutes for an hour.
    statuses =
      for minutes <- 0..55//5 do
        %{
          from: DateTime.add(at(10, 0), minutes, :minute),
          until: DateTime.add(at(10, 0), minutes + 5, :minute),
          status: if(rem(minutes, 10) == 0, do: :warning, else: :unhealthy)
        }
      end

    {html, document} = draw(%{statuses: statuses})

    assert document |> LazyHTML.query("[data-band-span]") |> Enum.count() == 1
    assert html =~ "Unhealthy at worst, changed 12 times"
  end

  test "says what each detection did toward health, where it is, and offers Dismiss on the open ones" do
    flapping = %Detection{
      id: 2,
      kind: :flapping,
      key: "connection",
      stage: :confirmed,
      started_at: at(9, 8),
      confirmed_at: at(9, 9),
      ended_at: at(9, 16),
      end_reason: :dismissed,
      feedback: :expected,
      latest: 12.0,
      last_outside_at: at(9, 15)
    }

    outlier = %Detection{
      id: 3,
      kind: :outlier,
      key: "cpu_usage_percent",
      stage: :suspected,
      started_at: at(10, 10),
      ended_at: at(11, 2),
      end_reason: :recovered,
      latest: 41.0,
      typical: 12.0
    }

    {_html, document} = draw(%{detections: [threshold(), flapping, outlier]})

    row = fn id -> document |> LazyHTML.query("#health-detection-#{id}") |> text() end

    assert row.(1) =~ "Memory over 85%"
    assert row.(1) =~ "Threshold · since Dec 12, 6 AM"
    assert row.(1) =~ "Unhealthy 6–11 AM on Dec 13, 2025"
    assert row.(1) =~ "Warning the rest"
    assert row.(1) =~ "92% now"
    assert row.(1) =~ "Dismiss"

    assert row.(2) =~ "12 drops in 7 h"
    assert row.(2) =~ "Warning 9 AM – 4 PM "

    assert document |> LazyHTML.query("#health-detection-2 [title]") |> LazyHTML.attribute("title") == [
             "Flapping connections · Dec 9, 8:00 AM – 4:00 PM",
             "Warning Dec 9, 9:00 AM – 4:00 PM"
           ]

    assert row.(2) =~ "While confirmed"
    assert row.(2) =~ "Dismissed"
    assert row.(2) =~ "Expected change"
    refute row.(2) =~ "Dismiss "

    assert row.(3) =~ "CPU 41%, peers 12%"
    assert row.(3) =~ "Doesn't count"
    assert row.(3) =~ "Ended, suspected"
    assert row.(3) =~ "Back with its peers"
  end

  test "names an alarm whole, with what the device said and the rule that counts it" do
    alarm = %Detection{
      id: 4,
      kind: :alarm,
      key: "SoilProbe.BatteryLow",
      stage: :confirmed,
      started_at: at(9, 16),
      confirmed_at: at(9, 16),
      latest: 3.0,
      last_outside_at: at(10, 8),
      metadata: %{"raised" => true, "description" => "battery at 3.41 V"}
    }

    quiet = %Detection{
      id: 5,
      kind: :alarm,
      key: "disk_almost_full",
      stage: :suspected,
      started_at: at(11, 2),
      ended_at: at(11, 3),
      end_reason: :recovered,
      latest: 1.0,
      metadata: %{"raised" => false}
    }

    counting = %HealthStatusSettings{
      alarms: %AlarmSettings{rules: [%AlarmRule{pattern: "SoilProbe.*", counts_as: :warning}]}
    }

    {_html, document} = draw(%{detections: [alarm, quiet], counting: counting})

    row = fn id -> document |> LazyHTML.query("#health-detection-#{id}") |> text() end

    assert row.(4) =~ "SoilProbe.BatteryLow"
    assert row.(4) =~ "Alarm · battery at 3.41 V · raised 3 times · since Dec 9, 4 PM"
    assert row.(4) =~ "Warning since 4 PM"
    assert row.(4) =~ "By the SoilProbe.* rule"
    assert row.(4) =~ "Confirmed"
    assert row.(4) =~ "Dismiss"

    assert row.(5) =~ "Doesn't count"
    assert row.(5) =~ "As any other alarm"
    assert row.(5) =~ "Ended, suspected"
    assert row.(5) =~ "Stayed clear"

    assert document |> LazyHTML.query("#health-detection-4 .bg-alarm") |> Enum.count() == 2
  end

  test "offers no Dismiss to a member who may not" do
    {_html, document} =
      draw(%{detections: [threshold()], current_scope: %Scope{permissions: Permissions.for_role(:view)}})

    assert document |> LazyHTML.query("#health-detection-1 button") |> Enum.empty?()
  end

  test "says so when nothing was detected" do
    {html, _document} = draw(%{})

    assert html =~ "Nothing was detected over this period."
  end
end
