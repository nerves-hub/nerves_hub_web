defmodule NervesHub.HealthDetections.AlarmSettingsTest do
  use ExUnit.Case, async: true

  alias NervesHub.HealthDetections.AlarmRule
  alias NervesHub.HealthDetections.AlarmSettings

  defp settings(rules, default \\ :none) do
    %AlarmSettings{
      default: default,
      rules: Enum.map(rules, fn {pattern, level} -> %AlarmRule{pattern: pattern, counts_as: level} end)
    }
  end

  describe "counts_as/2" do
    test "an exact rule wins over a prefix, and a longer prefix over a shorter one" do
      settings =
        settings([
          {"SoilProbe.*", :warning},
          {"SoilProbe.Pump*", :none},
          {"SoilProbe.SensorTimeout", :unhealthy}
        ])

      assert AlarmSettings.counts_as(settings, "SoilProbe.SensorTimeout") == :unhealthy
      assert AlarmSettings.counts_as(settings, "SoilProbe.PumpStalled") == :none
      assert AlarmSettings.counts_as(settings, "SoilProbe.BatteryLow") == :warning
    end

    test "a name no rule matches counts as the default" do
      assert AlarmSettings.counts_as(settings([{"SoilProbe.*", :warning}]), "disk_almost_full") == :none
      assert AlarmSettings.counts_as(settings([], :warning), "disk_almost_full") == :warning
    end

    test "a * anywhere but the end is part of the name" do
      settings = settings([{"Probe*Low", :warning}])

      assert AlarmSettings.counts_as(settings, "Probe*Low") == :warning
      assert AlarmSettings.counts_as(settings, "ProbeBatteryLow") == :none
    end
  end

  describe "changeset/2" do
    test "takes rules and minutes" do
      changeset =
        AlarmSettings.changeset(%AlarmSettings{}, %{
          confirm_minutes: 0,
          clear_minutes: 30,
          default: :warning,
          rules: [%{pattern: " SoilProbe.* ", counts_as: :unhealthy}]
        })

      assert changeset.valid?

      assert %AlarmSettings{confirm_minutes: 0, rules: [%AlarmRule{pattern: "SoilProbe.*"}]} =
               Ecto.Changeset.apply_changes(changeset)
    end

    test "refuses two rules for one name, a bare *, and minutes out of range" do
      refute AlarmSettings.changeset(%AlarmSettings{}, %{
               rules: [%{pattern: "A", counts_as: :warning}, %{pattern: "A", counts_as: :none}]
             }).valid?

      refute AlarmSettings.changeset(%AlarmSettings{}, %{rules: [%{pattern: "*", counts_as: :warning}]}).valid?
      refute AlarmSettings.changeset(%AlarmSettings{}, %{clear_minutes: 0}).valid?
      refute AlarmSettings.changeset(%AlarmSettings{}, %{confirm_minutes: 1_441}).valid?
    end

    test "counts a pattern's length in code points, not what displays as one" do
      combining = "e" <> String.duplicate("\u0301", 255)
      assert String.length(combining) == 1

      refute AlarmSettings.changeset(%AlarmSettings{}, %{rules: [%{pattern: combining, counts_as: :warning}]}).valid?

      assert AlarmSettings.changeset(%AlarmSettings{}, %{
               rules: [%{pattern: String.duplicate("é", 255), counts_as: :warning}]
             }).valid?
    end
  end
end
