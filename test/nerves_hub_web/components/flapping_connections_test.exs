defmodule NervesHubWeb.Components.FlappingConnectionsTest do
  use ExUnit.Case, async: true

  alias NervesHubWeb.Components.FlappingConnections

  test "writes a drop's place in a burst as an ordinal" do
    assert FlappingConnections.ordinal(3) == "third"
    assert FlappingConnections.ordinal(11) == "11th"
    assert FlappingConnections.ordinal(13) == "13th"
    assert FlappingConnections.ordinal(21) == "21st"
    assert FlappingConnections.ordinal(22) == "22nd"
    assert FlappingConnections.ordinal(23) == "23rd"
    assert FlappingConnections.ordinal(100) == "100th"
  end
end
