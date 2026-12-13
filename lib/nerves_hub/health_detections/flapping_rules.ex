defmodule NervesHub.HealthDetections.FlappingRules do
  @moduledoc """
  The flapping detector's rules, worked out from drop times alone.

  Times are Unix seconds, oldest first. `NervesHub.HealthDetections.FlappingDetector`
  applies `burst/2`, `still_dropping?/4` and `most_in_window/2` to each
  check's drops, and `replay/3` runs all of them over a week of a product's
  drops, for the settings page's "Checked against last week".
  """

  alias NervesHub.HealthDetections.FlappingSettings

  @doc """
  The first burst in `drops`: `settings.drops` of them within its window.

  Returns `{first, raising}`, the burst's first drop and the drop that made it
  a burst, or nil where there's none.
  """
  @spec burst([integer()], FlappingSettings.t()) :: {integer(), integer()} | nil
  def burst(drops, %FlappingSettings{drops: count, window_minutes: window}) do
    drops
    |> Enum.chunk_every(count, 1, :discard)
    |> Enum.find_value(fn [first | _rest] = chunk ->
      raising = List.last(chunk)
      if raising - first <= window * 60, do: {first, raising}
    end)
  end

  @doc """
  Whether a detection raised by the drop at `raising` is still dropping when
  it's due to be confirmed: whether any of `drops` came after `raising`,
  within the window before `confirm_minutes` after it, or since.
  """
  @spec still_dropping?([integer()], integer(), FlappingSettings.t(), integer()) :: boolean()
  def still_dropping?(drops, raising, %FlappingSettings{} = settings, until) do
    from = confirms_at(raising, settings) - settings.window_minutes * 60
    Enum.any?(drops, &(&1 > raising and &1 > from and &1 <= until))
  end

  @doc "When a detection raised by the drop at `raising` is due to be confirmed, as Unix seconds."
  @spec confirms_at(integer(), FlappingSettings.t()) :: integer()
  def confirms_at(raising, %FlappingSettings{confirm_minutes: minutes})
      when is_integer(raising) and is_integer(minutes), do: raising + minutes * 60

  @doc "The most of `drops` within one window of `window_minutes`."
  @spec most_in_window([integer()], pos_integer()) :: non_neg_integer()
  def most_in_window(drops, window_minutes) do
    window = window_minutes * 60
    times = List.to_tuple(drops)

    {most, _first} =
      Enum.reduce(0..(tuple_size(times) - 1)//1, {0, 0}, fn last, {most, first} ->
        first = first_within(times, first, elem(times, last) - window)
        {max(most, last - first + 1), first}
      end)

    most
  end

  defp first_within(times, first, from) do
    if elem(times, first) < from, do: first_within(times, first + 1, from), else: first
  end

  @doc """
  How many devices `settings` would have suspected, and how many of those
  they'd have confirmed, judging each device's drops in `drops_by_device` up
  to `until`.

  Each device is walked as the detector would have checked it: a burst raises
  a detection, confirmed if the device was still dropping when it was due
  (`still_dropping?/4`) and ended there otherwise, after which only later
  drops count toward another. One due after `until` counts as suspected.
  Connection history doesn't say whether a device was online between its
  drops, so the replay can't tell when a confirmed one would have ended, and
  a device's drops after it's first confirmed don't change the counts.
  """
  @spec replay(%{optional(term()) => [integer()]}, FlappingSettings.t(), integer()) :: %{
          suspected: non_neg_integer(),
          confirmed: non_neg_integer()
        }
  def replay(drops_by_device, %FlappingSettings{} = settings, until) do
    Enum.reduce(drops_by_device, %{suspected: 0, confirmed: 0}, fn {_device_id, drops}, counts ->
      case walk(drops, settings, until, :none) do
        :none -> counts
        :suspected -> %{counts | suspected: counts.suspected + 1}
        :confirmed -> %{suspected: counts.suspected + 1, confirmed: counts.confirmed + 1}
      end
    end)
  end

  defp walk(drops, settings, until, seen) do
    case burst(drops, settings) do
      nil ->
        seen

      {_first, raising} ->
        confirms_at = confirms_at(raising, settings)

        cond do
          confirms_at > until -> :suspected
          still_dropping?(drops, raising, settings, confirms_at) -> :confirmed
          true -> walk(Enum.drop_while(drops, &(&1 <= confirms_at)), settings, until, :suspected)
        end
    end
  end
end
