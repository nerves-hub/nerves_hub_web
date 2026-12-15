defmodule NervesHubWeb.Live.ScriptRuns.New do
  @moduledoc """
  The form for starting a script run. Code is typed or copied from a support
  script; either way the run stores its own copy.
  """

  use NervesHubWeb, :live_view

  alias NervesHub.Devices
  alias NervesHub.ManagedDeployments
  alias NervesHub.ScriptRunners
  alias NervesHub.ScriptRunners.ScriptRunner
  alias NervesHub.Scripts
  alias NervesHub.Scripts.Script
  alias NervesHubWeb.Components.ScriptRuns
  alias NervesHubWeb.Mounts.RequireEveryDevice

  # Runs target devices by filter, so this needs access to every device.
  on_mount(RequireEveryDevice)

  # Matches `ScriptRunner.max_identifiers/0` at about 100 bytes an identifier.
  @max_csv_bytes 2_000_000
  @max_identifiers ScriptRunner.max_identifiers()

  # Unmatched identifiers named in the flash before falling back to a count.
  @unmatched_named_limit 10

  @impl Phoenix.LiveView
  @decorate requires_permission(:"script_runner:create")
  # A run's script is free text, so starting one also takes writing scripts.
  @decorate requires_permission(:"support_script:create")
  def mount(_params, _session, %{assigns: %{current_scope: scope}} = socket) do
    socket
    |> page_title("Run a Script - #{scope.product.name}")
    |> sidebar_tab(:support_scripts)
    |> assign(:scripts, Scripts.all_by_product(scope.product))
    |> assign(:deployment_groups, ManagedDeployments.get_deployment_groups_by_product(scope.product))
    |> assign(:identifier_source, :typed)
    |> assign(:group_query, "")
    |> assign(:csv_identifiers, [])
    |> assign(:csv_filename, nil)
    |> allow_upload(:identifiers_csv,
      accept: ~w(.csv),
      max_entries: 1,
      max_file_size: @max_csv_bytes,
      auto_upload: true,
      progress: &handle_progress/3
    )
    |> assign_form(%{})
    |> ok()
  end

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def handle_event("validate", %{"script_runner" => params} = form_params, socket) do
    socket
    |> assign(:group_query, Map.get(form_params, "group_query", socket.assigns.group_query))
    |> drop_rejected_csv()
    |> assign_form(params)
    |> noreply()
  end

  # Switching between typing and uploading clears the other side's identifiers.
  @decorate requires_membership()
  def handle_event("identifier-source", %{"identifier_source" => source}, socket) do
    params = put_in_filter(socket.assigns.params, "identifiers", "")

    socket
    |> assign(:identifier_source, if(source == "csv", do: :csv, else: :typed))
    |> assign(:csv_identifiers, [])
    |> assign(:csv_filename, nil)
    |> assign_form(params)
    |> noreply()
  end

  # Server-side tag suggestions; big products have thousands of tags.
  @decorate requires_membership()
  def handle_event("search-device-tags", %{"query" => query}, %{assigns: %{current_scope: scope}} = socket) do
    {:reply, %{tags: Devices.search_tags_for_product(scope.product, query)}, socket}
  end

  @decorate requires_membership()
  def handle_event("remove-csv", _params, socket) do
    socket
    |> assign(:csv_identifiers, [])
    |> assign(:csv_filename, nil)
    |> assign_form(socket.assigns.params)
    |> noreply()
  end

  # Removes the identifiers that matched no device.
  @decorate requires_membership()
  def handle_event("remove-unmatched", _params, %{assigns: %{target_summary: %{unmatched: unmatched}}} = socket) do
    remaining =
      socket.assigns.params
      |> get_in(["filter", "identifiers"])
      |> ScriptRunner.parse_identifiers()
      |> Kernel.--(unmatched)
      |> Enum.join("\n")

    socket
    |> assign_form(put_in_filter(socket.assigns.params, "identifiers", remaining))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("remove-unmatched", _params, socket), do: noreply(socket)

  # Fills code, language and (if blank) name from a support script.
  # `phx-change` on the picker sends only that input, so the rest comes from the
  # params `assign_form/2` kept.
  @decorate requires_membership()
  def handle_event("copy-script", %{"script_id" => script_id}, socket) do
    case Enum.find(socket.assigns.scripts, &(to_string(&1.id) == script_id)) do
      nil ->
        socket
        |> assign(:copied_script_id, "")
        |> noreply()

      script ->
        params =
          socket.assigns.params
          |> Map.put("text", script.text)
          |> Map.put("language", to_string(script.language))
          |> Map.update("name", script.name, fn
            "" -> script.name
            name -> name
          end)

        socket
        |> assign(:copied_script_id, script_id)
        |> assign_form(params)
        |> noreply()
    end
  end

  @decorate requires_permission(:"script_runner:create")
  # A run's script is free text, so starting one also takes writing scripts.
  @decorate requires_permission(:"support_script:create")
  def handle_event("create-run", %{"script_runner" => params}, %{assigns: %{current_scope: scope}} = socket) do
    params =
      params
      |> drop_blank_group_ids()
      |> merge_csv_identifiers(socket.assigns)

    case ScriptRunners.create(scope, scope.user, params) do
      {:ok, runner, unmatched} ->
        socket
        |> put_flash(:info, "Running “#{runner.name}” on #{ScriptRuns.devices(runner.device_count)}.")
        |> maybe_warn_unmatched(unmatched)
        |> push_navigate(to: ~p"/org/#{scope.org}/#{scope.product}/scripts/runs")
        |> noreply()

      # Valid filter, no devices: not a field error.
      {:error, :no_devices} ->
        socket
        |> put_flash(:error, "No devices matched the filter, so there is nothing to run.")
        |> assign_form(params)
        |> noreply()

      {:error, :too_many_active_runs} ->
        socket
        |> put_flash(:error, ScriptRuns.too_many_active_runs_message())
        |> assign_form(params)
        |> noreply()

      {:error, changeset} ->
        socket
        |> put_flash(:error, "There was an error starting the Script Run.")
        |> assign(:form, to_form(changeset))
        |> noreply()
    end
  end

  @doc false
  @decorate requires_membership()
  def handle_progress(:identifiers_csv, %{done?: true} = entry, socket) do
    result =
      consume_uploaded_entry(socket, entry, fn %{path: path} ->
        {:ok, Devices.parse_identifier_csv(path)}
      end)

    case result do
      {:error, :invalid_csv} ->
        socket
        |> put_flash(:error, "CSV must have a single 'identifier' column header")
        |> noreply()

      {:ok, []} ->
        socket
        |> put_flash(:error, "CSV contained no identifier values")
        |> noreply()

      # Refused before it is held in the socket and queried on every change.
      {:ok, identifiers} when length(identifiers) > @max_identifiers ->
        socket
        |> put_flash(
          :error,
          "CSV has more than #{ScriptRuns.number(@max_identifiers)} identifiers; use tags or deployment groups for more"
        )
        |> noreply()

      {:ok, identifiers} ->
        socket
        |> assign(:csv_identifiers, identifiers)
        |> assign(:csv_filename, entry.client_name)
        |> assign_form(socket.assigns.params)
        |> noreply()
    end
  end

  @decorate requires_membership()
  def handle_progress(:identifiers_csv, _entry, socket), do: noreply(socket)

  # A file LiveView refused (too big, or not a CSV) would otherwise sit in the
  # upload silently, blocking another.
  defp drop_rejected_csv(socket) do
    upload = socket.assigns.uploads.identifiers_csv

    case Enum.find(upload.entries, &(!&1.valid?)) do
      nil ->
        socket

      entry ->
        socket
        |> put_flash(:error, csv_upload_error(upload_errors(upload, entry)))
        |> cancel_upload(:identifiers_csv, entry.ref)
    end
  end

  defp csv_upload_error([:too_large | _]), do: "CSV must be under #{div(@max_csv_bytes, 1_000_000)} MB"
  defp csv_upload_error([:not_accepted | _]), do: "Only .csv files can be uploaded"
  defp csv_upload_error(_other), do: "The CSV couldn't be uploaded"

  # The upload can't be nested in the main form, so its identifiers are held in
  # the socket and merged into the params here.
  defp merge_csv_identifiers(params, %{identifier_source: :csv, csv_identifiers: identifiers}) do
    put_in_filter(params, "identifiers", identifiers)
  end

  defp merge_csv_identifiers(params, _typed), do: params

  defp put_in_filter(params, key, value) do
    Map.update(params, "filter", %{key => value}, &Map.put(&1, key, value))
  end

  defp assign_form(socket, params) do
    scope = socket.assigns.current_scope
    params = drop_blank_group_ids(params)

    changeset = ScriptRunner.create_changeset(scope.product, scope.user, merge_csv_identifiers(params, socket.assigns))
    filter = Ecto.Changeset.get_field(changeset, :filter)
    group_ids = (filter && filter.deployment_group_ids) || []

    socket
    |> assign(:form, to_form(changeset, action: if(params != %{}, do: :validate)))
    |> assign(:filter_type, Ecto.Changeset.get_field(changeset, :filter_type))
    # From the changeset, not the form's raw string.
    |> assign(:language, Ecto.Changeset.get_field(changeset, :language))
    |> assign(:tags, (filter && filter.tags) || [])
    # Worked out once here rather than for every row of the checklist.
    |> assign(:selected_group_ids, MapSet.new(group_ids))
    |> assign(:groups_chosen, groups_chosen(socket.assigns.deployment_groups, group_ids))
    |> assign(:target_summary, target_summary(scope.product, changeset))
    # Kept for `copy-script`, whose `phx-change` sends only one input.
    |> assign(:params, params)
    |> assign_new(:copied_script_id, fn -> "" end)
  end

  # Recounted on each change, once the filter is valid.
  defp target_summary(product, changeset) do
    filter_type = Ecto.Changeset.get_field(changeset, :filter_type)

    if filter_type && !Keyword.has_key?(changeset.errors, :filter) do
      ScriptRunners.target_summary(product, filter_type, Ecto.Changeset.get_field(changeset, :filter))
    end
  end

  # The checklist's hidden empty value lets unchecking the last box clear the
  # field; drop it before casting.
  defp drop_blank_group_ids(%{"filter" => %{"deployment_group_ids" => ids} = filter} = params) when is_list(ids) do
    Map.put(params, "filter", Map.put(filter, "deployment_group_ids", Enum.reject(ids, &(&1 == ""))))
  end

  defp drop_blank_group_ids(params), do: params

  # Filtering only hides rows; ticked groups stay in the form.
  defp group_shown?(_group, ""), do: true

  defp group_shown?(group, query) do
    String.contains?(String.downcase(group.name), String.downcase(String.trim(query)))
  end

  # Shown under the checklist once a group is ticked.
  defp groups_chosen(deployment_groups, group_ids) do
    case group_ids do
      [] ->
        nil

      ids ->
        devices =
          deployment_groups
          |> Enum.filter(&(&1.id in ids))
          |> Enum.sum_by(&(&1.device_count || 0))

        "#{length(ids)} #{if length(ids) == 1, do: "group", else: "groups"} chosen · #{ScriptRuns.devices(devices)}"
    end
  end

  defp target_count(nil), do: 0
  defp target_count(%{device_count: count}), do: count

  defp targeting_hint(nil), do: "Choose devices in section 2."
  defp targeting_hint(:tags), do: "Add tags and choose which devices match."
  defp targeting_hint(:identifiers), do: "Add device identifiers."
  defp targeting_hint(:deployment_groups), do: "Choose at least one deployment group."

  defp targeted_by(nil, _form, _summary), do: "Not chosen"

  defp targeted_by(:tags, form, _summary) do
    case Ecto.Changeset.get_field(form.source, :filter) do
      %{tag_operator: :and} -> "Tags, every tag"
      %{tag_operator: :or} -> "Tags, any tag"
      _unchosen -> "Tags"
    end
  end

  defp targeted_by(:identifiers, form, summary) do
    case Ecto.Changeset.get_field(form.source, :filter) do
      %{identifiers: [_ | _] = identifiers} ->
        named = ScriptRuns.number(length(identifiers)) <> " " <> identifiers(length(identifiers))

        case summary do
          %{unmatched: [_ | _] = unmatched} -> "#{named}, #{ScriptRuns.number(length(unmatched))} unmatched"
          _all_matched -> named
        end

      _none ->
        "Device identifiers"
    end
  end

  defp targeted_by(:deployment_groups, form, _summary) do
    case Ecto.Changeset.get_field(form.source, :filter) do
      %{deployment_group_ids: [_ | _] = ids} ->
        "#{length(ids)} deployment #{if length(ids) == 1, do: "group", else: "groups"}"

      _none ->
        "Deployment groups"
    end
  end

  defp copied_script(_scripts, ""), do: nil

  defp copied_script(scripts, id) do
    case Enum.find(scripts, &(to_string(&1.id) == id)) do
      nil -> nil
      script -> script.name
    end
  end

  defp identifier_total(params) do
    params
    |> get_in(["filter", "identifiers"])
    |> ScriptRunner.parse_identifiers()
    |> case do
      [] -> ""
      identifiers -> " #{ScriptRuns.number(length(identifiers))} #{identifiers(length(identifiers))}."
    end
  end

  # Two matching and one non-matching example device, from the typed tags.
  defp tag_examples(_operator, []), do: []

  defp tag_examples(:and, [only]), do: [{[only], true}, {[only, "other-tag"], true}, {["other-tag"], false}]
  defp tag_examples(:and, [first | _] = tags), do: [{tags, true}, {tags ++ ["other-tag"], true}, {[first], false}]

  defp tag_examples(:or, [only]), do: [{[only], true}, {[only, "other-tag"], true}, {["other-tag"], false}]
  defp tag_examples(:or, [first | _] = tags), do: [{tags, true}, {[first], true}, {["other-tag"], false}]

  attr(:operator, :atom, required: true)
  attr(:tags, :list, required: true)

  # A tag operator's meaning, phrased with the typed tags.
  defp tag_description(%{tags: []} = assigns) do
    ~H"{ScriptRunner.tag_operator_description(@operator)}"
  end

  defp tag_description(%{operator: :and, tags: [_only]} = assigns) do
    ~H"""
    A device needs <.tag_name :for={tag <- @tags} tag={tag} />. Other tags on the device don't matter.
    """
  end

  defp tag_description(%{operator: :and, tags: [_first, _second]} = assigns) do
    ~H"""
    A device needs both <.tag_names tags={@tags} joiner="and" />. Other tags on the device don't matter.
    """
  end

  defp tag_description(%{operator: :and} = assigns) do
    ~H"""
    A device needs every one of <.tag_names tags={@tags} joiner="and" />. Other tags on the device don't matter.
    """
  end

  defp tag_description(%{operator: :or, tags: [_only]} = assigns) do
    ~H"""
    A device needs <.tag_name :for={tag <- @tags} tag={tag} />.
    """
  end

  defp tag_description(%{operator: :or} = assigns) do
    ~H"""
    A device needs <.tag_names tags={@tags} joiner="or" />. One is enough.
    """
  end

  attr(:tags, :list, required: true)
  attr(:joiner, :string, required: true)

  # "a, b and c".
  defp tag_names(assigns) do
    {init, [last]} = Enum.split(assigns.tags, -1)
    assigns = assign(assigns, init: init, last: last)

    ~H"""
    <%= for {tag, index} <- Enum.with_index(@init) do %>
      <span :if={index > 0}>, </span><.tag_name tag={tag} />
    <% end %>
    {@joiner} <.tag_name tag={@last} />
    """
  end

  attr(:tag, :string, required: true)

  defp tag_name(assigns) do
    ~H|<span class="text-content-body">{@tag}</span>|
  end

  # Filter errors attach to the embed as a whole, so `inputs_for` can't show
  # them. Shown only after submit.
  defp filter_errors(%{source: %Ecto.Changeset{action: :insert} = changeset}) do
    for {:filter, {message, _opts}} <- changeset.errors, do: message
  end

  defp filter_errors(_form), do: []

  defp maybe_warn_unmatched(socket, []), do: socket

  # `:notice`: the flash group renders only `:notice`, `:info` and `:error`.
  # Names at most `@unmatched_named_limit`, since flashes live in the 4KB session
  # cookie.
  defp maybe_warn_unmatched(socket, unmatched) do
    count = length(unmatched)
    named = Enum.take(unmatched, @unmatched_named_limit)

    message =
      case count - length(named) do
        0 -> "#{count} #{identifiers(count)} matched no device: #{Enum.join(named, ", ")}"
        rest -> "#{count} #{identifiers(count)} matched no device: #{Enum.join(named, ", ")} and #{rest} more"
      end

    put_flash(socket, :notice, message)
  end

  defp identifiers(1), do: "identifier"
  defp identifiers(_many), do: "identifiers"

  # A string while editing, an atom from the struct.
  defp syntax_hint(language) when language in [:shell, "shell"] do
    "Make sure this is valid shell and will not crash the device"
  end

  defp syntax_hint(_elixir) do
    "Make sure this is valid Elixir and will not crash the device"
  end
end
