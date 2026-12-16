defmodule NervesHubWeb.Components.DeviceHealth.StatusBadgeTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias NervesHubWeb.Components.DeviceHealth.StatusBadge

  @memory %{
    "id" => 1,
    "kind" => "threshold",
    "key" => "mem_used_percent",
    "level" => "warning",
    "direction" => "up",
    "threshold" => 85,
    "since" => "2026-12-09T03:10:00Z"
  }
  @flapping %{
    "id" => 2,
    "kind" => "flapping",
    "key" => "connection",
    "level" => "warning",
    "since" => "2026-12-10T11:00:00Z"
  }
  @disk %{@memory | "id" => 3, "key" => "disk_used_percentage", "level" => "unhealthy", "threshold" => 95}
  @alarm %{
    "id" => 4,
    "kind" => "alarm",
    "key" => "SoilProbe.SensorTimeout",
    "level" => "unhealthy",
    "since" => "2026-12-09T16:15:00Z"
  }

  defp badge(health, attrs \\ %{}) do
    render_component(&StatusBadge.render/1, Map.merge(%{health: health}, attrs)) |> squash()
  end

  defp squash(html), do: html |> String.replace(~r/\s+/, " ")

  defp health(status, causes),
    do: %{status: status, causes: causes, status_reasons: nil, status_since: ~U[2026-12-09 03:10:00Z]}

  test "names what makes it Warning, and how many others count" do
    html = badge(health(:warning, [@memory, @flapping]))

    assert html =~ "Warning<span class=\"font-normal\"> · Memory over 85%</span>"
    assert html =~ "+1"
  end

  test "names the one at the status's level, leaving out those below it" do
    html = badge(health(:unhealthy, [@memory, @disk]))

    assert html =~ "Unhealthy<span class=\"font-normal\"> · Disk over 95%</span>"
    refute html =~ "+1"
  end

  test "lists every one on hover, with when each began" do
    html = badge(health(:warning, [@memory, @flapping]), %{id: "badge", time_zone: "Etc/UTC"})

    assert html =~ ~s(id="badge-why")
    assert html =~ "Warning since Dec 9, 3:10 AM"
    assert html =~ "Memory over 85%, since Dec 9, 3:10 AM"
    assert html =~ "Flapping connections, since Dec 10, 11:00 AM"
    assert html =~ "Named for the one that has counted longest."
  end

  test "names an alarm by the last part of its name, and gives it whole on hover" do
    html = badge(health(:unhealthy, [@alarm, @memory]), %{id: "badge", time_zone: "Etc/UTC"})

    assert html =~ "Unhealthy<span class=\"font-normal\"> · SensorTimeout alarm</span>"
    assert html =~ ~s(<span class="font-mono">SoilProbe.SensorTimeout</span> alarm, since Dec 9, 4:15 PM)
    assert html =~ "bg-alarm"
  end

  test "falls back to a row's threshold reasons when it has no causes" do
    reasons = %{"warning" => %{"cpu_temp" => %{"operator" => "lte", "threshold" => 5}}}
    html = badge(%{status: :warning, causes: [], status_reasons: reasons, status_since: nil})

    assert html =~ "CPU temperature under 5 °C"
  end

  test "names no reason for a row that isn't Warning or Unhealthy" do
    # A threshold dismissed while its metric is still over it.
    reasons = %{"warning" => %{"mem_used_percent" => %{"operator" => "gt", "threshold" => 70}}}
    health = %{status: :healthy, causes: [], status_reasons: reasons, status_since: nil}

    assert StatusBadge.causes(health) == []
    refute badge(health) =~ "Memory"
  end

  test "names nothing when Healthy, Unknown or no longer reporting" do
    assert badge(health(:healthy, [])) =~ "Healthy"
    assert badge(nil) =~ "Unknown"
    assert badge(health(:warning, [@memory]), %{stale?: true}) =~ "No recent data"
    refute badge(health(:warning, [@memory]), %{stale?: true}) =~ "Memory"
  end
end
