defmodule NervesHubWeb.Components.DevicePage.RefusedConnections do
  @moduledoc """
  How the Connection row of the Health tab (`ConnectionLane`) says that
  connections as the device were refused, and why, from
  `NervesHub.Devices.RefusedAttempts`.

  Anyone holding a product's secret can sign as any of its devices, so the
  copy never says the device tried, or that being refused is why it was
  offline.
  """

  use NervesHubWeb, :component
  use Gettext, backend: NervesHubWeb.Gettext

  import Number.Delimit, only: [number_to_delimited: 2]

  alias NervesHub.Devices.RefusedAttempts
  alias NervesHub.ProductNotifications.Copy
  alias NervesHubWeb.Components.DateTimes

  # Reasons listed before the rest are only counted.
  @most_reasons 3

  attr(:stretches, :list, required: true, doc: "the ones that lasted, from `RefusedAttempts.stretches/1`")

  @doc """
  What the row's summary adds: " · 84 refused, clock 7 min behind", or
  " · 158 refused for 2 reasons". Nothing when none were.
  """
  def summary(assigns) do
    assigns = assign(assigns, :reasons, RefusedAttempts.reasons(assigns.stretches))

    ~H"""
    <span :if={@reasons != []} data-refused-summary>
      · <span class="font-medium text-content-strong">{delimited(total(@reasons))}</span> {summed_up(@reasons)}
    </span>
    """
  end

  attr(:stretches, :list, required: true, doc: "the ones that lasted")
  attr(:since, DateTime, default: nil, doc: "a time beside them whose day needn't be said again")
  attr(:time_zone, :string, required: true)
  attr(:class, :any, default: nil)

  attr(:beside?, :boolean,
    default: false,
    doc: "put a reason beside its count, when it's the only one and there's room"
  )

  @doc """
  How many were refused for each reason, and from when: "84 refused from
  8:55 AM", "Clock 7 min behind".
  """
  def reasons(assigns) do
    {shown, more} = assigns.stretches |> RefusedAttempts.reasons() |> Enum.split(@most_reasons)
    assigns = assign(assigns, shown: shown, more: length(more), beside?: assigns.beside? and match?([_only], shown))

    ~H"""
    <div class={["flex flex-col gap-1", @class]}>
      <div :for={refused <- @shown} class="flex gap-1.75">
        <span class="mt-1 size-2 shrink-0 rounded-[2px] bg-reconnect-tick" aria-hidden="true"></span>
        <div class={["flex min-w-0 flex-1", if(@beside?, do: "flex-wrap justify-between gap-x-3", else: "flex-col")]}>
          <span class="text-xs font-medium text-content-strong">{delimited(refused.count)} refused from {began(refused.from, @since, @time_zone)}</span>
          <.reason refused={refused} class="text-xs text-content-muted" />
        </div>
      </div>
      <span :if={@more > 0} class="pl-3.75 text-xs text-content-muted">{more_reasons(@more)}</span>
    </div>
    """
  end

  attr(:refused, :map, required: true, doc: "one of `RefusedAttempts.reasons/1`")
  attr(:class, :any, default: nil)

  @doc """
  Why they were refused: "Clock 7 min behind", "Deactivated secret nhp_8fKq2LxA…".
  """
  def reason(%{refused: %{kind: :deactivated_shared_secret, key: key}} = assigns) when key != "" do
    ~H"""
    <span class={@class}>Deactivated secret <code class="font-mono text-2xs">{@refused.key}</code></span>
    """
  end

  def reason(assigns) do
    assigns = assign(assigns, :text, reason_text(assigns.refused))

    ~H"""
    <span :if={@text} class={[@class, "wrap-anywhere"]}>{@text}</span>
    """
  end

  @doc """
  The same in a few words without any formatting, for a label: "refused once,
  clock 7 min behind", "84 connections refused for 2 reasons".
  """
  @spec in_words([RefusedAttempts.stretch()]) :: String.t()
  def in_words(stretches) do
    reasons = RefusedAttempts.reasons(stretches)

    count =
      case total(reasons) do
        1 -> "refused once"
        count -> "refused #{delimited(count)} times"
      end

    count <> why(reasons)
  end

  @doc """
  How many connections were refused, as a headline: "41 connections refused".
  """
  @spec headline([RefusedAttempts.stretch()]) :: String.t()
  def headline(stretches) do
    count = stretches |> RefusedAttempts.reasons() |> total()
    ngettext("1 connection refused", "%{delimited} connections refused", count, delimited: delimited(count))
  end

  defp summed_up(reasons), do: "refused" <> why(reasons)

  defp why([reason]) do
    case short_reason(reason) do
      nil -> ""
      text -> ", #{text}"
    end
  end

  defp why(reasons), do: " for #{length(reasons)} reasons"

  defp total(reasons), do: Enum.sum_by(reasons, & &1.count)

  defp reason_text(%{kind: :wrong_device_clock} = refused), do: refused |> clock() |> String.capitalize()
  defp reason_text(%{kind: :wrong_shared_secret}), do: "Secret doesn't match its key"
  defp reason_text(%{kind: :deactivated_shared_secret}), do: "Deactivated secret"
  defp reason_text(%{kind: :device_key_reused, key_identifier: ""}), do: "Secret belongs to another device"
  defp reason_text(%{kind: :device_key_reused, key_identifier: owner}), do: "Secret belongs to #{owner}"

  # One a newer release recorded.
  defp reason_text(_unknown), do: nil

  # As the end of a sentence, where there's less room.
  defp short_reason(%{kind: :wrong_device_clock} = refused), do: clock(refused)
  defp short_reason(%{kind: :wrong_shared_secret}), do: "secret doesn't match"
  defp short_reason(%{kind: :deactivated_shared_secret}), do: "secret deactivated"
  defp short_reason(%{kind: :device_key_reused}), do: "another device's secret"
  defp short_reason(_unknown), do: nil

  defp clock(%{clock_offset_seconds: nil}), do: "clock is wrong"

  # One only a little behind may be a connection that was slow to deliver what
  # the device signed.
  defp clock(%{clock_offset_seconds: offset}) do
    if Copy.surely_the_clock?(offset),
      do: "clock #{off_by(offset)}",
      else: "clock #{off_by(offset)}, or a slow connection"
  end

  defp off_by(offset) when offset < 0, do: "#{rounded(-offset)} behind"
  defp off_by(offset), do: "#{rounded(offset)} ahead"

  # As the notification about it rounds it
  # (`NervesHub.ProductNotifications.Copy`), up to years: a device with no
  # battery behind its clock starts in 1970.
  defp rounded(seconds) when seconds < 2 * 3600, do: "#{max(round(seconds / 60), 1)} min"
  defp rounded(seconds) when seconds < 2 * 86_400, do: "#{round(seconds / 3600)} hr"
  defp rounded(seconds) when seconds < 2 * 31_536_000, do: "#{delimited(round(seconds / 86_400))} days"
  defp rounded(seconds), do: "#{delimited(round(seconds / 31_557_600))} years"

  defp began(at, since, time_zone) do
    same_day? = since && DateTimes.day_key(at, time_zone) == DateTimes.day_key(since, time_zone)
    DateTimes.to_local_string(at, time_zone, if(same_day?, do: :time, else: :short_datetime), false)
  end

  defp more_reasons(count), do: ngettext("and 1 more reason", "and %{count} more reasons", count)

  defp delimited(count), do: number_to_delimited(count, precision: 0)
end
