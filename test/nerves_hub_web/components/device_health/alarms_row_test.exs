defmodule NervesHubWeb.Components.DeviceHealth.AlarmsRowTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias NervesHub.HealthDetections.AlarmRule
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.Support.Utils
  alias NervesHubWeb.Components.DeviceHealth.AlarmsRow

  defp row(alarms, time_zone \\ "UTC") do
    render_component(&AlarmsRow.render/1, %{id: "alarms", alarms: alarms, time_zone: time_zone})
  end

  test "says when an alarm raised today started, as a time" do
    raised_at = DateTime.utc_now()
    time_zone = Utils.midday_time_zone()
    time = raised_at |> DateTime.shift_zone!(time_zone) |> Calendar.strftime("%-I:%M %p")

    assert row([{"DiskAlmostFull", nil, raised_at}], time_zone) =~ ~r/since\s+<time[^>]*>#{time}<\/time>/
  end

  test "gives the date as well for an alarm raised before today" do
    html = row([{"DiskAlmostFull", "/data", ~U[2026-03-05 22:41:17.000000Z]}])

    assert html =~ ~r/since\s+<time[^>]*>Mar 5, 10:41 PM<\/time>/
  end

  test "says when it started in the viewer's zone" do
    html = row([{"DiskAlmostFull", nil, ~U[2026-03-05 22:41:17.000000Z]}], "America/New_York")

    assert html =~ ~r/since\s+<time[^>]*>Mar 5, 5:41 PM<\/time>/
  end

  test "says none are active when there are none" do
    assert row(nil) =~ "None active"
  end

  test "lists the alarms the product ignores last, marked Ignored, still counting them" do
    now = DateTime.utc_now()

    html =
      render_component(&AlarmsRow.render/1, %{
        id: "alarms",
        alarms: [{"NervesHubLink.UpdateInProgress", nil, now}, {"SoilProbe.BatteryLow", "3.41 V", now}],
        settings: %AlarmSettings{}
      })

    assert html =~ "2 active"
    refute html =~ "active, ignored"
    [battery, updating] = html |> String.split("<li") |> Enum.drop(1)
    assert battery =~ "SoilProbe.BatteryLow" and battery =~ "border-l-alarm"
    assert updating =~ "NervesHubLink.UpdateInProgress" and updating =~ "Ignored"
    refute updating =~ "border-l-alarm"
  end

  test "drops the blue when every alarm raised is ignored" do
    settings = %AlarmSettings{rules: [%AlarmRule{pattern: "disk_full", counts_as: :none, ignore: true}]}

    html =
      render_component(&AlarmsRow.render/1, %{
        id: "alarms",
        alarms: [{"disk_full", "/data", DateTime.utc_now()}],
        settings: settings
      })

    assert html =~ "1 active, ignored"
    refute html =~ "text-alarm-mark"
  end
end
