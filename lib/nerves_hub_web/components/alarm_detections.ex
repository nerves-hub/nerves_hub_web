defmodule NervesHubWeb.Components.AlarmDetections do
  @moduledoc """
  The Health signals page's Alarms tab: the alarms devices have raised,
  kept as detections (`NervesHub.HealthDetections.AlarmList`).

  The open ones, confirmed then suspected, each with its raises and clears
  over the last day on a strip and what it does to its device's health, and
  the ones that ended in the last day under them; or, in the Ended view,
  every one that ended in the last 30 days, a page at a time. The open ones
  can be grouped by alarm name instead (`name_cards/1`), a card for each
  name, the worst first. Alarms are blue (`alarm` in `app.css`) and named
  whole, in mono.
  `NervesHubWeb.Live.Product.HealthSignals` reads them and handles the
  events; these only draw.
  """

  use NervesHubWeb, :component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]
  import NervesHubWeb.Helpers.Authorization, only: [authorized?: 2]

  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.Detection
  alias NervesHubWeb.Components.DetectionDismissal
  alias NervesHubWeb.Components.DevicePage.ConnectionLane
  alias Phoenix.LiveView.JS

  # The ones of each stage listed before "Show N more", in the list and in
  # each name's card.
  @shown %{confirmed: 10, suspected: 5}
  @shown_by_name %{confirmed: 5, suspected: 5}

  @day 86_400

  ## The header

  attr(:counts, :map, required: true)
  attr(:names, :list, required: true, doc: "`{name, open}` for the filter, most open first")
  attr(:name, :string, default: nil)
  attr(:view, :atom, required: true, values: [:open, :ended])
  attr(:open_path, :string, required: true)
  attr(:ended_path, :string, required: true)
  attr(:settings_path, :string, required: true)
  attr(:ignored, :integer, default: 0, doc: "how many rules ignore alarms, built-ins included")
  attr(:grouped?, :boolean, default: false)

  @doc "The tab's title and open counts, the Open and Ended switch, the alarm filter and a link to its settings."
  def header(assigns) do
    ~H"""
    <div id="alarms-header" class="flex flex-wrap items-center justify-between gap-x-6 gap-y-3 px-6 pt-5 pb-4 max-sm:px-4 max-sm:pt-3">
      <div class="flex min-w-0 flex-col gap-1">
        <h2 class="flex items-center gap-2 text-section-title text-content-strong">
          <span class="size-2.5 shrink-0 rounded-xs bg-alarm" aria-hidden="true"></span> Alarms
        </h2>
        <p id="alarms-summary" class="text-xs/4.5 text-content-body">
          <span class="font-semibold text-content-strong">{delimited(@counts.confirmed)}</span>
          confirmed{if making(@counts), do: ", #{making(@counts)}"} · <span class="font-semibold text-content-strong">{delimited(@counts.suspected)}</span>
          suspected{if @counts.devices > 0, do: " · raised by #{count_noun(@counts.devices, "device", "devices")}"}
          <span :if={@ignored > 0}>
            ·
            <.link
              id="alarms-ignored-link"
              patch={@settings_path}
              class="text-content-muted underline decoration-line-strong underline-offset-2 hover:text-content-strong"
            >{count_noun(@ignored, "rule ignores", "rules ignore")} alarms</.link>
          </span>
        </p>
      </div>

      <form id="alarms-filters" phx-change="alarm-filter" class="flex flex-wrap items-center gap-2 max-sm:basis-full">
        <nav aria-label="Open or ended" class="flex shrink-0 rounded border border-line-control bg-surface-raised max-sm:flex-1">
          <.link
            id="alarms-view-open"
            patch={@open_path}
            aria-current={if @view == :open, do: "true"}
            class="flex h-7 items-center gap-1.5 border-r border-line-control px-2.5 text-xs whitespace-nowrap text-content-body hover:text-content-strong aria-current:bg-surface-muted aria-current:font-medium aria-current:text-content-strong max-sm:flex-1 max-sm:justify-center"
          >
            Open <span class="font-normal text-content-muted">{delimited(@counts.confirmed + @counts.suspected)}</span>
          </.link>
          <.link
            id="alarms-view-ended"
            patch={@ended_path}
            aria-current={if @view == :ended, do: "true"}
            class="flex h-7 items-center gap-1.5 px-2.5 text-xs whitespace-nowrap text-content-body hover:text-content-strong aria-current:bg-surface-muted aria-current:font-medium aria-current:text-content-strong max-sm:flex-1 max-sm:justify-center"
          >
            Ended <span class="font-normal text-content-muted">{delimited(@counts.ended_month)}</span>
          </.link>
        </nav>

        <label class="grid h-7.5 max-w-60 grid-cols-1 rounded border border-line-control bg-surface-raised max-sm:max-w-none max-sm:flex-1">
          <span class="sr-only">Alarm</span>
          <select
            id="alarms-filter-name"
            name="alarm"
            class="col-start-1 row-start-1 h-full min-w-0 cursor-pointer appearance-none truncate border-0 bg-transparent bg-none py-0 pr-7 pl-2.5 text-xs text-content-body focus:ring-0"
          >
            {Phoenix.HTML.Form.options_for_select(name_options(@names, @name), @name || "")}
          </select>
          <span class="pointer-events-none col-start-1 row-start-1 mr-2.5 lucide-chevron-down size-3 self-center justify-self-end text-content-muted" aria-hidden="true"></span>
        </label>

        <.tooltip :if={@view == :open} id="alarms-group-tooltip" placement="bottom" class="z-20 flex">
          <button
            id="alarms-group"
            type="button"
            phx-click="alarm-group"
            aria-pressed={to_string(@grouped?)}
            aria-label="Group by alarm"
            class={[
              "flex size-7.5 items-center justify-center rounded border border-line-control bg-surface-raised text-content-body hover:cursor-pointer hover:text-content-strong",
              "focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-focus-ring",
              "aria-pressed:border-primary aria-pressed:bg-primary/10 aria-pressed:text-primary",
              "light:aria-pressed:border-indigo-300 light:aria-pressed:bg-indigo-50 light:aria-pressed:text-indigo-700"
            ]}
          >
            <span class="lucide-list-tree size-3.5" aria-hidden="true"></span>
          </button>
          <:content>Group by alarm</:content>
        </.tooltip>

        <.link
          id="alarms-settings-link"
          patch={@settings_path}
          class="flex h-7.5 items-center gap-1.5 rounded border border-line-control bg-surface-raised px-2.5 text-xs font-medium text-content-body hover:text-content-strong"
        >
          <span class="lucide-settings-2 size-3.5 text-content-muted" aria-hidden="true"></span> Settings
        </.link>
      </form>
    </div>
    """
  end

  # "making 1 device Unhealthy and 4 Warning", for what the confirmed ones
  # make their devices, or nil when they count for nothing.
  defp making(%{unhealthy: 0, warning: 0}), do: nil
  defp making(%{unhealthy: unhealthy, warning: 0}), do: "making #{count_noun(unhealthy, "device", "devices")} Unhealthy"
  defp making(%{unhealthy: 0, warning: warning}), do: "making #{count_noun(warning, "device", "devices")} Warning"

  defp making(%{unhealthy: unhealthy, warning: warning}),
    do: "making #{count_noun(unhealthy, "device", "devices")} Unhealthy and #{delimited(warning)} Warning"

  defp name_options(names, selected) do
    listed = for {name, open} <- names, do: {"#{name} (#{delimited(open)})", name}

    # One picked that isn't listed, as from an old link.
    picked = if selected && !List.keymember?(listed, selected, 1), do: [{selected, selected}], else: []

    [{"Every alarm", ""} | listed ++ picked]
  end

  ## The open list

  attr(:open, :list, required: true, doc: "the open ones, confirmed first, as `AlarmList.list_open/4` orders them")
  attr(:counts, :map, required: true, doc: "how many are open at each stage, from `AlarmList.counts/5`")
  attr(:show_all, :list, default: [], doc: "the stages listed in full")
  attr(:settings, AlarmSettings, required: true)
  attr(:filtered?, :boolean, default: false)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  @doc """
  The open ones in a card: the confirmed, then the suspected under their own
  heading.

  `AlarmList.list_open/4` reads at most 500, so the suspected count and the
  open total come from `counts`, and a line says when the list stops short.
  """
  def open_card(assigns) do
    {confirmed, suspected} = Enum.split_with(assigns.open, &(&1.stage == :confirmed))
    {confirmed, more_confirmed} = shown(confirmed, :confirmed, assigns.show_all)
    {suspected, more_suspected} = shown(suspected, :suspected, assigns.show_all)
    total = assigns.counts.confirmed + assigns.counts.suspected

    assigns =
      assign(assigns,
        confirmed: confirmed,
        more_confirmed: more_confirmed,
        suspected: suspected,
        more_suspected: more_suspected,
        suspected_count: assigns.counts.suspected,
        total: total,
        cut_short?: length(assigns.open) < total
      )

    ~H"""
    <section id="alarms-open" aria-label="Open" class="mx-6 overflow-hidden rounded-card border border-line-default bg-surface-raised max-sm:mx-4">
      <div role="table" aria-label="Open alarms" class="flex flex-col">
        <.column_headers :if={@open != []} />

        <.row :for={detection <- @confirmed} detection={detection} settings={@settings} now={@now} time_zone={@time_zone} current_scope={@current_scope} />
        <.show_more stage={:confirmed} more={@more_confirmed} />

        <div :if={@suspected_count > 0} id="alarms-not-confirmed" class="flex h-8 items-center gap-2 border-b border-line-subtle bg-surface-muted px-5 text-xs text-content-muted">
          <span class="font-medium text-content-body">Not confirmed yet</span>
          <span class="truncate">
            {delimited(@suspected_count)} · confirmed if still raised {count_noun(@settings.confirm_minutes, "minute", "minutes")} after it was raised, or once it’s raised a third time
          </span>
        </div>

        <.row :for={detection <- @suspected} detection={detection} settings={@settings} now={@now} time_zone={@time_zone} current_scope={@current_scope} />
        <.show_more stage={:suspected} more={@more_suspected} />

        <p :if={@cut_short?} id="alarms-open-more" class="flex h-10 items-center px-5 text-xs text-content-muted">
          The list holds the first {delimited(length(@open))} of {delimited(@total)} open. Pick an alarm above to narrow it.
        </p>

        <div :if={@open == []} id="alarms-none-open" class="flex flex-col items-center gap-2 px-4 py-10 text-center">
          <span class="lucide-circle-check size-7 text-success" aria-hidden="true"></span>
          <span class="text-sm font-medium text-content-strong">
            {if @filtered?, do: "No device has this alarm raised", else: "No device has an alarm raised"}
          </span>
          <span class="max-w-lg text-ui text-content-muted">
            An alarm shows here once a device raises it, and stays until it has been clear for {count_noun(@settings.clear_minutes, "minute", "minutes")}.
          </span>
        </div>
      </div>
    </section>
    """
  end

  # The ones of a stage listed, and how many more there are.
  defp shown(detections, stage, show_all) do
    if stage in show_all,
      do: {detections, 0},
      else: {Enum.take(detections, @shown[stage]), max(length(detections) - @shown[stage], 0)}
  end

  # The same in a name's card, which lists fewer until asked for the rest.
  defp shown(detections, stage, name, show_all) do
    if {name, stage} in show_all,
      do: {detections, 0},
      else: {Enum.take(detections, @shown_by_name[stage]), max(length(detections) - @shown_by_name[stage], 0)}
  end

  attr(:id, :string, default: "alarms")
  attr(:stage, :atom, required: true)
  attr(:name, :string, default: nil, doc: "the alarm name of the card it's in, when grouped")
  attr(:more, :integer, required: true)

  defp show_more(assigns) do
    ~H"""
    <button
      :if={@more > 0}
      id={"#{@id}-show-more-#{@stage}"}
      type="button"
      phx-click={JS.push("alarm-show-all", value: if(@name, do: %{stage: @stage, name: @name}, else: %{stage: @stage}))}
      class="flex h-10 items-center border-b border-line-subtle px-5 text-xs font-medium text-primary hover:cursor-pointer hover:underline light:text-indigo-600"
    >
      Show {delimited(@more)} more {@stage}
    </button>
    """
  end

  attr(:said?, :boolean, default: false, doc: "whether rows show what the device said, in a name's card")

  defp column_headers(assigns) do
    ~H"""
    <div
      role="row"
      class="flex h-8 shrink-0 items-center gap-4 border-b border-line-default bg-surface-muted px-5 text-label text-content-muted uppercase @max-4xl:hidden"
    >
      <span role="columnheader" class="w-40 shrink-0">Device</span>
      <span role="columnheader" class="min-w-40 flex-1">{if @said?, do: "Said", else: "Alarm"}</span>
      <span role="columnheader" class="w-40 shrink-0">Stage</span>
      <span role="columnheader" class="w-32 shrink-0">Raised</span>
      <span role="columnheader" class="flex w-40 shrink-0 justify-between @max-6xl:hidden">
        <span>24 h ago</span><span>Now</span>
      </span>
      <span role="columnheader" class="w-24 shrink-0">Health</span>
      <span class="w-14 shrink-0"><span class="sr-only">Actions</span></span>
    </div>
    """
  end

  ## The ended

  attr(:ended, :list, required: true)
  attr(:counts, :map, required: true)
  attr(:all_path, :string, required: true)
  attr(:settings, AlarmSettings, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  @doc "The ones that ended in the last day, in a card under the open ones."
  def recent_card(assigns) do
    ~H"""
    <section id="alarms-recent" aria-label="Ended in the last 24 hours" class="mx-6 mt-4 overflow-hidden rounded-card border border-line-default bg-surface-raised max-sm:mx-4">
      <div class="flex h-11 items-center justify-between gap-4 border-b border-line-default px-5">
        <div class="flex min-w-0 items-baseline gap-2">
          <h3 class="text-sm font-semibold text-content-strong">Ended in the last 24 hours</h3>
          <span class="truncate text-xs text-content-muted">
            {delimited(@counts.ended_day)} of {delimited(@counts.ended_month)} in 30 days
          </span>
        </div>
        <.link id="alarms-all-ended" patch={@all_path} class="shrink-0 text-xs font-medium text-primary hover:underline light:text-indigo-600">
          All ended →
        </.link>
      </div>
      <div role="table" aria-label="Ended in the last 24 hours" class="flex flex-col">
        <.row :for={detection <- @ended} detection={detection} settings={@settings} now={@now} time_zone={@time_zone} current_scope={@current_scope} />
        <p :if={@ended == []} id="alarms-none-recent" class="px-5 py-4 text-xs text-content-muted">None ended in the last 24 hours.</p>
        <p :if={length(@ended) < @counts.ended_day} id="alarms-recent-more" class="flex h-10 items-center gap-1.5 px-5 text-xs text-content-muted">
          Showing the latest {delimited(length(@ended))} of {delimited(@counts.ended_day)}.
          <.link patch={@all_path} class="font-medium text-primary hover:underline light:text-indigo-600">All ended →</.link>
        </p>
      </div>
    </section>
    """
  end

  attr(:ended, :list, required: true)
  attr(:settings, AlarmSettings, required: true)
  attr(:filtered?, :boolean, default: false)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  @doc "The Ended view's page of the ones that ended in the last 30 days."
  def ended_card(assigns) do
    ~H"""
    <section id="alarms-ended" aria-label="Ended" class="mx-6 overflow-hidden rounded-card border border-line-default bg-surface-raised max-sm:mx-4">
      <div role="table" aria-label="Ended alarms" class="flex flex-col">
        <.column_headers :if={@ended != []} />
        <.row :for={detection <- @ended} detection={detection} settings={@settings} now={@now} time_zone={@time_zone} current_scope={@current_scope} />
        <div :if={@ended == []} id="alarms-none-ended" class="flex flex-col items-center gap-2 px-4 py-10 text-center">
          <span class="text-sm font-medium text-content-strong">
            {if @filtered?, do: "None with this name ended in the last 30 days", else: "None ended in the last 30 days"}
          </span>
          <span class="max-w-lg text-ui text-content-muted">
            One ends once its alarm has been clear for {count_noun(@settings.clear_minutes, "minute", "minutes")}, or when someone dismisses it.
          </span>
        </div>
      </div>
    </section>
    """
  end

  ## Grouped by name

  attr(:open, :list, required: true, doc: "the open ones, as `AlarmList.list_open/4` orders them")
  attr(:counts, :map, required: true)
  attr(:show_all, :list, default: [], doc: "`{name, stage}` for each stage of a card listed in full")
  attr(:settings, AlarmSettings, required: true)
  attr(:settings_path, :string, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  @doc """
  A card for each alarm name open, the worst first: those that count as
  Unhealthy once confirmed, then Warning, then those that don't count, and
  within each the name raised by the most devices. Each says the rule that
  decides it, how many devices raise it and what it does to them, then
  lists them as the open list does, with what each device said.
  """
  def name_cards(assigns) do
    total = assigns.counts.confirmed + assigns.counts.suspected
    assigns = assign(assigns, names: by_name(assigns.open, assigns.settings), total: total)

    ~H"""
    <div id="alarms-by-name" class="flex flex-col gap-4">
      <.name_card
        :for={{group, index} <- Enum.with_index(@names)}
        id={"alarms-name-#{index}"}
        group={group}
        show_all={@show_all}
        settings={@settings}
        settings_path={@settings_path}
        now={@now}
        time_zone={@time_zone}
        current_scope={@current_scope}
      />
      <p :if={length(@open) < @total} id="alarms-open-more" class="px-6 text-xs text-content-muted max-sm:px-4">
        These hold the first {delimited(length(@open))} of {delimited(@total)} open. Pick an alarm above to narrow them.
      </p>
    </div>
    """
  end

  # The open ones by name, each `%{name, level, rule, confirmed, suspected}`,
  # the worst first, then the most devices, then by name.
  defp by_name(open, settings) do
    open
    |> Enum.group_by(& &1.key)
    |> Enum.map(fn {name, detections} ->
      {confirmed, suspected} = Enum.split_with(detections, &(&1.stage == :confirmed))

      %{
        name: name,
        level: AlarmSettings.counts_as(settings, name),
        rule: AlarmSettings.rule_for(settings, name),
        confirmed: confirmed,
        suspected: suspected
      }
    end)
    |> Enum.sort_by(&{-level_rank(&1.level), -(length(&1.confirmed) + length(&1.suspected)), &1.name})
  end

  defp level_rank(:unhealthy), do: 2
  defp level_rank(:warning), do: 1
  defp level_rank(:none), do: 0

  attr(:id, :string, required: true)
  attr(:group, :map, required: true)
  attr(:show_all, :list, required: true)
  attr(:settings, AlarmSettings, required: true)
  attr(:settings_path, :string, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  defp name_card(assigns) do
    %{group: group, show_all: show_all} = assigns
    {confirmed, more_confirmed} = shown(group.confirmed, :confirmed, group.name, show_all)
    {suspected, more_suspected} = shown(group.suspected, :suspected, group.name, show_all)

    assigns =
      assign(assigns,
        devices: length(group.confirmed) + length(group.suspected),
        confirmed: confirmed,
        more_confirmed: more_confirmed,
        suspected: suspected,
        more_suspected: more_suspected
      )

    ~H"""
    <section id={@id} aria-label={@group.name} class="mx-6 overflow-hidden rounded-card border border-line-default bg-surface-raised max-sm:mx-4">
      <div class="flex flex-wrap items-center gap-x-8 gap-y-3 border-b border-line-default px-5 py-4">
        <div class="flex min-w-0 flex-col gap-0.5 @4xl:w-85">
          <span class="truncate font-mono text-base/5.5 font-semibold text-content-strong" title={@group.name}>{@group.name}</span>
          <span class="truncate text-xs text-content-muted">
            <%= case @group.rule do %>
              <% %{pattern: pattern} when pattern == @group.name -> %>
                its own rule
              <% %{pattern: pattern} -> %>
                by <span class="font-mono">{pattern}</span>
              <% nil -> %>
                by Any other alarm
            <% end %>
          </span>
        </div>
        <div class="flex flex-col gap-0.5 @4xl:w-47.5">
          <span class="text-ui/4.5 text-content-strong">
            <span class="font-semibold">{count_noun(@devices, "device", "devices")}</span> raising it
          </span>
          <span class="text-xs text-content-muted">{stages_line(length(@group.confirmed), length(@group.suspected))}</span>
        </div>
        <div class="flex min-w-0 flex-1 flex-col gap-0.5">
          <span class="flex items-center gap-2">
            <span class={["inline-flex items-center gap-1.25 rounded-full py-px pr-2 pl-1.75 text-xs font-medium", group_pill(@group.level)]}>
              <span class={["size-1.5 shrink-0 rounded-full", group_dot(@group.level)]} aria-hidden="true"></span>
              {if @group.level == :none, do: "Doesn’t count", else: level_name(@group.level)}
            </span>
            <span :if={@group.level != :none} class="text-ui/4.5 text-content-strong">once confirmed</span>
          </span>
          <span class="text-xs text-content-muted">{makes_line(@group.level, length(@group.confirmed))}</span>
        </div>
        <.link
          id={"#{@id}-rule"}
          patch={@settings_path}
          class="ml-auto shrink-0 text-xs font-medium text-primary hover:underline light:text-indigo-600"
        >
          Its rule →
        </.link>
      </div>

      <div role="table" aria-label={"Devices raising #{@group.name}"} class="flex flex-col">
        <.column_headers said?={true} />

        <.row
          :for={detection <- @confirmed}
          detection={detection}
          settings={@settings}
          now={@now}
          time_zone={@time_zone}
          current_scope={@current_scope}
          said?={true}
        />
        <.show_more id={@id} stage={:confirmed} name={@group.name} more={@more_confirmed} />

        <div :if={@group.suspected != []} class="flex h-8 items-center gap-2 border-b border-line-subtle bg-surface-muted px-5 text-xs text-content-muted">
          <span class="font-medium text-content-body">Not confirmed yet</span>
          <span class="truncate">
            {delimited(length(@group.suspected))} · confirmed if still raised {count_noun(@settings.confirm_minutes, "minute", "minutes")} after it was raised, or once it’s raised a third time
          </span>
        </div>

        <.row
          :for={detection <- @suspected}
          detection={detection}
          settings={@settings}
          now={@now}
          time_zone={@time_zone}
          current_scope={@current_scope}
          said?={true}
        />
        <.show_more id={@id} stage={:suspected} name={@group.name} more={@more_suspected} />
      </div>
    </section>
    """
  end

  defp stages_line(confirmed, 0), do: "#{delimited(confirmed)} confirmed"
  defp stages_line(0, suspected), do: "#{delimited(suspected)} suspected"
  defp stages_line(confirmed, suspected), do: "#{delimited(confirmed)} confirmed · #{delimited(suspected)} suspected"

  defp makes_line(:none, _confirmed), do: "kept, but changes no device’s health"
  defp makes_line(_level, 0), do: "makes no device anything until one is confirmed"

  defp makes_line(level, confirmed), do: "makes #{count_noun(confirmed, "device", "devices")} #{level_name(level)} now"

  defp group_pill(:none), do: "bg-surface-muted text-content-muted"
  defp group_pill(level), do: pill(level)

  defp group_dot(:none), do: "bg-content-faint"
  defp group_dot(level), do: dot(level)

  ## A row

  attr(:detection, Detection, required: true)
  attr(:settings, AlarmSettings, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)
  attr(:said?, :boolean, default: false, doc: "whether it shows what the device said in place of the name")

  defp row(assigns) do
    %{detection: detection, settings: settings, now: now, time_zone: time_zone} = assigns
    {label, swatch, detail} = stage(detection, settings, time_zone)
    {raised, raised_detail} = raised(detection, now, time_zone)

    assigns =
      assign(assigns,
        device: detection.device,
        label: label,
        swatch: swatch,
        detail: detail,
        raised: raised,
        raised_detail: raised_detail,
        description: Detection.description(detection)
      )

    ~H"""
    <div
      id={"alarm-#{@detection.id}"}
      role="row"
      class={[
        "flex h-13 items-center gap-4 border-b border-line-subtle px-5 last:border-b-0",
        "@max-4xl:h-auto @max-4xl:flex-wrap @max-4xl:gap-x-3 @max-4xl:gap-y-2 @max-4xl:py-3"
      ]}
    >
      <div role="cell" class="flex w-40 shrink-0 flex-col gap-0.5 @max-4xl:w-auto @max-4xl:min-w-0 @max-4xl:flex-1">
        <.link navigate={health_path(@current_scope, @device)} class="min-w-0 truncate font-mono text-ui/4 text-content-strong hover:underline">
          {@device.identifier}
        </.link>
        <span :if={firmware_line(@device)} class="truncate text-2xs text-content-muted">{firmware_line(@device)}</span>
      </div>

      <div :if={!@said?} role="cell" class="flex min-w-40 flex-1 flex-col gap-0.5 @max-4xl:order-1 @max-4xl:min-w-0 @max-4xl:basis-full">
        <span class="truncate font-mono text-xs font-medium text-content-strong" title={@detection.key}>{@detection.key}</span>
        <span :if={@description} class="truncate font-mono text-2xs text-content-muted" title={@description}>{@description}</span>
      </div>

      <div :if={@said?} role="cell" class="flex min-w-40 flex-1 @max-4xl:order-1 @max-4xl:min-w-0 @max-4xl:basis-full">
        <span :if={@description} class="truncate font-mono text-xs text-content-body" title={@description}>{@description}</span>
        <span :if={!@description} class="text-xs text-content-faint">—</span>
      </div>

      <div role="cell" class="flex w-40 shrink-0 flex-col gap-0.5 @max-4xl:order-1 @max-4xl:w-auto">
        <span class="flex items-center gap-1.5">
          <span class={["h-2 w-3.5 shrink-0 rounded-xs", @swatch]} aria-hidden="true"></span>
          <span class="text-xs font-medium text-content-strong">{@label}</span>
        </span>
        <span :if={@detail} class="pl-5 text-2xs text-content-muted">{@detail}</span>
      </div>

      <div role="cell" class="flex w-32 shrink-0 flex-col gap-0.5 @max-4xl:order-1 @max-4xl:w-auto">
        <span class="text-xs text-content-strong">{@raised}</span>
        <span :if={@raised_detail} class="truncate text-2xs text-content-muted" title={@raised_detail}>{@raised_detail}</span>
      </div>

      <div role="cell" class="w-40 shrink-0 @max-6xl:hidden">
        <.strip detection={@detection} now={@now} />
      </div>

      <div role="cell" class="w-24 shrink-0 @max-4xl:order-1 @max-4xl:w-auto">
        <.health detection={@detection} settings={@settings} />
      </div>

      <div role="cell" class="flex w-14 shrink-0 justify-end @max-4xl:w-auto">
        <button
          :if={is_nil(@detection.ended_at) && authorized?(:"health_detection:dismiss", @current_scope)}
          id={"alarm-#{@detection.id}-dismiss"}
          type="button"
          phx-click={JS.push("alarm-dismiss-open", value: %{id: @detection.id})}
          aria-label={"Dismiss the #{@detection.key} alarm on #{@device.identifier}"}
          class="text-xs font-medium text-primary hover:cursor-pointer hover:underline light:text-indigo-600"
        >
          Dismiss
        </button>
      </div>
    </div>
    """
  end

  # What stage it's at or how it ended, as a label, a swatch's classes and a
  # line under it.
  defp stage(%Detection{ended_at: nil, stage: :confirmed} = detection, settings, time_zone) do
    if Detection.raised?(detection) do
      by_raise = if confirmed_by_raise?(detection), do: ", raised a third time", else: ""
      {"Confirmed", "bg-alarm", time(detection.confirmed_at, time_zone) <> by_raise}
    else
      {"Confirmed, cleared", "bg-alarm", "ends #{time(ends_at(detection, settings), time_zone)} if still clear"}
    end
  end

  defp stage(%Detection{ended_at: nil} = detection, settings, time_zone) do
    swatch = "alarm-hatch inset-ring inset-ring-alarm"

    if Detection.raised?(detection) do
      confirms_at = DateTime.add(detection.last_outside_at, settings.confirm_minutes, :minute)
      {"Suspected", swatch, "confirms at #{time(confirms_at, time_zone)}"}
    else
      {"Suspected, cleared", swatch, "ends #{time(ends_at(detection, settings), time_zone)} if still clear"}
    end
  end

  defp stage(%Detection{end_reason: :recovered, confirmed_at: nil}, _settings, _time_zone) do
    {"Ended, suspected", "alarm-ended-hatch inset-ring inset-ring-alarm-line", "never confirmed"}
  end

  defp stage(%Detection{end_reason: :recovered} = detection, _settings, time_zone) do
    {"Recovered", "bg-alarm-soft inset-ring inset-ring-alarm-ended-edge",
     "stayed clear, #{time(detection.ended_at, time_zone)}"}
  end

  defp stage(%Detection{end_reason: :dismissed} = detection, _settings, _time_zone) do
    {"Dismissed", "bg-surface-muted inset-ring inset-ring-line-strong",
     if(detection.feedback == :expected, do: "Expected change", else: "Not a problem")}
  end

  defp stage(%Detection{end_reason: :moved}, _settings, _time_zone) do
    {"Moved", "bg-surface-muted inset-ring inset-ring-line-strong", "to another product"}
  end

  # Ended because its product ignores its name now, by a save or as the
  # device raised or cleared it.
  defp stage(%Detection{end_reason: :switched_off}, _settings, _time_zone) do
    {"Ignored", "bg-surface-muted inset-ring inset-ring-line-strong", "its name is now ignored"}
  end

  defp stage(%Detection{}, _settings, _time_zone) do
    {"Ended", "bg-surface-muted inset-ring inset-ring-line-strong", nil}
  end

  # Whether its third raise confirmed it, rather than its staying raised.
  defp confirmed_by_raise?(%Detection{confirmed_at: %DateTime{} = confirmed_at} = detection) do
    detection
    |> Detection.edges()
    |> Enum.filter(&(elem(&1, 1) == :raised))
    |> Enum.at(2)
    |> case do
      {at, :raised} -> DateTime.compare(at, confirmed_at) == :eq
      nil -> false
    end
  end

  defp confirmed_by_raise?(%Detection{}), do: false

  # When a cleared one ends if its alarm stays clear.
  defp ends_at(%Detection{latest_at: cleared_at}, settings),
    do: DateTime.add(cleared_at, settings.clear_minutes, :minute)

  # How long it was raised, and when: "for 6 hr 18 min" and "since 9:42 AM",
  # or "4 times in 3 hr 30 min" and "raised since 1:24 PM".
  defp raised(%Detection{ended_at: nil} = detection, now, time_zone) do
    if Detection.raised?(detection) do
      since = if detection.latest > 1, do: detection.last_outside_at, else: detection.started_at
      {how_long(detection, now), raised_since(detection) <> time(since, time_zone)}
    else
      {how_long(detection, detection.latest_at), "cleared #{time(detection.latest_at, time_zone)}"}
    end
  end

  defp raised(%Detection{end_reason: :dismissed, note: note} = detection, _now, _time_zone)
       when is_binary(note) and note != "" do
    {how_long(detection, detection.ended_at), "“#{note}”"}
  end

  defp raised(%Detection{} = detection, _now, time_zone) do
    until = if detection.end_reason == :recovered, do: detection.latest_at, else: detection.ended_at
    {how_long(detection, until), "#{time(detection.started_at, time_zone)} – #{time(until, time_zone)}"}
  end

  defp raised_since(%Detection{latest: latest}) when latest > 1, do: "raised since "
  defp raised_since(%Detection{}), do: "since "

  defp how_long(%Detection{latest: latest} = detection, until) when latest > 1,
    do: "#{times(latest)} in #{span(detection.started_at, until)}"

  defp how_long(%Detection{} = detection, until), do: "for #{span(detection.started_at, until)}"

  # `latest` is a float, so 2.0, which only `==` matches.
  defp times(count) when count == 2, do: "Twice"
  defp times(count), do: "#{delimited(trunc(count))} times"

  defp span(from, until), do: ConnectionLane.duration(max(DateTime.diff(until, from), 60))

  # How long, in its largest unit only, for the narrow Health column.
  defp rough_span(from, until) do
    case max(DateTime.diff(until, from), 60) do
      seconds when seconds < 3600 -> "#{div(seconds, 60)} min"
      seconds when seconds < 86_400 -> "#{div(seconds, 3600)} hr"
      seconds -> count_noun(div(seconds, 86_400), "day", "days")
    end
  end

  # "rpi4 · 2.4.0", the device's platform and firmware version.
  defp firmware_line(%{firmware_metadata: %{platform: platform, version: version}}) do
    [platform, version] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ") |> then(&if(&1 != "", do: &1))
  end

  defp firmware_line(_device), do: nil

  # Today's time is a time; any other day's, its date and time.
  defp time(at, time_zone) do
    if day_label(at, time_zone) == "Today",
      do: to_local_string(at, time_zone, :time, false),
      else: to_local_string(at, time_zone, :short_datetime, false)
  end

  defp health_path(scope, device), do: ~p"/org/#{scope.org}/#{scope.product}/devices/#{device}/health"

  ## What it does to health

  attr(:detection, Detection, required: true)
  attr(:settings, AlarmSettings, required: true)

  # What it counts as now, once confirmed; for an ended one, what it counted
  # as and for how long, by its rule today.
  defp health(assigns) do
    %{detection: detection, settings: settings} = assigns
    assigns = assign(assigns, level: AlarmSettings.counts_as(settings, detection.key))

    ~H"""
    <%= cond do %>
      <% @level == :none -> %>
        <span class="text-xs text-content-muted">{if @detection.ended_at, do: "Didn’t count", else: "Doesn’t count"}</span>
      <% is_nil(@detection.confirmed_at) -> %>
        <span class="text-xs text-content-muted">{if @detection.ended_at, do: "Didn’t count", else: "Not yet"}</span>
      <% @detection.ended_at -> %>
        <span class="text-xs text-content-body">
          {level_name(@level)} {rough_span(@detection.confirmed_at, @detection.ended_at)}
        </span>
      <% true -> %>
        <span class={["inline-flex items-center gap-1.25 rounded-full py-0.5 pr-2 pl-1.5 text-xs font-medium", pill(@level)]}>
          <span class={["size-1.5 shrink-0 rounded-full", dot(@level)]} aria-hidden="true"></span>
          {level_name(@level)}
        </span>
    <% end %>
    """
  end

  defp level_name(:unhealthy), do: "Unhealthy"
  defp level_name(:warning), do: "Warning"

  defp pill(:unhealthy), do: "bg-alert-soft text-alert-content"
  defp pill(:warning), do: "bg-warning-soft text-warning-content"

  defp dot(:unhealthy), do: "bg-alert"
  defp dot(:warning), do: "bg-warning"

  ## The strip

  attr(:detection, Detection, required: true)
  attr(:now, DateTime, required: true)

  # The last day, a bar for each stretch its alarm was raised. A suspected
  # one is striped and an ended one paler.
  defp strip(assigns) do
    %{detection: detection, now: now} = assigns
    from = DateTime.add(now, -@day)
    until = detection.ended_at || now

    bars =
      for {start, stop} <- raised_spans(detection, until),
          DateTime.after?(stop, from),
          do: {share(start, from), max(share(stop, from) - share(start, from), 0.75)}

    assigns =
      assign(assigns,
        bars: bars,
        tone:
          cond do
            detection.ended_at -> "bg-alarm-ended"
            detection.stage == :suspected -> "alarm-hatch inset-ring inset-ring-alarm"
            true -> "bg-alarm"
          end
      )

    ~H"""
    <div class="relative h-3.5 w-40 overflow-hidden rounded-xs bg-surface-muted" aria-hidden="true">
      <span :for={{x, width} <- @bars} class={["absolute inset-y-0.5 rounded-xs", @tone]} style={"left: #{x}%; width: #{width}%"}></span>
    </div>
    """
  end

  # Each stretch its alarm was raised up to `until`, from its raises and
  # clears. A detection's first is always a raise, so a first kept clear
  # means older ones were dropped (`AlarmDetector` keeps the latest 200),
  # and it starts nothing: when it was raised went with them.
  defp raised_spans(detection, until) do
    {spans, raised_at} =
      detection
      |> Detection.edges()
      |> Enum.reduce({[], nil}, fn
        {at, :raised}, {spans, nil} -> {spans, at}
        {at, :cleared}, {spans, raised_at} when not is_nil(raised_at) -> {[{raised_at, at} | spans], nil}
        _repeat, acc -> acc
      end)

    spans = if raised_at, do: [{raised_at, until} | spans], else: spans

    for {start, stop} <- Enum.reverse(spans),
        DateTime.before?(start, until),
        do: {start, Enum.min([stop, until], DateTime)}
  end

  # How far through the day `at` is, as a percentage with one decimal.
  defp share(at, from), do: Float.round(min(max(DateTime.diff(at, from) / @day, 0.0), 1.0) * 100, 1)

  ## Dismissing one

  attr(:dismissing, :map, required: true, doc: "`%{detection: detection, feedback: value, note: text}`")
  attr(:settings, AlarmSettings, required: true)

  @doc "Asks what it was before dismissing one."
  def dialog(assigns) do
    ~H"""
    <DetectionDismissal.dialog id="alarm-dismiss" dismissing={@dismissing} options={DetectionDismissal.options(:alarm)}>
      <:subtitle>
        <span class="font-mono">{@dismissing.detection.key}</span> on <span class="font-mono">{@dismissing.detection.device.identifier}</span>
      </:subtitle>
      Dismissing it stops it counting toward the device’s health, and doesn’t clear the alarm on the device.
      <:note>Not looked at again until it has been clear for {count_noun(@settings.clear_minutes, "minute", "minutes")}.</:note>
    </DetectionDismissal.dialog>
    """
  end
end
