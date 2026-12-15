defmodule NervesHub.HealthDetections.NamesTest do
  use ExUnit.Case, async: true

  alias NervesHub.HealthDetections.Names

  describe "in_sentence/2" do
    test "lowers a name of the platform's own, unless it begins with an acronym" do
      assert Names.in_sentence("mem_used_mb") == "memory"
      assert Names.in_sentence("load_1min") == "load (1 min)"
      assert Names.in_sentence("cpu_usage_percent") == "CPU"
      assert Names.in_sentence("cpu_temp") == "CPU temperature"
    end

    test "keeps a product's label, or a key it gave no label, as written" do
      assert Names.in_sentence("battery_mv", %{"battery_mv" => "Battery"}) == "Battery"
      assert Names.in_sentence("battery_mv") == "battery_mv"
    end
  end
end
