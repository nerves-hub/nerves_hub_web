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
end
