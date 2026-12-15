defmodule NervesHubWeb.Live.ScriptRuns.Show do
  @moduledoc """
  One run: its script, its targets, and each device's result.

  Device results are paginated, filterable and sortable. Live updates refresh
  only the status counts, never the visible rows.

  Needs `support_script:run`, since it shows device output.
  """

  use NervesHubWeb, :live_view

  alias NervesHub.ManagedDeployments
  alias NervesHub.ScriptRunners
  alias NervesHub.ScriptRunners.ScriptRunner
  alias NervesHub.ScriptRunners.ScriptRunnerDevice
  alias NervesHub.Scripts.Script
  alias NervesHubWeb.Components.ScriptRuns
  alias NervesHubWeb.Components.Sorting
  alias NervesHubWeb.Mounts.RequireEveryDevice

  # Runs target devices by filter, so this needs access to every device.
  on_mount(RequireEveryDevice)

  # Minimum time between status recounts. See the `:device_finished` handlers.
  @status_counts_interval to_timeout(second: 1)

  @default_page 1
  @default_page_size 25
  @page_sizes [25, 50, 100]

  @default_pagination %{
    page_number: @default_page,
    page_size: @default_page_size,
    page_sizes: @page_sizes,
    total_pages: 0
  }

  @pagination_types %{
    page_number: :integer,
    page_size: :integer,
    page_sizes: {:array, :integer},
    total_pages: :integer
  }

  @default_sorting %{sort_direction: "asc", sort: "identifier"}
  @sort_types %{sort_direction: :string, sort: :string}

  @default_filters %{identifier: "", status: ""}
  @filter_types %{identifier: :string, status: :string}

  @impl Phoenix.LiveView
  @decorate requires_permission(:"support_script:run")
  def mount(%{"script_run_id" => id}, _session, %{assigns: %{current_scope: scope}} = socket) do
    run = ScriptRunners.get_by_id!(scope, id)

    if connected?(socket) do
      :ok = ScriptRunners.subscribe(run)
    end

    socket
    |> page_title("#{run.name} - #{scope.product.name}")
    # Same sidebar entry as the scripts listing.
    |> sidebar_tab(:support_scripts)
    |> assign(:script_run, run)
    |> assign(:targeted_deployment_groups, targeted_deployment_groups(scope.product, run))
    |> assign(:status_counts, ScriptRunners.status_counts(run))
    |> assign(:status_counts_throttled?, false)
    |> assign(:status_counts_stale?, false)
    |> assign(:expanded_device_id, nil)
    |> assign(:expanded_output, nil)
    |> assign(:rerun_preview, nil)
    |> assign(:rerun_name, nil)
    |> assign(:confirming_delete?, false)
    |> assign(:editing_description?, false)
    |> assign(:description_form, description_form(run))
    |> assign(:paginate_opts, @default_pagination)
    |> assign(:sort_direction, @default_sorting.sort_direction)
    |> assign(:current_sort, @default_sorting.sort)
    |> assign(:current_filters, @default_filters)
    |> assign(:currently_filtering, false)
    |> ok()
  end

  @impl Phoenix.LiveView
  @decorate requires_permission(:"support_script:run")
  def handle_params(params, _uri, socket) do
    pagination_opts = Map.merge(@default_pagination, pagination_changes(params))
    filters = Map.merge(@default_filters, filter_changes(params))

    socket
    |> assign(:params, params)
    |> assign(:paginate_opts, pagination_opts)
    |> assign(:current_sort, Map.get(params, "sort", @default_sorting.sort))
    |> assign(:sort_direction, Map.get(params, "sort_direction", @default_sorting.sort_direction))
    |> assign(:current_filters, filters)
    |> assign(:currently_filtering, filters != @default_filters)
    |> assign_devices_with_pagination()
    |> noreply()
  end

  @impl Phoenix.LiveView
  @decorate requires_permission(:"support_script:run")
  def handle_event("paginate", %{"page" => page_num}, socket) do
    socket
    |> push_patch(to: self_path(socket, %{"page_number" => page_num}))
    |> noreply()
  end

  @decorate requires_permission(:"support_script:run")
  def handle_event("set-paginate-opts", %{"page-size" => page_size}, socket) do
    socket
    |> push_patch(to: self_path(socket, %{"page_size" => page_size, "page_number" => 1}))
    |> noreply()
  end

  @decorate requires_permission(:"support_script:run")
  def handle_event("update-filters", params, %{assigns: %{paginate_opts: paginate_opts}} = socket) do
    page_params = %{"page_number" => @default_page, "page_size" => paginate_opts.page_size}

    socket
    |> push_patch(to: self_path(socket, Map.merge(params, page_params)))
    |> noreply()
  end

  # Clicking the sorted column reverses it.
  @decorate requires_permission(:"support_script:run")
  def handle_event("sort", %{"sort" => value}, %{assigns: %{current_sort: value}} = socket) do
    sort_direction = if socket.assigns.sort_direction == "desc", do: "asc", else: "desc"

    socket
    |> push_patch(to: self_path(socket, %{sort_direction: sort_direction, sort: value}))
    |> noreply()
  end

  @decorate requires_permission(:"support_script:run")
  def handle_event("sort", %{"sort" => value}, socket) do
    socket
    |> push_patch(to: self_path(socket, %{sort_direction: "asc", sort: value}))
    |> noreply()
  end

  # Clicking a row shows its output; clicking it again hides it.
  @decorate requires_permission(:"support_script:run")
  def handle_event("toggle-output", %{"id" => id}, socket) do
    id = String.to_integer(id)
    expanded = if socket.assigns.expanded_device_id != id, do: id

    # Rows are listed without output, so the opened row's is read here.
    output = if expanded, do: ScriptRunners.device_output(socket.assigns.script_run, expanded)

    socket
    |> assign(:expanded_device_id, expanded)
    |> assign(:expanded_output, output)
    |> noreply()
  end

  # Shows what a rerun would target now, before creating anything.
  @decorate requires_permission(:"script_runner:create")
  # A run's script is free text, so starting one also takes writing scripts.
  @decorate requires_permission(:"support_script:create")
  def handle_event("preview-rerun", _params, %{assigns: %{current_scope: scope}} = socket) do
    run = socket.assigns.script_run

    socket
    |> assign(:rerun_preview, ScriptRunners.rerun_preview(scope, run))
    |> assign(:rerun_name, ScriptRunners.copy_name(scope.product, run.name))
    |> noreply()
  end

  @decorate requires_permission(:"support_script:run")
  def handle_event("cancel-rerun", _params, socket) do
    socket
    |> assign(:rerun_preview, nil)
    |> assign(:rerun_name, nil)
    |> noreply()
  end

  @decorate requires_permission(:"script_runner:create")
  # A run's script is free text, so starting one also takes writing scripts.
  @decorate requires_permission(:"support_script:create")
  def handle_event("rerun", _params, %{assigns: %{current_scope: scope}} = socket) do
    case ScriptRunners.rerun(scope, scope.user, socket.assigns.script_run) do
      {:ok, run, _unmatched} ->
        socket
        |> put_flash(:info, "Running “#{run.name}” on #{ScriptRuns.devices(run.device_count)}.")
        |> push_navigate(to: ~p"/org/#{scope.org}/#{scope.product}/scripts/runs/#{run.id}")
        |> noreply()

      {:error, :no_devices} ->
        socket
        |> assign(:rerun_preview, nil)
        |> put_flash(:error, "No devices match the filter any more, so there is nothing to run.")
        |> noreply()

      # The button only shows for completed runs, so this is a hand-sent event.
      {:error, :not_completed} ->
        socket
        |> assign(:rerun_preview, nil)
        |> put_flash(:error, "A run can only be rerun once it has finished.")
        |> noreply()

      {:error, :too_many_active_runs} ->
        socket
        |> assign(:rerun_preview, nil)
        |> put_flash(:error, ScriptRuns.too_many_active_runs_message())
        |> noreply()

      {:error, _changeset} ->
        socket
        |> assign(:rerun_preview, nil)
        |> put_flash(:error, "There was an error starting the Script Run.")
        |> noreply()
    end
  end

  @decorate requires_permission(:"script_runner:update")
  def handle_event("edit-description", _params, socket) do
    socket
    |> assign(:editing_description?, true)
    |> assign(:description_form, description_form(socket.assigns.script_run))
    |> noreply()
  end

  @decorate requires_permission(:"support_script:run")
  def handle_event("cancel-description", _params, socket) do
    socket
    |> assign(:editing_description?, false)
    |> noreply()
  end

  @decorate requires_permission(:"script_runner:update")
  def handle_event("save-description", %{"script_runner" => %{"description" => description}}, socket) do
    case ScriptRunners.update_description(socket.assigns.script_run, description) do
      {:ok, run} ->
        socket
        |> assign(:script_run, run)
        |> assign(:editing_description?, false)
        |> put_flash(:info, "Description saved.")
        |> noreply()

      # Description is required; keep the form open with the error.
      {:error, changeset} ->
        socket
        |> assign(:description_form, to_form(changeset, action: :update))
        |> noreply()
    end
  end

  @decorate requires_permission(:"script_runner:delete")
  def handle_event("confirm-delete", _params, socket) do
    socket
    |> assign(:confirming_delete?, true)
    |> noreply()
  end

  @decorate requires_permission(:"support_script:run")
  def handle_event("cancel-delete", _params, socket) do
    socket
    |> assign(:confirming_delete?, false)
    |> noreply()
  end

  # Confirmed in a dialog first.
  @decorate requires_permission(:"script_runner:delete")
  def handle_event("delete-run", _params, %{assigns: %{current_scope: scope}} = socket) do
    case ScriptRunners.delete(socket.assigns.script_run, scope.user, scope.product) do
      {:ok, run} ->
        socket
        |> put_flash(:info, "Deleted “#{run.name}”.")
        |> push_navigate(to: ~p"/org/#{scope.org}/#{scope.product}/scripts/runs")
        |> noreply()

      {:error, _changeset} ->
        socket
        |> put_flash(:error, "There was an error deleting the Script Run.")
        |> noreply()
    end
  end

  # Only the counts refresh as devices report; the visible rows stay put.
  # Recounts happen at most once per `@status_counts_interval`, since each reads
  # every row in the run. The first event after a quiet spell recounts at once;
  # later ones in the interval are folded into one recount when it ends.
  @impl Phoenix.LiveView
  def handle_info({:script_runner, :device_finished, _payload}, %{assigns: %{status_counts_throttled?: true}} = socket) do
    socket
    |> assign(:status_counts_stale?, true)
    |> noreply()
  end

  def handle_info({:script_runner, :device_finished, _payload}, socket) do
    socket
    |> refresh_status_counts()
    |> noreply()
  end

  # Interval over: recount if anything arrived during it.
  def handle_info(:refresh_status_counts, %{assigns: %{status_counts_stale?: true}} = socket) do
    socket
    |> refresh_status_counts()
    |> noreply()
  end

  def handle_info(:refresh_status_counts, socket) do
    socket
    |> assign(:status_counts_throttled?, false)
    |> noreply()
  end

  # The run's own status changed.
  def handle_info({:script_runner, event, _payload}, socket) when event in [:started, :finished] do
    run = ScriptRunners.get_by_id!(socket.assigns.current_scope, socket.assigns.script_run.id)

    socket
    |> assign(:script_run, run)
    |> assign(:status_counts, ScriptRunners.status_counts(run))
    |> noreply()
  end

  def handle_info(_message, socket), do: noreply(socket)

  # Recount now, and treat device events as stale-markers until the interval ends.
  defp refresh_status_counts(socket) do
    _ = Process.send_after(self(), :refresh_status_counts, @status_counts_interval)

    socket
    |> assign(:status_counts, ScriptRunners.status_counts(socket.assigns.script_run))
    |> assign(:status_counts_throttled?, true)
    |> assign(:status_counts_stale?, false)
  end

  # Looked up by stored id, so deleted groups drop out and renamed ones show
  # their current name.
  defp targeted_deployment_groups(product, %ScriptRunner{filter_type: :deployment_groups} = run) do
    ManagedDeployments.get_deployment_groups_by_ids(product, run.filter.deployment_group_ids)
  end

  defp targeted_deployment_groups(_product, _run), do: []

  defp assign_devices_with_pagination(socket) do
    %{
      assigns: %{
        script_run: run,
        paginate_opts: paginate_opts,
        sort_direction: sort_direction,
        current_sort: current_sort,
        current_filters: current_filters
      }
    } = socket

    opts = %{
      pagination: %{page: paginate_opts.page_number, page_size: paginate_opts.page_size},
      sort: {String.to_existing_atom(sort_direction), String.to_existing_atom(current_sort)},
      filters: current_filters
    }

    {entries, pager_meta} = ScriptRunners.filter_devices(run, opts)

    socket
    |> assign(:device_results, entries)
    |> assign(:pager_meta, pager_meta)
  end

  defp self_path(socket, new_params) do
    params = Enum.into(stringify_keys(new_params), socket.assigns.params)

    query =
      params
      |> filter_changes()
      |> Map.merge(pagination_changes(params))
      |> Map.merge(sort_changes(params))

    scope = socket.assigns.current_scope

    ~p"/org/#{scope.org}/#{scope.product}/scripts/runs/#{socket.assigns.script_run.id}?#{query}"
  end

  # Only the page and a listed page size come from the URL; anything else
  # would let a link load every row at once.
  defp pagination_changes(params) do
    {@default_pagination, @pagination_types}
    |> Ecto.Changeset.cast(params, [:page_number, :page_size])
    |> Ecto.Changeset.validate_inclusion(:page_size, @page_sizes)
    |> Ecto.Changeset.validate_number(:page_number, greater_than: 0)
    |> then(fn changeset -> Map.drop(changeset.changes, Keyword.keys(changeset.errors)) end)
  end

  defp sort_changes(params) do
    Ecto.Changeset.cast({@default_sorting, @sort_types}, params, Map.keys(@default_sorting)).changes
  end

  defp filter_changes(params) do
    Ecto.Changeset.cast({@default_filters, @filter_types}, params, Map.keys(@default_filters), empty_values: []).changes
  end

  defp stringify_keys(params) do
    for {key, value} <- params, into: %{} do
      if is_atom(key), do: {to_string(key), value}, else: {key, value}
    end
  end

  defp description_form(run) do
    run
    |> ScriptRunner.description_changeset(%{})
    |> to_form()
  end

  # "All", then a chip per status present, with counts.
  defp status_chips(counts) do
    [{"", "All", ScriptRuns.total_count(counts)}] ++
      for status <- ScriptRuns.present_statuses(counts) ++ unfinished_statuses(counts) do
        {to_string(status), ScriptRunnerDevice.status_label(status), Map.get(counts, status, 0)}
      end
  end

  defp unfinished_statuses(counts) do
    for status <- [:running, :pending], Map.get(counts, status, 0) > 0, do: status
  end

  # The Output column: the first line, or why there is none.
  defp output_line(%{output_preview: preview}) when preview not in [nil, ""], do: preview
  defp output_line(%{output_expired_at: %DateTime{}}), do: "Output removed after the retention period"
  defp output_line(%{status: status}), do: no_output_explanation(status)

  defp no_output_explanation(:pending), do: "Not sent yet"
  defp no_output_explanation(:running), do: "Waiting for the device to answer"
  defp no_output_explanation(:completed), do: "Nothing was printed"
  defp no_output_explanation(:timed_out), do: "No response within 30 seconds"
  defp no_output_explanation(:offline), do: "Not connected when its turn came, so nothing was sent"
  defp no_output_explanation(:unsupported), do: "Its client is too old to run scripts"
  defp no_output_explanation(:abandoned), do: "Sent, but whether it ran is unknown"
  defp no_output_explanation(:failed), do: "The attempt errored"

  # The count under the table, worded for the current filter.
  defp results_summary(pager, %{status: "", identifier: ""}, counts) do
    "#{ScriptRuns.number(pager.total_count)} of #{ScriptRuns.devices(ScriptRuns.total_count(counts))}"
  end

  defp results_summary(pager, %{status: ""}, counts) do
    "#{ScriptRuns.number(pager.total_count)} of #{ScriptRuns.devices(ScriptRuns.total_count(counts))} match"
  end

  # Unknown statuses from the URL are treated as no status.
  defp results_summary(pager, %{status: status} = filters, counts) do
    case Enum.find(ScriptRunnerDevice.statuses(), &(to_string(&1) == status)) do
      nil ->
        results_summary(pager, %{filters | status: ""}, counts)

      status ->
        label = status |> ScriptRunnerDevice.status_label() |> String.downcase()
        "#{ScriptRuns.number(pager.total_count)} of #{ScriptRuns.number(Map.get(counts, status, 0))} #{label}"
    end
  end

  # Every outcome, for the delete dialog.
  defp delete_summary(counts) do
    case ScriptRuns.present_statuses(counts) ++ unfinished_statuses(counts) do
      [] ->
        "No device output yet"

      statuses ->
        Enum.map_join(statuses, " · ", fn status ->
          "#{ScriptRuns.number(Map.get(counts, status, 0))} #{status |> ScriptRunnerDevice.status_label() |> String.downcase()}"
        end)
    end
  end

  # Completes "Matches devices with ...".
  defp tag_operator_short(:and), do: "every tag"
  defp tag_operator_short(:or), do: "any tag"

  defp rerun_targeted_by(%{filter_type: :tags, filter: filter}),
    do: ScriptRunner.tag_operator_label(filter.tag_operator)

  defp rerun_targeted_by(%{filter_type: :identifiers, filter: filter}) do
    "#{ScriptRuns.number(length(filter.identifiers))} named #{identifiers(length(filter.identifiers))}"
  end

  defp rerun_targeted_by(%{filter_type: filter_type}), do: ScriptRunner.filter_type_label(filter_type)

  defp difference_class(%{previous_device_count: same, new_device_count: same}), do: "text-content-muted"

  defp difference_class(%{previous_device_count: previous, new_device_count: new}) when new > previous,
    do: "text-notice-content"

  defp difference_class(_fewer), do: "text-warning-content"

  defp present?(nil), do: false
  defp present?(""), do: false
  defp present?(_value), do: true

  defp identifiers(1), do: "identifier"
  defp identifiers(_many), do: "identifiers"

  defp target_difference(%{previous_device_count: same, new_device_count: same}), do: "(unchanged)"

  defp target_difference(%{previous_device_count: previous, new_device_count: new}) when new > previous do
    "(#{new - previous} more than before)"
  end

  defp target_difference(%{previous_device_count: previous, new_device_count: new}) do
    "(#{previous - new} fewer than before)"
  end
end
