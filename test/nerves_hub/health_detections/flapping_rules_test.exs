defmodule NervesHub.HealthDetections.FlappingRulesTest do
  use ExUnit.Case, async: true

  alias NervesHub.HealthDetections.FlappingRules
  alias NervesHub.HealthDetections.FlappingSettings

  @settings %FlappingSettings{drops: 3, window_minutes: 60, confirm_minutes: 90, hold_hours: 2}

  defp minutes(list), do: Enum.map(list, &(&1 * 60))

  describe "burst/2" do
    test "finds the first drops within one window" do
      assert FlappingRules.burst(minutes([0, 70, 100, 125]), @settings) == {70 * 60, 125 * 60}
    end

    test "counts a burst that takes the whole window" do
      assert FlappingRules.burst(minutes([0, 30, 60]), @settings) == {0, 60 * 60}
    end

    test "finds none when the drops are spread out, or too few" do
      assert FlappingRules.burst(minutes([0, 40, 90, 140]), @settings) == nil
      assert FlappingRules.burst(minutes([0, 1]), @settings) == nil
      assert FlappingRules.burst([], @settings) == nil
    end
  end

  describe "still_dropping?/4" do
    test "is true for a drop after the raising one within the window before it's due" do
      # Raised at 0, due at 90, so the window is 30 to 90.
      assert FlappingRules.still_dropping?(minutes([0, 45]), 0, @settings, 90 * 60)
      refute FlappingRules.still_dropping?(minutes([0, 20]), 0, @settings, 90 * 60)
    end

    test "counts a drop after it was due, when the check came late" do
      assert FlappingRules.still_dropping?(minutes([0, 95]), 0, @settings, 100 * 60)
      refute FlappingRules.still_dropping?(minutes([0, 95]), 0, @settings, 90 * 60)
    end
  end

  test "most_in_window/2 counts the busiest window" do
    assert FlappingRules.most_in_window(minutes([0, 10, 20, 100, 105, 110, 115]), 60) == 4
    assert FlappingRules.most_in_window(minutes([0]), 60) == 1
    assert FlappingRules.most_in_window([], 60) == 0
  end

  describe "replay/3" do
    test "counts each device once, as far as it got" do
      until = 10_000 * 60

      drops = %{
        # A burst, still dropping when due.
        confirmed: minutes([0, 10, 20, 60]),
        # A burst that stopped.
        suspected: minutes([0, 10, 20]),
        # Never three in an hour.
        quiet: minutes([0, 90, 200]),
        # A burst that stopped, then one that didn't.
        twice: minutes([0, 10, 20, 500, 510, 520, 560])
      }

      assert FlappingRules.replay(drops, @settings, until) == %{suspected: 3, confirmed: 2}
    end

    test "counts one due after the end as suspected" do
      assert FlappingRules.replay(%{one: minutes([0, 10, 20])}, @settings, 60 * 60) == %{suspected: 1, confirmed: 0}
    end

    test "judges with the numbers it's given" do
      drops = %{one: minutes([0, 10, 20, 60])}

      assert FlappingRules.replay(drops, %{@settings | drops: 5}, 10_000 * 60) == %{suspected: 0, confirmed: 0}

      assert FlappingRules.replay(drops, %{@settings | confirm_minutes: 200}, 10_000 * 60) == %{
               suspected: 1,
               confirmed: 0
             }
    end
  end
end
