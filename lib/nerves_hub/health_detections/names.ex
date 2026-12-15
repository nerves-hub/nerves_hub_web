defmodule NervesHub.HealthDetections.Names do
  @moduledoc """
  What a person reads a detection as, wherever it's named: the health badge
  and its tooltip, the Health tab, the Activity tab.

  A threshold is its metric, which way it went and the threshold, such as
  "Memory over 85%". The others are named for what they are: "Flapping
  connections", "Failing updates", "Memory anomaly", "Unlike its peers", and
  an alarm by the last part of its name, "SensorTimeout alarm". Failing
  updates are named in full by the firmware and the count: "Update to 2.5.0
  failed 4 times".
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
  def cause(%{"kind" => "update_failure"}, _labels), do: "Failing updates"
  def cause(%{"kind" => "anomaly", "key" => key}, labels), do: metric(key, labels) <> " anomaly"
  def cause(%{"kind" => "outlier"}, _labels), do: "Unlike its peers"
  def cause(%{"kind" => "alarm", "key" => key}, _labels), do: alarm(key)
  def cause(%{"key" => key}, labels), do: metric(key, labels)

  @doc """
  An alarm named short enough to lead a badge: the last part of its name
  after a dot, and "alarm", such as "SensorTimeout alarm" for
  `SoilProbe.SensorTimeout`. Where there's room, show the whole name.
  """
  @spec alarm(String.t()) :: String.t()
  def alarm(name) when is_binary(name) do
    short =
      name
      |> String.split(".")
      |> Enum.reject(&(&1 == ""))
      |> List.last()
      |> case do
        nil -> name
        last -> last
      end

    short <> " alarm"
  end

  @doc ~s(A threshold as a person reads it: "Memory over 85%", or "Memory over its threshold" without one.)
  @spec threshold(String.t(), String.t() | atom() | nil, number() | nil, %{optional(String.t()) => String.t()}) ::
          String.t()
  def threshold(key, direction, threshold, labels \\ %{})

  def threshold(key, direction, threshold, labels) when is_number(threshold),
    do: "#{metric(key, labels)} #{way(direction)} #{value(key, threshold)}"

  def threshold(key, direction, _none, labels), do: "#{metric(key, labels)} #{way(direction)} its threshold"

  @doc """
  A threshold or failing updates detection as a person reads it: a
  threshold by the threshold it's over at its level, "Memory over 85%", and
  failing updates as `update_failure/2` names them.
  """
  @spec detection(Detection.t(), %{optional(String.t()) => String.t()}) :: String.t()
  def detection(detection, labels \\ %{})

  def detection(%Detection{kind: :threshold} = detection, labels),
    do: threshold(detection.key, detection.direction, threshold_value(detection), labels)

  def detection(%Detection{kind: :update_failure} = detection, _labels), do: update_failure(detection)

  @doc """
  Failing updates as a person reads them, by the firmware the latest
  failure was to and how many have failed in a row: "Update to 2.5.0 failed
  4 times", or "Reverted from 2.5.0 4 times" when every one reverted.
  `in_a_row: true` adds " in a row" to a count above one.
  """
  @spec update_failure(Detection.t(), keyword()) :: String.t()
  def update_failure(%Detection{kind: :update_failure} = detection, opts \\ []) do
    failure = Detection.update_failure(detection)
    count = max(round(detection.latest || 0), 1)
    firmware = firmware_name(failure.target)

    named =
      if failure.counts.reverted == count,
        do: "Reverted from #{firmware} #{times(count)}",
        else: "Update to #{firmware} failed #{times(count)}"

    if opts[:in_a_row] && count > 1, do: named <> " in a row", else: named
  end

  @doc ~s(A firmware as a failing update names it: its version, else the start of its UUID, else "new firmware".)
  @spec firmware_name(%{uuid: String.t(), version: String.t() | nil} | nil) :: String.t()
  def firmware_name(%{version: version}) when is_binary(version) and version != "", do: version
  def firmware_name(%{uuid: uuid}) when is_binary(uuid), do: String.slice(uuid, 0, 8)
  def firmware_name(_none), do: "new firmware"

  @doc ~s("once", "twice" or "4 times".)
  @spec times(non_neg_integer()) :: String.t()
  def times(1), do: "once"
  def times(2), do: "twice"
  def times(count), do: "#{count} times"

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
