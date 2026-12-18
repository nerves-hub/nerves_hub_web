defmodule NervesHubWeb.Components.DeploymentGroupPage.StepFlow do
  @moduledoc """
  A release's workflow steps on a deployment group's Overview, in a line from
  the release to done.

  Every step is a pill with its title, its badge saying what kind of step it
  is: a square for one that updates devices, a circle for a watch or a
  sign-off. The step under way is filled in, with how far it has got under it.

  When the pills don't all fit on one line, the `StepFlow` hook
  (`assets/js/hooks/stepFlow.js`) draws the same steps as icons, their titles
  hidden, and the step under way opens into a card. When even the icons don't
  fit, as on a phone, the pills go down the page in a column. Nothing is
  folded away. The hook sets `data-flow` on the flow (`pills`, `icons` or
  `stack`), which the `flow-icons:` and `flow-stack:` variants in `app.css`
  read; the server guesses from the length of the titles first, so the first
  paint is usually what the hook settles on.

  Clicking a step opens a popover with the rest of what's known about it, and
  its arrows step through the others. Every step's popover is rendered,
  hidden, and the hook shows one at a time, so opening one costs no round
  trip and the page's refresh keeps it open and up to date.
  """
  use NervesHubWeb, :component
  use Gettext, backend: NervesHubWeb.Gettext

  import NervesHubWeb.Components.Fleet, only: [delimited: 1]

  alias NervesHub.Helpers.RelativeTime
  alias NervesHub.ManagedDeployments.Monitor
  alias NervesHub.ManagedDeployments.Workflows
  alias NervesHubWeb.Components.DeploymentGroups

  # About how wide the pills are, for guessing whether they fit before the
  # hook measures: the release, each title at the pills' 12px, each badge and
  # its padding, and the shortest rules between them.
  @release_width 90
  @pill_chrome 46
  @title_char 7
  @rule_width 14
  @done_width 22

  # The narrowest a rollout card usually is beside the sidebar, inside its
  # padding.
  @usual_width 900

  attr(:entry, :map, required: true)
  attr(:time_zone, :string, required: true)

  def render(assigns) do
    now = DateTime.utc_now()
    items = Enum.map(assigns.entry.steps, &item(&1, assigns.entry, now))

    assigns =
      assign(assigns,
        items: items,
        total: length(items),
        flow: guess(items),
        version: assigns.entry.group.current_release.firmware.version
      )

    ~H"""
    <div id="step-flow" phx-hook="StepFlow" data-flow={@flow} class="border-t border-line-subtle workflow-canvas px-5 pt-6 pb-7">
      <div data-flow-width class="h-0" aria-hidden="true"></div>
      <ol data-flow-row aria-label="Steps" class="flex items-start flow-stack:flex-col">
        <li class="flex h-9 shrink-0 items-center">
          <span class="flex h-8 items-center gap-1.5 rounded-full bg-content-strong px-3 text-xs font-medium text-surface">
            <span class="lucide-tag--bold size-3" aria-hidden="true"></span>
            <span class="font-mono">{@version}</span>
            <span class="sr-only">released</span>
          </span>
        </li>
        <%= for {item, previous} <- Enum.zip(@items, [nil | @items]) do %>
          <.rule tone={rule_tone(item, previous)} />
          <.step item={item} total={@total} entry={@entry} time_zone={@time_zone} />
        <% end %>
        <.rule tone={rule_tone(finish(@items), List.last(@items))} />
        <li class="flex h-9 shrink-0 items-center">
          <span class={[
            "flex size-5.5 items-center justify-center rounded-full border",
            (finished?(@items) && "border-success bg-success text-primary-content") || "border-line-control bg-surface-raised text-content-faint"
          ]}>
            <span class="lucide-check--bold size-3" aria-hidden="true"></span>
            <span class="sr-only">{(finished?(@items) && "Done") || "Then done"}</span>
          </span>
        </li>
      </ol>
    </div>
    """
  end

  attr(:tone, :atom, required: true)

  # The rule leading into a step: solid once the step is reached, dashed
  # before, in the step colour when the step before it is under way.
  defp rule(assigns) do
    ~H"""
    <li
      aria-hidden="true"
      class="flex h-9 min-w-3.5 grow items-center flow-icons:min-w-2 flow-stack:h-3 flow-stack:min-w-0 flow-stack:grow-0 flow-stack:pl-4.5"
    >
      <span class={["grow", rule_class(@tone)]}></span>
    </li>
    """
  end

  defp rule_class(:reached), do: "h-0.5 bg-success flow-stack:h-full flow-stack:w-0.5 flow-stack:grow-0"

  defp rule_class(:next),
    do:
      "border-t-2 border-dashed border-notice/50 flow-stack:h-full flow-stack:grow-0 flow-stack:border-t-0 flow-stack:border-l-2"

  defp rule_class(:later),
    do:
      "border-t-2 border-dashed border-line-dashed flow-stack:h-full flow-stack:grow-0 flow-stack:border-t-0 flow-stack:border-l-2"

  defp rule_tone(%{state: state}, _previous) when state != :waiting, do: :reached
  defp rule_tone(_item, %{active?: true}), do: :next
  defp rule_tone(_item, _previous), do: :later

  # Done, as the rule into it sees it: reached once every step is.
  defp finish(items), do: %{state: (finished?(items) && :completed) || :waiting}

  defp finished?(items), do: items != [] and Enum.all?(items, &(&1.state in [:completed, :skipped]))

  attr(:item, :map, required: true)
  attr(:total, :integer, required: true)
  attr(:entry, :map, required: true)
  attr(:time_zone, :string, required: true)

  defp step(%{item: %{active?: true}} = assigns) do
    assigns = assign(assigns, :progress, progress(assigns.item))

    ~H"""
    <li id={"step-#{@item.number}"} class="relative flex shrink-0 flex-col items-center gap-1.5 flow-stack:items-start">
      <button
        type="button"
        data-step-toggle={@item.number}
        aria-expanded="false"
        aria-controls={"step-popover-#{@item.number}"}
        class={[
          "flex h-9 cursor-pointer items-center gap-2 rounded-full border pr-3.5 pl-1.5 text-xs/4 font-semibold whitespace-nowrap ring-4 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary flow-icons:hidden",
          active_pill_class(@item.state)
        ]}
      >
        <span class={["flex size-6 shrink-0 items-center justify-center", badge_shape(@item.kind), active_badge_class(@item.state)]}>
          <span class={[badge_icon(@item), "size-3.5"]} aria-hidden="true"></span>
        </span>
        {@item.name}
        <span class="sr-only">, step {@item.number} of {@total}, {state_word(@item)}</span>
      </button>
      <div class="flex w-full flex-col items-center gap-1.5 px-2.5 flow-icons:hidden flow-stack:items-start flow-stack:px-1.5">
        <.meter :if={@progress.meter} meter={@progress.meter} class="h-1.25 w-full flow-stack:w-48" />
        <span class="text-2xs whitespace-nowrap text-content-body">
          <.parts parts={@progress.summary ++ List.wrap(@progress.time && {@progress.time, state_class(@item.state)})} />
        </span>
      </div>

      <button
        type="button"
        data-step-toggle={@item.number}
        aria-expanded="false"
        aria-controls={"step-popover-#{@item.number}"}
        class={[
          "hidden w-70 cursor-pointer flex-col gap-2 rounded-lg border-[1.5px] bg-surface-raised pb-2.5 text-left shadow-card ring-4 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary flow-icons:flex",
          active_card_class(@item.state)
        ]}
      >
        <span class="flex h-8 items-center gap-2 pr-2.5 pl-0.5">
          <span class={["flex size-7 shrink-0 items-center justify-center", badge_shape(@item.kind), card_badge_class(@item.state)]}>
            <span class={[badge_icon(@item), "size-3.5"]} aria-hidden="true"></span>
          </span>
          <span class="min-w-0 grow truncate text-ui font-semibold text-content-strong">{@item.name}</span>
          <span class={["shrink-0 text-label uppercase", state_class(@item.state)]}>{@item.number} · {state_word(@item)}</span>
        </span>
        <span class="flex flex-col gap-1.5 px-3">
          <.meter :if={@progress.meter} meter={@progress.meter} class="h-1.5" />
          <span :if={@progress.summary != []} class="text-xs text-content-body"><.parts parts={@progress.summary} /></span>
          <span class="flex items-baseline justify-between gap-3 text-xs">
            <span class="text-content-muted">{@progress.limit}</span>
            <span :if={@progress.time} class={["shrink-0 font-medium", state_class(@item.state)]}>{@progress.time}</span>
          </span>
        </span>
      </button>

      <.popover item={@item} total={@total} entry={@entry} time_zone={@time_zone} />
    </li>
    """
  end

  defp step(assigns) do
    ~H"""
    <li id={"step-#{@item.number}"} class="group/step relative flex shrink-0 flex-col items-center gap-1.5 flow-stack:items-start">
      <button
        type="button"
        data-step-toggle={@item.number}
        aria-expanded="false"
        aria-controls={"step-popover-#{@item.number}"}
        class={[
          "flex h-9 cursor-pointer items-center gap-2 rounded-full border bg-surface-raised pr-3.5 pl-1.5 text-xs/4 font-medium whitespace-nowrap hover:border-line-strong focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary aria-expanded:ring-4 aria-expanded:ring-notice-soft",
          "flow-icons:h-auto flow-icons:border-0 flow-icons:bg-transparent flow-icons:p-0",
          @item.kind in [:update, :rest] && "flow-icons:rounded-lg",
          pill_class(@item)
        ]}
      >
        <span class={[
          "flex size-6 shrink-0 items-center justify-center flow-icons:size-8 flow-icons:border-[1.5px]",
          badge_shape(@item.kind),
          badge_class(@item)
        ]}>
          <span class={[badge_icon(@item), "size-3.5 flow-icons:size-4"]} aria-hidden="true"></span>
        </span>
        <span class={["flow-icons:sr-only", @item.state == :skipped && "line-through"]}>{@item.name}</span>
        <span class="sr-only">, step {@item.number} of {@total}, {state_word(@item)}</span>
        <span
          aria-hidden="true"
          class="pointer-events-none absolute bottom-full left-1/2 z-20 mb-2 hidden -translate-x-1/2 rounded-md bg-content-strong px-2 py-1 text-xs font-medium whitespace-nowrap text-surface shadow-overlay flow-icons:group-hover/step:block"
        >
          {@item.name} <span class="font-normal opacity-60">{state_word(@item)}</span>
        </span>
      </button>
      <span :if={label = under_icon(@item)} class="hidden font-mono text-2xs text-content-muted flow-icons:block">{label}</span>

      <.popover item={@item} total={@total} entry={@entry} time_zone={@time_zone} />
    </li>
    """
  end

  defp pill_class(%{state: :completed}), do: "border-success/40 text-content-body"
  defp pill_class(%{state: :skipped}), do: "border-dashed border-line-dashed text-content-faint"
  defp pill_class(%{kind: :rest}), do: "border-dashed border-line-dashed text-content-body"
  defp pill_class(_waiting), do: "border-dashed border-notice/50 text-content-body"

  # The badge on its own, as an icon, carries the border the pill had.
  defp badge_class(%{state: :completed, kind: kind}) when kind in [:update, :rest],
    do: "bg-success text-primary-content flow-icons:border-success"

  defp badge_class(%{state: :completed}), do: "bg-success-soft text-success-content flow-icons:border-success"

  defp badge_class(%{state: :skipped}),
    do:
      "bg-surface-muted text-content-faint flow-icons:border-dashed flow-icons:border-line-dashed flow-icons:bg-surface-raised"

  defp badge_class(%{kind: :rest}),
    do:
      "bg-surface-muted text-content-muted flow-icons:border-dashed flow-icons:border-line-dashed flow-icons:bg-surface-raised"

  defp badge_class(_waiting),
    do: "bg-notice-soft text-primary flow-icons:border-dashed flow-icons:border-notice/50 flow-icons:bg-surface-raised"

  defp active_pill_class(:running), do: "border-primary bg-primary text-primary-content ring-notice-soft"
  defp active_pill_class(:awaiting), do: "border-waiting bg-waiting-soft text-waiting-content ring-waiting-soft"
  defp active_pill_class(:failed), do: "border-alert bg-alert-soft text-alert-content ring-alert-soft"

  defp active_badge_class(:running), do: "bg-primary-content text-primary"
  defp active_badge_class(state), do: card_badge_class(state)

  defp card_badge_class(:running), do: "bg-primary text-primary-content"
  defp card_badge_class(:awaiting), do: "bg-waiting text-primary-content"
  defp card_badge_class(:failed), do: "bg-alert text-primary-content"

  defp active_card_class(:running), do: "border-primary ring-notice-soft"
  defp active_card_class(:awaiting), do: "border-waiting ring-waiting-soft"
  defp active_card_class(:failed), do: "border-alert ring-alert-soft"

  defp state_class(:running), do: "text-notice-content"
  defp state_class(:awaiting), do: "text-waiting-content"
  defp state_class(:failed), do: "text-alert-content"
  defp state_class(:completed), do: "text-success-content"
  defp state_class(_state), do: "text-content-muted"

  defp badge_shape(kind) when kind in [:update, :rest], do: "rounded-md flow-icons:rounded-lg"
  defp badge_shape(_kind), do: "rounded-full"

  defp badge_icon(%{state: :completed, kind: kind}) when kind in [:update, :rest], do: "lucide-check--bold"
  defp badge_icon(%{kind: :update}), do: "lucide-arrow-down-to-line--bold"
  defp badge_icon(%{kind: :rest}), do: "lucide-layers--bold"
  defp badge_icon(%{kind: :watch}), do: "lucide-eye--bold"
  defp badge_icon(%{kind: :approval}), do: "lucide-user-check--bold"

  # Under an icon, how long a step took, or how long a watch to come lasts.
  defp under_icon(%{state: :completed, step: step}) do
    case took(step) do
      nil -> nil
      seconds -> DeploymentGroups.short_duration(seconds)
    end
  end

  defp under_icon(%{state: :skipped}), do: "Skipped"

  defp under_icon(%{state: :waiting, kind: :watch, step: step}),
    do: DeploymentGroups.short_duration(step.monitor.duration_minutes * 60)

  defp under_icon(_item), do: nil

  attr(:meter, :any, required: true)
  attr(:class, :any, default: nil)

  defp meter(%{meter: {:devices, counts}} = assigns) do
    assigns = assign(assigns, :counts, counts)

    ~H"""
    <span class={["flex overflow-hidden rounded-full bg-line-subtle", @class]} aria-hidden="true">
      <span :if={@counts.devices > 0} class="h-full bg-success" style={"width: #{@counts.updated * 100 / @counts.devices}%"}></span>
      <span :if={@counts.devices > 0} class="h-full bg-alert" style={"width: #{@counts.failed * 100 / @counts.devices}%"}></span>
    </span>
    """
  end

  defp meter(%{meter: {:watch, percent, state}} = assigns) do
    assigns = assign(assigns, percent: percent, state: state)

    ~H"""
    <span class={["flex overflow-hidden rounded-full bg-line-subtle", @class]} aria-hidden="true">
      <span class={["h-full", (@state == :failed && "bg-alert") || "bg-notice"]} style={"width: #{@percent}%"}></span>
    </span>
    """
  end

  attr(:parts, :list, required: true)

  defp parts(assigns) do
    ~H"""
    <%= for {{text, class}, index} <- Enum.with_index(@parts) do %>
      <span :if={index > 0}> · </span><span class={class}>{text}</span>
    <% end %>
    """
  end

  # How far the step under way has got: a meter, what it has done so far,
  # what stops it and its time, written short for the pill's caption and the
  # icons' card.
  defp progress(%{kind: kind, state: state, counts: counts} = item) when kind in [:update, :rest] do
    limit = Workflows.failure_limit(item.step, counts.devices)

    %{
      meter: {:devices, counts},
      summary:
        Enum.reject(
          [
            {"#{delimited(counts.updated)}/#{delimited(counts.devices)}", "font-mono font-medium text-content-strong"},
            counts.failed > 0 && {"#{delimited(counts.failed)} failed", "text-alert-content"}
          ],
          &(&1 == false)
        ),
      limit:
        (limit == :never && "Doesn’t stop on failures") ||
          "Stops at #{ngettext("1 failure", "%{count} failures", limit)}",
      time:
        if state == :failed do
          "Stopped"
        else
          (left = eta(item)) && "≈ #{left} left"
        end
    }
  end

  defp progress(%{kind: :watch, state: state, step: step, watch: watch}) do
    %{
      meter: {:watch, DeploymentGroups.watched_percent(step), state},
      summary: (watch && [{"#{delimited(watch.summary.worse)} got worse", worse_class(state)}]) || [],
      limit: if(watch && watch.limit != :never, do: "Stops at #{watch.limit}"),
      time: (state == :failed && "Stopped") || "#{DeploymentGroups.time_left(step)} left"
    }
  end

  defp progress(%{kind: :approval, step: step}) do
    %{
      meter: nil,
      summary: [{"Needs approval", "font-medium text-waiting-content"}],
      limit: DeploymentGroups.step_detail(step),
      time: step.started_at && "Waiting #{RelativeTime.elapsed(step.started_at)}"
    }
  end

  defp worse_class(:failed), do: "text-alert-content"
  defp worse_class(_state), do: "text-notice-content"

  attr(:item, :map, required: true)
  attr(:total, :integer, required: true)
  attr(:entry, :map, required: true)
  attr(:time_zone, :string, required: true)

  defp popover(assigns) do
    assigns =
      assign(assigns,
        figures: figures(assigns.item),
        lines: lines(assigns.item, assigns.entry, assigns.time_zone)
      )

    ~H"""
    <div
      id={"step-popover-#{@item.number}"}
      data-step-popover={@item.number}
      role="dialog"
      aria-labelledby={"step-popover-#{@item.number}-title"}
      style="display: none"
      class="group/popover absolute top-full left-0 z-30 mt-2.5 w-80 cursor-auto rounded-md border border-line-default bg-surface-overlay text-left text-xs/4 font-normal whitespace-normal shadow-overlay data-[align=end]:right-0 data-[align=end]:left-auto flow-stack:static flow-stack:mt-1 flow-stack:w-full flow-stack:max-w-96"
    >
      <span
        class="absolute -top-1.5 left-3 size-3 rotate-45 border-t border-l border-line-default bg-surface-overlay group-data-[align=end]/popover:right-3 group-data-[align=end]/popover:left-auto flow-stack:hidden"
        aria-hidden="true"
      ></span>
      <div class="flex flex-col gap-1 px-4 py-3">
        <div class="flex items-center justify-between gap-3">
          <span class={["text-label uppercase", state_class(@item.state)]}>
            Step {@item.number} of {@total} · {state_word(@item)}
          </span>
          <span class="flex shrink-0 gap-1">
            <button
              type="button"
              data-step-go={@item.number - 1}
              disabled={@item.number == 1}
              class="flex size-6 cursor-pointer items-center justify-center rounded border border-line-default text-content-body hover:border-line-strong hover:text-content-strong disabled:cursor-not-allowed disabled:opacity-40"
            >
              <span class="lucide-chevron-left--bold size-3.5" aria-hidden="true"></span>
              <span class="sr-only">Previous step</span>
            </button>
            <button
              type="button"
              data-step-go={@item.number + 1}
              disabled={@item.number == @total}
              class="flex size-6 cursor-pointer items-center justify-center rounded border border-line-default text-content-body hover:border-line-strong hover:text-content-strong disabled:cursor-not-allowed disabled:opacity-40"
            >
              <span class="lucide-chevron-right--bold size-3.5" aria-hidden="true"></span>
              <span class="sr-only">Next step</span>
            </button>
          </span>
        </div>
        <p id={"step-popover-#{@item.number}-title"} class="text-sm/5 font-semibold text-content-strong">{@item.name}</p>
        <p class="text-content-body">{DeploymentGroups.step_detail(@item.step, @entry.steps)}</p>
      </div>

      <dl :if={@figures != []} class="flex border-t border-line-subtle px-4 py-3">
        <div :for={{label, value, class} <- @figures} class="flex flex-1 flex-col gap-0.5">
          <dt class="text-label text-content-muted uppercase">{label}</dt>
          <dd class={["text-figure-sm", class]}>{value}</dd>
        </div>
      </dl>

      <dl :if={@lines != []} class="flex flex-col gap-1.5 border-t border-line-subtle px-4 py-3">
        <div :for={{label, value} <- @lines} class="flex justify-between gap-4">
          <dt class="shrink-0 text-content-muted">{label}</dt>
          <dd class="min-w-0 text-right text-content-body">{value}</dd>
        </div>
      </dl>
    </div>
    """
  end

  # The step's devices by how they've got on, for a step that has some.
  defp figures(%{kind: kind, counts: %{devices: devices} = counts} = item)
       when kind in [:update, :rest] and devices > 0 do
    limit = Workflows.failure_limit(item.step, devices)

    [
      {"Updated", delimited(counts.updated), "text-content-strong"},
      {"Failed", failed_figure(counts.failed, limit),
       (counts.failed > 0 && "text-alert-content") || "text-content-strong"},
      {"To go", delimited(max(devices - counts.updated - counts.failed, 0)), "text-content-strong"}
    ]
  end

  defp figures(_item), do: []

  defp failed_figure(failed, :never), do: delimited(failed)
  defp failed_figure(failed, limit), do: "#{delimited(failed)} of #{delimited(limit)}"

  # What there is to say about a step besides its devices: when it ran or
  # starts, how it's going, what stops it and what comes after it.
  defp lines(item, entry, time_zone) do
    item
    |> kind_lines(entry, time_zone)
    |> Kernel.++([{"Then", next_name(item, entry)}])
    |> Enum.filter(fn {_label, value} -> is_binary(value) end)
  end

  defp kind_lines(%{kind: kind, state: state, step: step} = item, entry, time_zone) when kind in [:update, :rest] do
    stops = stops_at(item)

    case state do
      :waiting -> [{"Starts", starts(item, entry)}, {"Stops at", stops}]
      :running -> [{"Started", local(step.started_at, time_zone)}, {"Pace", pace(item)}, {"Stops at", stops}]
      :failed -> [{"Stopped", local(step.finished_at, time_zone)}, {"Stops at", stops}]
      :completed -> [{"Took", took_text(step)}, {"Done", local(step.finished_at, time_zone)}]
      :skipped -> [{"Skipped", local(step.skipped_at, time_zone)}]
    end
  end

  defp kind_lines(%{kind: :watch, state: state, step: step, watch: watch} = item, entry, time_zone) do
    case state do
      :waiting ->
        [
          {"Starts", starts(item, entry)},
          {"Stops at", (tolerance = DeploymentGroups.tolerance_label(step)) && "#{tolerance} getting worse"}
        ]

      :running ->
        {_started_at, ends_at} = Monitor.window(step)

        [
          {"Got worse", worse(watch)},
          {"Ends", "#{local(ends_at, time_zone)}, in #{DeploymentGroups.time_left(step)}"}
        ]

      :failed ->
        [{"Got worse", worse(watch)}, {"Stopped", local(step.finished_at, time_zone)}]

      :completed ->
        [{"Watched", window(step, time_zone)}]

      :skipped ->
        [{"Skipped", local(step.skipped_at, time_zone)}]
    end
  end

  defp kind_lines(%{kind: :approval, state: state, step: step} = item, entry, time_zone) do
    case state do
      :waiting -> [{"Starts", starts(item, entry)}]
      :awaiting -> [{"Waiting", step.started_at && RelativeTime.elapsed(step.started_at)}]
      :completed -> [{"Approved", local(step.approved_at, time_zone)}]
      :skipped -> [{"Skipped", local(step.skipped_at, time_zone)}]
      _state -> []
    end
  end

  defp starts(%{number: number}, entry) do
    case Enum.filter(entry.steps, &(&1.number < number)) do
      [] -> "First"
      earlier -> "After #{earlier |> List.last() |> DeploymentGroups.step_name()}"
    end
  end

  defp next_name(%{number: number}, entry) do
    case Enum.find(entry.steps, &(&1.number > number)) do
      nil -> "The release is done"
      next -> DeploymentGroups.step_name(next)
    end
  end

  # How many failures stop an update step. One that hasn't started has
  # claimed no devices yet, so a share of them is given as the share.
  defp stops_at(%{state: :waiting, step: %{failure_tolerance: %{percent: percent}}}) when is_integer(percent),
    do: "#{percent}% failing"

  defp stops_at(%{step: step, counts: counts}) do
    case Workflows.failure_limit(step, counts.devices) do
      :never -> "Never"
      limit -> ngettext("1 failure", "%{count} failures", limit)
    end
  end

  defp worse(nil), do: nil
  defp worse(%{limit: :never, summary: summary}), do: delimited(summary.worse)
  defp worse(%{limit: limit, summary: summary}), do: "#{delimited(summary.worse)} of the #{limit} that stop it"

  defp window(step, time_zone) do
    case {step.started_at, step.finished_at} do
      {%NaiveDateTime{} = from, %NaiveDateTime{} = to} -> "#{local(from, time_zone)} – #{local(to, time_zone)}"
      _ -> nil
    end
  end

  defp pace(item) do
    case rate(item) do
      nil ->
        nil

      per_hour ->
        rate = "#{delimited(max(round(per_hour), 1))} an hour"

        case eta(item) do
          nil -> rate
          left -> "#{rate} · ≈ #{left} left"
        end
    end
  end

  # How many devices an hour the step has seen to since it started, once it
  # has seen to one and run a minute.
  defp rate(%{step: %{started_at: %NaiveDateTime{} = started_at}, counts: counts, now: now}) do
    seconds = DateTime.diff(now, DateTime.from_naive!(started_at, "Etc/UTC"))
    done = counts.updated + counts.failed

    if seconds >= 60 and done > 0, do: done * 3600 / seconds
  end

  defp rate(_item), do: nil

  # How long the rest of the step's devices take at the pace so far.
  defp eta(%{counts: counts} = item) do
    left = counts.devices - counts.updated - counts.failed

    case rate(item) do
      per_hour when is_number(per_hour) and left > 0 -> DeploymentGroups.short_duration(round(left * 3600 / per_hour))
      _ -> nil
    end
  end

  defp took_text(step) do
    case took(step) do
      nil -> nil
      seconds -> DeploymentGroups.short_duration(seconds)
    end
  end

  # How long a finished step took: an approval until it was approved, any
  # other until it finished.
  defp took(%{type: :approval_required, started_at: %NaiveDateTime{} = from, approved_at: %NaiveDateTime{} = to}),
    do: max(NaiveDateTime.diff(to, from), 0)

  defp took(%{started_at: %NaiveDateTime{} = from, finished_at: %NaiveDateTime{} = to}),
    do: max(NaiveDateTime.diff(to, from), 0)

  defp took(_step), do: nil

  defp local(nil, _time_zone), do: nil
  defp local(at, time_zone), do: to_local_string(at, time_zone, :short_datetime, false)

  defp state_word(%{kind: :watch, state: :running}), do: "Watching"
  defp state_word(%{kind: :watch, state: :completed}), do: "Watched"
  defp state_word(%{kind: :approval, state: :completed}), do: "Approved"
  defp state_word(%{state: :running}), do: "Updating"
  defp state_word(%{state: :awaiting}), do: "Needs approval"
  defp state_word(%{state: :completed}), do: "Done"
  defp state_word(%{state: :failed}), do: "Stopped"
  defp state_word(%{state: :skipped}), do: "Skipped"
  defp state_word(%{state: :waiting}), do: "Not yet"

  defp item(step, entry, now) do
    state = DeploymentGroups.step_state(step)

    %{
      step: step,
      number: step.number,
      name: DeploymentGroups.step_name(step),
      kind: kind(step),
      state: state,
      active?: state in [:running, :awaiting, :failed],
      counts: Map.get(entry.step_counts, step.id, %{devices: 0, updated: 0, failed: 0}),
      watch: entry.watch && entry.watch.step.id == step.id && entry.watch,
      now: now
    }
  end

  defp kind(%{type: :update_devices}), do: :update
  defp kind(%{type: :catch_all}), do: :rest
  defp kind(%{type: :monitor}), do: :watch
  defp kind(%{type: :approval_required}), do: :approval

  # Whether the titles likely fit on one line at the usual width, so the
  # first paint is usually what the hook settles on.
  defp guess(items) do
    pills = Enum.sum(Enum.map(items, &(@pill_chrome + String.length(&1.name) * @title_char)))
    width = @release_width + pills + @rule_width * (length(items) + 1) + @done_width

    if width <= @usual_width, do: "pills", else: "icons"
  end
end
