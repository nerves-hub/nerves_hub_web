defmodule NervesHubWeb.Components.DeviceHealth.AlarmsRow do
  @moduledoc """
  The row of a device's active alarms at the foot of the Details tab's Health
  card: a count, then each alarm on its own line with its description and
  when it was raised under it. In blue, the colour of an alarm detection
  (`alarm` in `app.css`): what it counts toward the device's health is the
  badge's to say, and the Health tab lists each with the device's other
  detections.

  An alarm its product ignores (`AlarmSettings.ignored?/2`) has no detection
  behind it, so it's listed after the others, on white with no blue edge
  and marked Ignored. When every alarm raised is ignored, the bell and the
  count drop the blue too.
  """

  use NervesHubWeb, :component

  alias NervesHub.HealthDetections.AlarmSettings

  attr(:id, :string, required: true)

  attr(:alarms, :any,
    required: true,
    doc: "`NervesHub.Devices.Alarms.current_alarms_for_device/1`: `[{alarm, description, raised_at}]`, or nil"
  )

  attr(:time_zone, :string, default: "UTC")

  attr(:settings, AlarmSettings,
    default: %AlarmSettings{},
    doc: "the product's alarm settings, for which alarms it ignores"
  )

  def render(assigns) do
    {ignored, kept} =
      Enum.split_with(assigns.alarms || [], fn {alarm, _description, _raised_at} ->
        AlarmSettings.ignored?(assigns.settings, alarm)
      end)

    assigns =
      assign(assigns,
        listed: Enum.map(kept, &{&1, false}) ++ Enum.map(ignored, &{&1, true}),
        all_ignored?: kept == [] and ignored != []
      )

    ~H"""
    <div class="px-4">
      <div id={@id} class="flex flex-col gap-2.5 border-t border-line-subtle pt-3 pb-3.5 text-ui/4">
        <div class="flex items-center gap-2.5">
          <span
            class={["lucide-bell size-3.75", if(@alarms && !@all_ignored?, do: "text-alarm-mark", else: "text-content-faint")]}
            aria-hidden="true"
          ></span>
          <span class="font-medium text-content-body">Alarms</span>
          <span :if={!@alarms} class="text-content-muted">None active</span>
          <span :if={@alarms && @all_ignored?} class="text-content-muted">{Enum.count(@alarms)} active, ignored</span>
          <span :if={@alarms && !@all_ignored?} class="font-medium text-alarm-content">{Enum.count(@alarms)} active</span>
        </div>
        <ul :if={@alarms} class="flex flex-col gap-1.5 pl-6.25">
          <li
            :for={{{alarm, description, raised_at}, ignored?} <- @listed}
            class={[
              "flex min-w-0 flex-col gap-0.5 rounded border border-line-default px-2.5 py-1.5",
              if(ignored?, do: "bg-surface-raised", else: "border-l-2 border-l-alarm bg-surface-muted")
            ]}
          >
            <span class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
              <code class="font-mono text-xs/4 font-semibold break-all text-content-strong">{alarm}</code>
              <span
                :if={ignored?}
                class="inline-flex shrink-0 items-center gap-1 rounded-xs border border-line-default bg-surface-muted px-1.25 py-px text-2xs/3.5 font-medium text-content-muted"
              >
                <span class="lucide-eye-off--bold size-2.5" aria-hidden="true"></span> Ignored
              </span>
            </span>
            <span :if={description?(description)} class="font-mono text-xs/4 break-all text-content-muted">{description}</span>
            <span class="font-mono text-xs/4 text-content-muted">
              since <.local_datetime at={raised_at} time_zone={@time_zone} format={since_format(raised_at, @time_zone)} zone_label={false} />
            </span>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  # The time alone for an alarm raised today, which most are; the date as
  # well once it has been up since an earlier day.
  defp since_format(raised_at, time_zone) do
    if day_key(raised_at, time_zone) == day_key(DateTime.utc_now(), time_zone), do: :time, else: :short_datetime
  end

  defp description?(description) do
    is_binary(description) and byte_size(description) > 0 and description != "[]"
  end
end
