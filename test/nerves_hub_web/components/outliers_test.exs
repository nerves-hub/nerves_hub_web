defmodule NervesHubWeb.Components.OutliersTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias NervesHubWeb.Components.Outliers

  describe "strip/1" do
    test "draws a group whose readings are all but equal" do
      # One device a denormal away from the rest, which read exactly 0.
      values = [{2, 5.0e-324} | for(id <- 3..12, do: {id, 0.0})]

      html = render_component(&Outliers.strip/1, key: "fan_rpm", values: values, outliers: [], typical: 0.0)

      assert html =~ "Fan rpm across the group"
      assert length(Regex.scan(~r/<circle /, html)) == 11
    end
  end

  describe "a group's strips" do
    # Three groups: 2 GB with two outliers, 4 GB with none, and 8 GB too small
    # to compare.
    @result %{
      period: "24h",
      groups: [
        %{firmware_uuid: "a", firmware: %{version: "2.4.0"}, ram_mb: 4096, devices: 30, compared?: true},
        %{firmware_uuid: "a", firmware: %{version: "2.4.0"}, ram_mb: 2048, devices: 12, compared?: true},
        %{firmware_uuid: "a", firmware: %{version: "2.4.0"}, ram_mb: 8192, devices: 3, compared?: false}
      ],
      devices: [
        %{
          id: 1,
          identifier: "busy",
          firmware_uuid: "a",
          ram_mb: 2048,
          metrics: [
            %{key: "cpu_usage_percent", direction: :up, share: 1.0, hours: 8, value: 80.0, typical: 11.0, score: 9.0},
            %{key: "fan_rpm", direction: :up, share: 1.0, hours: 8, value: 900.0, typical: 300.0, score: 6.0}
          ]
        },
        %{
          id: 2,
          identifier: "warm",
          firmware_uuid: "a",
          ram_mb: 2048,
          metrics: [%{key: "cpu_temp", direction: :up, share: 0.5, hours: 8, value: 70.0, typical: 48.0, score: 4.0}]
        }
      ]
    }

    test "the group with the most outliers comes first, then the order they were found" do
      assert [{%{ram_mb: 2048}, 2}, {%{ram_mb: 4096}, 0}] = Outliers.ranked_groups(@result)
      assert Outliers.default_group(@result) == {"a", 2048}
      assert Outliers.default_group(%{@result | groups: [], devices: []}) == nil
      assert Outliers.compared?(@result, {"a", 4096})
      refute Outliers.compared?(@result, {"a", 8192})
    end

    test "the everyday metrics, then any other one a device is out on" do
      keys = Outliers.strip_keys(@result, {"a", 2048})
      assert List.last(keys) == "fan_rpm"
      assert "cpu_usage_percent" in keys
      refute "fan_rpm" in Outliers.strip_keys(@result, {"a", 4096})
    end

    test "each strip reported, with its outliers and its typical value" do
      spread = %{
        "cpu_usage_percent" => [{1, 80.0}, {3, 10.0}, {4, 12.0}],
        "cpu_temp" => [{2, 70.0}, {3, 48.0}, {4, 47.0}]
      }

      strips = Outliers.strips(@result, {"a", 2048}, spread)

      # In the strips' own order, and only those the spread has readings for.
      assert Enum.map(strips, & &1.key) == ["cpu_temp", "cpu_usage_percent"]

      cpu = Enum.find(strips, &(&1.key == "cpu_usage_percent"))
      assert cpu.outliers == [{1, "busy"}]
      assert cpu.typical == 12.0

      temp = Enum.find(strips, &(&1.key == "cpu_temp"))
      assert temp.outliers == [{2, "warm"}]
    end
  end
end
