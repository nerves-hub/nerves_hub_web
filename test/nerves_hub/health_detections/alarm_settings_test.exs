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

  describe "ignoring" do
    test "every product ignores the alarm NervesHubLink raises through an update, until it has its own rule" do
      assert AlarmSettings.ignored?(%AlarmSettings{}, "NervesHubLink.UpdateInProgress")
      assert AlarmSettings.counts_as(%AlarmSettings{default: :warning}, "NervesHubLink.UpdateInProgress") == :none
      refute AlarmSettings.ignored?(%AlarmSettings{}, "NervesHubLink.UpdateInProgressNow")

      own = settings([{"NervesHubLink.UpdateInProgress", :warning}])
      refute AlarmSettings.ignored?(own, "NervesHubLink.UpdateInProgress")
      assert AlarmSettings.counts_as(own, "NervesHubLink.UpdateInProgress") == :warning
      assert [%AlarmRule{pattern: "NervesHubLink.UpdateInProgress", counts_as: :warning}] = AlarmSettings.rules(own)
    end

    test "a rule ignores the names it matches, and a rule that wins over it keeps one" do
      settings = %AlarmSettings{
        default: :warning,
        rules: [
          %AlarmRule{pattern: "SoilProbe.*", counts_as: :none, ignore: true},
          %AlarmRule{pattern: "SoilProbe.SensorTimeout", counts_as: :unhealthy}
        ]
      }

      assert AlarmSettings.ignored?(settings, "SoilProbe.BatteryLow")
      assert AlarmSettings.counts_as(settings, "SoilProbe.BatteryLow") == :none
      refute AlarmSettings.ignored?(settings, "SoilProbe.SensorTimeout")
      refute AlarmSettings.ignored?(settings, "disk_full")
      assert AlarmSettings.ignore_patterns(settings) == ["SoilProbe.*", "NervesHubLink.UpdateInProgress"]
    end

    test "takes ignore as what a rule counts as, and any level stops ignoring" do
      changeset =
        AlarmSettings.changeset(%AlarmSettings{}, %{
          "rules" => [
            %{"pattern" => "disk_full", "counts_as" => "ignore"},
            %{"pattern" => "mem", "counts_as" => :ignore}
          ]
        })

      assert %AlarmSettings{rules: [%AlarmRule{counts_as: :none, ignore: true}, %AlarmRule{ignore: true}] = rules} =
               Ecto.Changeset.apply_changes(changeset)

      assert %AlarmSettings{rules: [%AlarmRule{counts_as: :warning, ignore: false}]} =
               %AlarmSettings{rules: rules}
               |> AlarmSettings.changeset(%{rules: [%{pattern: "disk_full", counts_as: :warning}]})
               |> Ecto.Changeset.apply_changes()
    end

    test "drops a rule that does what the built-in for its name does, and doesn't count built-ins toward the most" do
      rules = for index <- 1..AlarmSettings.max_rules(), do: %{pattern: "Probe.#{index}", counts_as: :warning}
      built_in = %{pattern: "NervesHubLink.UpdateInProgress", counts_as: "ignore"}
      changeset = AlarmSettings.changeset(%AlarmSettings{}, %{rules: rules ++ [built_in]})

      assert changeset.valid?
      saved = Ecto.Changeset.apply_changes(changeset)
      assert length(saved.rules) == AlarmSettings.max_rules()
      assert length(AlarmSettings.rules(saved)) == AlarmSettings.max_rules() + 1

      assert %AlarmSettings{rules: [%AlarmRule{counts_as: :none, ignore: false}]} =
               %AlarmSettings{}
               |> AlarmSettings.changeset(%{rules: [%{built_in | counts_as: :none}]})
               |> Ecto.Changeset.apply_changes()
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
