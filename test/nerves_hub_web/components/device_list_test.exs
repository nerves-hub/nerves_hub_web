defmodule NervesHubWeb.Components.DeviceListTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.Firmwares.FirmwareMetadata
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHubWeb.Components.DeviceList

  @now ~U[2026-11-17 12:00:00Z]

  defp group(attrs \\ []) do
    struct!(
      %DeploymentGroup{
        is_active: true,
        current_release: %DeploymentRelease{firmware: %Firmware{uuid: "release", version: "2.4.0"}}
      },
      attrs
    )
  end

  defp device(attrs) do
    struct!(
      %Device{
        firmware_metadata: %FirmwareMetadata{uuid: "older", version: "2.3.2"},
        update_mode: :automatic,
        consecutive_failed_updates: 0,
        deployment_group: group()
      },
      attrs
    )
  end

  describe "update_state/3" do
    test "an update in progress comes first, with the firmware it installs" do
      device = device(inflight_update: %{firmware: %Firmware{version: "2.4.0"}})
      progress = %{stage: "downloading", percent: 43}

      assert DeviceList.update_state(device, progress, @now) == {:updating, progress, "2.4.0"}
    end

    test "a device running the release is up to date" do
      device = device(firmware_metadata: %FirmwareMetadata{uuid: "release", version: "2.4.0"})

      assert DeviceList.update_state(device, nil, @now) == :up_to_date
    end

    test "a device that can take the release is waiting for it" do
      assert DeviceList.update_state(device([]), nil, @now) == {:waiting, "2.4.0"}
    end

    test "a device blocked after failures is failing to take the release" do
      device = device(updates_blocked_until: DateTime.add(@now, 2, :hour), consecutive_failed_updates: 9)

      assert DeviceList.update_state(device, nil, @now) == {:failing, "2.4.0", 9}
    end

    test "a device blocked without a failure is in the penalty box" do
      until = DateTime.add(@now, 2, :hour)
      device = device(updates_blocked_until: until)

      assert DeviceList.update_state(device, nil, @now) == {:blocked, until}
    end

    test "says so when updates are off or the group is paused" do
      assert DeviceList.update_state(device(update_mode: :off), nil, @now) == :updates_off
      assert DeviceList.update_state(device(deployment_group: group(is_active: false)), nil, @now) == :group_paused
    end

    test "says nothing of a device in no group unless its updates are off" do
      assert DeviceList.update_state(device(deployment_group: nil), nil, @now) == nil
      assert DeviceList.update_state(device(deployment_group: nil, update_mode: :off), nil, @now) == :updates_off
    end

    test "says nothing of a device that hasn't reported its firmware" do
      assert DeviceList.update_state(device(firmware_metadata: nil), nil, @now) == nil
    end
  end

  describe "attention_reason/3" do
    defp failing(attrs \\ []) do
      struct!(
        %Detection{
          kind: :update_failure,
          key: "firmware_update",
          stage: :confirmed,
          latest: 4.0,
          metadata: %{"target" => %{"uuid" => "release", "version" => "2.4.0"}, "counts" => %{"failed" => 4}}
        },
        attrs
      )
    end

    defp unhealthy() do
      %DeviceHealth{
        status: :unhealthy,
        status_reasons: %{"unhealthy" => %{"cpu_temp" => %{"value" => 82, "threshold" => 80}}},
        causes: [
          %{"kind" => "threshold", "key" => "cpu_temp", "level" => "unhealthy", "direction" => "up", "threshold" => 80}
        ]
      }
    end

    defp seen_days_ago(days), do: %DeviceConnection{last_seen_at: DateTime.add(DateTime.utc_now(), -days, :day)}

    test "is failing updates once its detection is confirmed" do
      detection = failing()

      assert DeviceList.attention_reason(device([]), "", detection) == {:failing, detection}
      assert DeviceList.attention_reason(device([]), "", failing(stage: :suspected)) == nil
      assert DeviceList.attention_reason(device([]), "", failing(ended_at: @now)) == nil
    end

    test "says what made the device unhealthy" do
      assert DeviceList.attention_reason(device(latest_health: unhealthy())) ==
               {:unhealthy, "CPU temperature over 80 °C"}
    end

    test "finds no problem in a device that hasn't been seen for a while" do
      assert DeviceList.attention_reason(device(latest_connection: seen_days_ago(20))) == nil
      assert DeviceList.attention_reason(device(status: :provisioned, latest_connection: nil)) == nil
    end

    test "puts failing updates first, unless the list is filtered to another reason" do
      device = device(latest_health: unhealthy())

      assert {:failing, _} = DeviceList.attention_reason(device, "", failing())
      assert {:unhealthy, _} = DeviceList.attention_reason(device, "unhealthy", failing())
    end

    test "doesn't count the penalty box without a detection" do
      device = device(updates_blocked_until: DateTime.add(DateTime.utc_now(), 1, :hour), consecutive_failed_updates: 4)

      assert DeviceList.attention_reason(device) == nil
    end
  end

  describe "attention_why/5" do
    defp peers_episode(key, family), do: %Anomaly{detector: "peers", key: key, metadata: %{"family" => family}}

    test "shows an outlier's furthest-out metric, or the one in the family the list is narrowed to" do
      # Furthest out first, as `Anomalies.open_for_devices/3` gives them.
      cpu = peers_episode("cpu_usage_percent", "cpu")
      memory = peers_episode("mem_used_percent", "memory")
      device = device([])

      assert DeviceList.attention_why(device, [cpu, memory], "peers") == {:peers, cpu}
      assert DeviceList.attention_why(device, [cpu, memory], "peers", "memory") == {:peers, memory}
      assert DeviceList.attention_why(device, [cpu, memory], "peers", "disk") == {:peers, cpu}
    end
  end

  describe "health_summary/1" do
    test "names the detection that has counted longest at the status's level" do
      causes = [
        %{"kind" => "flapping", "key" => "connection", "level" => "warning"},
        %{
          "kind" => "threshold",
          "key" => "mem_used_percent",
          "level" => "unhealthy",
          "direction" => "up",
          "threshold" => 95
        },
        %{
          "kind" => "threshold",
          "key" => "disk_used_percentage",
          "level" => "unhealthy",
          "direction" => "up",
          "threshold" => 90
        }
      ]

      assert DeviceList.health_summary(%{status: :unhealthy, causes: causes}) == "Memory over 95%, +1 more"
      assert DeviceList.health_summary(%{status: :warning, causes: Enum.take(causes, 1)}) == "Flapping connections"
    end

    test "names a threshold from the reasons of a row with no causes" do
      reasons = %{"unhealthy" => %{"mem_used_percent" => %{"value" => 94.4, "threshold" => 90}}}

      assert DeviceList.health_summary(%{status: :unhealthy, causes: [], status_reasons: reasons}) == "Memory over 90%"
    end

    test "names a falling metric's threshold as under it" do
      reasons = %{"warning" => %{"cpu_temp" => %{"value" => 2, "threshold" => 5, "operator" => "lte"}}}

      assert DeviceList.health_summary(%{status: :warning, status_reasons: reasons}) == "CPU temperature under 5 °C"
    end

    test "counts the others at that level" do
      reasons = %{"unhealthy" => %{"disk_used_percentage" => %{"value" => 97}, "load_15min" => %{"value" => 6}}}

      assert DeviceList.health_summary(%{status: :unhealthy, status_reasons: reasons}) ==
               "Disk over its threshold, +1 more"
    end

    test "says so when nothing says why" do
      assert DeviceList.health_summary(%{status: :unhealthy, status_reasons: nil}) == "the device didn't say why"
    end
  end

  describe "state_tabs/1" do
    test "shows a placeholder for each count while new ones load" do
      tabs = Enum.map(DeviceList.tabs(), &Map.put(&1, :path, "/"))
      counts = %{"all" => 3, "online" => 1, "attention" => 0, "updating" => 0, "offline" => 2}

      html = render_component(&DeviceList.state_tabs/1, tabs: tabs, selected: "", counts: counts)
      refute html =~ "data-count-pending"

      html = render_component(&DeviceList.state_tabs/1, tabs: tabs, selected: "", counts: counts, loading: true)
      assert length(Regex.scan(~r/data-count-pending/, html)) == 5
    end

    test "Needs attention counts every device it lists, problems and unusual alike" do
      tabs = Enum.map(DeviceList.tabs(), &Map.put(&1, :path, "/"))

      counts = %{
        "all" => 40,
        "online" => 30,
        "attention" => 33,
        "problems" => 23,
        "held" => 4,
        "pending" => 6,
        "updating" => 0,
        "offline" => 10
      }

      tab = render_component(&DeviceList.state_tabs/1, tabs: tabs, selected: "", counts: counts) |> attention_tab()
      assert tab =~ ~r/text-alert-content[^>]*>\s*33\s*</
      refute tab =~ ~r/>\s*23\s*</
      refute tab =~ ~r/>\s*\+4\s*</
    end
  end

  defp attention_tab(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#state-tab-attention")
    |> LazyHTML.to_html()
  end

  describe "no_matches/1" do
    test "offers the removals that would bring devices back, most first" do
      suggestions = [
        %{key: :tags, text: "tags: prod", count: 214},
        %{key: :platform, text: "platform: rpi4", count: 0},
        %{key: :advanced_query, text: "search", count: 6}
      ]

      html = render_component(&DeviceList.no_matches/1, removable: 3, suggestions: suggestions, can_reset: true)

      assert html =~ "No devices match these filters"
      assert html =~ ~s(id="no-matches-remove-tags")
      assert html =~ ~s(id="no-matches-remove-advanced_query")
      refute html =~ ~s(id="no-matches-remove-platform")
      assert html =~ "Clear filters"
    end

    test "says what one filter is hiding" do
      html =
        render_component(&DeviceList.no_matches/1,
          removable: 1,
          suggestions: [%{key: :tags, text: "tags: prod", count: 1}]
        )

      assert html =~ "No devices match this filter"
      assert html =~ "Without it, 1 device would show here."
    end

    test "waits for the counts before saying anything about them" do
      html = render_component(&DeviceList.no_matches/1, removable: 2, suggestions: nil)

      assert html =~ "No devices match both filters"
      refute html =~ "Removing one"
      refute html =~ "no-matches-remove"
    end
  end
end
