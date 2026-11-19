defmodule NervesHubWeb.Live.ScriptRuns.Show do
  @moduledoc """
  One run: what it ran, which devices it chose, and what each of them said.

  The device results are paginated, searchable by identifier and sortable, the
  same way the listings are. A run can be tens of thousands of devices wide, so
  nothing here loads the whole result set — including the live updates, which
  refresh the status counts (one grouped query) and leave the visible page of rows
  where the operator put it.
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

  # A run targets a product's devices by filter, not one device at a time.
  on_mount(RequireEveryDevice)

  # The most often the status counts are recounted while devices report. See the
  # `:device_finished` handlers.
  @status_counts_interval to_timeout(second: 1)

  @default_page 1
  @default_page_size 25

  @default_pagination %{
    page_number: @default_page,
    page_size: @default_page_size,
    page_sizes: [25, 50, 100],
    total_pages: 0
  }

  @pagination_types %{
    page_number: :integer,
    page_size: :integer,
    page_sizes: {:array, :integer},
    total_pages: :integer
  }

  # Identifier ascending: the one column a person scans, and the order they would
  # look a device up in.
  @default_sorting %{sort_direction: "asc", sort: "identifier"}
  @sort_types %{sort_direction: :string, sort: :string}

  @default_filters %{identifier: "", status: ""}
  @filter_types %{identifier: :string, status: :string}

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def mount(%{"script_run_id" => id}, _session, %{assigns: %{current_scope: scope}} = socket) do
    run = ScriptRunners.get_by_id!(scope, id)

    if connected?(socket) do
      :ok = ScriptRunners.subscribe(run)
    end

    socket
    |> page_title("#{run.name} - #{scope.product.name}")
    # Shares the sidebar entry with the scripts listing, like the runs index.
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
  @decorate requires_membership()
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
  @decorate requires_membership()
  def handle_event("paginate", %{"page" => page_num}, socket) do
    socket
    |> push_patch(to: self_path(socket, %{"page_number" => page_num}))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("set-paginate-opts", %{"page-size" => page_size}, socket) do
    socket
    |> push_patch(to: self_path(socket, %{"page_size" => page_size, "page_number" => 1}))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("update-filters", params, %{assigns: %{paginate_opts: paginate_opts}} = socket) do
    page_params = %{"page_number" => @default_page, "page_size" => paginate_opts.page_size}

    socket
    |> push_patch(to: self_path(socket, Map.merge(params, page_params)))
    |> noreply()
  end

  # Clicking the column already sorted reverses it.
  @decorate requires_membership()
  def handle_event("sort", %{"sort" => value}, %{assigns: %{current_sort: value}} = socket) do
    sort_direction = if socket.assigns.sort_direction == "desc", do: "asc", else: "desc"

    socket
    |> push_patch(to: self_path(socket, %{sort_direction: sort_direction, sort: value}))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("sort", %{"sort" => value}, socket) do
    socket
    |> push_patch(to: self_path(socket, %{sort_direction: "asc", sort: value}))
    |> noreply()
  end

  # Output is often long and sometimes many lines, so it is revealed a row at a
  # time rather than given a column. Clicking the open row closes it.
  @decorate requires_membership()
  def handle_event("toggle-output", %{"id" => id}, socket) do
    # The browser sends the value as a string; a test pushing the event directly
    # sends whatever it was given.
    id = if is_binary(id), do: String.to_integer(id), else: id
    expanded = if socket.assigns.expanded_device_id != id, do: id

    # The page's rows carry no output (see `ScriptRunners.filter_devices/2`), so
    # the opened row's is read on its own.
    output = if expanded, do: ScriptRunners.device_output(socket.assigns.script_run, expanded)

    socket
    |> assign(:expanded_device_id, expanded)
    |> assign(:expanded_output, output)
    |> noreply()
  end

  # A rerun is a new run with the same settings, and the fleet moves between runs,
  # so what it would target is resolved and shown before anything is created.
  @decorate requires_permission(:"script_runner:create")
  def handle_event("preview-rerun", _params, %{assigns: %{current_scope: scope}} = socket) do
    run = socket.assigns.script_run

    socket
    |> assign(:rerun_preview, ScriptRunners.rerun_preview(scope, run))
    |> assign(:rerun_name, ScriptRunners.copy_name(scope.product, run.name))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("cancel-rerun", _params, socket) do
    socket
    |> assign(:rerun_preview, nil)
    |> assign(:rerun_name, nil)
    |> noreply()
  end

  @decorate requires_permission(:"script_runner:create")
  def handle_event("rerun", _params, %{assigns: %{current_scope: scope}} = socket) do
    case ScriptRunners.rerun(scope, scope.user, socket.assigns.script_run) do
      {:ok, run, _unmatched} ->
        socket
        |> put_flash(:info, "Running “#{run.name}” on #{run.device_count} #{devices(run.device_count)}.")
        |> push_navigate(to: ~p"/org/#{scope.org}/#{scope.product}/scripts/runs/#{run.id}")
        |> noreply()

      {:error, :no_devices} ->
        socket
        |> assign(:rerun_preview, nil)
        |> put_flash(:error, "No devices match the filter any more, so there is nothing to run.")
        |> noreply()

      # The button is only shown once the run is done, so this is an event sent by
      # hand.
      {:error, :not_completed} ->
        socket
        |> assign(:rerun_preview, nil)
        |> put_flash(:error, "A run can only be rerun once it has finished.")
        |> noreply()

      {:error, _changeset} ->
        socket
        |> assign(:rerun_preview, nil)
        |> put_flash(:error, "There was an error starting the Script Run.")
        |> noreply()
    end
  end

  # The description is operator commentary rather than a record of the run, so it
  # stays editable. Edited in place in the Details card rather than on a page of its
  # own: it is one field, and the rest of what it annotates is right there.
  @decorate requires_permission(:"script_runner:update")
  def handle_event("edit-description", _params, socket) do
    socket
    |> assign(:editing_description?, true)
    |> assign(:description_form, description_form(socket.assigns.script_run))
    |> noreply()
  end

  @decorate requires_membership()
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

      # A run's description is required, so clearing it is refused and the form
      # stays open to say why.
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

  @decorate requires_membership()
  def handle_event("cancel-delete", _params, socket) do
    socket
    |> assign(:confirming_delete?, false)
    |> noreply()
  end

  # Deleting a run takes its devices' output with it, which is the whole record of
  # what the fleet said, so it is confirmed in a dialog before it gets here.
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

  # Only the counts are refreshed as devices report. Reloading the visible page of
  # rows on every device would re-query a paginated table once per device, and a
  # run can be tens of thousands of devices wide.
  #
  # Even the counts are recounted at most once per `@status_counts_interval`. Each
  # recount reads every row in the run, and offline devices finish a dispatch pass
  # (up to 500 of them) within about a second. Recounting per event, a 50k-device
  # run's page managed only about 85 events a second, fell behind each pass, and
  # kept a database connection about 90% busy for every person watching. The
  # first event in a quiet spell recounts straight away, so a small run updates as
  # fast as it did before; the rest of a burst is folded into one recount when the
  # interval ends.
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

  # The interval is over. Recount if anything reported during it, which starts
  # another interval; otherwise the next event recounts straight away.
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

  # The run's own status changed, which the header shows.
  def handle_info({:script_runner, event, _payload}, socket) when event in [:started, :finished] do
    run = ScriptRunners.get_by_id!(socket.assigns.current_scope, socket.assigns.script_run.id)

    socket
    |> assign(:script_run, run)
    |> assign(:status_counts, ScriptRunners.status_counts(run))
    |> noreply()
  end

  def handle_info(_message, socket), do: noreply(socket)

  # Recounts now and opens an interval during which further device events only
  # mark the counts stale. See the `:device_finished` handlers.
  defp refresh_status_counts(socket) do
    _ = Process.send_after(self(), :refresh_status_counts, @status_counts_interval)

    socket
    |> assign(:status_counts, ScriptRunners.status_counts(socket.assigns.script_run))
    |> assign(:status_counts_throttled?, true)
    |> assign(:status_counts_stale?, false)
  end

  # The groups a `:deployment_groups` run targeted, so the page can name them
  # rather than only count them. The run stores ids, and a group can be renamed or
  # deleted after the run, so this is a lookup rather than a snapshot: a group that
  # no longer exists simply drops out, and the stored count still tells the
  # operator how many were chosen.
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

  defp pagination_changes(params) do
    Ecto.Changeset.cast({@default_pagination, @pagination_types}, params, Map.keys(@default_pagination)).changes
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

  # The device filter chips: every device, then each status the run has devices
  # at, with the count each would show.
  defp status_chips(counts) do
    [{"", "All", ScriptRuns.total_count(counts)}] ++
      for status <- ScriptRuns.present_statuses(counts) ++ unfinished_statuses(counts) do
        {to_string(status), ScriptRunnerDevice.status_label(status), Map.get(counts, status, 0)}
      end
  end

  defp unfinished_statuses(counts) do
    for status <- [:running, :pending], Map.get(counts, status, 0) > 0, do: status
  end

  # The line a row shows in its Output column: what the device said, or why it
  # said nothing.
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

  # Under the table: how much of the run the rows on screen are, so a filtered
  # page says what it was filtered to.
  defp results_summary(pager, %{status: "", identifier: ""}, counts) do
    "#{ScriptRuns.number(pager.total_count)} of #{ScriptRuns.devices(ScriptRuns.total_count(counts))}"
  end

  defp results_summary(pager, %{status: ""}, counts) do
    "#{ScriptRuns.number(pager.total_count)} of #{ScriptRuns.devices(ScriptRuns.total_count(counts))} match"
  end

  # The status comes from the URL, so it is matched against the known statuses
  # rather than turned into an atom: an unknown one is ignored by the filter, and
  # is summed up the same way as no status at all.
  defp results_summary(pager, %{status: status} = filters, counts) do
    case Enum.find(ScriptRunnerDevice.statuses(), &(to_string(&1) == status)) do
      nil ->
        results_summary(pager, %{filters | status: ""}, counts)

      status ->
        label = status |> ScriptRunnerDevice.status_label() |> String.downcase()
        "#{ScriptRuns.number(pager.total_count)} of #{ScriptRuns.number(Map.get(counts, status, 0))} #{label}"
    end
  end

  # The outcome of every device, for the delete dialog to say what is about to go.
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

  # Finishes "Matches devices with", beside the tags themselves.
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

  defp devices(1), do: "device"
  defp devices(_many), do: "devices"

  # A description the operator cleared comes back as "" rather than nil, and both
  # mean the same thing on the page.
  defp present?(nil), do: false
  defp present?(""), do: false
  defp present?(_value), do: true

  defp identifiers(1), do: "identifier"
  defp identifiers(_many), do: "identifiers"

  # How the rerun's target set compares with the original's, since the two counts
  # on their own leave the reader to subtract.
  defp target_difference(%{previous_device_count: same, new_device_count: same}), do: "(unchanged)"

  defp target_difference(%{previous_device_count: previous, new_device_count: new}) when new > previous do
    "(#{new - previous} more than before)"
  end

  defp target_difference(%{previous_device_count: previous, new_device_count: new}) do
    "(#{previous - new} fewer than before)"
  end
end
