defmodule NervesHubWeb.Components.WorkflowBuilder do
  @moduledoc """
  What the workflow builder (`NervesHubWeb.Live.DeploymentGroups.Workflow`)
  draws: the header with its Visual and JSON views, the pipeline of steps
  with the gates between them, how long a release would take, the panel that
  edits the step picked, and the gallery of templates.

  The pipeline's cards and gates are dragged into place, and the palette's
  steps dragged in, by the `WorkflowPipeline` hook, which sends the same
  `move` and `add` events the buttons do.
  """
  use NervesHubWeb, :component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]

  alias NervesHub.ManagedDeployments.WorkflowDraft
  alias NervesHub.ManagedDeployments.WorkflowPreview
  alias NervesHub.ManagedDeployments.WorkflowTemplates
  alias NervesHubWeb.Components.DeploymentGroups
  alias NervesHubWeb.Components.Switch

  @interfaces [{"wifi", "Wi-Fi"}, {"ethernet", "Ethernet"}, {"cellular", "Cellular"}, {"unknown", "Unknown"}]

  attr(:deployment_group, :map, required: true)
  attr(:current_scope, :map, required: true)
  attr(:steps, :list, required: true)
  attr(:saved, :list, default: nil)
  attr(:selected, :integer, required: true)
  attr(:mode, :atom, required: true)
  attr(:json, :string, default: nil)
  attr(:json_error, :string, default: nil)
  attr(:gallery?, :boolean, required: true)
  attr(:fleet, :map, default: nil)
  attr(:fleet_failed?, :boolean, default: false)
  attr(:counts, :list, default: nil)
  attr(:minutes, :list, default: nil)
  attr(:update_seconds, :any, default: nil)
  attr(:problems, :map, required: true)
  attr(:problem_count, :integer, required: true)
  attr(:dirty?, :boolean, required: true)
  attr(:can_edit?, :boolean, required: true)
  attr(:available_tags, :list, required: true)
  attr(:counting, :map, required: true)
  attr(:approvers, :list, required: true)
  attr(:hearing, :list, required: true)

  @doc "The whole builder, under the page's top bar."
  def page(assigns) do
    ~H"""
    <div id="workflow-builder" class="flex min-h-full flex-col">
      <.header {assigns} />

      <.gallery :if={@gallery?} {assigns} />

      <div :if={!@gallery? and @mode == :json} class="flex-1 border-t border-line-default bg-surface-muted px-6 py-5">
        <.json_view json={@json} json_error={@json_error} can_edit?={@can_edit?} />
      </div>

      <div :if={!@gallery? and @mode == :visual} class="flex flex-1 flex-col">
        <.canvas {assigns} />
        <.panel {assigns} step={Enum.at(@steps, @selected)} index={@selected} />
      </div>
    </div>
    """
  end

  defp header(assigns) do
    ~H"""
    <div class="flex flex-wrap items-start justify-between gap-x-6 gap-y-3 px-6 pt-5 pb-4">
      <div class="min-w-0">
        <div class="flex items-center gap-2.5">
          <h1 class="text-page-title font-semibold text-content-strong">Workflow</h1>
          <.badge :if={@problem_count > 0} id="workflow-problem-count" tone="alert" dot>
            {problem_count(@problem_count)}
          </.badge>
          <.badge :if={@problem_count == 0 and @dirty?} id="workflow-unsaved" tone="warning" dot>Unsaved changes</.badge>
        </div>
        <p class="mt-1 text-ui text-content-muted">
          The steps each release of {@deployment_group.name} walks through. A saved workflow applies from the next release.
        </p>
      </div>

      <div class="flex items-center gap-2">
        <div class="flex rounded border border-line-control bg-surface-muted p-0.5" role="group" aria-label="View">
          <button
            :for={{mode, label} <- [visual: "Visual", json: "JSON"]}
            type="button"
            phx-click="mode"
            phx-value-mode={mode}
            aria-pressed={to_string(!@gallery? and @mode == mode)}
            class={[
              "h-6.5 cursor-pointer rounded-sm px-2.5 text-ui",
              mode == :json && "font-mono text-xs",
              if(!@gallery? and @mode == mode,
                do: "bg-surface-raised font-medium text-content-strong shadow-control",
                else: "text-content-muted hover:text-content-strong"
              )
            ]}
          >
            {label}
          </button>
        </div>
        <.button :if={@can_edit?} id="workflow-templates" phx-click="templates" aria-pressed={to_string(@gallery?)} class={@gallery? && "border-primary bg-notice-soft"}>
          <span class="lucide-layout-grid size-4" aria-hidden="true"></span> Templates
        </.button>
        <span :if={@can_edit?} class="mx-1 h-6 w-px bg-line-default" aria-hidden="true"></span>
        <.button :if={@can_edit?} id="workflow-discard" phx-click="discard" disabled={@mode == :visual and !@dirty?}>
          Discard
        </.button>
        <.button
          :if={@can_edit?}
          id="workflow-save"
          style="primary"
          phx-click="save"
          disabled={@mode == :visual and (!@dirty? or @problem_count > 0)}
        >
          Save workflow
        </.button>
      </div>
    </div>
    """
  end

  defp problem_count(1), do: "1 problem"
  defp problem_count(n), do: "#{n} problems"

  defp json_view(assigns) do
    ~H"""
    <form id="workflow-json" phx-change="edit-json" class="mx-auto flex max-w-4xl flex-col gap-2">
      <label for="workflow-json-text" class="text-label text-content-muted uppercase">Workflow definition</label>
      <textarea
        id="workflow-json-text"
        name="json"
        rows="24"
        spellcheck="false"
        phx-debounce="300"
        disabled={!@can_edit?}
        class={DeploymentGroups.textarea_class(!!@json_error, "font-mono text-xs/5")}
      >{@json}</textarea>
      <p :if={@json_error} class="text-xs text-alert-content">{@json_error}</p>
      <p class="text-xs text-content-muted">
        The same workflow as the visual view, as a definition. Going back to the visual view or saving reads it as it is here.
      </p>
    </form>
    """
  end

  ## The pipeline

  defp canvas(assigns) do
    assigns =
      assign(assigns,
        room?: WorkflowDraft.room?(assigns.steps),
        workflow_problems: Map.get(assigns.problems, nil, [])
      )

    ~H"""
    <div id="workflow-canvas" phx-hook={@can_edit? && "WorkflowPipeline"} class="border-y border-line-default workflow-canvas px-6 pt-4 pb-5">
      <div class="flex flex-wrap items-center gap-2">
        <span :if={@can_edit?} class="mr-1 text-ui text-content-muted">Drag in a step</span>
        <button
          :for={{kind, icon, label} <- palette()}
          :if={@can_edit?}
          type="button"
          id={"workflow-palette-#{kind}"}
          draggable={to_string(@room?)}
          data-palette-kind={kind}
          phx-click="add"
          phx-value-kind={kind}
          disabled={!@room?}
          class="flex h-7 cursor-grab items-center gap-1.5 rounded border border-line-control bg-surface-raised px-2.5 text-ui text-content-body shadow-control hover:border-line-strong hover:text-content-strong disabled:cursor-not-allowed disabled:opacity-50"
        >
          <span class={[icon, "size-3.5", kind == "update" && "text-primary"]} aria-hidden="true"></span> {label}
        </button>
        <span class="ml-auto text-ui text-content-muted tabular-nums">
          {length(@steps)} of {WorkflowDraft.max_steps()} steps
        </span>
      </div>

      <div
        :for={problem <- @workflow_problems}
        class="mt-3 flex items-start gap-2 rounded-card bg-alert-soft px-3 py-2 text-xs/4 text-alert-content"
      >
        <span class="mt-px lucide-circle-exclamation-point size-3.5" aria-hidden="true"></span> {problem.message}
      </div>

      <div class="overflow-x-auto">
        <ol
          id="workflow-pipeline"
          class="flex min-w-max items-center py-7"
          aria-label="Steps"
        >
          <li class="flex items-center">
            <span class="flex h-7 items-center gap-1.5 rounded-full bg-content-strong px-3 text-ui font-medium text-surface">
              <span class="lucide-tag size-3.5" aria-hidden="true"></span> Release
            </span>
          </li>
          <%= for {step, index} <- Enum.with_index(@steps) do %>
            <.connector gap={index} />
            <li class="flex items-center">
              <.step_node
                step={step}
                index={index}
                selected?={index == @selected}
                count={@counts && Enum.at(@counts, index)}
                minutes={@minutes && Enum.at(@minutes, index)}
                total={@fleet && @fleet.total}
                first_update?={first_update?(@steps, index)}
                problems={Map.get(@problems, index, [])}
                draggable?={@can_edit? and WorkflowDraft.kind(step) != :catch_all}
              />
            </li>
          <% end %>
          <.connector gap={length(@steps)} last?={true} />
          <li class="flex items-center">
            <span class="flex size-6 items-center justify-center rounded-full border border-line-control bg-surface-raised text-content-muted">
              <span class="lucide-check size-3.5" aria-hidden="true"></span>
              <span class="sr-only">Done</span>
            </span>
          </li>
        </ol>
      </div>

      <.estimate {assigns} />
    </div>
    """
  end

  defp palette() do
    [
      {"update", "lucide-arrow-down-to-line", "Update devices"},
      {"monitor", "lucide-eye", "Watch health"},
      {"approval", "lucide-user-check", "Wait for approval"}
    ]
  end

  attr(:gap, :integer, required: true)
  attr(:last?, :boolean, default: false)

  # The line between two steps, where a step dragged in lands. Nothing lands
  # after the last step.
  defp connector(assigns) do
    ~H"""
    <li
      class="group flex h-10 w-7 items-center transition-[width] data-over:w-14"
      data-gap={!@last? && @gap}
      aria-hidden="true"
    >
      <span class="h-px w-full border-t border-dashed border-line-strong group-data-over:border-t-2 group-data-over:border-primary"></span>
    </li>
    """
  end

  attr(:step, :map, required: true)
  attr(:index, :integer, required: true)
  attr(:selected?, :boolean, required: true)
  attr(:count, :map, default: nil)
  attr(:minutes, :integer, default: nil)
  attr(:total, :integer, default: nil)
  attr(:first_update?, :boolean, required: true)
  attr(:problems, :list, required: true)
  attr(:draggable?, :boolean, required: true)

  defp step_node(%{step: step} = assigns) do
    assigns = assign(assigns, :kind, WorkflowDraft.kind(step))

    case assigns.kind do
      kind when kind in [:monitor, :approval] -> gate(assigns)
      _card -> card(assigns)
    end
  end

  defp card(assigns) do
    ~H"""
    <button
      type="button"
      id={"workflow-step-#{@index}"}
      phx-click="select"
      phx-value-index={@index}
      draggable={to_string(@draggable?)}
      data-step-index={@index}
      aria-current={@selected? && "step"}
      class={[
        "block w-51 cursor-pointer rounded-card border border-t-2 bg-surface-raised text-left shadow-card",
        @problems != [] && "border-alert border-t-alert",
        @problems == [] && @kind == :catch_all && "border-line-default border-t-content-faint",
        @problems == [] && @kind != :catch_all && "border-line-default border-t-primary",
        @selected? && "outline-2 outline-offset-1 outline-primary"
      ]}
    >
      <div class="px-3 pt-2.5 pb-2">
        <div class="flex items-center justify-between gap-2 text-2xs font-medium tracking-wide text-content-muted uppercase">
          <span>{@index + 1} · {card_kind(@kind)}</span>
          <span :if={@minutes && @minutes > 0} class="text-xs font-medium tracking-normal text-content-strong normal-case">
            ≈ {short_duration(@minutes)}
          </span>
        </div>
        <p class="mt-1 truncate text-ui font-semibold text-content-strong">{label(@step)}</p>
        <p class="truncate text-xs text-content-muted">{covers(@step, @kind, @first_update?)}</p>

        <div class="mt-2.5 h-1 overflow-hidden rounded-full bg-line-subtle">
          <div
            class={["h-full rounded-full", if(@kind == :catch_all, do: "bg-content-faint", else: "bg-primary")]}
            style={"width: #{share(@count, @total)}%"}
          >
          </div>
        </div>
        <div class="mt-1.5 flex items-center justify-between text-xs text-content-muted">
          <span>
            <span class="font-semibold text-content-strong tabular-nums">{(@count && delimited(@count.devices)) || "—"}</span>
            {if @count && @count.devices == 1, do: "device", else: "devices"}
          </span>
          <span :if={@count && @total} class="tabular-nums">{share(@count, @total)}%</span>
        </div>
      </div>
      <div class="border-t border-line-subtle px-3 py-2 text-xs text-content-muted">
        <span :if={@problems != []} class="text-alert-content">{problem_count(length(@problems))}</span>
        <span :if={@problems == []}>{card_footer(@step, @kind)}</span>
      </div>
    </button>
    """
  end

  defp gate(assigns) do
    ~H"""
    <button
      type="button"
      id={"workflow-step-#{@index}"}
      phx-click="select"
      phx-value-index={@index}
      draggable={to_string(@draggable?)}
      data-step-index={@index}
      aria-current={@selected? && "step"}
      class="group flex w-28 cursor-pointer flex-col items-center gap-1.5 pt-9.5"
    >
      <span class={[
        "flex size-8 items-center justify-center rounded-full border bg-surface-raised",
        @problems != [] && "border-alert bg-alert-soft text-alert-content",
        @problems == [] && "border-line-strong text-content-body group-hover:border-content-faint",
        @selected? && "outline-2 outline-offset-2 outline-primary"
      ]}>
        <span class={[gate_icon(@kind), "size-4"]} aria-hidden="true"></span>
      </span>
      <span class={["max-w-full truncate text-xs font-semibold", (@problems != [] && "text-alert-content") || "text-content-strong"]}>
        {label(@step)}
      </span>
      <span class={["text-xs", (@problems != [] && "text-alert-content") || "text-content-muted"]}>
        {gate_detail(@step, @kind, @problems)}
      </span>
    </button>
    """
  end

  # A step's name, or for one saved without a name, what the rest of the
  # pages call it (`DeploymentWorkflowStep.label/1`).
  defp label(%{"name" => name} = step) when is_binary(name) do
    if String.trim(name) == "", do: unnamed(step), else: name
  end

  defp label(step), do: unnamed(step)

  defp unnamed(step) do
    case WorkflowDraft.kind(step) do
      :approval -> "Approval required"
      :monitor -> "Monitor"
      :catch_all -> "Remaining devices"
      _update -> "Unnamed step"
    end
  end

  defp gate_icon(:monitor), do: "lucide-eye"
  defp gate_icon(:approval), do: "lucide-user-check"

  defp gate_detail(_step, :monitor, [%{field: :watch} | _]), do: "Nothing to watch"
  defp gate_detail(_step, _kind, [_ | _] = problems), do: problem_count(length(problems))

  defp gate_detail(step, :monitor, _problems) do
    "#{short_duration(step["duration_minutes"])} · stops at #{tolerance_phrase(step)}"
  end

  defp gate_detail(_step, :approval, _problems), do: "Someone approves"

  defp card_kind(:catch_all), do: "Everything else"
  defp card_kind(_kind), do: "Update"

  defp first_update?(steps, index) do
    steps |> Enum.take(index) |> Enum.all?(&(WorkflowDraft.kind(&1) != :update))
  end

  defp share(nil, _total), do: 0
  defp share(_count, total) when total in [nil, 0], do: 0
  defp share(%{devices: devices}, total), do: round(devices * 100 / total)

  # What a step covers, as a card says it.
  defp covers(_step, :catch_all, _first?), do: "Whatever is left"

  defp covers(step, _kind, first?) do
    conditions = step["matching_conditions"]

    case {which(conditions), limit(conditions)} do
      {nil, nil} -> "Every device"
      {nil, {:percent, p}} -> if first?, do: "#{p}% of the group", else: "#{p}% of what's left"
      {nil, {:devices, n}} -> "Up to #{delimited(n)} devices"
      {which, nil} -> which
      {which, {:percent, p}} -> "#{which}, #{p}% of them"
      {which, {:devices, n}} -> "#{which}, up to #{delimited(n)}"
    end
  end

  defp which(conditions) when is_map(conditions) do
    tags = list(conditions["tags"])
    interfaces = list(conditions["network_interfaces"])

    [
      tags != [] && "tagged #{Enum.join(tags, " and ")}",
      interfaces != [] && "on #{interfaces |> Enum.map(&interface_name/1) |> join_or()}"
    ]
    |> Enum.filter(& &1)
    |> case do
      [] -> nil
      parts -> parts |> Enum.join(", ") |> upcase_first()
    end
  end

  defp which(_conditions), do: nil

  # How many a step's conditions take: a share, a number, or nil for every
  # device. Conditions that leave the number out take the 10 they always have.
  defp limit(conditions) when is_map(conditions) do
    case conditions do
      %{"match_percent" => p} when is_integer(p) -> {:percent, p}
      %{"match_limit" => n} when is_integer(n) -> {:devices, n}
      %{"match_limit" => nil} -> nil
      %{"match_limit" => _typed} -> nil
      _default -> {:devices, 10}
    end
  end

  defp limit(_conditions), do: nil

  defp card_footer(step, :catch_all), do: "#{at_once(step)} at a time · never stops"
  defp card_footer(step, _kind), do: "#{at_once(step)} at a time · stops after #{tolerance_phrase(step)}"

  defp at_once(step) do
    case step["concurrent_updates"] do
      n when is_integer(n) -> delimited(n)
      _default -> "10"
    end
  end

  defp tolerance_phrase(step) do
    case step["failure_tolerance"] do
      %{"percent" => p} when is_integer(p) -> "#{p}%"
      %{"devices" => n} when is_integer(n) -> delimited(n)
      _default -> "1"
    end
  end

  ## The estimate

  defp estimate(assigns) do
    assigns =
      assign(assigns,
        blocked: blocked_by(assigns.steps, assigns.problems),
        segments: segments(assigns.steps, assigns.minutes),
        signs_off?: Enum.any?(assigns.steps, &(WorkflowDraft.kind(&1) == :approval))
      )

    ~H"""
    <div
      :if={@blocked || is_nil(@minutes)}
      id="workflow-estimate"
      class="mt-1 flex items-baseline gap-3 rounded-card border border-dashed border-line-dashed px-4 py-3"
    >
      <span class="text-label text-content-muted uppercase">Each release takes</span>
      <span class="text-ui text-content-muted">
        {cond do
          @blocked -> @blocked
          @fleet_failed? -> "Couldn't be worked out: the group's devices didn't load. Reload the page to try again."
          true -> "Working it out from the group's devices…"
        end}
      </span>
    </div>

    <div :if={!@blocked && @minutes} id="workflow-estimate" class="mt-1 rounded-card border border-line-default bg-surface-raised px-4 pt-3 pb-2.5">
      <div class="flex flex-wrap items-baseline justify-between gap-x-6 gap-y-1">
        <p class="flex items-baseline gap-2.5">
          <span class="text-label text-content-muted uppercase">Each release takes</span>
          <span class="text-card-title font-semibold text-content-strong">{String.capitalize(about(total(@minutes)))}</span>
          <span :if={@signs_off?} class="text-ui text-content-body">plus however long sign-off takes</span>
        </p>
        <p class="text-xs text-content-muted">{basis(@update_seconds)}</p>
      </div>
      <div class="mt-2.5 flex gap-0.5">
        <div :for={segment <- @segments} class="min-w-0" style={"flex: #{segment.grow} 1 0%"}>
          <div class={["h-1.5 rounded-xs", segment_class(segment.kind)]}></div>
          <p :if={segment.label} class="mt-1.5 truncate text-xs text-content-body">{segment.label}</p>
        </div>
      </div>
    </div>
    """
  end

  # The estimate waits for a watch that has nothing to watch, and for every
  # other problem.
  defp blocked_by(steps, problems) do
    case Enum.find(problems, fn {_index, list} -> list != [] end) do
      nil ->
        nil

      {index, [%{field: :watch} | _]} when is_integer(index) ->
        "Worked out once #{Enum.at(steps, index)["name"]} has something to watch."

      _other ->
        "Worked out once the workflow's problems are fixed."
    end
  end

  defp total(minutes), do: minutes |> Enum.reject(&is_nil/1) |> Enum.sum()

  # Each step's share of the bar. Sign-off has no time of its own, so it
  # gets a sliver to show where it waits.
  defp segments(_steps, nil), do: []

  defp segments(steps, minutes) do
    total = max(total(minutes), 1)

    steps
    |> Enum.zip(minutes)
    |> Enum.map(fn {step, minutes} ->
      kind = WorkflowDraft.kind(step)
      grow = if kind == :approval, do: total * 0.06, else: max(minutes || 0, total * 0.01)
      shown? = kind == :approval or (minutes || 0) / total >= 0.1

      %{kind: kind, grow: Float.round(grow * 1.0, 2), label: shown? && segment_label(step, kind, minutes)}
    end)
  end

  defp segment_label(_step, :approval, _minutes), do: "Sign-off"
  defp segment_label(step, _kind, minutes), do: "#{label(step)} · #{short_duration(minutes)}"

  defp segment_class(:update), do: "bg-primary"
  defp segment_class(:monitor), do: "bg-primary/30"
  defp segment_class(:approval), do: "border border-dashed border-line-dashed"
  defp segment_class(_catch_all), do: "bg-content-faint"

  defp basis(nil), do: nil

  defp basis({seconds, :group}),
    do: "If every device is online, at this group's typical #{short_duration(minutes_of(seconds))} an update"

  defp basis({seconds, :product}),
    do: "If every device is online, at this product's typical #{short_duration(minutes_of(seconds))} an update"

  defp basis({seconds, :assumed}),
    do:
      "If every device is online, taking #{short_duration(minutes_of(seconds))} an update until this product has updated one"

  defp minutes_of(seconds), do: max(div(seconds + 30, 60), 1)

  @doc """
  A length of time as a card or gate shows it: "44 min", "24 h", "2 d".
  """
  @spec short_duration(integer() | term()) :: String.t()
  def short_duration(minutes) when is_integer(minutes) and minutes < 60, do: "#{max(minutes, 1)} min"
  def short_duration(minutes) when is_integer(minutes) and minutes < 48 * 60, do: "#{round(minutes / 60)} h"

  def short_duration(minutes) when is_integer(minutes) do
    days = minutes / 1440
    if days == trunc(days), do: "#{trunc(days)} d", else: "#{Float.round(days, 1)} d"
  end

  def short_duration(_minutes), do: "—"

  @doc """
  A length of time in words, as the estimate gives it: "about 44 minutes",
  "about 30 hours", "about 2½ days".
  """
  @spec about(non_neg_integer()) :: String.t()
  def about(minutes) when minutes < 1, do: "under a minute"
  def about(1), do: "about a minute"
  def about(minutes) when minutes < 60, do: "about #{minutes} minutes"
  def about(minutes) when minutes < 90, do: "about an hour"
  def about(minutes) when minutes < 48 * 60, do: "about #{round(minutes / 60)} hours"

  def about(minutes) do
    halves = round(minutes / 720)
    days = div(halves, 2)

    if rem(halves, 2) == 0, do: "about #{days} days", else: "about #{days}½ days"
  end

  ## The step panel

  defp panel(assigns) do
    assigns =
      assign(assigns,
        kind: WorkflowDraft.kind(assigns.step),
        step_problems: Map.get(assigns.problems, assigns.index, []),
        count: assigns.counts && Enum.at(assigns.counts, assigns.index)
      )

    ~H"""
    <form
      id="workflow-panel"
      phx-change="change"
      phx-submit="change"
      class="flex flex-1 flex-col bg-surface"
      aria-label={"Edit #{@step["name"]}"}
    >
      <fieldset disabled={!@can_edit?} class="contents">
        <div class="flex flex-wrap items-center gap-3 border-b border-line-default px-6 py-3">
          <span class={["flex size-7 shrink-0 items-center justify-center rounded-full", panel_icon_class(@kind)]}>
            <span class={[panel_icon(@kind), "size-3.5"]} aria-hidden="true"></span>
          </span>
          <div class="w-70 shrink-0">
            <input
              type="text"
              id="workflow-step-name"
              name="step[name]"
              value={@step["name"]}
              maxlength="50"
              aria-label="Name"
              phx-debounce="200"
              class={DeploymentGroups.field_class(has?(@step_problems, :name), "font-semibold")}
            />
          </div>
          <div class="min-w-60 flex-1">
            <input
              type="text"
              id="workflow-step-description"
              name="step[description]"
              value={@step["description"]}
              maxlength="100"
              aria-label="Description"
              placeholder="Add a description, shown on the group's Overview"
              phx-debounce="200"
              class={DeploymentGroups.field_class(has?(@step_problems, :description), "w-auto min-w-60 flex-1")}
            />
          </div>
          <div :if={@kind != :catch_all and @can_edit?} class="flex items-center gap-2">
            <.button
              square
              id="workflow-move-earlier"
              phx-click="nudge"
              phx-value-by="-1"
              disabled={@index == 0}
              aria-label="Move earlier"
              title="Move earlier"
            >
              <span class="lucide-arrow-left size-4" aria-hidden="true"></span>
            </.button>
            <.button
              square
              id="workflow-move-later"
              phx-click="nudge"
              phx-value-by="1"
              disabled={@index >= length(@steps) - 2}
              aria-label="Move later"
              title="Move later"
            >
              <span class="lucide-arrow-right size-4" aria-hidden="true"></span>
            </.button>
            <.button id="workflow-remove-step" style="danger" phx-click="remove">
              <span class="lucide-trash size-4" aria-hidden="true"></span> Remove
            </.button>
          </div>
          <span
            :if={@kind == :catch_all}
            class="flex h-8 items-center gap-1.5 rounded border border-line-default bg-surface-muted px-2.5 text-ui text-content-muted"
          >
            <span class="lucide-lock size-3.5" aria-hidden="true"></span> Always last
          </span>
        </div>

        <.problem_box problems={@step_problems} steps={@steps} />

        <.update_panel :if={@kind == :update} {assigns} />
        <.monitor_panel :if={@kind == :monitor} {assigns} />
        <.approval_panel :if={@kind == :approval} {assigns} />
        <.catch_all_panel :if={@kind == :catch_all} {assigns} />
        <div :if={@kind == :unknown} class="px-6 py-5 text-ui text-content-body">
          This step's type isn't one the builder knows. Edit it in the JSON view.
        </div>
      </fieldset>
    </form>
    """
  end

  defp panel_icon(:update), do: "lucide-arrow-down-to-line"
  defp panel_icon(:catch_all), do: "lucide-arrow-down-to-line"
  defp panel_icon(:monitor), do: "lucide-eye"
  defp panel_icon(:approval), do: "lucide-user-check"
  defp panel_icon(_kind), do: "lucide-braces"

  defp panel_icon_class(:update), do: "bg-primary text-white"
  defp panel_icon_class(:catch_all), do: "bg-content-faint text-surface"
  defp panel_icon_class(_kind), do: "border border-line-strong text-content-body"

  defp has?(problems, field), do: Enum.any?(problems, &(&1.field == field))

  attr(:problems, :list, required: true)
  attr(:steps, :list, required: true)

  defp problem_box(assigns) do
    ~H"""
    <div :if={@problems != []} id="workflow-step-problems" class="mx-6 mt-4 rounded-card border border-alert/40 bg-alert-soft px-3.5 py-2.5">
      <div :for={problem <- @problems} class="flex flex-wrap items-center gap-x-3 gap-y-2 py-0.5 text-ui text-alert-content">
        <span class="flex items-start gap-2">
          <span class="mt-0.5 lucide-circle-exclamation-point size-3.5" aria-hidden="true"></span>
          {problem.message}
        </span>
        <.button
          :if={problem.fix}
          id="workflow-fix"
          size="sm"
          phx-click="fix"
          phx-value-from={elem(problem.fix, 1)}
          phx-value-to={elem(problem.fix, 2)}
        >
          Move it after {Enum.at(@steps, elem(problem.fix, 2))["name"]}
        </.button>
      </div>
    </div>
    """
  end

  attr(:label, :string, required: true)
  slot(:pill)
  slot(:inner_block, required: true)

  defp column_head(assigns) do
    ~H"""
    <div class="mb-3 flex min-h-5 items-center justify-between gap-2">
      <h3 class="text-label text-content-muted uppercase">{@label}</h3>
      {render_slot(@pill)}
    </div>
    {render_slot(@inner_block)}
    """
  end

  attr(:for, :string, required: true)
  attr(:label, :string, required: true)
  attr(:class, :any, default: nil)

  defp field_label(assigns) do
    ~H"""
    <label for={@for} class={["mb-1.5 block text-ui font-medium text-content-strong", @class]}>{@label}</label>
    """
  end

  slot(:inner_block, required: true)

  defp hint(assigns) do
    ~H"""
    <p class="mt-1.5 text-xs/4 text-content-muted">{render_slot(@inner_block)}</p>
    """
  end

  attr(:problems, :list, required: true)
  attr(:field, :atom, required: true)

  defp field_error(assigns) do
    ~H"""
    <p :for={problem <- @problems} :if={problem.field == @field} class="mt-1.5 text-xs/4 text-alert-content">
      {problem.message}
    </p>
    """
  end

  # Update a share of devices

  defp update_panel(assigns) do
    conditions = assigns.step["matching_conditions"]

    assigns =
      assign(assigns,
        tags: list(conditions && conditions["tags"]),
        interfaces: list(conditions && conditions["network_interfaces"]),
        limit: conditions && Map.take(conditions, ["match_limit", "match_percent"]),
        previous: previous_update(assigns.steps, assigns.index)
      )

    ~H"""
    <div class="grid flex-1 grid-cols-1 lg:grid-cols-[2fr_1fr_1fr]">
      <section class="border-line-default px-6 py-5 lg:border-r">
        <.column_head label="Which devices">
          <:pill>
            <.badge :if={@count} id="workflow-match-count" tone="notice">{delimited(@count.matching)} match</.badge>
          </:pill>
          <.field_label for="workflow-new-tag" label="Tagged" />
          <.tags_field tags={@tags} available_tags={@available_tags} />
          <.hint>A device needs every tag listed.</.hint>

          <p class="mt-4 mb-1.5 text-ui font-medium text-content-strong">Last connected over</p>
          <div class="flex flex-wrap gap-1.5" role="group" aria-label="Last connected over">
            <button
              :for={{value, label} <- [{"any", "Any"} | interfaces()]}
              type="button"
              phx-click="interface"
              phx-value-interface={value}
              aria-pressed={to_string(interface_on?(@interfaces, value))}
              class={[
                "h-7 cursor-pointer rounded-full border px-3 text-xs font-medium",
                if(interface_on?(@interfaces, value),
                  do: "border-content-strong bg-content-strong text-surface",
                  else: "border-line-control bg-surface-raised text-content-body hover:border-line-strong"
                )
              ]}
            >
              {label}
            </button>
          </div>

          <p :if={@count} class="mt-4 border-t border-line-subtle pt-3 text-ui text-content-body">
            {match_sentence(@count, @previous, @tags, @interfaces)} A device only ever belongs to one step.
          </p>
        </.column_head>
      </section>

      <section class="border-line-default px-6 py-5 max-lg:border-t lg:border-r">
        <.column_head label="How many">
          <.field_label for="workflow-limit" label="At most" />
          <div class="flex gap-2">
            <div class="w-24 shrink-0">
              <input
                type="text"
                inputmode="numeric"
                id="workflow-limit"
                name="step[limit]"
                value={limit_value(@limit)}
                placeholder="No limit"
                phx-debounce="300"
                class={DeploymentGroups.field_class(has?(@step_problems, :limit))}
              />
            </div>
            <DeploymentGroups.select_control id="workflow-limit-unit" name="step[limit_unit]" class="w-30 shrink-0">
              <option value="devices" selected={!match?(%{"match_percent" => _}, @limit)}>devices</option>
              <option value="percent" selected={match?(%{"match_percent" => _}, @limit)}>% of them</option>
            </DeploymentGroups.select_control>
          </div>
          <.field_error problems={@step_problems} field={:limit} />
          <.hint>
            Or a share of the devices it matches, worked out as the step starts. <span :if={limit_value(@limit) == ""}>With no limit, it waits for every device it matches, offline ones too.</span>
          </.hint>

          <.field_label for="workflow-at-once" label="Updating at once" class="mt-4" />
          <div class="flex items-center gap-2">
            <div class="w-24 shrink-0">
              <input
                type="text"
                inputmode="numeric"
                id="workflow-at-once"
                name="step[concurrent_updates]"
                value={@step["concurrent_updates"] || 10}
                phx-debounce="300"
                class={DeploymentGroups.field_class(has?(@step_problems, :concurrent_updates))}
              />
            </div>
            <span class="text-ui text-content-body">devices</span>
          </div>
          <.field_error problems={@step_problems} field={:concurrent_updates} />
          <.hint>A soft limit: a few more can be updating as devices reconnect.</.hint>
        </.column_head>
      </section>

      <section class="px-6 py-5 max-lg:border-t max-lg:border-line-default">
        <.column_head label="If updates fail">
          <.field_label for="workflow-tolerance" label="Stop the release after" />
          <.tolerance_fields step={@step} problems={@step_problems} units={[{"devices", "failures"}, {"percent", "% of the step"}]} />
          <.hint>Or a share of the step's devices. A stopped step waits for someone to retry or skip it.</.hint>
        </.column_head>
      </section>
    </div>
    """
  end

  defp interfaces(), do: @interfaces

  defp interface_on?(interfaces, "any"), do: interfaces == []
  defp interface_on?(interfaces, value), do: value in interfaces

  defp interface_name(value) do
    case List.keyfind(@interfaces, value, 0) do
      {_value, name} -> name
      nil -> value
    end
  end

  defp limit_value(%{"match_percent" => p}) when not is_nil(p), do: to_string(p)
  defp limit_value(%{"match_limit" => nil}), do: ""
  defp limit_value(%{"match_limit" => n}), do: to_string(n)
  defp limit_value(limit) when is_map(limit), do: "10"
  defp limit_value(_none), do: ""

  defp previous_update(steps, index) do
    steps |> Enum.take(index) |> Enum.filter(&(WorkflowDraft.kind(&1) == :update)) |> List.last()
  end

  defp match_sentence(count, previous, tags, interfaces) do
    from =
      if previous,
        do: "the #{delimited(count.left)} devices #{previous["name"]} leaves",
        else: "the group's #{delimited(count.left)} devices"

    which =
      [
        tags != [] && "tagged #{Enum.join(tags, " and ")}",
        interfaces != [] && "last connected over #{interfaces |> Enum.map(&interface_name/1) |> join_or()}"
      ]
      |> Enum.filter(& &1)

    case which do
      [] -> "It takes from #{from}."
      parts -> "#{delimited(count.matching)} of #{from} are #{Enum.join(parts, " and ")}."
    end
  end

  attr(:tags, :list, required: true)
  attr(:available_tags, :list, required: true)

  # The tags as removable chips, with a field after them that adds one on
  # Enter, a comma or a suggestion (the `TagAutocomplete` hook).
  defp tags_field(assigns) do
    ~H"""
    <div class={[
      "flex min-h-8 flex-wrap items-center gap-1 rounded border bg-surface-raised px-1 py-0.75 focus-within:ring-3",
      "border-line-control border-b-line-strong focus-within:border-primary focus-within:ring-primary/20"
    ]}>
      <span
        :for={tag <- @tags}
        data-tag={tag}
        class="flex h-6 items-center gap-1 rounded border border-line-default bg-surface-muted pr-1 pl-2 font-mono text-xs text-content-body"
      >
        {tag}
        <button
          type="button"
          phx-click="remove-tag"
          phx-value-tag={tag}
          aria-label={"Remove #{tag}"}
          class="flex cursor-pointer rounded-sm text-content-faint hover:text-content-strong"
        >
          <span class="lucide-x--bold size-3" aria-hidden="true"></span>
        </button>
      </span>
      <div
        id="workflow-tags"
        class="relative min-w-24 grow basis-24"
        phx-hook="TagAutocomplete"
        data-commit-event="add-tag"
        data-available-tags={Jason.encode!(@available_tags -- @tags)}
      >
        <input
          type="text"
          id="workflow-new-tag"
          name="new_tag"
          value=""
          placeholder="Add a tag"
          autocomplete="off"
          data-tag-input
          class="h-6 w-full border-0 bg-transparent p-0 pl-1 text-ui text-content-strong placeholder:text-content-faint focus:ring-0 focus:outline-none"
        />
        <ul
          id="workflow-tag-suggestions"
          phx-update="ignore"
          data-tag-suggestions
          role="listbox"
          hidden
          class="absolute z-10 mt-1 max-h-56 w-48 overflow-y-auto rounded-md border border-line-default bg-surface-overlay py-1 shadow-overlay"
        >
        </ul>
      </div>
    </div>
    """
  end

  attr(:step, :map, required: true)
  attr(:problems, :list, required: true)
  attr(:units, :list, required: true)

  defp tolerance_fields(assigns) do
    {unit, value} =
      case assigns.step["failure_tolerance"] do
        %{"percent" => p} -> {"percent", p}
        %{"devices" => n} -> {"devices", n}
        _default -> {"devices", 1}
      end

    assigns = assign(assigns, unit: unit, value: value)

    ~H"""
    <div class="flex gap-2">
      <div class="w-16 shrink-0">
        <input
          type="text"
          inputmode="numeric"
          id="workflow-tolerance"
          name="step[tolerance]"
          value={@value}
          phx-debounce="300"
          class={DeploymentGroups.field_class(has?(@problems, :tolerance))}
        />
      </div>
      <DeploymentGroups.select_control id="workflow-tolerance-unit" name="step[tolerance_unit]" class="w-36 shrink-0">
        <option :for={{value, label} <- @units} value={value} selected={value == @unit}>{label}</option>
      </DeploymentGroups.select_control>
    </div>
    <.field_error problems={@problems} field={:tolerance} />
    """
  end

  # Watch health

  defp monitor_panel(assigns) do
    earlier = assigns.steps |> Enum.take(assigns.index) |> Enum.filter(&(WorkflowDraft.kind(&1) == :update))
    level = if assigns.step["level"] == "warning", do: "warning", else: "unhealthy"

    assigns =
      assign(assigns,
        earlier: earlier,
        watch: if(assigns.step["watch"] == "previous_step", do: "previous_step", else: "all_updated"),
        level: level,
        counts?: Map.get(assigns.counting, String.to_existing_atom(level), true),
        duration: duration_fields(assigns.step["duration_minutes"]),
        before: Enum.at(assigns.steps, assigns.index - 1),
        next: Enum.at(assigns.steps, assigns.index + 1)
      )

    ~H"""
    <div class="grid flex-1 grid-cols-1 lg:grid-cols-[2fr_1fr_1fr]">
      <section class="border-line-default px-6 py-5 lg:border-r">
        <.column_head label="What it watches">
          <:pill>
            <.badge :if={@earlier == []} tone="alert">Nothing to watch</.badge>
            <.badge :if={@earlier != [] and @count} id="workflow-watch-count" tone="notice">
              Up to {count_noun(@count.devices, "device", "devices")}
            </.badge>
          </:pill>
          <div class="flex flex-col gap-2" role="radiogroup" aria-label="What it watches">
            <.watch_option
              value="all_updated"
              checked?={@watch == "all_updated"}
              title="Every device earlier steps updated"
              detail={if @earlier == [], do: "No step before it updates any devices.", else: @earlier |> Enum.map(& &1["name"]) |> join_and()}
              error?={@earlier == []}
            />
            <.watch_option
              value="previous_step"
              checked?={@watch == "previous_step"}
              title="Only the update step before it"
              detail={previous_only_detail(@earlier)}
              error?={@earlier == []}
            />
          </div>

          <p :if={!@counts?} id="workflow-nothing-counts" class="mt-3 flex items-start gap-2.5 rounded-card bg-warning-soft px-3 py-2.5 text-xs/4.25 text-warning-content">
            <span class="mt-px lucide-triangle-exclamation-point size-4 text-warning" aria-hidden="true"></span>
            <span>
              Nothing in {@current_scope.product.name} counts toward {level_name(@level)} yet, so this only catches devices that revert or go quiet.
              <.link navigate={~p"/org/#{@current_scope.org}/#{@current_scope.product}/health?tab=settings"} class="font-semibold underline">
                Set up health signals
              </.link>
            </span>
          </p>

          <p class="mt-4 border-t border-line-subtle pt-3 text-ui text-content-body">
            A watch updates nothing. It holds the release while it watches{if @next, do: ", then #{@next["name"]} starts", else: ""}.
          </p>
        </.column_head>
      </section>

      <section class="border-line-default px-6 py-5 max-lg:border-t lg:border-r">
        <.column_head label="How long">
          <.field_label for="workflow-duration" label="For" />
          <div class="flex gap-2">
            <div class="w-16 shrink-0">
              <input
                type="text"
                inputmode="numeric"
                id="workflow-duration"
                name="step[duration]"
                value={elem(@duration, 0)}
                phx-debounce="300"
                class={DeploymentGroups.field_class(has?(@step_problems, :duration))}
              />
            </div>
            <DeploymentGroups.select_control id="workflow-duration-unit" name="step[duration_unit]" class="w-30 shrink-0">
              <option :for={unit <- ~w(minutes hours days)} value={unit} selected={unit == elem(@duration, 1)}>{unit}</option>
            </DeploymentGroups.select_control>
          </div>
          <.field_error problems={@step_problems} field={:duration} />
          <.hint>
            From when {if @before, do: @before["name"], else: "the step before it"} finishes.
          </.hint>
        </.column_head>
      </section>

      <section class="px-6 py-5 max-lg:border-t max-lg:border-line-default">
        <.column_head label="When it stops the release">
          <p class="mb-1.5 text-ui font-medium text-content-strong">A device gets worse when it reaches</p>
          <div class="flex flex-wrap gap-1.5" role="radiogroup" aria-label="A device gets worse when it reaches">
            <label
              :for={{value, label} <- [{"unhealthy", "Unhealthy"}, {"warning", "Warning or worse"}]}
              class={[
                "flex h-7 cursor-pointer items-center rounded-full border px-3 text-xs font-medium whitespace-nowrap has-focus-visible:outline-2 has-focus-visible:outline-focus-ring",
                if(@level == value,
                  do: "border-content-strong bg-content-strong text-surface",
                  else: "border-line-control bg-surface-raised text-content-body hover:border-line-strong"
                )
              ]}
            >
              <input type="radio" name="step[level]" value={value} checked={@level == value} class="sr-only" />
              {label}
            </label>
          </div>

          <div class="mt-3.5 flex items-start gap-2.5">
            <input type="hidden" name="step[compare_to_before]" value="false" />
            <Switch.switch
              id="workflow-compare"
              name="step[compare_to_before]"
              value="true"
              checked={@step["compare_to_before"] != false}
            />
            <label for="workflow-compare" class="-mt-px">
              <span class="block text-ui font-medium text-content-strong">Compare with before the update</span>
              <span class="block text-xs/4 text-content-muted">
                A device that was already {level_name(@level)} counts only if it gets worse.
              </span>
            </label>
          </div>

          <.field_label for="workflow-tolerance" label="Stop the release at" class="mt-4" />
          <.tolerance_fields step={@step} problems={@step_problems} units={[{"devices", "devices"}, {"percent", "% of them"}]} />
          <.hint>Or a share of the devices it watches. One that reverts, or goes quiet for an hour, counts too.</.hint>
        </.column_head>
      </section>
    </div>
    """
  end

  attr(:value, :string, required: true)
  attr(:checked?, :boolean, required: true)
  attr(:title, :string, required: true)
  attr(:detail, :string, required: true)
  attr(:error?, :boolean, required: true)

  defp watch_option(assigns) do
    ~H"""
    <label class={[
      "flex cursor-pointer items-start gap-3 rounded-card border px-3.5 py-2.5 has-focus-visible:outline-2 has-focus-visible:outline-focus-ring",
      if(@checked?, do: "border-primary bg-notice-soft", else: "border-line-default bg-surface-raised hover:border-line-strong")
    ]}>
      <input
        type="radio"
        name="step[watch]"
        value={@value}
        checked={@checked?}
        class="mt-0.5 size-4 shrink-0 cursor-pointer border-line-strong bg-surface-raised text-primary focus:ring-0 focus:ring-offset-0"
      />
      <span>
        <span class="block text-ui font-medium text-content-strong">{@title}</span>
        <span class={["block text-xs", (@error? && "text-alert-content") || "text-content-muted"]}>{@detail}</span>
      </span>
    </label>
    """
  end

  defp previous_only_detail([]), do: "There isn't one."
  defp previous_only_detail([only]), do: "The same here: #{only["name"]} is the only one so far."
  defp previous_only_detail(earlier), do: List.last(earlier)["name"]

  defp level_name("warning"), do: "Warning"
  defp level_name(_unhealthy), do: "Unhealthy"

  # A watch's length in the unit it reads best in.
  defp duration_fields(minutes) when is_integer(minutes) and minutes > 0 do
    cond do
      rem(minutes, 1440) == 0 -> {div(minutes, 1440), "days"}
      rem(minutes, 60) == 0 -> {div(minutes, 60), "hours"}
      true -> {minutes, "minutes"}
    end
  end

  defp duration_fields(typed), do: {typed, "minutes"}

  # Wait for approval

  defp approval_panel(assigns) do
    {shown, more} = Enum.split(assigns.approvers, 3)
    before = assigns.steps |> Enum.take(assigns.index) |> List.last()

    updated =
      if assigns.counts do
        assigns.steps
        |> Enum.zip(assigns.counts)
        |> Enum.take(assigns.index)
        |> Enum.filter(fn {step, _count} -> WorkflowDraft.kind(step) == :update end)
        |> Enum.map(fn {_step, count} -> count.devices end)
        |> Enum.sum()
      end

    after_it = if assigns.counts && updated, do: assigns.fleet.total - updated

    assigns = assign(assigns, shown: shown, more: length(more), before: before, updated: updated, after_it: after_it)

    ~H"""
    <div class="grid flex-1 grid-cols-1 lg:grid-cols-[2fr_1fr_1fr]">
      <section class="border-line-default px-6 py-5 lg:border-r">
        <.column_head label="What it does">
          <p class="text-ui text-content-body">
            Holds the release{if @before, do: " after #{@before["name"]}", else: ""} until someone approves it. It never times out, and skipping it lets the release carry on too.
          </p>
          <p class="mt-3 mb-1.5 text-xs text-content-muted">On the group's Overview it shows as</p>
          <div class="flex items-center gap-3 rounded-card border border-primary/30 bg-notice-soft px-3.5 py-2.5" aria-hidden="true">
            <span class="lucide-user-check size-4 text-notice-content"></span>
            <span class="min-w-0 flex-1">
              <span class="block text-ui font-semibold text-notice-content">{@step["name"]} is waiting for approval</span>
              <span :if={@updated} class="block text-xs text-notice-content">
                {delimited(@updated)} updated so far. {delimited(@after_it)} go once it's approved.
              </span>
            </span>
            <span class="rounded border border-line-control bg-surface-raised px-2.5 py-1 text-xs text-content-strong">Skip</span>
            <span class="rounded bg-primary px-2.5 py-1 text-xs font-medium text-white">Approve</span>
          </div>
        </.column_head>
      </section>

      <section class="border-line-default px-6 py-5 max-lg:border-t lg:border-r">
        <.column_head label="Who can approve">
          <p class="mb-3 text-xs text-content-body">
            Anyone in {@current_scope.org.name} who can manage releases, here or from Slack.
          </p>
          <ul id="workflow-approvers" class="flex flex-col gap-2.5">
            <li :for={member <- @shown} class="flex items-center gap-2.5">
              <span class="flex size-6 shrink-0 items-center justify-center rounded-full bg-notice-soft text-2xs font-semibold text-notice-content">
                {initials(member.user.name)}
              </span>
              <span class="min-w-0 flex-1 truncate text-ui text-content-strong">{member.user.name}</span>
              <span class="text-xs text-content-muted">{role_name(member)}</span>
            </li>
          </ul>
          <p :if={@more > 0} class="mt-2.5 pl-8.5 text-xs text-content-muted">and {@more} more</p>
        </.column_head>
      </section>

      <section class="px-6 py-5 max-lg:border-t max-lg:border-line-default">
        <.column_head label="Who hears it's waiting">
          <ul :if={@hearing != []} id="workflow-hearing" class="flex flex-col gap-2">
            <li :for={listener <- @hearing} class="flex items-center gap-2.5 rounded border border-line-default px-3 py-2">
              <span class={[listener_icon(listener.kind), "size-3.5 text-content-muted"]} aria-hidden="true"></span>
              <span class="min-w-0 flex-1 truncate text-ui text-content-strong">{listener.name}</span>
              <span class="text-xs text-content-muted">{listener_kind(listener.kind)}</span>
            </li>
          </ul>
          <p :if={@hearing == []} class="text-ui text-content-body">Nothing hears it yet, so nobody is told it's waiting.</p>
          <.hint>
            The integrations that hear workflow steps for {@current_scope.product.name}.
            <.link navigate={~p"/org/#{@current_scope.org}/settings/integrations"} class="underline hover:text-content-strong">
              Change in Integrations
            </.link>
          </.hint>
        </.column_head>
      </section>
    </div>
    """
  end

  defp initials(name) do
    name
    |> to_string()
    |> String.split(~r/\s+/, trim: true)
    |> Enum.take(2)
    |> Enum.map_join(&String.first/1)
    |> String.upcase()
  end

  defp role_name(%{org_role: %{name: name}}), do: name
  defp role_name(%{role: role}), do: role |> to_string() |> String.capitalize()

  defp listener_icon(:slack), do: "lucide-hash"
  defp listener_icon(:webhook), do: "lucide-link"
  defp listener_icon(_chat), do: "lucide-message-square"

  defp listener_kind(:slack), do: "Slack, with buttons"
  defp listener_kind(:webhook), do: "Webhook"
  defp listener_kind(:teams), do: "Teams"
  defp listener_kind(:discord), do: "Discord"

  # Everything else

  defp catch_all_panel(assigns) do
    takes =
      if assigns.counts do
        assigns.steps
        |> Enum.zip(assigns.counts)
        |> Enum.take(assigns.index)
        |> Enum.filter(fn {step, _count} -> WorkflowDraft.kind(step) == :update end)
        |> Enum.map(fn {step, count} -> {step["name"], count.devices} end)
      end

    assigns = assign(assigns, takes: takes, full?: !WorkflowDraft.room?(assigns.steps))

    ~H"""
    <div class="grid flex-1 grid-cols-1 lg:grid-cols-[2fr_1fr_1fr]">
      <section class="border-line-default px-6 py-5 lg:border-r">
        <.column_head label="Which devices">
          <:pill>
            <.badge :if={@count} id="workflow-match-count" tone="notice">{delimited(@count.devices)} match</.badge>
          </:pill>
          <p class="text-ui text-content-body">
            Every device the steps before it leave, so each one in the group gets the release in the end. It takes no tags or connection type.
          </p>
          <dl :if={@takes} id="workflow-remaining" class="mt-3 max-w-72 rounded-card border border-line-default bg-surface-muted px-3 py-2 text-xs">
            <div class="flex justify-between py-0.5">
              <dt class="text-content-body">In {@deployment_group.name}</dt>
              <dd class="font-mono text-content-strong">{delimited(@fleet.total)}</dd>
            </div>
            <div :for={{name, devices} <- @takes} class="flex justify-between py-0.5">
              <dt class="truncate text-content-body">{name}</dt>
              <dd class="font-mono text-content-strong">- {delimited(devices)}</dd>
            </div>
            <div class="mt-1 flex justify-between border-t border-line-default pt-1.5">
              <dt class="font-semibold text-content-strong">{@step["name"]}</dt>
              <dd class="font-mono font-semibold text-content-strong">{delimited(@count.devices)}</dd>
            </div>
          </dl>
          <p class="mt-4 border-t border-line-subtle pt-3 text-xs text-content-body">
            Watches and sign-off take no devices of their own.{if @full?, do: " The workflow is full: remove a step to add another.", else: ""}
          </p>
        </.column_head>
      </section>

      <section class="border-line-default px-6 py-5 max-lg:border-t lg:border-r">
        <.column_head label="How many">
          <.field_label for="workflow-at-once" label="Updating at once" />
          <div class="flex items-center gap-2">
            <div class="w-24 shrink-0">
              <input
                type="text"
                inputmode="numeric"
                id="workflow-at-once"
                name="step[concurrent_updates]"
                value={@step["concurrent_updates"] || 10}
                phx-debounce="300"
                class={DeploymentGroups.field_class(has?(@step_problems, :concurrent_updates))}
              />
            </div>
            <span class="text-ui text-content-body">devices</span>
          </div>
          <.field_error problems={@step_problems} field={:concurrent_updates} />
          <.hint>A soft limit: a few more can be updating as devices reconnect.</.hint>
        </.column_head>
      </section>

      <section class="px-6 py-5 max-lg:border-t max-lg:border-line-default">
        <.column_head label="If updates fail">
          <p class="text-ui text-content-body">It never stops the release: nothing comes after it to hold back.</p>
          <.hint>Its devices whose updates fail are listed on the Overview with the others the release didn't reach.</.hint>
        </.column_head>
      </section>
    </div>
    """
  end

  ## Templates

  defp gallery(assigns) do
    fleet = assigns.fleet || %{total: 0, buckets: []}

    assigns =
      assign(assigns,
        templates: WorkflowTemplates.list(fleet),
        scratch: WorkflowTemplates.get(:scratch, fleet),
        own_steps?: assigns.dirty? or assigns.saved != nil
      )

    ~H"""
    <div id="workflow-templates-gallery" class="flex-1 border-t border-line-default bg-surface-muted p-6">
      <div class="mb-4 flex flex-wrap items-start justify-between gap-3">
        <div>
          <h2 class="text-section-title font-semibold text-content-strong">Start from a template</h2>
          <p class="mt-0.5 text-ui text-content-muted">
            {if @own_steps?, do: "Picking one replaces your #{length(@steps)} steps in the builder. ", else: ""}Nothing changes until you save the workflow.
          </p>
        </div>
        <.button :if={@own_steps?} id="workflow-back" phx-click="templates">
          <span class="lucide-arrow-left size-4" aria-hidden="true"></span> Back to your {length(@steps)} steps
        </.button>
      </div>

      <div class="grid grid-cols-1 gap-4 md:grid-cols-2 xl:grid-cols-3">
        <.template_card :for={template <- @templates} template={template} fleet={@fleet} update_seconds={@update_seconds} />
        <button
          type="button"
          id="workflow-template-scratch"
          phx-click="use-template"
          phx-value-key="scratch"
          class="flex min-h-53 cursor-pointer flex-col justify-center gap-1 rounded-card border border-dashed border-line-dashed px-5 text-left hover:border-line-strong hover:bg-surface"
        >
          <span class="mb-2 flex size-7 items-center justify-center rounded-full bg-surface-raised text-content-body">
            <span class="lucide-plus size-4" aria-hidden="true"></span>
          </span>
          <span class="text-ui font-semibold text-content-strong">{@scratch.name}</span>
          <span class="text-ui text-content-muted">{@scratch.summary}</span>
        </button>
      </div>
    </div>
    """
  end

  attr(:template, :map, required: true)
  attr(:fleet, :map, default: nil)
  attr(:update_seconds, :any, default: nil)

  defp template_card(assigns) do
    %{template: template, fleet: fleet, update_seconds: update_seconds} = assigns
    counts = fleet && WorkflowPreview.counts(template.steps, fleet)

    minutes =
      counts && update_seconds &&
        WorkflowPreview.step_minutes(template.steps, counts, elem(update_seconds, 0))

    assigns =
      assign(assigns,
        parts: template_parts(template.steps, counts),
        length: template_length(template.steps, minutes)
      )

    ~H"""
    <div id={"workflow-template-#{@template.key}"} class="flex min-h-53 flex-col rounded-card border border-line-default bg-surface-raised">
      <div class="flex items-start gap-1.5 rounded-t-card border-b border-line-default bg-surface-muted px-4 pt-5 pb-3" aria-hidden="true">
        <div :for={part <- @parts} class="flex min-w-0 flex-col items-center gap-1.5" style={part.style}>
          <span :if={part.kind in [:update, :catch_all]} class={["mt-1.5 h-1.5 w-full rounded-full", part.class]}></span>
          <span
            :if={part.kind in [:monitor, :approval]}
            class="flex size-5 items-center justify-center rounded-full border border-line-strong bg-surface-raised text-content-body"
          >
            <span class={[gate_icon(part.kind), "size-3"]}></span>
          </span>
          <span class="max-w-full truncate text-2xs text-content-muted">{part.label}</span>
        </div>
      </div>
      <div class="flex flex-1 flex-col px-4 pt-3.5 pb-3">
        <h3 class="text-ui font-semibold text-content-strong">{@template.name}</h3>
        <p class="mt-1 flex-1 text-ui text-content-body">{@template.summary}</p>
        <div class="mt-3 flex items-center justify-between">
          <span class="text-xs text-content-muted">{length(@template.steps)} steps{@length}</span>
          <button
            type="button"
            phx-click="use-template"
            phx-value-key={@template.key}
            class="flex cursor-pointer items-center gap-1 text-ui font-medium text-primary hover:underline"
            aria-label={"Use #{@template.name}"}
          >
            Use <span class="lucide-arrow-right size-3.5" aria-hidden="true"></span>
          </button>
        </div>
      </div>
    </div>
    """
  end

  defp template_parts(steps, counts) do
    counts = counts || List.duplicate(nil, length(steps))
    total = counts |> Enum.map(&((&1 && &1.devices) || 0)) |> Enum.max(fn -> 0 end) |> max(1)
    tagged? = Enum.any?(steps, &which(&1["matching_conditions"]))

    steps
    |> Enum.zip(counts)
    |> Enum.with_index()
    |> Enum.map(fn {{step, count}, index} ->
      template_part(WorkflowDraft.kind(step), step, count && count.devices, %{
        index: index,
        total: total,
        tagged?: tagged?
      })
    end)
  end

  defp template_part(:monitor, step, _devices, _context),
    do: %{kind: :monitor, label: short_duration(step["duration_minutes"]), class: nil, style: "flex: 0 0 auto"}

  defp template_part(:approval, _step, _devices, _context),
    do: %{kind: :approval, label: "Sign-off", class: nil, style: "flex: 0 0 auto"}

  # Update steps take turns at two shades, so two in a row read apart.
  defp template_part(kind, step, devices, context) do
    %{
      kind: kind,
      label: part_label(step, kind, devices, context.tagged?),
      class:
        if(kind == :catch_all,
          do: "bg-content-faint",
          else: Enum.at(["bg-primary", "bg-primary/60"], rem(context.index, 2))
        ),
      style: "flex: #{max((devices || 1) / context.total, 0.15)} 1 0%"
    }
  end

  defp part_label(_step, _kind, nil, _tagged?), do: ""
  defp part_label(_step, :catch_all, devices, true), do: "#{delimited(devices)} the rest"
  defp part_label(_step, :catch_all, devices, false), do: delimited(devices)

  defp part_label(step, _kind, devices, _tagged?) do
    conditions = step["matching_conditions"] || %{}

    case {list(conditions["tags"]), list(conditions["network_interfaces"])} do
      {[tag | _], _interfaces} -> "#{delimited(devices)} #{tag}"
      {[], [_ | _] = interfaces} -> "#{delimited(devices)} on #{interfaces |> Enum.map(&interface_name/1) |> join_or()}"
      _plain -> delimited(devices)
    end
  end

  defp template_length(_steps, nil), do: ""

  defp template_length(steps, minutes) do
    signs_off = if Enum.any?(steps, &(WorkflowDraft.kind(&1) == :approval)), do: " plus sign-off", else: ""
    " · #{about(total(minutes))}#{signs_off}"
  end

  ## Shared

  defp list(value) when is_list(value), do: Enum.filter(value, &is_binary/1)
  defp list(_value), do: []

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  defp join_or([one]), do: one
  defp join_or(items), do: "#{items |> Enum.drop(-1) |> Enum.join(", ")} or #{List.last(items)}"

  defp join_and([one]), do: one
  defp join_and(items), do: "#{items |> Enum.drop(-1) |> Enum.join(", ")} and #{List.last(items)}"
end
