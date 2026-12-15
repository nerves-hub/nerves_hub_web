defmodule NervesHub.HealthDetections.Names do
  @moduledoc """
  What a person reads a detection as, wherever it's named: the health badge
  and its tooltip, the Health tab, the Activity tab.

  A threshold is its metric, which way it went and the threshold, such as
  "Memory over 85%". The others are named for what they are: "Flapping
  connections", "Memory anomaly", "Unlike its peers".
  """

  alias NervesHub.Anomalies
  alias NervesHub.HealthDetections.Detection

  # Short enough to lead a badge, for the metrics devices report by default.
  @metric_names %{
    "cpu_usage_percent" => "CPU",
    "cpu_temp" => "CPU temperature",
    "disk_used_percentage" => "Disk",
    "load_1min" => "Load (1 min)",
    "load_5min" => "Load (5 min)",
    "load_15min" => "Load (15 min)",
    "mem_used_mb" => "Memory",
    "mem_used_percent" => "Memory"
  }

  @doc """
  A metric's name: a short one for those devices report by default, else
  the label its product gave it (`labels`), else the key as sent.
  """
  @spec metric(String.t(), %{optional(String.t()) => String.t()}) :: String.t()
  def metric(key, labels \\ %{}), do: Map.get(@metric_names, key) || Map.get(labels || %{}, key) || key

  @doc """
  A metric's name inside a sentence: "memory" for Memory, but "CPU" and
  "CPU temperature" as they are, and a product's own label or a key as
  written.
  """
  @spec in_sentence(String.t(), %{optional(String.t()) => String.t()}) :: String.t()
  def in_sentence(key, labels \\ %{}) do
    case Map.get(@metric_names, key) do
      nil -> metric(key, labels)
      name -> if acronym?(name), do: name, else: lcfirst(name)
    end
  end

  defp acronym?(name) do
    [first_word | _rest] = String.split(name, " ")
    first_word == String.upcase(first_word)
  end

  defp lcfirst(<<first::utf8, rest::binary>>), do: String.downcase(<<first::utf8>>) <> rest

  @doc """
  A detection that counts toward a device's status, from the map
  `device_health.causes` keeps it as.
  """
  @spec cause(map(), %{optional(String.t()) => String.t()}) :: String.t()
  def cause(cause, labels \\ %{})

  def cause(%{"kind" => "threshold", "key" => key} = cause, labels),
    do: threshold(key, cause["direction"], cause["threshold"], labels)

  def cause(%{"kind" => "flapping"}, _labels), do: "Flapping connections"
  def cause(%{"kind" => "anomaly", "key" => key}, labels), do: metric(key, labels) <> " anomaly"
  def cause(%{"kind" => "outlier"}, _labels), do: "Unlike its peers"
  def cause(%{"key" => key}, labels), do: metric(key, labels)

  @doc ~s(A threshold as a person reads it: "Memory over 85%", or "Memory over its threshold" without one.)
  @spec threshold(String.t(), String.t() | atom() | nil, number() | nil, %{optional(String.t()) => String.t()}) ::
          String.t()
  def threshold(key, direction, threshold, labels \\ %{})

  def threshold(key, direction, threshold, labels) when is_number(threshold),
    do: "#{metric(key, labels)} #{way(direction)} #{value(key, threshold)}"

  def threshold(key, direction, _none, labels), do: "#{metric(key, labels)} #{way(direction)} its threshold"

  @doc """
  A threshold detection as a person reads it, by the threshold it's over at
  its level: "Memory over 85%".
  """
  @spec detection(Detection.t(), %{optional(String.t()) => String.t()}) :: String.t()
  def detection(%Detection{kind: :threshold} = detection, labels \\ %{}),
    do: threshold(detection.key, detection.direction, threshold_value(detection), labels)

  @doc """
  The threshold a threshold detection is over, from what it was judged by
  (`metadata`): the alert threshold while it's Unhealthy, else the warning
  one.
  """
  @spec threshold_value(Detection.t()) :: number() | nil
  def threshold_value(%Detection{kind: :threshold, level: level, metadata: metadata}),
    do: metadata[if(level == :unhealthy, do: "alert", else: "warning")]

  @doc """
  A threshold named with the level it's at, as the Health tab lists it:
  "Memory over its Warning threshold, 85%".
  """
  @spec threshold_at(String.t(), String.t() | atom() | nil, atom(), number() | nil, %{
          optional(String.t()) => String.t()
        }) ::
          String.t()
  def threshold_at(key, direction, level, threshold, labels \\ %{}) do
    named =
      "#{metric(key, labels)} #{way(direction)} its #{if level == :unhealthy, do: "Alert", else: "Warning"} threshold"

    if is_number(threshold), do: "#{named}, #{value(key, threshold)}", else: named
  end

  @doc """
  A flapping connection as a person reads it, by its drops: "14 drops in
  7 h", every drop since it began over the time from the first to the
  last.
  """
  @spec flapping(Detection.t()) :: String.t()
  def flapping(%Detection{kind: :flapping, latest: latest, started_at: started_at, last_outside_at: last}) do
    drops = round(latest || 0)
    "#{drops} #{if drops == 1, do: "drop", else: "drops"} in #{span(DateTime.diff(last || started_at, started_at))}"
  end

  # "40 m" under an hour, "7 h" from one on.
  defp span(seconds) when seconds < 3_600, do: "#{max(round(seconds / 60), 1)} m"
  defp span(seconds), do: "#{round(seconds / 3_600)} h"

  @doc ~s(A reading of `key` with its unit, such as "85%", "1,240 MB" or "72 °C".)
  @spec value(String.t(), number()) :: String.t()
  def value("cpu_temp", value), do: Anomalies.format_value("cpu_temp", value) <> " °C"
  def value(key, value), do: Anomalies.format_value(key, value)

  defp way(direction) when direction in [:down, "down"], do: "under"
  defp way(_up), do: "over"
end
