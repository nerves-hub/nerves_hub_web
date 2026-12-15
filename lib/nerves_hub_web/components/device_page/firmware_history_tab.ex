defmodule NervesHubWeb.Components.DevicePage.FirmwareHistoryTab do
  @moduledoc """
  The device page's Firmware History tab: every update sent to the device and
  the firmware it ran, as one timeline down a rail (`NervesHub.Devices.FirmwareHistory`).

  Each entry is an update attempt, with the firmware it installed inside it;
  an install no update led to, such as the firmware the device first connected
  with or one it fell back to; or a run of unsuccessful attempts at the same
  firmware, summed up with a chart of attempts a day and the reasons they
  ended. A run's attempts open under it, 25 at a time, and clicking one of
  its reasons lists only the attempts that ended that way. A run that was
  confirmed as failing updates carries a strip saying so, with Dismiss while
  it's open (`NervesHub.HealthDetections.UpdateFailures.for_runs/3`).

  An update in progress shows how far it has got from the page's own progress
  assigns, and the timeline is read again shortly after an update moves on to
  another stage or the device comes back online. On a phone the date moves
  inside each entry, beside a narrower rail.
  """

  use NervesHubWeb, tab_component: :firmware_history

  alias NervesHub.Anomalies
  alias NervesHub.Branding
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.FirmwareHistory
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.UpdateFailures
  alias NervesHubWeb.Components.AnomalyDismissal
  alias NervesHubWeb.Components.FailingUpdates
  alias NervesHubWeb.Components.Fleet
  alias NervesHubWeb.Components.Pager
  alias NervesHubWeb.Components.UpdateProgress
  alias NervesHubWeb.Helpers.Timezone

  # How many of a run's attempts are listed at first, and added by each
  # "Show more".
  @run_attempts_step 25

  # How long after an update changes stage the timeline is read again, so a
  # burst of reports reads it once.
  @refresh_delay 1_000

  @progress_stages ["downloading", "updating"]

  @active_statuses DeviceUpdateAttempt.active_statuses()

  def tab_params(params, _uri, socket) do
    page_number = String.to_integer(Map.get(params, "page_number", "1"))
    page_size = String.to_integer(Map.get(params, "page_size", "25"))

    socket
    |> assign(:history_runs, %{})
    |> assign(:history_refresh_scheduled, false)
    |> assign(:history_failing_dismissing, nil)
    |> load_history(page_number, page_size)
    |> cont()
  end

  def cleanup() do
    [
      :history_entries,
      :history_pager,
      :history_runs,
      :history_refresh_scheduled,
      :history_failing,
      :history_failing_dismissing
    ]
  end

  defp load_history(socket, page_number, page_size) do
    %{device: device, time_zone: time_zone} = socket.assigns

    {entries, pager} = FirmwareHistory.page(device, page_number, page_size, Timezone.resolve(time_zone))

    runs = for %{kind: :run} = run <- entries, do: run

    socket
    |> assign(:history_entries, entries)
    |> assign(:history_pager, pager)
    |> assign(:history_failing, UpdateFailures.for_runs(socket.assigns.current_scope, device, runs))
    |> reload_runs()
  end

  # The runs left open stay open across a reload while they're still on the
  # page.
  defp reload_runs(socket) do
    runs =
      for %{kind: :run, key: key} = run <- socket.assigns.history_entries,
          state = socket.assigns.history_runs[key],
          into: %{} do
        {key, load_run_attempts(run, state)}
      end

    assign(socket, :history_runs, runs)
  end

  defp load_run_attempts(run, state) do
    reason = find_reason(run.reasons, state.reason)
    {attempts, total} = FirmwareHistory.run_attempts(run.range, reason, state.limit)

    %{state | attempts: attempts, total: total, reason: reason && state.reason}
  end

  # A run's reason as the tab holds it while it's chosen: how the attempts
  # ended and what the device said. Its place in the list won't do, as the
  # reasons are sorted by count and a new failure can reorder them.
  defp reason_key(reason), do: {reason.status, reason.reason}

  defp find_reason(_reasons, nil), do: nil
  defp find_reason(reasons, key), do: Enum.find(reasons, &(reason_key(&1) == key))

  # `fun` is given the run's state and the run, and returns its new state, or
  # nil to close it.
  defp update_run(socket, key, fun) do
    case Enum.find(socket.assigns.history_entries, &(&1.key == key)) do
      %{kind: :run} = run ->
        state =
          Map.get(socket.assigns.history_runs, key, %{reason: nil, limit: @run_attempts_step, attempts: [], total: 0})

        case fun.(state, run) do
          nil ->
            assign(socket, :history_runs, Map.delete(socket.assigns.history_runs, key))

          state ->
            assign(socket, :history_runs, Map.put(socket.assigns.history_runs, key, load_run_attempts(run, state)))
        end

      _gone ->
        socket
    end
  end

  def render(assigns) do
    ~H"""
    <div
      id="device-firmwares-tab"
      phx-mounted={JS.remove_class("opacity-0")}
      class="tab-content flex h-full flex-col items-start gap-4 opacity-0 transition-all duration-500 phx-click-loading:opacity-50"
    >
      <div class="w-full p-4 sm:p-6">
        <div class="flex w-full flex-col overflow-clip rounded-card border border-line-default bg-surface-raised shadow-card">
          <div class="flex flex-wrap items-baseline justify-between gap-x-2.5 gap-y-0.5 px-4 py-3.5 max-sm:py-3 sm:justify-start">
            <h2 class="text-sm/4.5 font-semibold text-content-strong max-sm:text-sm/5">Firmware history</h2>
            <p class="text-xs text-content-faint max-sm:order-last max-sm:basis-full sm:mr-auto">Every update sent to this device, and the firmware it ran</p>
            <p class="shrink-0 text-xs text-content-faint">
              <span :if={@device.consecutive_failed_updates > 0} class="font-medium text-alert-content">{failures_in_a_row(@device.consecutive_failed_updates)}</span>
              <span :if={@device.consecutive_failed_updates == 0}>No failures in a row</span>
              <span :if={penalty_until(@device)} class="max-sm:hidden">
                · Penalty box until <.local_datetime at={@device.updates_blocked_until} time_zone={@time_zone} format={day_format(@device.updates_blocked_until, @time_zone)} zone_label={false} />
              </span>
            </p>
          </div>

          <div :if={@history_entries == []} class="flex items-center justify-center border-t border-line-subtle p-14">
            <span class="text-ui text-content-faint">No firmware reported and no updates sent yet.</span>
          </div>

          <ol :if={@history_entries != []} id="firmware-history" class="flex flex-col border-t border-line-subtle px-4 py-2 max-sm:py-1 max-sm:pr-0 max-sm:pl-3.5">
            <.entry
              :for={{entry, index} <- Enum.with_index(@history_entries)}
              entry={entry}
              first?={index == 0}
              last?={index == length(@history_entries) - 1}
              device={@device}
              org={@org}
              product={@product}
              time_zone={@time_zone}
              stage={@firmware_update_stage}
              progress={@firmware_update_progress}
              run={@history_runs[entry.key]}
              penalty_until={index == 0 && penalty_until(@device)}
              failing={@history_failing[entry.key]}
              current_scope={@current_scope}
            />
          </ol>

          <Pager.footer id="firmware-history-pager" pager={@history_pager} />
        </div>
      </div>

      <FailingUpdates.dialog :if={@history_failing_dismissing} dismissing={@history_failing_dismissing} />
    </div>
    """
  end

  attr(:entry, :map, required: true)
  attr(:first?, :boolean, required: true)
  attr(:last?, :boolean, required: true)
  attr(:device, :any, required: true)
  attr(:org, :any, required: true)
  attr(:product, :any, required: true)
  attr(:time_zone, :string, required: true)
  attr(:stage, :any, required: true)
  attr(:progress, :any, required: true)
  attr(:run, :map, default: nil)
  attr(:penalty_until, :any, default: nil)
  attr(:failing, Detection, default: nil, doc: "the failing updates detection a run is about")
  attr(:current_scope, :any, default: nil)

  defp entry(%{entry: %{kind: :run}} = assigns) do
    ~H"""
    <.rail_entry id={@entry.key} first?={@first?} last?={@last?} dot={:run} count={@entry.failures} at={@entry.at} time_zone={@time_zone}>
      <:when_on_phone>
        <span class="font-medium text-content-body">{run_days(@entry, @time_zone)}</span> · last <.local_datetime at={@entry.at} time_zone={@time_zone} format={:time} zone_label={false} />
      </:when_on_phone>

      <.headline entry={@entry} org={@org} product={@product}>
        Couldn't update to <.version firmware={@entry.target} />, {count_times(@entry.failures)}
      </.headline>

      <p class="text-xs text-content-faint">
        <%= for {{status, count}, index} <- Enum.with_index(@entry.counts) do %>
          <span :if={index > 0}> · </span><span class={["font-medium", outcome_text(status)]}>{outcome_label(status)} {count}</span>
        <% end %>
        <span class="max-sm:hidden">
          · <.local_datetime at={@entry.first_at} time_zone={@time_zone} format={:short_datetime} zone_label={false} /> to
          <.local_datetime at={@entry.at} time_zone={@time_zone} format={:short_datetime} zone_label={false} />
        </span>
        <span :if={@penalty_until} class="block sm:hidden">
          Penalty box until <.local_datetime at={@penalty_until} time_zone={@time_zone} format={day_format(@penalty_until, @time_zone)} zone_label={false} />
        </span>
      </p>

      <.failing_strip :if={@failing} detection={@failing} product={@product} time_zone={@time_zone} current_scope={@current_scope} />

      <div class="mt-1.5 flex flex-col rounded border border-line-subtle bg-surface sm:max-w-140">
        <.run_chart bars={@entry.bars} time_zone={@time_zone} />
        <ul class="flex flex-col gap-0.5 border-t border-line-subtle px-1.5 pt-1.5 pb-2 max-sm:px-1 max-sm:pt-1 max-sm:pb-1.5">
          <li :for={{reason, index} <- Enum.with_index(@entry.reasons)}>
            <button
              type="button"
              phx-click="filter-run"
              phx-value-run={@entry.key}
              phx-value-reason={index}
              aria-pressed={to_string(!!(@run && @run.reason == reason_key(reason)))}
              title={if @run && @run.reason == reason_key(reason), do: "Show every attempt", else: "Show only these attempts"}
              class="flex h-6.5 w-full cursor-pointer items-center gap-2 rounded px-1.5 text-left text-xs text-content-body hover:bg-surface-muted aria-pressed:bg-surface-muted max-sm:h-9"
            >
              <span class={["size-1.5 shrink-0 rounded-full", outcome_dot(reason.status)]}></span>
              <span class={["min-w-0 grow truncate in-aria-pressed:font-medium in-aria-pressed:text-content-strong", reason.reason && "font-mono"]}>{reason_label(reason)}</span>
              <span class="shrink-0 text-content-muted in-aria-pressed:text-content-body">
                <span class="max-sm:hidden">{count_times(reason.count)} · last <.local_datetime at={reason.last_at} time_zone={@time_zone} format={:short_date} zone_label={false} /></span>
                <span class="sm:hidden">{reason.count}</span>
              </span>
              <span class="lucide-x hidden size-3.5 text-content-muted in-aria-pressed:block" aria-hidden="true"></span>
            </button>
          </li>
        </ul>
      </div>

      <button
        type="button"
        phx-click="toggle-run"
        phx-value-run={@entry.key}
        aria-expanded={to_string(!!@run)}
        class="flex w-fit cursor-pointer items-center gap-1 pt-1.5 text-xs font-medium text-content-body hover:text-content-strong max-sm:pb-0.5"
      >
        {if @run, do: "Hide attempts", else: "Show all #{@entry.attempts} attempts"}
        <span class={["size-3.5", if(@run, do: "lucide-chevron-up", else: "lucide-chevron-down")]} aria-hidden="true"></span>
      </button>

      <.run_attempts :if={@run} entry={@entry} run={@run} time_zone={@time_zone} />
    </.rail_entry>
    """
  end

  defp entry(%{entry: %{kind: :install}} = assigns) do
    ~H"""
    <.rail_entry id={@entry.key} first?={@first?} last?={@last?} dot={:install} at={@entry.at} time_zone={@time_zone}>
      <div class="flex flex-wrap items-center gap-x-2 gap-y-0.75">
        <p class="text-sm/4.5 font-medium text-content-strong max-sm:basis-full">
          {install_title(@entry)} <.version firmware={@entry.install.firmware} />
        </p>
        <span class="flex items-center gap-2 max-sm:py-0.5">
          <.firmware_uuid firmware={@entry.install.firmware} org={@org} product={@product} />
          <.validation install={@entry.install} />
        </span>
      </div>
      <p class="text-xs text-content-faint">{install_detail(@entry)}</p>
    </.rail_entry>
    """
  end

  defp entry(%{entry: %{status: status}} = assigns) do
    assigns =
      assign(assigns,
        active?: status in @active_statuses,
        stage: live_stage(assigns),
        live_progress: live_progress(assigns)
      )

    ~H"""
    <.rail_entry id={@entry.key} first?={@first?} last?={@last?} dot={dot(@entry.status)} at={@entry.at} time_zone={@time_zone} gap={if @active?, do: "gap-1.5", else: "gap-1"}>
      <.headline entry={@entry} org={@org} product={@product}>
        <.attempt_title entry={@entry} />
      </.headline>

      <div :if={@active?} class="flex items-center gap-2.5 max-sm:pt-1">
        <div class="h-1 w-60 shrink-0 rounded-full bg-line-subtle max-sm:w-auto max-sm:grow">
          <div class="h-1 rounded-full bg-waiting-content transition-[width]" style={"width: #{UpdateProgress.percent(@stage, @live_progress)}%"}></div>
        </div>
        <span class="text-xs font-medium text-waiting-content">{UpdateProgress.phase(@stage, @live_progress)}</span>
      </div>

      <p :if={!@active?} class="text-xs text-content-faint">
        <span class={["font-medium", outcome_text(@entry.status)]}>{outcome_label(@entry.status)}</span>
        <span :if={detail = attempt_detail(@entry)}>
          · <span class={@entry.reason && "font-mono text-content-body"}>{detail}</span>
        </span>
      </p>

      <.install_box :if={@entry.install} install={@entry.install} sent_at={@entry.at} org={@org} product={@product} time_zone={@time_zone} />
    </.rail_entry>
    """
  end

  attr(:detection, Detection, required: true)
  attr(:product, :any, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  # The failing updates detection a run is about: when it was confirmed and
  # what it counts as while it's open, or how it ended.
  defp failing_strip(assigns) do
    assigns =
      assigns
      |> assign(:open?, is_nil(assigns.detection.ended_at))
      |> assign(:confirmed_at_failure, Detection.confirmed_at_failure(assigns.detection))

    ~H"""
    <div
      id={"failing-strip-#{@detection.id}"}
      class={[
        "mt-1.5 flex items-center gap-2 rounded-card border px-2.5 py-1.5 sm:max-w-140",
        if(@open?, do: "border-update-failure-line bg-update-failure-wash", else: "border-line-subtle bg-surface")
      ]}
    >
      <span class={["size-2 shrink-0 rounded-xs", if(@open?, do: "bg-update-failure", else: "bg-update-failure-ended")]} aria-hidden="true"></span>
      <p class={["min-w-0 grow text-xs", if(@open?, do: "text-update-failure-content", else: "text-content-muted")]}>
        <span class="font-medium">Failing updates</span>
        · confirmed {if @confirmed_at_failure, do: "at the #{figure_ordinal(@confirmed_at_failure)}, "}<.local_datetime
          at={@detection.confirmed_at}
          time_zone={@time_zone}
          format={:short_datetime}
          zone_label={false}
        /> · <.failing_outcome detection={@detection} product={@product} time_zone={@time_zone} />
      </p>
      <button
        :if={@open? && authorized?(HealthDetections.dismiss_permission(@detection), @current_scope)}
        id={"failing-strip-#{@detection.id}-dismiss"}
        type="button"
        phx-click="failing-dismiss-open"
        phx-value-id={@detection.id}
        class="shrink-0 cursor-pointer text-xs font-medium text-primary hover:underline light:text-indigo-600"
      >
        Dismiss
      </button>
    </div>
    """
  end

  attr(:detection, Detection, required: true)
  attr(:product, :any, required: true)
  attr(:time_zone, :string, required: true)

  defp failing_outcome(%{detection: %Detection{ended_at: nil}} = assigns) do
    ~H"""
    {case @product.health_status.update_failure do
      :unhealthy -> "counting as Unhealthy"
      :warning -> "counting as Warning"
      _none -> "not counting toward health"
    end}
    """
  end

  defp failing_outcome(%{detection: %Detection{end_reason: :dismissed}} = assigns) do
    ~H"""
    dismissed {if @detection.feedback_by, do: "by #{@detection.feedback_by.name}, "}<.local_datetime
      at={@detection.ended_at}
      time_zone={@time_zone}
      format={:short_datetime}
      zone_label={false}
    />: {if @detection.feedback == :expected, do: "Expected change", else: "Not a problem"}{if @detection.note, do: " · “#{@detection.note}”"}
    """
  end

  defp failing_outcome(assigns) do
    ~H"""
    ended <.local_datetime at={@detection.ended_at} time_zone={@time_zone} format={:short_datetime} zone_label={false} />{failing_end(@detection.end_reason)}
    """
  end

  defp failing_end(:recovered), do: ", when it updated"
  defp failing_end(:reset), do: ", with nothing left to take"
  defp failing_end(:switched_off), do: ", when failing updates were turned off"
  defp failing_end(:moved), do: ", when the device moved to another product"
  defp failing_end(_other), do: nil

  # "3rd", "11th", "22nd".
  defp figure_ordinal(count) when rem(count, 100) in 11..13, do: "#{count}th"
  defp figure_ordinal(count) when rem(count, 10) == 1, do: "#{count}st"
  defp figure_ordinal(count) when rem(count, 10) == 2, do: "#{count}nd"
  defp figure_ordinal(count) when rem(count, 10) == 3, do: "#{count}rd"
  defp figure_ordinal(count), do: "#{count}th"

  attr(:id, :string, required: true)
  attr(:first?, :boolean, required: true)
  attr(:last?, :boolean, required: true)
  attr(:dot, :atom, required: true)
  attr(:count, :integer, default: nil)
  attr(:at, :any, required: true)
  attr(:time_zone, :string, required: true)
  attr(:gap, :string, default: "gap-1")
  slot(:when_on_phone)
  slot(:inner_block, required: true)

  # One entry down the rail: when it happened, its dot on the rail, and what
  # happened. A phone has no room for the column of times, so it says when
  # above the entry.
  defp rail_entry(assigns) do
    ~H"""
    <li id={@id} class="flex">
      <div class="flex w-26 shrink-0 flex-col gap-0.5 pt-3.5 max-sm:hidden">
        <.local_datetime at={@at} time_zone={@time_zone} format={:short_date} zone_label={false} class="text-ui/4 font-medium text-content-strong" />
        <.local_datetime at={@at} time_zone={@time_zone} format={:time} zone_label={false} class="text-xs text-content-faint" />
      </div>

      <div class="flex w-7 shrink-0 flex-col items-center max-sm:w-5" aria-hidden="true">
        <div class={["w-px shrink-0", dot_offset(@dot), !@first? && "bg-line-default"]}></div>
        <.rail_dot dot={@dot} count={@count} />
        <div class={["w-px grow", !@last? && "bg-line-default"]}></div>
      </div>

      <div class={[
        "flex min-w-0 grow basis-0 flex-col pt-3.5 pl-3 max-sm:gap-0.75 max-sm:pt-3 max-sm:pr-4 max-sm:pl-2.5",
        @gap,
        if(@last?, do: "pb-4 max-sm:pb-3", else: "pb-5 max-sm:pb-4")
      ]}>
        <p class="text-xs text-content-faint sm:hidden">
          <%= if @when_on_phone != [] do %>
            {render_slot(@when_on_phone)}
          <% else %>
            <.local_datetime at={@at} time_zone={@time_zone} format={:short_date} zone_label={false} class="font-medium text-content-body" /> ·
            <.local_datetime at={@at} time_zone={@time_zone} format={:time} zone_label={false} />
          <% end %>
        </p>
        {render_slot(@inner_block)}
      </div>
    </li>
    """
  end

  # How far down the rail the dot sits, so its middle lines up with the first
  # line of the entry.
  defp dot_offset(:progress), do: "h-3.25 max-sm:h-2.75"
  defp dot_offset(:run), do: "h-3.5 max-sm:h-3"
  defp dot_offset(_dot), do: "h-4.25 max-sm:h-3.75"

  attr(:dot, :atom, required: true)
  attr(:count, :integer, default: nil)

  defp rail_dot(%{dot: :progress} = assigns) do
    ~H"""
    <span class="flex size-4.5 shrink-0 items-center justify-center rounded-full bg-waiting-soft">
      <span class="size-2.5 rounded-full bg-waiting-content"></span>
    </span>
    """
  end

  defp rail_dot(%{dot: :run} = assigns) do
    ~H"""
    <span class="flex h-4 min-w-4 shrink-0 items-center justify-center rounded-full bg-alert px-1 text-2xs/3 font-semibold text-white tabular-nums">
      {@count}
    </span>
    """
  end

  defp rail_dot(%{dot: :install} = assigns) do
    ~H"""
    <span class="size-2.5 shrink-0 rounded-full border-[1.5px] border-line-strong bg-surface-raised"></span>
    """
  end

  defp rail_dot(assigns) do
    ~H"""
    <span class={["size-2.5 shrink-0 rounded-full", dot_color(@dot)]}></span>
    """
  end

  defp dot_color(:success), do: "bg-success"
  defp dot_color(:alert), do: "bg-alert"
  defp dot_color(:warning), do: "bg-warning"
  defp dot_color(:neutral), do: "bg-zinc-400"

  defp dot(status) do
    cond do
      status in @active_statuses -> :progress
      status == :succeeded -> :success
      status == :rescheduled -> :neutral
      status in [:expired, :abandoned] -> :warning
      true -> :alert
    end
  end

  attr(:entry, :map, required: true)
  attr(:org, :any, required: true)
  attr(:product, :any, required: true)
  slot(:inner_block, required: true)

  # What happened, then where the update came from and who sent it: beside
  # each other, or on a phone one under the other.
  defp headline(assigns) do
    ~H"""
    <div class="flex flex-wrap items-baseline gap-x-2 gap-y-0.5 max-sm:flex-col max-sm:gap-y-0.75">
      <p class="text-sm/4.5 font-medium text-content-strong">{render_slot(@inner_block)}</p>
      <p class="text-xs text-content-faint">
        <span :if={@entry.source}>from <.version firmware={@entry.source} /> ·</span>
        <span :if={@entry.deployment_group}>
          sent by
          <.link
            navigate={~p"/org/#{@org}/#{@product}/deployment_groups/#{@entry.deployment_group.name}"}
            class="text-content-body underline decoration-line-strong underline-offset-2 hover:decoration-content-muted"
          >
            {@entry.deployment_group.name}
          </.link>
        </span>
        <span :if={!@entry.deployment_group}>manual request</span>
      </p>
    </div>
    """
  end

  attr(:entry, :map, required: true)

  defp attempt_title(%{entry: %{status: :succeeded}} = assigns) do
    ~H"""
    Updated to <.version firmware={@entry.target} />{if @entry.duration, do: " in #{short_duration(@entry.duration)}"}
    """
  end

  defp attempt_title(%{entry: %{status: :rescheduled}} = assigns) do
    ~H"""
    Asked to take <.version firmware={@entry.target} /> later
    """
  end

  defp attempt_title(%{entry: %{status: :failed}} = assigns) do
    ~H"""
    Couldn't update to <.version firmware={@entry.target} />
    """
  end

  defp attempt_title(%{entry: %{status: :expired}} = assigns) do
    ~H"""
    Update to <.version firmware={@entry.target} /> went quiet
    """
  end

  defp attempt_title(%{entry: %{status: :abandoned}} = assigns) do
    ~H"""
    Came back without <.version firmware={@entry.target} />
    """
  end

  defp attempt_title(%{entry: %{status: :ignored}} = assigns) do
    ~H"""
    Declined <.version firmware={@entry.target} />
    """
  end

  defp attempt_title(assigns) do
    ~H"""
    Updating to <.version firmware={@entry.target} />
    """
  end

  defp attempt_detail(%{reason: reason}) when is_binary(reason), do: reason

  defp attempt_detail(%{status: :succeeded, picked_back_up?: true}),
    do: "Went quiet, then picked back up when the device reported"

  defp attempt_detail(%{status: :succeeded}), do: nil
  defp attempt_detail(%{status: :rescheduled}), do: nil
  defp attempt_detail(%{status: :failed}), do: "The device reported an error while updating"
  defp attempt_detail(%{status: :expired}), do: "The update stopped making progress"
  defp attempt_detail(%{status: :abandoned}), do: "The device came back still running its old firmware"
  defp attempt_detail(%{status: :ignored}), do: "The device declined the update"

  attr(:install, :map, required: true)
  attr(:sent_at, :any, required: true)
  attr(:org, :any, required: true)
  attr(:product, :any, required: true)
  attr(:time_zone, :string, required: true)

  # The firmware an attempt installed. On a phone how it went drops to a second
  # line, under the firmware.
  defp install_box(assigns) do
    ~H"""
    <div class="mt-1.5 flex flex-wrap items-center gap-x-3 gap-y-1.5 rounded border border-line-subtle bg-surface px-3 py-2 max-sm:gap-x-2 max-sm:px-2.5 sm:max-w-140">
      <span class="lucide-download size-3.5 text-content-faint" aria-hidden="true"></span>
      <span class="text-xs text-content-body">Installed</span>
      <.firmware_uuid firmware={@install.firmware} org={@org} product={@product} />
      <span class="flex items-center gap-2.5 max-sm:order-last max-sm:basis-full max-sm:pl-5.5 sm:contents">
        <.validation install={@install} />
        <span :if={@install.running?} class="flex items-center gap-1.5 text-xs font-medium text-success-content">
          <span class="size-1.5 rounded-full bg-success"></span>Running now
        </span>
        <span :if={!@install.running? && @install.reverted_after} class="text-xs text-content-faint">
          Reverted {Fleet.duration(@install.reverted_after)} later
        </span>
      </span>
      <.local_datetime at={@install.at} time_zone={@time_zone} format={same_day_format(@install.at, @sent_at, @time_zone)} zone_label={false} class="ml-auto text-xs text-content-faint" />
    </div>
    """
  end

  attr(:install, :map, required: true)

  defp validation(assigns) do
    ~H"""
    <span class={["inline-flex h-5 items-center rounded px-1.75 text-xs font-medium whitespace-nowrap", validation_tone(@install)]}>
      {validation_label(@install)}
    </span>
    """
  end

  defp validation_label(%{revert_detected?: true}), do: "Revert detected"
  defp validation_label(%{validation: :validated}), do: "Validated"
  defp validation_label(%{validation: :not_validated}), do: "Not validated"
  defp validation_label(_install), do: "Unknown"

  defp validation_tone(%{revert_detected?: true}), do: "bg-warning-soft text-warning-content"
  defp validation_tone(%{validation: :validated}), do: "bg-success-soft text-success-content"
  defp validation_tone(_install), do: "bg-surface-muted text-content-muted"

  defp install_title(%{install: %{revert_detected?: true}}), do: "Booted back into"
  defp install_title(%{first?: true}), do: "First reported"
  defp install_title(_entry), do: "Started running"

  defp install_detail(%{install: %{revert_detected?: true}}),
    do: "Not sent by #{Branding.friendly_platform_name()}. The device fell back to the firmware it ran before."

  defp install_detail(%{first?: true}), do: "The firmware the device had when it first connected"
  defp install_detail(_entry), do: "Not sent by an update in this history"

  attr(:bars, :map, required: true)
  attr(:time_zone, :string, required: true)

  # Attempts a day, or every few days for a long run, each bar stacked by how
  # they ended: failures at the bottom, then expiries, then reschedules.
  defp run_chart(assigns) do
    max = assigns.bars.bars |> Enum.map(&bar_total/1) |> Enum.max(fn -> 0 end) |> max(1)
    assigns = assign(assigns, :max, max)

    ~H"""
    <div class="flex flex-col gap-1.5 px-3 pt-3 pb-2.5 max-sm:px-2.5 max-sm:pt-2.5 max-sm:pb-2">
      <div class="flex h-6 shrink-0 items-end gap-1.5 max-sm:gap-0.75" aria-hidden="true">
        <div :for={bar <- @bars.bars} class="flex grow basis-0 flex-col overflow-clip rounded-t-xs" style={"height: #{bar_height(bar, @max)}"}>
          <div :for={{tone, count} <- bar_segments(bar)} class={["shrink-0", tone_fill(tone)]} style={"flex-grow: #{count}"}></div>
        </div>
      </div>
      <div class="flex justify-between text-2xs/3.5 text-content-faint">
        <span>{Calendar.strftime(@bars.first_day, "%b %-d")}</span>
        <span>{per_bar(@bars.days_per_bar)}</span>
        <span>{Calendar.strftime(@bars.last_day, "%b %-d")}</span>
      </div>
    </div>
    """
  end

  defp bar_total(bar), do: bar |> Map.values() |> Enum.sum()

  defp bar_height(bar, max) do
    case bar_total(bar) do
      0 -> "0"
      total -> "max(2px, #{Float.round(total * 100 / max, 1)}%)"
    end
  end

  defp bar_segments(bar) do
    for {tone, statuses} <- [neutral: [:rescheduled], warning: [:expired, :abandoned], alert: [:failed, :ignored]],
        count = bar |> Map.take(statuses) |> Map.values() |> Enum.sum(),
        count > 0,
        do: {tone, count}
  end

  defp tone_fill(:alert), do: "bg-alert"
  defp tone_fill(:warning), do: "bg-warning"
  defp tone_fill(:neutral), do: "bg-zinc-400"

  defp per_bar(1), do: "Attempts per day"
  defp per_bar(7), do: "Attempts per week"
  defp per_bar(days), do: "Attempts every #{days} days"

  attr(:entry, :map, required: true)
  attr(:run, :map, required: true)
  attr(:time_zone, :string, required: true)

  # A run's attempts, newest first, as rows of when, how it ended, why and how
  # long it took; on a phone, a card each. Filtered to one reason, the bar
  # names it, and on a phone the cards leave the reason out.
  defp run_attempts(assigns) do
    assigns = assign(assigns, :filter, find_reason(assigns.entry.reasons, assigns.run.reason))

    ~H"""
    <div id={"#{@entry.key}-attempts"} class="mt-1 flex flex-col rounded border border-line-subtle max-sm:mt-0.5 sm:max-w-140">
      <div :if={@filter} class="flex h-9 shrink-0 items-center gap-2 rounded-t border-b border-line-subtle bg-surface px-3 max-sm:h-auto max-sm:px-2.5 max-sm:py-2">
        <span class="text-xs text-content-muted max-sm:hidden">Only</span>
        <span class="flex h-5.5 min-w-0 items-center gap-1.5 rounded border border-line-default bg-surface-raised pr-1 pl-2 max-sm:h-7 max-sm:pr-1.5">
          <span class={["min-w-0 truncate text-xs text-content-strong", @filter.reason && "font-mono"]}>{reason_label(@filter)}</span>
          <button type="button" phx-click="clear-run-filter" phx-value-run={@entry.key} aria-label="Show every attempt" class="flex cursor-pointer text-content-faint hover:text-content-strong">
            <span class="lucide-x size-3.5" aria-hidden="true"></span>
          </button>
        </span>
        <button type="button" phx-click="clear-run-filter" phx-value-run={@entry.key} class="ml-auto shrink-0 cursor-pointer text-xs font-medium text-content-body hover:text-content-strong max-sm:hidden">
          Show every attempt
        </button>
      </div>

      <ul>
        <li
          :for={attempt <- @run.attempts}
          data-run-attempt
          class="flex h-8 items-center gap-3 border-b border-line-subtle px-3 text-xs max-sm:grid max-sm:h-auto max-sm:grid-cols-[minmax(0,1fr)_auto] max-sm:items-baseline max-sm:gap-x-2 max-sm:gap-y-0.5 max-sm:p-2.5"
        >
          <.local_datetime at={attempt.at} time_zone={@time_zone} format={:short_datetime} zone_label={false} class="w-29 shrink-0 text-content-body max-sm:hidden" />
          <span class={["w-19 shrink-0 font-medium max-sm:w-auto", outcome_text(attempt.status)]}>
            {outcome_label(attempt.status)}<span class="font-normal text-content-body sm:hidden"> · <.local_datetime at={attempt.at} time_zone={@time_zone} format={:short_datetime} zone_label={false} /></span>
          </span>
          <span class={["min-w-0 grow truncate text-content-body max-sm:order-last max-sm:col-span-2", attempt.reason && "font-mono", @filter && "max-sm:hidden"]}>
            {reason_label(attempt)}
          </span>
          <span class="shrink-0 text-content-faint">{if attempt.duration, do: short_duration(attempt.duration), else: "—"}</span>
        </li>
      </ul>

      <div class="flex h-9 shrink-0 items-center justify-between rounded-b bg-surface px-3 text-xs max-sm:px-2.5">
        <span class="text-content-faint">Showing {length(@run.attempts)} of {@run.total}</span>
        <button
          :if={length(@run.attempts) < @run.total}
          type="button"
          phx-click="more-run-attempts"
          phx-value-run={@entry.key}
          class="cursor-pointer font-medium text-content-body hover:text-content-strong"
        >
          Show {more_count(@run)} more
        </button>
      </div>
    </div>
    """
  end

  # How many more of a run's attempts "Show more" adds.
  defp more_count(run), do: min(run.total - length(run.attempts), @run_attempts_step)

  attr(:firmware, :map, default: nil)

  defp version(%{firmware: nil} = assigns) do
    ~H"""
    unknown firmware
    """
  end

  defp version(assigns) do
    ~H"""
    <span class="font-mono" title={@firmware.uuid}>{@firmware.version || String.slice(@firmware.uuid, 0..7)}</span>
    """
  end

  attr(:firmware, :map, required: true)
  attr(:org, :any, required: true)
  attr(:product, :any, required: true)

  defp firmware_uuid(%{firmware: %{available?: true}} = assigns) do
    ~H"""
    <.link
      navigate={~p"/org/#{@org}/#{@product}/firmware/#{@firmware.uuid}"}
      class="font-mono text-xs text-content-muted underline decoration-line-strong underline-offset-2 hover:text-content-strong"
    >
      {String.slice(@firmware.uuid, 0..7)}
    </.link>
    """
  end

  defp firmware_uuid(assigns) do
    ~H"""
    <span class="font-mono text-xs text-content-muted" title={"#{@firmware.uuid} isn't uploaded to this product"}>{String.slice(@firmware.uuid, 0..7)}</span>
    """
  end

  defp outcome_label(status), do: status |> Atom.to_string() |> String.capitalize()

  defp outcome_text(status) when status in [:failed, :ignored], do: "text-alert-content"
  defp outcome_text(status) when status in [:expired, :abandoned], do: "text-warning-content"
  defp outcome_text(:succeeded), do: "text-success-content"
  defp outcome_text(_status), do: "text-content-muted"

  defp outcome_dot(status) when status in [:failed, :ignored], do: "bg-alert"
  defp outcome_dot(status) when status in [:expired, :abandoned], do: "bg-warning"
  defp outcome_dot(_status), do: "bg-zinc-400"

  # Why attempts ended: what the device said, or what ending that way means.
  defp reason_label(%{reason: reason}) when is_binary(reason), do: reason
  defp reason_label(%{status: :failed}), do: "No reason given"
  defp reason_label(%{status: :ignored}), do: "Declined the update"
  defp reason_label(%{status: :expired}), do: "Went quiet"
  defp reason_label(%{status: :abandoned}), do: "Came back on its old firmware"
  defp reason_label(%{status: :rescheduled}), do: "Asked to take it later"
  defp reason_label(_attempt), do: ""

  defp run_days(run, time_zone) do
    first = to_local_string(run.first_at, time_zone, :short_date, false)
    last = to_local_string(run.at, time_zone, :short_date, false)

    if first == last, do: last, else: "#{first} – #{last}"
  end

  defp count_times(1), do: "once"
  defp count_times(count), do: "#{count} times"

  defp failures_in_a_row(1), do: "1 failure in a row"
  defp failures_in_a_row(count), do: "#{count} failures in a row"

  defp penalty_until(%{updates_blocked_until: %DateTime{} = until}) do
    if DateTime.after?(until, DateTime.utc_now()), do: until
  end

  defp penalty_until(_device), do: nil

  # A time on its own when it's today, or with the date when it isn't.
  defp day_format(at, time_zone), do: same_day_format(at, DateTime.utc_now(), time_zone)

  defp same_day_format(at, other, time_zone) do
    if to_local_string(at, time_zone, :date, false) == to_local_string(other, time_zone, :date, false),
      do: :time,
      else: :short_datetime
  end

  defp short_duration(seconds) when seconds < 60, do: "#{seconds} s"
  defp short_duration(seconds) when seconds < 3600, do: "#{div(seconds, 60)} min"

  defp short_duration(seconds) when seconds < 86_400 do
    seconds
    |> rem(3600)
    |> div(60)
    |> case do
      0 -> "#{div(seconds, 3600)} h"
      minutes -> "#{div(seconds, 3600)} h #{minutes} min"
    end
  end

  defp short_duration(seconds), do: "#{div(seconds, 86_400)} d #{seconds |> rem(86_400) |> div(3600)} h"

  # While the page's own progress assigns show an update under way, an active
  # entry draws them, as they move with each report.
  defp live_stage(%{stage: stage, entry: entry}) do
    if UpdateProgress.updating?(stage), do: stage, else: Atom.to_string(entry.status)
  end

  defp live_progress(%{stage: stage, progress: progress, entry: entry}) do
    if UpdateProgress.updating?(stage), do: progress, else: entry.progress
  end

  @decorate requires_membership()
  def hooked_event("set-paginate-opts", %{"page-size" => page_size}, socket) do
    %{org: org, product: product, device: device} = socket.assigns
    params = %{"page_size" => page_size, "page_number" => "1"}

    socket
    |> load_history(1, String.to_integer(page_size))
    |> push_patch(to: ~p"/org/#{org}/#{product}/devices/#{device}/firmware_history?#{params}")
    |> halt()
  end

  @decorate requires_membership()
  def hooked_event("paginate", %{"page" => page_num}, socket) do
    %{org: org, product: product, device: device, history_pager: pager} = socket.assigns
    params = %{"page_size" => pager.page_size, "page_number" => page_num}

    socket
    |> load_history(String.to_integer(page_num), pager.page_size)
    |> push_patch(to: ~p"/org/#{org}/#{product}/devices/#{device}/firmware_history?#{params}")
    |> halt()
  end

  @decorate requires_membership()
  def hooked_event("toggle-run", %{"run" => key}, socket) do
    open? = Map.has_key?(socket.assigns.history_runs, key)

    socket
    |> update_run(key, fn state, _run -> if not open?, do: state end)
    |> halt()
  end

  # The reason clicked comes as its place in the list the page shows.
  @decorate requires_membership()
  def hooked_event("filter-run", %{"run" => key, "reason" => index}, socket) do
    index = String.to_integer(index)

    socket
    |> update_run(key, fn state, run ->
      reason = run.reasons |> Enum.at(index) |> then(&(&1 && reason_key(&1)))

      %{state | reason: if(state.reason != reason, do: reason), limit: @run_attempts_step}
    end)
    |> halt()
  end

  @decorate requires_membership()
  def hooked_event("clear-run-filter", %{"run" => key}, socket) do
    socket
    |> update_run(key, fn state, _run -> %{state | reason: nil, limit: @run_attempts_step} end)
    |> halt()
  end

  @decorate requires_membership()
  def hooked_event("more-run-attempts", %{"run" => key}, socket) do
    socket
    |> update_run(key, fn state, _run -> %{state | limit: state.limit + @run_attempts_step} end)
    |> halt()
  end

  # Dismiss, on a run's failing updates strip, asks what it was.
  @decorate requires_permission(:"health_detection:dismiss")
  def hooked_event("failing-dismiss-open", %{"id" => id}, socket) do
    case Enum.find(
           Map.values(socket.assigns.history_failing),
           &(is_nil(&1.ended_at) and to_string(&1.id) == to_string(id))
         ) do
      nil ->
        halt(socket)

      detection ->
        dismissing = %{detection: %{detection | device: socket.assigns.device}, feedback: "expected", note: ""}

        socket
        |> assign(:history_failing_dismissing, dismissing)
        |> halt()
    end
  end

  # Keeps the answer and the note as they're changed, so a re-render while
  # the dialog is open doesn't put back the answer it opened with.
  @decorate requires_permission(:"health_detection:dismiss")
  def hooked_event("failing-dismiss-change", params, socket) do
    with %{detection: %{id: id}} = dismissing <- socket.assigns.history_failing_dismissing,
         true <- params["detection_id"] == Integer.to_string(id) do
      socket
      |> assign(:history_failing_dismissing, AnomalyDismissal.change(dismissing, params))
      |> halt()
    else
      _closed_or_another -> halt(socket)
    end
  end

  @decorate requires_membership()
  def hooked_event("failing-dismiss-cancel", _params, socket) do
    socket
    |> assign(:history_failing_dismissing, nil)
    |> halt()
  end

  @decorate requires_permission(:"health_detection:dismiss")
  def hooked_event("failing-dismiss", %{"detection_id" => id, "feedback" => feedback} = params, socket) do
    %{history_pager: pager} = socket.assigns

    with {id, ""} <- Integer.parse(to_string(id)),
         {:ok, feedback} <- Anomalies.parse_feedback(feedback),
         {:ok, _detection} <- HealthDetections.dismiss(socket.assigns.current_scope, id, feedback, params["note"]) do
      socket
      |> assign(:history_failing_dismissing, nil)
      |> load_history(pager.current_page, pager.page_size)
      |> put_flash(:info, "Failing updates dismissed.")
      |> halt()
    else
      {:error, %Ecto.Changeset{}} ->
        socket
        |> put_flash(:error, "A note can be up to #{Detection.note_max_length()} characters.")
        |> halt()

      _not_found ->
        socket
        |> assign(:history_failing_dismissing, nil)
        |> load_history(pager.current_page, pager.page_size)
        |> put_flash(:error, "Those failing updates have already ended.")
        |> halt()
    end
  end

  @decorate requires_membership()
  def hooked_event(_name, _params, socket), do: {:cont, socket}

  # Progress reports come every few seconds while an update downloads or
  # installs, and only move its bar, which reads the page's own assigns. Any
  # other stage changes what the timeline shows, so it's read again.
  def hooked_info(%Broadcast{event: "firmware_update_progress", payload: %{"stage" => stage}}, socket) do
    if stage in @progress_stages and not missing_progress?(socket),
      do: {:cont, socket},
      else: {:cont, schedule_refresh(socket)}
  end

  # An update the device took, or came back without, ends as the device joins,
  # with no progress report, so the page hears only that it's back online. The
  # page goes on to handle it too.
  def hooked_info(%Broadcast{event: "connection:change", payload: %{status: "online"}}, socket),
    do: {:cont, schedule_refresh(socket)}

  def hooked_info(:refresh_firmware_history, socket) do
    %{history_pager: pager} = socket.assigns

    socket
    |> assign(:history_refresh_scheduled, false)
    |> load_history(pager.current_page, pager.page_size)
    |> halt()
  end

  def hooked_info(_name, socket), do: {:cont, socket}

  def hooked_async(_name, _async_fun_result, socket), do: {:cont, socket}

  # On the first page, an update in progress that the timeline doesn't show
  # yet. Later pages only move when an entry is added.
  defp missing_progress?(%{assigns: %{history_pager: %{current_page: 1}, history_entries: entries}}),
    do: not match?([%{kind: :attempt, status: status} | _] when status in @active_statuses, entries)

  defp missing_progress?(_socket), do: false

  defp schedule_refresh(%{assigns: %{history_refresh_scheduled: true}} = socket), do: socket

  defp schedule_refresh(socket) do
    _ = Process.send_after(self(), :refresh_firmware_history, @refresh_delay)

    assign(socket, :history_refresh_scheduled, true)
  end
end
