defmodule NervesHubWeb.Components.DeploymentGroups do
  @moduledoc """
  What the deployment groups list and a group's page share: how far a group's
  release has got, the status that sums it up, its workflow steps drawn as a
  trail or as bars, and the dialogs that ask before a step is approved or
  skipped.

  `load/1` turns deployment groups into entries carrying their counts from
  `NervesHub.ManagedDeployments.Rollout`, with two queries for any number of
  groups, and one more for each group with a monitor step watching or stopped
  (`NervesHub.ManagedDeployments.Monitor`). `act/3` approves, skips or retries
  the step a group is held on, or ends a watch early, for both pages.

  The forms on a group's pages (the release dialogs and the Settings cards)
  draw their fields from `field_class/2`, `textarea_class/2`, `select_control/1` and
  `field_error/1`, which follow the design system's form controls.
  """
  use NervesHubWeb, :component
  use Gettext, backend: NervesHubWeb.Gettext

  import NervesHubWeb.Components.Fleet, only: [delimited: 1]

  alias NervesHub.Accounts.User
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.ManagedDeployments.DeploymentWorkflowStep
  alias NervesHub.ManagedDeployments.Monitor
  alias NervesHub.ManagedDeployments.Rollout
  alias NervesHub.ManagedDeployments.Workflows
  alias NervesHubWeb.Components.Dialog
  alias Phoenix.LiveView.JS

  @typedoc """
  A deployment group with what the pages draw from: how many of its devices
  are in each state, its steps in order with each one's counts, the step it
  is held on, if any, the monitor step watching, if any, how a monitor step
  watching or stopped sees its devices, and the status those add up to.
  """
  @type entry() :: %{
          group: DeploymentGroup.t(),
          counts: Rollout.counts(),
          steps: [DeploymentWorkflowStep.t()],
          step_counts: %{pos_integer() => Rollout.step_counts()},
          awaiting_step: DeploymentWorkflowStep.t() | nil,
          failed_step: DeploymentWorkflowStep.t() | nil,
          watching_step: DeploymentWorkflowStep.t() | nil,
          watch: watch() | nil,
          status: Rollout.status()
        }

  @typedoc """
  A monitor step watching or stopped: the step, how its devices compare with
  before they updated, and how many getting worse stops it (`:never` for a
  step with no limit).
  """
  @type watch() :: %{
          step: DeploymentWorkflowStep.t(),
          summary: Monitor.summary(),
          limit: pos_integer() | :never
        }

  @doc """
  The classes for a one-line field (an input or a select), as the design
  system's form controls draw one: 32px tall with a 4px corner (40px with a
  6px corner and 14px text on a phone), `line-control` sides and top over a
  `line-strong` bottom, an indigo edge with a 3px halo on focus, and red when
  `error?`. A disabled field takes the muted fill. `extra` is appended.

  The vertical padding is zero, as the device filters' fields have it: the
  forms plugin's own padding would push a select's text out of a 32px box.
  """
  @spec field_class(boolean(), String.t() | nil) :: [String.t() | nil]
  def field_class(error?, extra \\ nil), do: control_class("h-8 py-0 text-ui/4 max-sm:h-10", error?, extra)

  @doc """
  The classes for a textarea: a field (`field_class/2`) that grows with its
  rows instead of keeping to 32px.
  """
  @spec textarea_class(boolean(), String.t() | nil) :: [String.t() | nil]
  def textarea_class(error?, extra \\ nil), do: control_class("py-2 text-ui/5", error?, extra)

  defp control_class(size, error?, extra) do
    [
      size,
      "w-full rounded border bg-surface-raised px-2.5 text-content-strong placeholder:text-content-faint focus:ring-3 focus:outline-none max-sm:rounded-md max-sm:text-sm",
      "disabled:cursor-not-allowed disabled:border-line-default disabled:bg-surface-muted disabled:text-content-muted",
      if(error?,
        do: "border-alert focus:border-alert focus:ring-alert/20",
        else: "border-line-control border-b-line-strong focus:border-primary focus:ring-primary/20"
      ),
      extra
    ]
  end

  attr(:id, :string, required: true)
  attr(:name, :string, required: true)
  attr(:error, :boolean, default: false)
  attr(:class, :any, default: nil)
  attr(:rest, :global, include: ~w(disabled form aria-label aria-describedby))
  slot(:inner_block, required: true)

  @doc """
  A select drawn as a field (`field_class/2`) with the design system's 14px
  chevron in `content-faint`, in place of the browser's own arrow.
  """
  def select_control(assigns) do
    ~H"""
    <div class={["grid grid-cols-1", @class]}>
      <select id={@id} name={@name} class={[field_class(@error), "col-start-1 row-start-1 cursor-pointer appearance-none bg-none pr-8"]} {@rest}>
        {render_slot(@inner_block)}
      </select>
      <span class="pointer-events-none col-start-1 row-start-1 mr-2 lucide-chevron-down--bold size-3.5 self-center justify-self-end text-content-faint" aria-hidden="true"></span>
    </div>
    """
  end

  slot(:inner_block, required: true)

  @doc """
  A field's error under it: 12/16 `alert-content` after a 14px icon.
  """
  def field_error(assigns) do
    ~H"""
    <p class="flex items-start gap-1.5 text-xs text-alert-content">
      <span class="mt-px lucide-circle-exclamation-point--bold size-3.5" aria-hidden="true"></span>
      <span>{render_slot(@inner_block)}</span>
    </p>
    """
  end

  @doc """
  Loads the counts for deployment groups whose current release was preloaded
  with its steps, as `ManagedDeployments.get_deployment_groups_by_product/1`
  and `get_by_product_and_name!/3` do.
  """
  @spec load([DeploymentGroup.t()], DateTime.t()) :: [entry()]
  def load(deployment_groups, now \\ DateTime.utc_now()) do
    %{counts: counts, step_counts: step_counts} = Rollout.progress(deployment_groups, now)

    Enum.map(deployment_groups, fn deployment_group ->
      steps = Enum.sort_by(deployment_group.current_release.steps, & &1.number)
      group_counts = Map.get(counts, deployment_group.id, Rollout.empty_counts())
      awaiting_step = Enum.find(steps, &Workflows.approvable?/1)
      failed_step = Enum.find(steps, &(&1.status == :error))
      watching_step = Enum.find(steps, &(&1.type == :monitor and &1.status == :in_progress))
      watched_step = watching_step || (failed_step && failed_step.type == :monitor && failed_step)

      %{
        group: deployment_group,
        counts: group_counts,
        steps: steps,
        step_counts: Map.take(step_counts, Enum.map(steps, & &1.id)),
        awaiting_step: awaiting_step,
        failed_step: failed_step,
        watching_step: watching_step,
        watch: watched_step && watch(deployment_group, watched_step, steps, now),
        status: Rollout.status(deployment_group, group_counts, failed_step, awaiting_step, watching_step)
      }
    end)
  end

  defp watch(deployment_group, step, steps, now) do
    summary = Monitor.summary(deployment_group, step, steps, now)
    %{step: step, summary: summary, limit: Workflows.failure_limit(step, summary.watched)}
  end

  @doc """
  Whether a group is held until somebody acts: a step waits for approval, or
  stopped on failures.
  """
  @spec needs_you?(entry()) :: boolean()
  def needs_you?(%{status: status}), do: status in [:awaiting_approval, :stopped]

  @doc """
  A release's one-line summary for the list and a group's Overview: the first
  line of its description, or of its notes when it has no description. Nil
  when it has neither.
  """
  @spec release_line(DeploymentRelease.t()) :: String.t() | nil
  def release_line(release) do
    [release.description, release.notes]
    |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))
    |> case do
      nil -> nil
      text -> text |> String.split("\n", parts: 2) |> hd() |> String.trim()
    end
  end

  @doc """
  Approves, skips or retries the step a group is held on, or ends the watch
  of the monitor step watching, as `user`, through
  `NervesHub.ManagedDeployments.Workflows.act_on_held_step/3`, which refuses a
  step somebody else already dealt with.

  Returns the flash to show. Watching a monitor step again is refused while
  as many devices as stop it are still worse, since it would stop again on
  the next check.
  """
  @spec act(:approve | :skip | :retry | :end_watch, DeploymentGroup.t(), User.t()) ::
          {:info | :error, String.t()}
  def act(action, deployment_group, user) do
    case Workflows.act_on_held_step(action, deployment_group, user) do
      {:ok, step} ->
        {:info, done_message(action, step)}

      {:error, :moved_on} ->
        {:error, "#{deployment_group.name} has moved on since the page loaded. Nothing was changed."}

      {:error, {:still_stopped, worse}} ->
        {:error, still_stopped_message(worse)}
    end
  end

  # Watch again judges the same devices on their status now, so it's refused
  # while enough are still worse to stop the step on the next check.
  defp still_stopped_message(1),
    do:
      "Watching again would stop the step at once: 1 device it watches is still worse. Dismiss what's behind its status, or skip the step."

  defp still_stopped_message(worse),
    do:
      "Watching again would stop the step at once: #{worse} devices it watches are still worse. Dismiss what's behind their status, or skip the step."

  defp done_message(:approve, step), do: "#{step_name(step)} approved. The release carries on with the next step."

  defp done_message(:skip, %{type: :monitor} = step),
    do: "#{step_name(step)} skipped. The release carries on with the next step."

  defp done_message(:skip, step), do: "#{step_name(step)} skipped. Its devices are picked up by a later step."

  defp done_message(:retry, %{type: :monitor} = step),
    do: "#{step_name(step)} is watching again, for another #{duration(step.monitor.duration_minutes)}."

  defp done_message(:retry, step), do: "#{step_name(step)} restarted. Its failed devices are offered the update again."

  defp done_message(:end_watch, step), do: "#{step_name(step)} ended early. The release carries on with the next step."

  @doc "A group's status as a badge."
  attr(:status, :atom, required: true)
  attr(:size, :string, default: "sm")
  attr(:class, :any, default: nil)

  def status_badge(assigns) do
    ~H"""
    <.badge tone={status_tone(@status)} size={@size} dot class={@class}>{status_label(@status)}</.badge>
    """
  end

  @doc "What a group's status is called."
  @spec status_label(Rollout.status()) :: String.t()
  def status_label(:awaiting_approval), do: "Awaiting approval"
  def status_label(:stopped), do: "Stopped"
  def status_label(:monitoring), do: "Monitoring"
  def status_label(:paused), do: "Paused"
  def status_label(:up_to_date), do: "Up to date"
  def status_label(:rolling_out), do: "Rolling out"
  def status_label(:no_devices), do: "No devices"

  defp status_tone(:awaiting_approval), do: "waiting"
  defp status_tone(:stopped), do: "alert"
  defp status_tone(:up_to_date), do: "success"
  defp status_tone(:rolling_out), do: "notice"
  defp status_tone(:monitoring), do: "notice"
  defp status_tone(_status), do: "neutral"

  @doc """
  How many of a group's devices are on its release, out of all of them, as a
  whole percentage. A group with no devices is at 0.
  """
  @spec percent_updated(Rollout.counts()) :: non_neg_integer()
  def percent_updated(%{total: 0}), do: 0
  def percent_updated(%{total: total, updated: updated}), do: floor(updated * 100 / total)

  @doc """
  A group's devices as one bar: those on the release, updating, failed, in
  the penalty box and with updates off, in that order, over a track standing
  for those still waiting.
  """
  attr(:counts, :map, required: true)
  attr(:class, :any, default: nil)

  def rollout_bar(assigns) do
    assigns = assign(assigns, :segments, segments(assigns.counts))

    ~H"""
    <div class={["flex h-1.5 gap-0.5 overflow-hidden rounded-full bg-line-subtle", @class]} aria-hidden="true">
      <span :for={{class, share} <- @segments} class={["h-full shrink-0", class]} style={"width: #{share}%"}></span>
    </div>
    """
  end

  @segments [
    updated: "bg-success",
    updating: "bg-primary",
    failed: "bg-alert",
    penalty_box: "bg-warning",
    updates_off: "bg-content-faint"
  ]

  defp segments(%{total: 0}), do: []

  defp segments(counts) do
    for {state, class} <- @segments, counts[state] > 0 do
      {class, Float.round(counts[state] * 100 / counts.total, 2)}
    end
  end

  @doc """
  A key to `rollout_bar/1`, naming each state that has devices in it.
  """
  attr(:counts, :map, required: true)
  attr(:workflow, :boolean, default: false, doc: "whether waiting devices wait for a step")

  def rollout_legend(assigns) do
    assigns =
      assign(assigns, :items, [
        {"bg-success", "On the release", assigns.counts.updated},
        {"bg-primary", "Updating", assigns.counts.updating},
        {"bg-alert", "Failed", assigns.counts.failed},
        {"bg-warning", "Penalty box", assigns.counts.penalty_box},
        {"bg-content-faint", "Updates off", assigns.counts.updates_off},
        {"bg-line-strong", (assigns.workflow && "Waiting for a step") || "Waiting", assigns.counts.waiting}
      ])

    ~H"""
    <ul class="flex flex-wrap gap-x-5 gap-y-1.5 text-xs text-content-muted">
      <li :for={{class, label, count} <- @items} :if={count > 0} class="flex items-center gap-1.5">
        <span class={["size-2 shrink-0 rounded-sm", class]} aria-hidden="true"></span>
        {label} <span class="font-mono text-content-strong">{delimited(count)}</span>
      </li>
    </ul>
    """
  end

  @doc """
  What a step is called: its name, or for one left unnamed, what it is.
  """
  @spec step_name(DeploymentWorkflowStep.t()) :: String.t()
  def step_name(%{name: name} = step) when is_binary(name) do
    case String.trim(name) do
      "" -> step_name(%{step | name: nil})
      name -> name
    end
  end

  def step_name(%{type: :catch_all}), do: "Remaining devices"
  def step_name(%{type: :approval_required}), do: "Approval"
  def step_name(%{number: number}), do: "Step #{number}"

  @doc """
  Where a step stands, as the pages draw it. A step waiting for its approval
  is `:awaiting` rather than `:running`.
  """
  @spec step_state(DeploymentWorkflowStep.t()) :: :completed | :skipped | :failed | :awaiting | :running | :waiting
  def step_state(%{status: :completed}), do: :completed
  def step_state(%{status: :skipped}), do: :skipped
  def step_state(%{status: :error}), do: :failed

  def step_state(%{type: :approval_required, status: :in_progress, approved_at: nil}), do: :awaiting

  # Approved, and waiting for the coordinator to hand on to the next step.
  def step_state(%{type: :approval_required, approved_at: %NaiveDateTime{}}), do: :completed

  def step_state(%{status: :in_progress}), do: :running
  def step_state(_step), do: :waiting

  @doc "A step's icon, coloured by where it stands."
  attr(:step, :map, required: true)
  attr(:class, :any, default: "size-3.5")

  def step_icon(assigns) do
    assigns = assign(assigns, :state, step_state(assigns.step))

    ~H"""
    <span class={[step_icon_class(@state), "shrink-0", @class]} aria-hidden="true"></span>
    """
  end

  defp step_icon_class(:completed), do: "lucide-circle-check--bold text-success"
  defp step_icon_class(:skipped), do: "lucide-circle-minus--bold text-content-faint"
  defp step_icon_class(:failed), do: "lucide-circle-x--bold text-alert"
  defp step_icon_class(:awaiting), do: "lucide-circle-dot--bold text-waiting"
  defp step_icon_class(:running), do: "lucide-circle-dot--bold text-notice"
  defp step_icon_class(:waiting), do: "lucide-circle-dashed--bold text-content-faint"

  @doc "The colour a step's name takes where it is drawn beside its icon."
  @spec step_name_class(DeploymentWorkflowStep.t()) :: String.t()
  def step_name_class(step) do
    case step_state(step) do
      :awaiting -> "font-medium text-waiting-content"
      :failed -> "font-medium text-alert-content"
      :running -> "font-medium text-notice-content"
      :waiting -> "text-content-faint"
      _done -> "text-content-muted"
    end
  end

  # How many steps fit side by side with their names: in a line, or as bars
  # with their names and counts under them in a card. A workflow can have
  # more, and past this only the step the release is on is named.
  @labelled_steps 6

  @doc """
  A group's steps in a line, each an icon and a name, joined by short rules.
  With more steps than fit on a line, only the step under way, held or
  stopped is named, and the others' names are in their titles.
  """
  attr(:steps, :list, required: true)
  attr(:class, :any, default: nil)

  def step_trail(assigns) do
    assigns = assign(assigns, :compact?, length(assigns.steps) > @labelled_steps)

    ~H"""
    <ol class={["flex flex-wrap items-center gap-y-1", (@compact? && "gap-x-1.5") || "gap-x-2", @class]} aria-label="Steps">
      <li
        :for={{step, index} <- Enum.with_index(@steps)}
        class={["flex items-center", (@compact? && "gap-1.5") || "gap-2"]}
        title={@compact? and not current?(step) and step_name(step)}
      >
        <span :if={index > 0} class={["h-px shrink-0 bg-line-strong", (@compact? && "w-2") || "w-4"]} aria-hidden="true"></span>
        <span class="flex items-center gap-1">
          <.step_icon step={step} />
          <span class={["text-xs whitespace-nowrap", step_name_class(step), (@compact? and not current?(step)) && "sr-only"]}>
            {step_name(step)}
          </span>
        </span>
      </li>
    </ol>
    """
  end

  # Whether a step is the one the release is on: under way, held or stopped.
  defp current?(step), do: step_state(step) in [:running, :awaiting, :failed]

  @doc """
  A group's steps side by side, each a bar filled by how far it has got, with
  its name and counts under it unless `labels` is false. With more steps than
  fit that way, one line under the bars names the step the release is on and
  how far it has got instead.
  """
  attr(:steps, :list, required: true)
  attr(:step_counts, :map, required: true)
  attr(:labels, :boolean, default: true)
  attr(:class, :any, default: nil)

  def step_bars(assigns) do
    labelled? = assigns.labels and length(assigns.steps) <= @labelled_steps

    assigns =
      assign(assigns,
        labelled?: labelled?,
        current: assigns.labels and not labelled? and current_step(assigns.steps)
      )

    ~H"""
    <div class={["flex flex-col gap-1.5", @class]}>
      <ol class="flex gap-1" aria-label="Steps">
        <li :for={step <- @steps} class="flex min-w-0 flex-1 flex-col gap-1.5">
          <.step_bar step={step} counts={Map.get(@step_counts, step.id, %{devices: 0, updated: 0, failed: 0})} />
          <div :if={@labelled?} class="flex min-w-0 flex-col gap-0.5">
            <span class="line-clamp-2 text-xs text-content-body">{step_name(step)}</span>
            <.step_progress step={step} counts={Map.get(@step_counts, step.id, %{devices: 0, updated: 0, failed: 0})} />
          </div>
          <span :if={!@labelled?} class="sr-only">{step_name(step)}</span>
        </li>
      </ol>
      <div :if={@labels and not @labelled?} class="flex min-w-0 flex-wrap items-baseline justify-between gap-x-3 gap-y-0.5 text-xs">
        <%= case @current do %>
          <% nil -> %>
            <span class="text-content-muted">All {length(@steps)} steps done</span>
          <% {step, number} -> %>
            <span class={["max-w-full truncate font-medium", current_step_class(step_state(step))]}>
              Step {number} of {length(@steps)} · {step_name(step)}
            </span>
            <span :if={step_state(step) == :waiting} class="shrink-0 text-2xs text-content-faint">Not yet</span>
            <span :if={step_state(step) != :waiting} class="shrink-0">
              <.step_progress step={step} counts={Map.get(@step_counts, step.id, %{devices: 0, updated: 0, failed: 0})} />
            </span>
        <% end %>
      </div>
    </div>
    """
  end

  # The step a release is on, with its number: the one under way, held or
  # stopped, or else the next to start. Nil once every step is done.
  defp current_step(steps) do
    numbered = Enum.with_index(steps, 1)

    Enum.find(numbered, fn {step, _number} -> current?(step) end) ||
      Enum.find(numbered, fn {step, _number} -> step_state(step) == :waiting end)
  end

  defp current_step_class(:awaiting), do: "text-waiting-content"
  defp current_step_class(:failed), do: "text-alert-content"
  defp current_step_class(:waiting), do: "text-content-muted"
  defp current_step_class(_state), do: "text-content-strong"

  attr(:step, :map, required: true)
  attr(:counts, :map, required: true)

  defp step_bar(assigns) do
    assigns = assign(assigns, :state, step_state(assigns.step))

    ~H"""
    <div class="flex h-1 overflow-hidden rounded-full bg-line-subtle" aria-hidden="true">
      <%= case @state do %>
        <% :completed -> %>
          <span class="size-full bg-success"></span>
        <% :awaiting -> %>
          <span class="size-full bg-waiting"></span>
        <% state when state in [:running, :failed] and @step.type == :monitor -> %>
          <span class={["h-full", (state == :failed && "bg-alert") || "bg-notice"]} style={"width: #{watched_percent(@step)}%"}></span>
        <% state when state in [:running, :failed] and @counts.devices > 0 -> %>
          <span class="h-full bg-success" style={"width: #{@counts.updated * 100 / @counts.devices}%"}></span>
          <span class="h-full bg-alert" style={"width: #{@counts.failed * 100 / @counts.devices}%"}></span>
        <% _ -> %>
      <% end %>
    </div>
    """
  end

  attr(:step, :map, required: true)
  attr(:counts, :map, required: true)

  defp step_progress(assigns) do
    ~H"""
    <%= cond do %>
      <% step_state(@step) == :awaiting -> %>
        <span class="line-clamp-2 text-2xs text-waiting-content">Needs your approval</span>
      <% @step.type == :monitor -> %>
        <span class={["line-clamp-2 text-2xs", monitor_progress_class(step_state(@step))]}>{monitor_progress(@step)}</span>
      <% @step.type == :approval_required -> %>
        <span class="line-clamp-2 text-2xs text-content-faint">{(step_state(@step) == :completed && "Approved") || "Waits for approval"}</span>
      <% true -> %>
        <%!-- In a narrow column the failed count drops under the progress
             rather than being cut off, as the step's name and the approval
             lines wrap. --%>
        <span class="flex flex-wrap gap-x-1 font-mono text-2xs text-content-muted">
          <span>{delimited(@counts.updated)}/{delimited(@counts.devices)}</span>
          <span :if={@counts.failed > 0} class="whitespace-nowrap text-alert-content">· {delimited(@counts.failed)} failed</span>
        </span>
    <% end %>
    """
  end

  defp monitor_progress_class(:running), do: "text-notice-content"
  defp monitor_progress_class(:failed), do: "text-alert-content"
  defp monitor_progress_class(_state), do: "text-content-faint"

  # A monitor step's line under its bar in the step bars.
  defp monitor_progress(step) do
    case step_state(step) do
      :running -> "Watching · #{time_left(step)} left"
      :failed -> "Stopped"
      :completed -> "Watched"
      :skipped -> "Skipped"
      :waiting -> "Watches for #{short_duration(step.monitor.duration_minutes * 60)}"
    end
  end

  @doc """
  How much of a monitor step's watch has passed, as a percentage: up to now
  while it watches, or up to when it stopped.
  """
  @spec watched_percent(DeploymentWorkflowStep.t(), DateTime.t()) :: float()
  def watched_percent(step, now \\ DateTime.utc_now()) do
    case Monitor.window(step) do
      {started_at, ends_at} ->
        until = watched_until(step, now)
        total = max(DateTime.diff(ends_at, started_at), 1)
        min(max(DateTime.diff(until, started_at), 0) * 100 / total, 100.0)

      nil ->
        0.0
    end
  end

  @doc """
  When a monitor step stopped watching: when it finished, or now while it
  still watches.
  """
  @spec watched_until(DeploymentWorkflowStep.t(), DateTime.t()) :: DateTime.t()
  def watched_until(%{finished_at: %NaiveDateTime{} = at}, _now), do: DateTime.from_naive!(at, "Etc/UTC")
  def watched_until(_step, now), do: now

  @doc """
  How long a monitor step has left to watch, written short ("14 h"), or nil
  once it has stopped or before it starts.
  """
  @spec time_left(DeploymentWorkflowStep.t(), DateTime.t()) :: String.t() | nil
  def time_left(step, now \\ DateTime.utc_now()) do
    case Monitor.window(step) do
      {_started_at, ends_at} -> short_duration(max(DateTime.diff(ends_at, now), 0))
      nil -> nil
    end
  end

  @doc """
  A length of time written short, as a watch's timeline writes it: minutes
  under an hour ("40 min"), hours under three days ("14 h"), then days
  ("4 d"). Rounded down, but never to nothing.
  """
  @spec short_duration(non_neg_integer()) :: String.t()
  def short_duration(seconds) when seconds < 3600, do: "#{max(div(seconds, 60), 1)} min"
  def short_duration(seconds) when seconds < 3 * 86_400, do: "#{div(seconds, 3600)} h"
  def short_duration(seconds), do: "#{div(seconds, 86_400)} d"

  @doc """
  How long a monitor step watches, written out: "24 hours", "90 minutes".
  """
  @spec duration(pos_integer()) :: String.t()
  def duration(minutes) when rem(minutes, 60) == 0, do: ngettext("1 hour", "%{count} hours", div(minutes, 60))
  def duration(minutes), do: ngettext("1 minute", "%{count} minutes", minutes)

  @doc """
  The devices a monitor step watches, named: the one update step before it
  ("Canary 5%"), or every device updated so far when there were more.
  """
  @spec watched_name(DeploymentWorkflowStep.t(), [DeploymentWorkflowStep.t()]) :: String.t()
  def watched_name(step, steps) do
    case Monitor.watched_steps(step, steps) do
      [one] -> step_name(one)
      _several -> "every device updated so far"
    end
  end

  @doc """
  What a step does, in a line: its own description if it has one, otherwise
  what it waits for, which devices it takes, or for a monitor step, which it
  watches and for how long (which needs the release's `steps`).
  """
  @spec step_detail(DeploymentWorkflowStep.t(), [DeploymentWorkflowStep.t()]) :: String.t()
  def step_detail(step, steps \\ [])

  def step_detail(%{description: description}, _steps) when is_binary(description) and description != "",
    do: description

  def step_detail(%{type: :approval_required}, _steps), do: "Waits for someone to approve it"
  def step_detail(%{type: :catch_all}, _steps), do: "Every other device in the group"

  def step_detail(%{type: :monitor} = step, steps),
    do: "Watches #{watched_name(step, steps)} for #{duration(step.monitor.duration_minutes)}"

  def step_detail(%{matching_conditions: conditions} = step, _steps) do
    tags = (conditions && conditions.tags) || []

    [
      tags != [] && "Tagged #{Enum.join(tags, ", ")}",
      step_limit_phrase(step)
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
    |> upcase_first()
  end

  @doc """
  How many devices an update step covers at most, as a phrase to follow
  which devices: "up to 5 devices", or for a share of them, "5% of them"
  until the step starts and works out its number, then "up to 53 devices
  (5%)". Nil for a step that covers every device it matches.
  """
  @spec step_limit_phrase(DeploymentWorkflowStep.t()) :: String.t() | nil
  def step_limit_phrase(%{matching_conditions: %{match_percent: percent, match_limit: limit}, started_at: started_at})
      when is_integer(percent) do
    if started_at && limit,
      do: "up to #{ngettext("1 device", "%{count} devices", limit)} (#{percent}%)",
      else: "#{percent}% of them"
  end

  def step_limit_phrase(%{matching_conditions: %{match_limit: limit}}) when is_integer(limit),
    do: "up to #{ngettext("1 device", "%{count} devices", limit)}"

  def step_limit_phrase(_step), do: nil

  @doc """
  Capitalizes the first letter of a sentence and leaves the rest as written,
  so a tag or an interface name in it keeps its case (`String.capitalize/1`
  would lowercase "LTE" to "lte").
  """
  @spec upcase_first(String.t()) :: String.t()
  def upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  def upcase_first(""), do: ""

  @doc """
  How many of a step's devices may fail before it stops, as written in a
  sentence, or nil if it never stops on failures.
  """
  @spec tolerance_label(DeploymentWorkflowStep.t()) :: String.t() | nil
  def tolerance_label(%{failure_tolerance: %{devices: devices}}) when is_integer(devices), do: "#{devices}"
  def tolerance_label(%{failure_tolerance: %{percent: percent}}) when is_integer(percent), do: "#{percent}%"
  def tolerance_label(_step), do: nil

  @doc """
  The step after `step`, and how many devices it holds.
  """
  @spec next_step(entry(), DeploymentWorkflowStep.t()) :: {DeploymentWorkflowStep.t(), non_neg_integer()} | nil
  def next_step(entry, step) do
    entry.steps
    |> Enum.find(&(&1.number > step.number and &1.type != :approval_required))
    |> case do
      nil -> nil
      next -> {next, entry.step_counts |> Map.get(next.id, %{devices: 0}) |> Map.fetch!(:devices)}
    end
  end

  @doc """
  The sentence that says why a group needs someone: how far its release got
  before the step it is held on.
  """
  attr(:entry, :map, required: true)

  def held_sentence(%{entry: %{status: :awaiting_approval}} = assigns) do
    assigns = assign(assigns, :next, next_step(assigns.entry, assigns.entry.awaiting_step))

    ~H"""
    <span class="font-mono font-medium text-content-strong">{@entry.group.current_release.firmware.version}</span>
    is on {delimited(@entry.counts.updated)} of {delimited(@entry.counts.total)} devices.
    <%= case @next do %>
      <% {next, devices} when devices > 0 -> %>
        Approving {step_name(@entry.awaiting_step)} sends it to {devices_in(next, devices)}.
      <% _ -> %>
        Approving {step_name(@entry.awaiting_step)} lets the release carry on.
    <% end %>
    """
  end

  def held_sentence(%{entry: %{status: :stopped, failed_step: %{type: :monitor}, watch: %{} = watch}} = assigns) do
    assigns = assign(assigns, summary: watch.summary, limit: watch.limit)

    ~H"""
    {delimited(@summary.worse)} of the {delimited(@summary.watched)} devices it watches {ngettext("got", "got", @summary.worse)} worse after updating to
    <span class="font-mono font-medium text-content-strong">{@entry.group.current_release.firmware.version}</span>
    <%= cond do %>
      <% @limit == :never -> %>
        .
      <% @summary.worse >= @limit -> %>
        , reaching the step’s limit of {@limit}.
      <% true -> %>
        . The step’s limit is {@limit}.
    <% end %>
    <span :if={@entry.counts.waiting > 0}>The other {delimited(@entry.counts.waiting)} are waiting.</span>
    """
  end

  def held_sentence(%{entry: %{status: :stopped}} = assigns) do
    step = assigns.entry.failed_step

    assigns =
      assign(assigns,
        step: step,
        step_counts: Map.get(assigns.entry.step_counts, step.id, %{devices: 0, failed: 0}),
        tolerance: tolerance_label(step)
      )

    ~H"""
    <span class="font-mono font-medium text-content-strong">{@entry.group.current_release.firmware.version}</span>
    <%= if @step_counts.devices > 0 do %>
      failed to install on {delimited(@step_counts.failed)} of the {delimited(@step_counts.devices)} devices in {step_name(@step)}<span :if={@tolerance}>, over the step’s limit of {@tolerance}</span>.
    <% else %>
      stopped at {step_name(@step)}.
    <% end %>
    <span :if={@entry.counts.waiting > 0}>The other {delimited(@entry.counts.waiting)} are waiting.</span>
    """
  end

  def held_sentence(assigns), do: ~H""

  # The devices a step sends the release to, by name, or as the rest of the
  # group for the catch-all.
  defp devices_in(%{type: :catch_all}, 1), do: "the 1 remaining device"
  defp devices_in(%{type: :catch_all}, devices), do: "the #{delimited(devices)} remaining devices"
  defp devices_in(step, 1), do: "the 1 device in #{step_name(step)}"
  defp devices_in(step, devices), do: "the #{delimited(devices)} devices in #{step_name(step)}"

  @doc """
  How long a group has been held: since its step started waiting for approval,
  or since it stopped.
  """
  @spec held_since(entry()) :: String.t() | nil
  def held_since(%{status: :awaiting_approval, awaiting_step: %{started_at: %NaiveDateTime{} = at}}),
    do: "for #{at |> from_now() |> String.replace(" ago", "")}"

  def held_since(%{status: :stopped, failed_step: %{finished_at: %NaiveDateTime{} = at}}), do: from_now(at)

  def held_since(_entry), do: nil

  @doc """
  The dialog that asks before a step is approved or skipped, or a watch is
  ended early: each sends firmware to more devices. `@confirm` is
  `{:approve | :skip | :end_watch, entry}`.
  """
  attr(:confirm, :any, required: true)

  def confirm_dialog(%{confirm: {:approve, entry}} = assigns) do
    step = entry.awaiting_step
    previous = entry.steps |> Enum.filter(&(&1.number < step.number and &1.type != :approval_required)) |> List.last()

    previous_counts = previous && Map.get(entry.step_counts, previous.id)

    assigns =
      assign(assigns,
        entry: entry,
        step: step,
        next: next_step(entry, step),
        previous: previous_counts && previous_counts.devices > 0 && previous,
        previous_counts: previous_counts
      )

    ~H"""
    <Dialog.confirm id="approve-step" title={"Approve #{step_name(@step)} for #{@entry.group.name}?"} on_cancel={JS.push("cancel-confirm")} wide>
      <p>
        <span class="font-mono text-content-strong">{@entry.group.current_release.firmware.version}</span>
        <%= case @next do %>
          <% {next, devices} when devices > 0 -> %>
            starts going to {devices_in(next, devices)}.
          <% {next, _devices} -> %>
            moves on to {step_name(next)}.
          <% nil -> %>
            carries on to the rest of the group.
        <% end %>
        You can pause the group at any point.
      </p>
      <ul
        :if={@previous || @entry.counts.penalty_box > 0 || @entry.counts.updates_off > 0}
        class="flex flex-col gap-1.5 rounded-card bg-surface-muted px-3 py-2.5 text-ui text-content-body"
      >
        <li :if={@previous} class="flex gap-2">
          <span class="mt-2 size-1 shrink-0 rounded-full bg-content-faint" aria-hidden="true"></span>
          <span>
            {step_name(@previous)} updated <span class="font-mono">{delimited(@previous_counts.updated)}</span>
            of
            <span class="font-mono">{delimited(@previous_counts.devices)}</span><span :if={@previous_counts.failed > 0}>, with {delimited(@previous_counts.failed)} failed</span><span :if={
              tolerance_label(@previous)
            }> (the limit is {tolerance_label(@previous)})</span>
          </span>
        </li>
        <li :if={@entry.counts.penalty_box > 0} class="flex gap-2">
          <span class="mt-2 size-1 shrink-0 rounded-full bg-content-faint" aria-hidden="true"></span>
          {ngettext("1 device stays", "%{count} devices stay", @entry.counts.penalty_box)} in the penalty box until it lifts
        </li>
        <li :if={@entry.counts.updates_off > 0} class="flex gap-2">
          <span class="mt-2 size-1 shrink-0 rounded-full bg-content-faint" aria-hidden="true"></span>
          {ngettext("1 device has", "%{count} devices have", @entry.counts.updates_off)} updates turned off and won’t get it
        </li>
      </ul>
      <:actions>
        <.button style="primary" phx-click="confirm-approve" phx-value-id={@entry.group.id}>
          <span class="lucide-check" aria-hidden="true"></span> Approve and continue
        </.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  def confirm_dialog(%{confirm: {:skip, %{failed_step: %{type: :monitor}, watch: %{} = watch} = entry}} = assigns) do
    step = entry.failed_step

    assigns =
      assign(assigns,
        entry: entry,
        step: step,
        summary: watch.summary,
        limit: watch.limit,
        next: next_step(entry, step),
        following: Enum.find(entry.steps, &(&1.number > step.number))
      )

    ~H"""
    <Dialog.confirm id="skip-step" title={"Skip #{step_name(@step)} for #{@entry.group.name}?"} on_cancel={JS.push("cancel-confirm")} wide>
      <p>
        <span class="font-mono text-content-strong">{@entry.group.current_release.firmware.version}</span>
        moves on{(@following && " to #{step_name(@following)}") || ""} even though {ngettext("1 device", "%{count} devices", @summary.worse)} got worse after updating. They stay on <span class="font-mono text-content-strong">{@entry.group.current_release.firmware.version}</span>.
      </p>
      <ul class="flex flex-col gap-1.5 rounded-card bg-surface-muted px-3 py-2.5 text-ui text-content-body">
        <li :if={@limit != :never} class="flex gap-2">
          <span class="mt-2 size-1 shrink-0 rounded-full bg-content-faint" aria-hidden="true"></span>
          {delimited(@summary.worse)} got worse{(@summary.worse >= @limit && ", reaching the step’s limit of #{@limit}") || ", and the step’s limit is #{@limit}"}
        </li>
        <li :if={@next && elem(@next, 1) > 0} class="flex gap-2">
          <span class="mt-2 size-1 shrink-0 rounded-full bg-content-faint" aria-hidden="true"></span> Next, it goes to {devices_in(elem(@next, 0), elem(@next, 1))}
        </li>
        <li class="flex gap-2">
          <span class="mt-2 size-1 shrink-0 rounded-full bg-content-faint" aria-hidden="true"></span> Watch again starts a new {duration(@step.monitor.duration_minutes)} instead
        </li>
      </ul>
      <:actions>
        <.button style="primary" phx-click="confirm-skip" phx-value-id={@entry.group.id}>Skip step</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  def confirm_dialog(%{confirm: {:end_watch, %{watching_step: %{} = step, watch: %{} = watch} = entry}} = assigns) do
    assigns =
      assign(assigns,
        entry: entry,
        step: step,
        summary: watch.summary,
        next: next_step(entry, step),
        following: Enum.find(entry.steps, &(&1.number > step.number)),
        watched: short_duration(DateTime.diff(DateTime.utc_now(), elem(Monitor.window(step), 0))),
        left: time_left(step)
      )

    ~H"""
    <Dialog.confirm id="end-watch" title={"End #{step_name(@step)} early?"} on_cancel={JS.push("cancel-confirm")} wide>
      <p>
        <span class="font-mono text-content-strong">{@entry.group.current_release.firmware.version}</span>
        moves on{(@following && " to #{step_name(@following)}") || ""} now, {@left} before {step_name(@step)} would finish.
      </p>
      <ul class="flex flex-col gap-1.5 rounded-card bg-surface-muted px-3 py-2.5 text-ui text-content-body">
        <li class="flex gap-2">
          <span class="mt-2 size-1 shrink-0 rounded-full bg-content-faint" aria-hidden="true"></span>
          {@watched} watched, {delimited(@summary.worse)} of the {delimited(@summary.watched)} devices got worse
        </li>
        <li :if={@next && elem(@next, 1) > 0} class="flex gap-2">
          <span class="mt-2 size-1 shrink-0 rounded-full bg-content-faint" aria-hidden="true"></span> Next, it goes to {devices_in(elem(@next, 0), elem(@next, 1))}
        </li>
        <li class="flex gap-2">
          <span class="mt-2 size-1 shrink-0 rounded-full bg-content-faint" aria-hidden="true"></span> They aren’t watched after this
        </li>
      </ul>
      <:actions>
        <.button style="primary" phx-click="confirm-end-watch" phx-value-id={@entry.group.id}>End watch and continue</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  def confirm_dialog(%{confirm: {:skip, entry}} = assigns) do
    step = entry.failed_step

    assigns =
      assign(assigns,
        entry: entry,
        step: step,
        next: next_step(entry, step),
        following: Enum.find(entry.steps, &(&1.number > step.number)),
        counts: Map.get(entry.step_counts, step.id, %{devices: 0, failed: 0}),
        tolerance: tolerance_label(step)
      )

    ~H"""
    <Dialog.confirm id="skip-step" title={"Skip #{step_name(@step)} for #{@entry.group.name}?"} on_cancel={JS.push("cancel-confirm")} wide>
      <p>
        <span class="font-mono text-content-strong">{@entry.group.current_release.firmware.version}</span>
        moves on{(@following && " to #{step_name(@following)}") || ""} without {step_name(@step)} finishing.
        <span :if={@counts.failed > 0}>
          It failed on {delimited(@counts.failed)} of the {delimited(@counts.devices)} devices there, and those keep the firmware they have.
        </span>
      </p>
      <ul class="flex flex-col gap-1.5 rounded-card bg-surface-muted px-3 py-2.5 text-ui text-content-body">
        <li :if={@tolerance && @counts.failed > 0} class="flex gap-2">
          <span class="mt-2 size-1 shrink-0 rounded-full bg-content-faint" aria-hidden="true"></span>
          {delimited(@counts.failed)} failed, over the step’s limit of {@tolerance}
        </li>
        <li :if={@next && elem(@next, 1) > 0} class="flex gap-2">
          <span class="mt-2 size-1 shrink-0 rounded-full bg-content-faint" aria-hidden="true"></span> Next, it goes to {devices_in(elem(@next, 0), elem(@next, 1))}
        </li>
        <li class="flex gap-2">
          <span class="mt-2 size-1 shrink-0 rounded-full bg-content-faint" aria-hidden="true"></span> Retry step tries the failed devices again instead
        </li>
      </ul>
      <:actions>
        <.button style="primary" phx-click="confirm-skip" phx-value-id={@entry.group.id}>Skip step</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  def confirm_dialog(assigns), do: ~H""
end
