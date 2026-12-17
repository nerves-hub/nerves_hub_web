defmodule NervesHubWeb.Components.FlappingConnections do
  @moduledoc """
  How a flapping connection's numbers are written, wherever one shows: the
  network it's on, a drop's place in a burst, and the settings' window.

  The Health signals page's Detections tab lists them
  (`NervesHubWeb.Components.Detections`), and its Settings tab edits their
  numbers (`NervesHubWeb.Components.FlappingSettings`).
  """

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3]

  ## Networks

  @doc "A network's name as a person reads it: Wi-Fi, Ethernet, Cellular."
  @spec interface_label(String.t() | nil) :: String.t() | nil
  def interface_label("wifi"), do: "Wi-Fi"
  def interface_label("ethernet"), do: "Ethernet"
  def interface_label("cellular"), do: "Cellular"
  def interface_label(_unknown), do: nil

  ## Words

  @doc ~S|"third" for 3: the drop that raises one.|
  @spec ordinal(pos_integer()) :: String.t()
  def ordinal(2), do: "second"
  def ordinal(3), do: "third"
  def ordinal(4), do: "fourth"
  def ordinal(5), do: "fifth"
  def ordinal(6), do: "sixth"
  def ordinal(7), do: "seventh"
  def ordinal(8), do: "eighth"
  def ordinal(9), do: "ninth"
  def ordinal(10), do: "tenth"
  def ordinal(count), do: figure_ordinal(count)

  @doc ~S|"3rd", "11th", "22nd": an ordinal in figures.|
  @spec figure_ordinal(pos_integer()) :: String.t()
  def figure_ordinal(count) when rem(count, 100) in 11..13, do: "#{count}th"
  def figure_ordinal(count) when rem(count, 10) == 1, do: "#{count}st"
  def figure_ordinal(count) when rem(count, 10) == 2, do: "#{count}nd"
  def figure_ordinal(count) when rem(count, 10) == 3, do: "#{count}rd"
  def figure_ordinal(count), do: "#{count}th"

  @doc ~S|"1 hour", "30 minutes": a window as the settings name it.|
  @spec window_label(pos_integer()) :: String.t()
  def window_label(minutes) when rem(minutes, 60) == 0, do: count_noun(div(minutes, 60), "hour", "hours")
  def window_label(minutes), do: "#{minutes} minutes"
end
