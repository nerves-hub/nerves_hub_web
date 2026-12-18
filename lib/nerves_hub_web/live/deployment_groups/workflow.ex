defmodule NervesHubWeb.Live.DeploymentGroups.Workflow do
  @moduledoc """
  The workflow builder: a deployment group's workflow drawn as the steps a
  release walks through, to change by picking a step and editing it, adding
  steps from a palette, dragging them into place, or starting from a template.

  What's on the page is a draft (`WorkflowDraft`) until it's saved, which
  replaces the group's `workflow_definition` as an upload would, and applies
  from the next release. The JSON view shows the same draft as the definition
  it saves as, to read or edit by hand.

  Each step shows how many of the group's devices it would cover and about
  how long it would take, from the group's devices as they are now and how
  long its updates have taken (`WorkflowPreview`), read once in a task as the
  page opens. A draft with problems (`WorkflowDraft.problems/1`) can't be
  saved, and shows no estimate until they're fixed.

  Every member can look at it. Changing the draft only changes what this
  page shows, so only saving it needs `deployment_group:update`, and a member
  without it gets the builder without the controls that change anything.
  """
  use NervesHubWeb, :live_view

  alias NervesHub.Accounts
  alias NervesHub.AuditLogs
  alias NervesHub.Devices
  alias NervesHub.Integrations
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.Monitor
  alias NervesHub.ManagedDeployments.WorkflowDraft
  alias NervesHub.ManagedDeployments.WorkflowPreview
  alias NervesHub.ManagedDeployments.WorkflowTemplates
  alias NervesHubWeb.Components.WorkflowBuilder
  alias NervesHubWeb.Mounts.RequireEveryDevice

  on_mount(RequireEveryDevice)

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def mount(%{"name" => name} = params, _session, socket) do
    %{org: org, product: product} = scope = socket.assigns.current_scope
    deployment_group = ManagedDeployments.get_by_product_and_name!(product, name, true)
    saved = saved_steps(deployment_group)
    can_edit? = authorized?(:"deployment_group:update", scope)

    socket
    |> page_title("Workflow - #{deployment_group.name} - #{product.name}")
    |> sidebar_tab(:deployments)
    |> assign(:deployment_group, deployment_group)
    |> assign(:saved, saved)
    |> assign(:steps, saved || WorkflowDraft.from_definition(nil))
    |> assign(:selected, 0)
    |> assign(:mode, :visual)
    |> assign(:json, nil)
    |> assign(:json_error, nil)
    |> assign(:gallery?, can_edit? and is_nil(saved))
    |> assign(:pending_template, params["template"])
    |> assign(:fleet, nil)
    |> assign(:fleet_failed?, false)
    |> assign(:update_seconds, nil)
    |> assign(:can_edit?, can_edit?)
    |> assign(:available_tags, Devices.distinct_tags_for_product(product))
    |> assign(:counting, %{
      unhealthy: Monitor.anything_counts?(product, :unhealthy),
      warning: Monitor.anything_counts?(product, :warning)
    })
    |> assign(:approvers, Accounts.members_with_permission(org, :"deployment_group:release:manage"))
    |> assign(:hearing, Integrations.listening(product.id, "deployment_group.workflow_step.awaiting_approval"))
    |> start_async(:fleet, fn ->
      {WorkflowPreview.fleet(deployment_group), WorkflowPreview.typical_update(deployment_group)}
    end)
    |> use_template(params["template"])
    |> derive()
    |> ok()
  end

  defp saved_steps(%{workflow_definition: nil}), do: nil
  defp saved_steps(%{workflow_definition: definition}), do: WorkflowDraft.from_definition(definition)

  @impl Phoenix.LiveView
  def handle_async(:fleet, {:ok, {fleet, {update_seconds, basis}}}, socket) do
    socket
    |> assign(fleet: fleet, update_seconds: {update_seconds, basis})
    |> use_template(socket.assigns.pending_template)
    |> derive()
    |> noreply()
  end

  # The page works without counts, so a failure only leaves them out, and
  # the estimate says it couldn't be worked out rather than wait for it.
  def handle_async(:fleet, {:exit, _reason}, socket), do: noreply(assign(socket, :fleet_failed?, true))

  # A template from the Settings tab's links waits for the devices when it's
  # made from them; Site by site is.
  defp use_template(socket, nil), do: socket

  defp use_template(socket, key) do
    case {WorkflowTemplates.get(key, socket.assigns.fleet || %{total: 0, buckets: []}), socket.assigns.fleet} do
      {nil, nil} ->
        socket

      {nil, _fleet} ->
        assign(socket, pending_template: nil, gallery?: socket.assigns.can_edit?)

      {template, _fleet} ->
        assign(socket, steps: template.steps, selected: 0, gallery?: false, pending_template: nil)
    end
  end

  # Everything the page shows that comes from the draft, worked out again
  # after each change to it.
  defp derive(socket) do
    %{steps: steps, fleet: fleet, update_seconds: update_seconds, saved: saved} = socket.assigns
    problems = WorkflowDraft.problems(steps)

    counts = fleet && WorkflowPreview.counts(steps, fleet)

    minutes =
      counts && update_seconds && WorkflowPreview.step_minutes(steps, counts, elem(update_seconds, 0))

    assign(socket,
      problems: problems,
      problem_count: WorkflowDraft.problem_count(problems),
      counts: counts,
      minutes: minutes,
      dirty?: dirty?(steps, saved),
      selected: min(socket.assigns.selected, length(steps) - 1)
    )
  end

  defp dirty?(steps, nil), do: steps != WorkflowDraft.from_definition(nil)
  defp dirty?(steps, saved), do: steps != saved

  defp change_steps(socket, steps, selected \\ nil) do
    socket
    |> assign(:steps, steps)
    |> assign(:selected, selected || socket.assigns.selected)
    |> derive()
  end

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def handle_event("select", %{"index" => index}, socket) do
    socket
    |> assign(:selected, to_index(index, socket))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("add", %{"kind" => kind} = params, socket) when kind in ~w(update monitor approval) do
    %{steps: steps, selected: selected} = socket.assigns
    # After the step picked, unless it's dropped in a place of its own.
    at = if params["at"], do: to_integer(params["at"]), else: selected + 1

    case WorkflowDraft.insert(steps, String.to_existing_atom(kind), at) do
      {:ok, steps, index} -> socket |> change_steps(steps, index) |> noreply()
      {:error, :full} -> noreply(socket)
    end
  end

  # `to` is the gap the step was dropped in, counted from before the first
  # step, so a step dropped further along lands one place before it.
  @decorate requires_membership()
  def handle_event("move", %{"from" => from, "to" => gap}, socket) do
    from = to_integer(from)
    gap = to_integer(gap)
    to = if gap > from, do: gap - 1, else: gap

    move(socket, from, to)
  end

  @decorate requires_membership()
  def handle_event("nudge", %{"by" => by}, socket) do
    %{selected: selected} = socket.assigns
    move(socket, selected, selected + to_integer(by))
  end

  @decorate requires_membership()
  def handle_event("fix", %{"from" => from, "to" => to}, socket) do
    move(socket, to_integer(from), to_integer(to))
  end

  @decorate requires_membership()
  def handle_event("remove", _params, socket) do
    %{steps: steps, selected: selected} = socket.assigns

    case WorkflowDraft.remove(steps, selected) do
      {:ok, steps} -> socket |> change_steps(steps, max(selected - 1, 0)) |> noreply()
      :error -> noreply(socket)
    end
  end

  @decorate requires_membership()
  def handle_event("change", %{"step" => params}, socket) do
    %{steps: steps, selected: selected} = socket.assigns

    socket
    |> change_steps(WorkflowDraft.change(steps, selected, params))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("add-tag", %{"tag" => tag}, socket) do
    %{steps: steps, selected: selected} = socket.assigns

    socket
    |> change_steps(WorkflowDraft.add_tag(steps, selected, tag))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("remove-tag", %{"tag" => tag}, socket) do
    %{steps: steps, selected: selected} = socket.assigns

    socket
    |> change_steps(WorkflowDraft.remove_tag(steps, selected, tag))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("interface", %{"interface" => interface}, socket) do
    %{steps: steps, selected: selected} = socket.assigns

    socket
    |> change_steps(WorkflowDraft.toggle_interface(steps, selected, interface))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("mode", %{"mode" => "json"}, socket) do
    socket
    |> assign(mode: :json, gallery?: false, json_error: nil)
    |> assign(:json, socket.assigns.steps |> WorkflowDraft.to_definition() |> Jason.encode!(pretty: true))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("mode", %{"mode" => "visual"}, socket) do
    case read_json(socket) do
      {:ok, socket} -> socket |> assign(mode: :visual, json: nil, gallery?: false) |> noreply()
      {:error, socket} -> noreply(socket)
    end
  end

  @decorate requires_membership()
  def handle_event("edit-json", %{"json" => json}, socket) do
    socket
    |> assign(json: json, json_error: nil)
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("templates", _params, socket) do
    socket
    |> assign(gallery?: !socket.assigns.gallery?, mode: :visual, json: nil, json_error: nil)
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("use-template", %{"key" => key}, socket) do
    case WorkflowTemplates.get(key, socket.assigns.fleet || %{total: 0, buckets: []}) do
      nil ->
        noreply(socket)

      template ->
        socket
        |> assign(:gallery?, false)
        |> change_steps(template.steps, 0)
        |> noreply()
    end
  end

  @decorate requires_membership()
  def handle_event("discard", _params, socket) do
    %{saved: saved} = socket.assigns

    socket
    |> assign(mode: :visual, json: nil, json_error: nil, gallery?: socket.assigns.can_edit? and is_nil(saved))
    |> change_steps(saved || WorkflowDraft.from_definition(nil), 0)
    |> noreply()
  end

  @decorate requires_permission(:"deployment_group:update")
  def handle_event("save", _params, socket) do
    with {:ok, socket} <- read_json(socket),
         0 <- socket.assigns.problem_count do
      save(socket)
    else
      {:error, socket} -> noreply(socket)
      _problems -> socket |> put_flash(:error, "Fix the problems the workflow has before saving it.") |> noreply()
    end
  end

  defp move(socket, from, to) do
    case WorkflowDraft.move(socket.assigns.steps, from, to) do
      {:ok, steps, index} -> socket |> change_steps(steps, index) |> noreply()
      :error -> noreply(socket)
    end
  end

  # In the JSON view, what's typed is the draft, once it reads as one.
  defp read_json(%{assigns: %{mode: :json, json: json}} = socket) do
    case Jason.decode(json || "") do
      {:ok, %{"steps" => steps} = definition} when is_list(steps) ->
        {:ok, change_steps(socket, WorkflowDraft.from_definition(definition), 0)}

      {:ok, _other} ->
        {:error, assign(socket, :json_error, ~s(A workflow is an object with a "steps" list.))}

      {:error, %Jason.DecodeError{position: position}} ->
        {:error, assign(socket, :json_error, "That isn't JSON: something is wrong at character #{position + 1}.")}
    end
  end

  defp read_json(socket), do: {:ok, socket}

  defp save(socket) do
    %{deployment_group: deployment_group, steps: steps, current_scope: %{user: user}} = socket.assigns
    params = %{workflow_definition: WorkflowDraft.to_definition(steps)}

    case ManagedDeployments.update_deployment_group(deployment_group, params, user) do
      {:ok, updated} ->
        :ok =
          AuditLogs.audit!(
            user,
            updated,
            "User #{user.name} saved the workflow of the deployment group #{updated.name} in the workflow builder"
          )

        saved = saved_steps(updated)

        socket
        |> assign(deployment_group: updated, saved: saved, mode: :visual, json: nil)
        |> change_steps(saved)
        |> put_flash(:info, "Workflow saved. It applies from the next release.")
        |> noreply()

      {:error, _changeset} ->
        socket
        |> put_flash(:error, "The workflow couldn’t be saved. Try again, and contact support if it keeps happening.")
        |> noreply()
    end
  end

  defp to_index(value, socket) do
    value |> to_integer() |> max(0) |> min(length(socket.assigns.steps) - 1)
  end

  defp to_integer(value) when is_integer(value), do: value

  defp to_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, _rest} -> n
      :error -> 0
    end
  end

  defp to_integer(_value), do: 0

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <NervesHubWeb.Layouts.sidebar flash={@flash} current_scope={@current_scope} sidebar_tab={@sidebar_tab}>
      <:top_bar>
        <.breadcrumb navigate={~p"/org/#{@current_scope.org}/#{@current_scope.product}/deployment_groups"} root_label="Deployment groups">
          <:crumb class="max-sm:hidden">
            <.link
              navigate={~p"/org/#{@current_scope.org}/#{@current_scope.product}/deployment_groups/#{@deployment_group.name}"}
              class="font-medium text-content-faint hover:text-content-strong"
            >
              {@deployment_group.name}
            </.link>
          </:crumb>
          <:crumb>Workflow</:crumb>
        </.breadcrumb>
      </:top_bar>

      <WorkflowBuilder.page
        deployment_group={@deployment_group}
        current_scope={@current_scope}
        steps={@steps}
        saved={@saved}
        selected={@selected}
        mode={@mode}
        json={@json}
        json_error={@json_error}
        gallery?={@gallery?}
        fleet={@fleet}
        fleet_failed?={@fleet_failed?}
        counts={@counts}
        minutes={@minutes}
        update_seconds={@update_seconds}
        problems={@problems}
        problem_count={@problem_count}
        dirty?={@dirty?}
        can_edit?={@can_edit?}
        available_tags={@available_tags}
        counting={@counting}
        approvers={@approvers}
        hearing={@hearing}
      />
    </NervesHubWeb.Layouts.sidebar>
    """
  end
end
