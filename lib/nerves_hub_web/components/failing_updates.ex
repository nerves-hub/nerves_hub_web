defmodule NervesHubWeb.Components.FailingUpdates do
  @moduledoc """
  Failing updates grouped by firmware, on the Health signals page's
  Detections tab with failing updates picked and `group=firmware`: devices
  that keep failing to take the firmware they're sent
  (`NervesHub.HealthDetections.UpdateFailures`).

  A card for each firmware they're failing to reach says how that firmware
  has gone in the deployment group sending it and counts how its devices
  last failed, any of which narrows the card to those devices. Each device
  has its failures over the last 14 days on a strip.
  `NervesHubWeb.Live.Product.HealthSignals` reads them and handles the
  events; these only draw. The device page's Firmware History tab asks
  `dialog/1` before dismissing one.
  """

  use NervesHubWeb, :component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]
  import NervesHubWeb.Helpers.Authorization, only: [authorized?: 2]

  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Names
  alias NervesHub.HealthDetections.UpdateFailureSettings
  alias NervesHubWeb.Components.DetectionDismissal
  alias NervesHubWeb.Components.DevicePage.ConnectionLane
  alias NervesHubWeb.Components.FlappingConnections
  alias Phoenix.LiveView.JS

  # The confirmed ones a card lists before "Show N more".
  @confirmed_shown 10

  @strip_days 14
  @strip_seconds @strip_days * 86_400

  ## Grouping

  @typedoc "The open ones failing to reach one firmware, and the deployment group most of them were sent it by."
  @type firmware_group :: %{
          target: %{uuid: String.t(), version: String.t() | nil} | nil,
          detections: [Detection.t()],
          deployment_id: pos_integer() | nil
        }

  @doc """
  The open ones split by the firmware each is failing to reach, the most
  devices first, each keeping the order it was given in.
  """
  @spec by_firmware([Detection.t()]) :: [firmware_group()]
  def by_firmware(detections) do
    detections
    |> Enum.group_by(&target_uuid/1)
    |> Enum.map(fn {_uuid, [first | _rest] = group} ->
      %{
        target: Detection.update_failure(first).target,
        detections: group,
        deployment_id:
          group
          |> Enum.map(&Detection.update_failure(&1).deployment_id)
          |> Enum.reject(&is_nil/1)
          |> Enum.frequencies()
          |> Enum.max_by(&elem(&1, 1), fn -> {nil, 0} end)
          |> elem(0)
      }
    end)
    |> Enum.sort_by(fn group -> {-length(group.detections), Names.firmware_name(group.target)} end)
  end

  @doc "The UUID of the firmware a detection is failing to reach, or nil."
  @spec target_uuid(Detection.t()) :: String.t() | nil
  def target_uuid(%Detection{} = detection) do
    case Detection.update_failure(detection).target do
      %{uuid: uuid} -> uuid
      nil -> nil
    end
  end

  @doc """
  How a detection's last failure went, as a key the tab's URL keeps: what
  the device said for one it reported as failed, or how it failed.
  """
  @spec last_key(Detection.t()) :: String.t()
  def last_key(%Detection{} = detection) do
    case Detection.update_failure(detection) do
      %{how: :failed, reason: reason} when is_binary(reason) and reason != "" -> "failed:" <> reason
      %{how: how} when not is_nil(how) -> Atom.to_string(how)
      _unknown -> "unknown"
    end
  end

  ## Listing a card

  # The confirmed a card lists before "Show N more", unless it's listed in full.
  defp assign_shown(assigns) do
    assign(assigns,
      shown: if(assigns.show_all?, do: assigns.confirmed, else: Enum.take(assigns.confirmed, @confirmed_shown)),
      more: max(length(assigns.confirmed) - @confirmed_shown, 0)
    )
  end

  attr(:id, :string, required: true)
  attr(:shown, :list, required: true)
  attr(:more, :integer, required: true)
  attr(:show_all?, :boolean, required: true)
  attr(:suspected, :list, required: true)
  attr(:settings, UpdateFailureSettings, required: true)
  attr(:level, :atom, required: true)
  attr(:groups, :map, required: true)
  attr(:target?, :boolean, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  # The confirmed shown, Show N more, then the suspected under their heading.
  defp rows(assigns) do
    ~H"""
    <.row
      :for={detection <- @shown}
      detection={detection}
      settings={@settings}
      level={@level}
      groups={@groups}
      target?={@target?}
      now={@now}
      time_zone={@time_zone}
      current_scope={@current_scope}
    />

    <button
      :if={@more > 0 && !@show_all?}
      id={"#{@id}-show-more"}
      type="button"
      phx-click="failing-show-all"
      class="flex h-10 items-center border-b border-line-subtle px-5 text-xs font-medium text-primary hover:cursor-pointer hover:underline light:text-indigo-600"
    >
      Show {delimited(@more)} more confirmed
    </button>

    <div
      :if={@suspected != []}
      id={"#{@id}-not-confirmed"}
      class="flex h-8 items-center gap-2 border-b border-line-subtle bg-surface-muted px-5 text-xs text-content-muted"
    >
      <span class="font-medium text-content-body">Not confirmed yet</span>
      <span>{delimited(length(@suspected))} · confirmed at the {FlappingConnections.ordinal(@settings.confirm_after)} failure in a row. A success ends it.</span>
    </div>

    <.row
      :for={detection <- @suspected}
      detection={detection}
      settings={@settings}
      level={@level}
      groups={@groups}
      target?={@target?}
      now={@now}
      time_zone={@time_zone}
      current_scope={@current_scope}
    />
    """
  end

  attr(:target?, :boolean, default: true)

  defp column_headers(assigns) do
    assigns = assign(assigns, :strip_days, @strip_days)

    ~H"""
    <div
      role="row"
      class="flex h-8 shrink-0 items-center gap-4 border-b border-line-default bg-surface-muted px-5 text-label text-content-muted uppercase @max-4xl:hidden"
    >
      <span role="columnheader" class="w-47.5 shrink-0">Device</span>
      <span role="columnheader" class="w-37.5 shrink-0">Stage</span>
      <span role="columnheader" class="min-w-37.5 flex-1">Failures</span>
      <span :if={@target?} role="columnheader" class="w-30 shrink-0 @max-5xl:hidden">Updating to</span>
      <span role="columnheader" class="flex w-50 shrink-0 justify-between @max-5xl:hidden">
        <span>{@strip_days} days ago</span><span>Now</span>
      </span>
      <span role="columnheader" class="w-32 shrink-0">Health</span>
      <span class="w-16 shrink-0"><span class="sr-only">Actions</span></span>
    </div>
    """
  end

  ## Grouped by firmware

  attr(:firmware_groups, :list, required: true, doc: "`by_firmware/1` of the open ones")

  attr(:stats, :map,
    required: true,
    doc: "`UpdateFailures.release_stats/2`, or an empty map for a member who sees only some devices"
  )

  attr(:last, :any,
    default: nil,
    doc: "`{firmware_uuid, last_key}` narrowing one card to the devices whose last failure went that way"
  )

  attr(:show_all?, :boolean, default: false)
  attr(:settings, UpdateFailureSettings, required: true)
  attr(:level, :atom, required: true)
  attr(:groups, :map, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  @doc "A card for each firmware the open ones are failing to reach."
  def firmware_cards(assigns) do
    ~H"""
    <div id="failing-by-firmware" class="flex flex-col gap-4">
      <.firmware_card
        :for={{firmware_group, index} <- Enum.with_index(@firmware_groups)}
        index={index}
        firmware_group={firmware_group}
        group={@groups[firmware_group.deployment_id]}
        stats={stats_for(@stats, firmware_group)}
        last={last_for(@last, firmware_group)}
        show_all?={@show_all?}
        settings={@settings}
        level={@level}
        groups={@groups}
        now={@now}
        time_zone={@time_zone}
        current_scope={@current_scope}
      />
      <section
        :if={@firmware_groups == []}
        id="failing-none-open"
        class="flex flex-col items-center gap-2 rounded-card border border-line-default bg-surface-raised px-4 py-10 text-center"
      >
        <span class="lucide-circle-check size-7 text-success" aria-hidden="true"></span>
        <span class="text-sm font-medium text-content-strong">No device is failing updates</span>
        <span class="max-w-lg text-ui text-content-muted">None of these devices has failed to take the firmware it was last sent.</span>
      </section>
    </div>
    """
  end

  defp stats_for(stats, %{target: %{uuid: uuid}, deployment_id: id}) when is_integer(id), do: stats[{uuid, id}]
  defp stats_for(_stats, _firmware_group), do: nil

  defp last_for({uuid, key}, %{target: %{uuid: uuid}}), do: key
  defp last_for(_last, _firmware_group), do: nil

  attr(:index, :integer, required: true)
  attr(:firmware_group, :map, required: true)
  attr(:group, :any, required: true)
  attr(:stats, :map, default: nil)
  attr(:last, :string, default: nil)
  attr(:show_all?, :boolean, required: true)
  attr(:settings, UpdateFailureSettings, required: true)
  attr(:level, :atom, required: true)
  attr(:groups, :map, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  defp firmware_card(assigns) do
    %{firmware_group: %{detections: detections}, last: last} = assigns
    listed = if last, do: Enum.filter(detections, &(last_key(&1) == last)), else: detections
    {confirmed, suspected} = Enum.split_with(listed, &(&1.stage == :confirmed))

    assigns =
      assigns
      |> assign(:id, "failing-firmware-#{assigns.index}")
      |> assign(:confirmed, confirmed)
      |> assign(:suspected, suspected)
      |> assign(:all_confirmed, Enum.count(detections, &(&1.stage == :confirmed)))
      |> assign(:chips, chips(detections))
      |> assign_shown()

    ~H"""
    <section id={@id} aria-label={"Updating to #{Names.firmware_name(@firmware_group.target)}"} class="overflow-hidden rounded-card border border-line-default bg-surface-raised">
      <div class="flex flex-wrap items-center gap-x-10 gap-y-3 border-b border-line-default px-5 py-4">
        <div class="flex min-w-0 flex-col gap-0.5 @4xl:w-93">
          <span class="flex items-baseline gap-2 text-ui text-content-body">
            Updating to <span class="font-mono text-base font-medium text-content-strong">{Names.firmware_name(@firmware_group.target)}</span>
          </span>
          <span class="truncate text-xs text-content-muted">
            {if @group, do: @group.name, else: "Sent by hand"}<span :if={@stats}> · released {when_label(@stats.released_at, @time_zone)}</span>
          </span>
        </div>
        <div class="flex flex-col gap-0.5 @4xl:w-50">
          <span class="text-ui text-content-strong">
            <span class="font-medium">{count_noun(length(@firmware_group.detections), "device", "devices")}</span> failing
          </span>
          <span class="text-xs text-content-muted">{confirmed_line(@all_confirmed, length(@firmware_group.detections) - @all_confirmed)}</span>
        </div>
        <div :if={@stats && @stats.attempts > 0} class="flex min-w-50 flex-1 flex-col gap-0.5">
          <span class="text-ui text-content-strong">
            <span class="font-medium">{delimited(@stats.failed)} of {delimited(@stats.attempts)}</span> attempts to send it failed
          </span>
          <span class="text-xs text-content-muted">
            {count_noun(@stats.took, "device", "devices")} took it, {if length(@firmware_group.detections) == 1,
              do: "this one hasn’t",
              else: "these #{delimited(length(@firmware_group.detections))} haven’t"}
          </span>
        </div>
        <div class="ml-auto flex shrink-0 items-center gap-4">
          <.link
            :if={@stats && @group}
            id={"#{@id}-stats"}
            navigate={~p"/org/#{@current_scope.org}/#{@current_scope.product}/deployment_groups/#{@group}/stats?release=#{@stats.number}"}
            class="text-xs font-medium text-primary hover:underline light:text-indigo-600"
          >
            Release stats →
          </.link>
          <%!-- Dismiss all takes the devices listed: only those of the last
                failure picked, when one is. --%>
          <.button
            :if={authorized?(:"health_detection:dismiss", @current_scope)}
            id={"#{@id}-dismiss-all"}
            size="sm"
            phx-click="failing-dismiss-all"
            phx-value-firmware={@firmware_group.target && @firmware_group.target.uuid}
          >
            Dismiss all <span class="font-mono">{delimited(length(@confirmed) + length(@suspected))}</span>
          </.button>
        </div>
      </div>

      <div :if={length(@chips) > 1 || @last} class="flex flex-wrap items-center gap-2 border-b border-line-default px-5 py-2.5">
        <span class="mr-2 text-label text-content-muted uppercase">Last failure</span>
        <button
          :for={{key, label, mono?, count} <- @chips}
          type="button"
          phx-click="failing-last"
          phx-value-firmware={@firmware_group.target && @firmware_group.target.uuid}
          phx-value-last={key}
          aria-pressed={to_string(@last == key)}
          class={[
            "flex h-6 max-w-80 items-center gap-1.5 rounded-full border border-line-control bg-surface-raised px-2.5 text-xs text-content-body hover:cursor-pointer hover:text-content-strong",
            "aria-pressed:border-update-failure-line aria-pressed:bg-update-failure-wash aria-pressed:text-update-failure-content"
          ]}
        >
          <span class={["truncate", mono? && "font-mono text-2xs"]}>{label}</span>
          <span class="shrink-0 text-2xs text-content-muted">{count}</span>
        </button>
        <span class="ml-auto text-xs text-content-muted max-lg:hidden">
          {if @last, do: "Pick it again to see every device", else: "Pick one to see only those devices"}
        </span>
      </div>

      <div role="table" aria-label={"Failing to reach #{Names.firmware_name(@firmware_group.target)}"} class="flex flex-col">
        <.column_headers target?={false} />
        <.rows
          id={@id}
          shown={@shown}
          more={@more}
          show_all?={@show_all?}
          suspected={@suspected}
          settings={@settings}
          level={@level}
          groups={@groups}
          target?={false}
          now={@now}
          time_zone={@time_zone}
          current_scope={@current_scope}
        />
      </div>
    </section>
    """
  end

  defp confirmed_line(0, suspected), do: "#{delimited(suspected)} suspected"
  defp confirmed_line(confirmed, 0), do: "#{delimited(confirmed)} confirmed"
  defp confirmed_line(confirmed, suspected), do: "#{delimited(confirmed)} confirmed · #{delimited(suspected)} suspected"

  # How the card's devices last failed, `{key, label, mono?, count}`, the
  # most first.
  defp chips(detections) do
    detections
    |> Enum.frequencies_by(&last_key/1)
    |> Enum.map(fn {key, count} ->
      {label, mono?} = chip_label(key)
      {key, label, mono?, count}
    end)
    |> Enum.sort_by(fn {key, _label, _mono?, count} -> {-count, key} end)
  end

  defp chip_label("failed:" <> reason), do: {reason, true}
  defp chip_label("failed"), do: {"Failed", false}
  defp chip_label("expired"), do: {"Timed out", false}
  defp chip_label("abandoned"), do: {"Came back without it", false}
  defp chip_label("reverted"), do: {"Reverted after booting", false}
  defp chip_label(_unknown), do: {"Unknown", false}

  ## A row

  attr(:detection, Detection, required: true)
  attr(:settings, UpdateFailureSettings, required: true)
  attr(:level, :atom, required: true)
  attr(:groups, :map, required: true)
  attr(:target?, :boolean, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  defp row(assigns) do
    %{detection: detection} = assigns
    failure = Detection.update_failure(detection)
    {label, swatch, detail} = stage(detection, assigns.settings, assigns.time_zone)

    assigns =
      assign(assigns,
        failure: failure,
        label: label,
        swatch: swatch,
        detail: detail,
        device: detection.device,
        group: assigns.groups[failure.deployment_id]
      )

    ~H"""
    <div
      id={"failing-#{@detection.id}"}
      role="row"
      class={[
        "flex h-13 items-center gap-4 border-b border-line-subtle px-5 last:border-b-0",
        "@max-4xl:h-auto @max-4xl:flex-wrap @max-4xl:gap-x-3 @max-4xl:gap-y-2 @max-4xl:py-3"
      ]}
    >
      <div role="cell" class="flex w-47.5 shrink-0 flex-col gap-0.5 @max-4xl:w-auto @max-4xl:min-w-0 @max-4xl:flex-1">
        <.link navigate={health_path(@current_scope, @device)} class="min-w-0 truncate font-mono text-ui/4 text-content-strong hover:underline">
          {@device.identifier}
        </.link>
        <%= if line = firmware_line(@device) do %>
          <span class="truncate text-2xs text-content-muted">{line}</span>
        <% end %>
      </div>

      <div role="cell" class="flex w-37.5 shrink-0 flex-col gap-0.5 @max-4xl:order-1 @max-4xl:w-auto">
        <span class="flex items-center gap-1.5">
          <span class={["h-2 w-3.5 shrink-0 rounded-xs", @swatch]} aria-hidden="true"></span>
          <span class="text-xs font-medium text-content-strong">{@label}</span>
        </span>
        <span :if={@detail} class="truncate pl-5 text-2xs text-content-muted">{@detail}</span>
      </div>

      <div role="cell" class="flex min-w-37.5 flex-1 flex-col gap-0.5 @max-4xl:order-1 @max-4xl:min-w-0">
        <span class="text-xs font-medium text-content-strong">{in_a_row(@detection)}</span>
        <.failures_detail detection={@detection} failure={@failure} />
      </div>

      <div :if={@target?} role="cell" class="flex w-30 shrink-0 flex-col gap-0.5 @max-5xl:hidden">
        <span class="truncate font-mono text-xs text-content-strong">{Names.firmware_name(@failure.target)}</span>
        <span class="truncate text-2xs text-content-muted">{if @group, do: @group.name, else: "Sent by hand"}</span>
      </div>

      <div role="cell" class="w-50 shrink-0 @max-5xl:hidden">
        <.strip detection={@detection} now={@now} />
      </div>

      <div role="cell" class="flex w-32 shrink-0 @max-4xl:order-1 @max-4xl:w-auto">
        <.health detection={@detection} level={@level} />
      </div>

      <div role="cell" class="flex w-16 shrink-0 justify-end @max-4xl:w-auto">
        <button
          :if={is_nil(@detection.ended_at) && authorized?(:"health_detection:dismiss", @current_scope)}
          id={"failing-#{@detection.id}-dismiss"}
          type="button"
          phx-click={JS.push("detection-dismiss-open", value: %{id: @detection.id})}
          aria-label={"Dismiss the failing updates on #{@device.identifier}"}
          class="text-xs font-medium text-primary hover:cursor-pointer hover:underline light:text-indigo-600"
        >
          Dismiss
        </button>
      </div>
    </div>
    """
  end

  defp in_a_row(%Detection{latest: latest}) when is_number(latest) and latest >= 2, do: "#{trunc(latest)} in a row"
  defp in_a_row(%Detection{}), do: "Failed once"

  attr(:detection, Detection, required: true)
  attr(:failure, :map, required: true)

  # What the device said last, or how it ended.
  defp failures_detail(%{detection: %Detection{end_reason: :dismissed, note: note}} = assigns) when is_binary(note) do
    assigns = assign(assigns, :note, note)

    ~H"""
    <span class="truncate text-2xs text-content-muted" title={"“#{@note}”"}>“{@note}”</span>
    """
  end

  defp failures_detail(%{detection: %Detection{end_reason: :recovered, latest: latest}} = assigns)
       when is_number(latest) do
    assigns = assign(assigns, :try, FlappingConnections.ordinal(trunc(latest) + 1))

    ~H"""
    <span class="truncate text-2xs text-content-muted">took it on the {@try} try</span>
    """
  end

  defp failures_detail(%{failure: %{how: :failed, reason: reason}} = assigns) when is_binary(reason) and reason != "" do
    ~H"""
    <span class="truncate text-2xs text-content-muted" title={@failure.reason}>
      last: <span class="font-mono">{@failure.reason}</span>
    </span>
    """
  end

  defp failures_detail(%{failure: %{how: :reverted}} = assigns) do
    ~H"""
    <span class="truncate text-2xs text-content-muted">
      last: <span class="font-medium text-update-failure-content">reverted</span>{if @failure.source,
        do: " to #{Names.firmware_name(@failure.source)}"} after booting
    </span>
    """
  end

  defp failures_detail(assigns) do
    ~H"""
    <span class="truncate text-2xs text-content-muted">{last_line(@failure)}</span>
    """
  end

  defp last_line(%{how: :expired, progress: progress}) when is_integer(progress), do: "last: timed out at #{progress}%"
  defp last_line(%{how: :expired}), do: "last: timed out"

  defp last_line(%{how: :abandoned, source: %{} = source}),
    do: "last: came back still on #{Names.firmware_name(source)}"

  defp last_line(%{how: :abandoned}), do: "last: came back without it"
  defp last_line(%{how: :failed}), do: "last: failed"
  defp last_line(_failure), do: nil

  attr(:detection, Detection, required: true)
  attr(:level, :atom, required: true)

  # What it counts toward the device's health: its level while it's
  # confirmed, and for one that ended, how long it counted.
  defp health(%{detection: %Detection{ended_at: nil, stage: :confirmed}, level: level} = assigns) when level != :none do
    ~H"""
    <.badge tone={if @level == :unhealthy, do: "alert", else: "warning"} dot>{level_name(@level)}</.badge>
    """
  end

  defp health(%{detection: %Detection{ended_at: nil, stage: :confirmed}} = assigns) do
    ~H"""
    <span class="text-xs text-content-muted">Doesn’t count</span>
    """
  end

  defp health(%{detection: %Detection{ended_at: nil}} = assigns) do
    ~H"""
    <span class="text-xs text-content-muted">Not yet</span>
    """
  end

  defp health(
         %{detection: %Detection{confirmed_at: %DateTime{} = confirmed_at, ended_at: ended_at}, level: level} = assigns
       )
       when level != :none do
    assigns = assign(assigns, :counted, ConnectionLane.duration(DateTime.diff(ended_at, confirmed_at)))

    ~H"""
    <span class="truncate text-xs text-content-body">{level_name(@level)} {@counted}</span>
    """
  end

  defp health(assigns) do
    ~H"""
    <span class="text-xs text-content-muted">Didn’t count</span>
    """
  end

  defp level_name(:unhealthy), do: "Unhealthy"
  defp level_name(_warning), do: "Warning"

  # What stage it's at or how it ended, as a label, a swatch's classes and a
  # line under it.
  defp stage(%Detection{ended_at: nil, stage: :confirmed} = detection, _settings, time_zone) do
    {"Confirmed", "bg-update-failure", when_label(detection.confirmed_at, time_zone)}
  end

  defp stage(%Detection{ended_at: nil} = detection, settings, _time_zone) do
    {"Suspected", "update-failure-hatch inset-ring inset-ring-update-failure", more_to_confirm(detection, settings)}
  end

  defp stage(%Detection{end_reason: :recovered, stage: :suspected} = detection, _settings, time_zone) do
    {"Ended, suspected", "update-failure-ended-hatch inset-ring inset-ring-update-failure-line",
     "took firmware, #{when_label(detection.ended_at, time_zone)}"}
  end

  defp stage(%Detection{end_reason: :recovered} = detection, _settings, time_zone) do
    {"Recovered", "bg-update-failure-soft inset-ring inset-ring-update-failure-ended-edge",
     "updated, #{when_label(detection.ended_at, time_zone)}"}
  end

  defp stage(%Detection{end_reason: :reset, stage: :suspected}, _settings, _time_zone) do
    {"Ended, suspected", "bg-surface-muted inset-ring inset-ring-line-strong", "nothing left to take"}
  end

  defp stage(%Detection{end_reason: :reset}, _settings, _time_zone) do
    {"Reset", "bg-surface-muted inset-ring inset-ring-line-strong", "nothing left to take"}
  end

  defp stage(%Detection{end_reason: :dismissed} = detection, _settings, _time_zone) do
    {"Dismissed", "bg-surface-muted inset-ring inset-ring-line-strong",
     if(detection.feedback == :expected, do: "Expected change", else: "Not a problem")}
  end

  defp stage(%Detection{end_reason: :switched_off}, _settings, _time_zone) do
    {"Switched off", "bg-surface-muted inset-ring inset-ring-line-strong", "for this product"}
  end

  defp stage(%Detection{end_reason: :moved}, _settings, _time_zone) do
    {"Moved", "bg-surface-muted inset-ring inset-ring-line-strong", "to another product"}
  end

  defp stage(%Detection{}, _settings, _time_zone) do
    {"Ended", "bg-surface-muted inset-ring inset-ring-line-strong", nil}
  end

  # "one more confirms it", "two more confirm it": the failures in a row
  # still to come before a suspected one is confirmed.
  defp more_to_confirm(%Detection{latest: latest}, %UpdateFailureSettings{confirm_after: confirm_after})
       when is_number(latest) do
    case confirm_after - trunc(latest) do
      1 -> "one more confirms it"
      2 -> "two more confirm it"
      left when left > 2 -> "#{left} more confirm it"
      _none -> "the next one confirms it"
    end
  end

  defp more_to_confirm(_detection, _settings), do: nil

  # "rpi4 · 2.4.0", the device's platform and firmware version.
  defp firmware_line(%{firmware_metadata: %{platform: platform, version: version}}) do
    case Enum.reject([platform, version], &(&1 in [nil, ""])) do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  defp firmware_line(_device), do: nil

  # Today's time is a time; any other day's, its date and time.
  defp when_label(at, time_zone) do
    if day_label(at, time_zone) == "Today",
      do: to_local_string(at, time_zone, :time, false),
      else: to_local_string(at, time_zone, :short_datetime, false)
  end

  defp health_path(scope, device), do: ~p"/org/#{scope.org}/#{scope.product}/devices/#{device}/health"

  ## The strip

  attr(:detection, Detection, required: true)
  attr(:now, DateTime, required: true)

  # The last 14 days, a tick at each failure it holds and its span shaded
  # behind them, with a dot where one that recovered took firmware. An
  # ended one is paler.
  defp strip(assigns) do
    %{detection: detection, now: now} = assigns
    from = DateTime.add(now, -@strip_seconds)
    span_from = Enum.max([detection.started_at, from], DateTime)
    span_until = detection.ended_at || now

    assigns =
      assign(assigns,
        ended?: not is_nil(detection.ended_at),
        span:
          if(DateTime.after?(span_until, from),
            do: {share(span_from, from), max(share(span_until, from) - share(span_from, from), 0.5)}
          ),
        ticks:
          for(
            {at, _how} <- Detection.update_failures(detection),
            DateTime.compare(at, from) != :lt,
            do: share(at, from)
          ),
        took:
          if(detection.end_reason == :recovered and DateTime.after?(detection.ended_at, from),
            do: share(detection.ended_at, from)
          )
      )

    ~H"""
    <div class="relative h-3.5 w-50 overflow-hidden rounded-xs bg-surface-muted" aria-hidden="true">
      <span
        :if={@span}
        class={[
          "absolute inset-y-0 rounded-xs bg-update-failure-wash inset-ring",
          if(@ended?, do: "inset-ring-update-failure-soft", else: "inset-ring-update-failure-line")
        ]}
        style={"left: #{elem(@span, 0)}%; width: #{elem(@span, 1)}%"}
      ></span>
      <span
        :for={x <- @ticks}
        class={["absolute top-px h-3 w-0.5 -translate-x-1/2", if(@ended?, do: "bg-update-failure-ended", else: "bg-update-failure")]}
        style={"left: #{x}%"}
      ></span>
      <span :if={@took} class="absolute top-1/2 size-1.5 -translate-1/2 rounded-full bg-success" style={"left: min(#{@took}%, calc(100% - 3px))"}></span>
    </div>
    """
  end

  # How far through the 14 days `at` is, as a percentage with one decimal.
  defp share(at, from), do: Float.round(min(max(DateTime.diff(at, from) / @strip_seconds, 0.0), 1.0) * 100, 1)

  ## Dismissing one

  attr(:dismissing, :map, required: true, doc: "`%{detection: detection, feedback: value, note: text}`")

  @doc "Asks what it was before dismissing one."
  def dialog(assigns) do
    ~H"""
    <DetectionDismissal.dialog id="failing-dismiss" dismissing={@dismissing} options={DetectionDismissal.options(@dismissing.detection)}>
      <:subtitle>
        Failing updates on <span class="font-mono">{@dismissing.detection.device.identifier}</span>
      </:subtitle>
      <:note>
        Not looked at again while it’s sent {Names.firmware_name(Detection.update_failure(@dismissing.detection).target)}. Its deployment group still holds it in the penalty box as before.
      </:note>
    </DetectionDismissal.dialog>
    """
  end
end
