defmodule NervesHubWeb.Live.ScriptRuns.New do
  @moduledoc """
  The form for starting a bulk script run.

  Shaped like the support script form, with a second section for choosing the
  devices. The code itself can be typed here or copied from a support script;
  either way what is submitted is a snapshot, so later edits to the script it
  came from do not change what this run recorded.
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

  # A run targets a product's devices by filter, not one device at a time.
  on_mount(RequireEveryDevice)

  # How many unmatched identifiers the flash names before falling back to a count.
  @unmatched_named_limit 10

  @impl Phoenix.LiveView
  @decorate requires_permission(:"script_runner:create")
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
    |> allow_upload(:identifiers_csv, accept: ~w(.csv), max_entries: 1, auto_upload: true, progress: &handle_progress/3)
    |> assign_form(%{})
    |> ok()
  end

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def handle_event("validate", %{"script_runner" => params} = form_params, socket) do
    socket
    |> assign(:group_query, Map.get(form_params, "group_query", socket.assigns.group_query))
    |> assign_form(params)
    |> noreply()
  end

  # Typing and uploading are alternatives rather than two halves of one list, so
  # switching drops whatever the other side held. Leaving it behind would mean
  # submitting identifiers that are no longer on screen.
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

  # The tag input asks for matches as the operator types rather than being handed
  # every tag up front: a big product has thousands of device tags.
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

  # Drops the typed identifiers the summary found no device for, so what is left
  # is what the run would target.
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

  # Copying a support script fills in the fields it can and leaves them editable;
  # the name is only taken when the operator has not already given the run one of
  # its own.
  #
  # `phx-change` on the picker sends that one input rather than the whole form, so
  # the fields already filled in come from the last params the form sent, which
  # `assign_form/2` keeps.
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
  def handle_event("create-run", %{"script_runner" => params}, %{assigns: %{current_scope: scope}} = socket) do
    params =
      params
      |> drop_blank_group_ids()
      |> merge_csv_identifiers(socket.assigns)

    case ScriptRunners.create(scope, scope.user, params) do
      {:ok, runner, unmatched} ->
        socket
        |> put_flash(:info, "Running “#{runner.name}” on #{runner.device_count} #{devices(runner.device_count)}.")
        |> maybe_warn_unmatched(unmatched)
        |> push_navigate(to: ~p"/org/#{scope.org}/#{scope.product}/scripts/runs")
        |> noreply()

      # Not a changeset error -- the filter is valid, it just selected nothing --
      # so there is no field to hang it on.
      {:error, :no_devices} ->
        socket
        |> put_flash(:error, "No devices matched the filter, so there is nothing to run.")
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

  # The upload cannot sit inside the main form -- nested forms are not valid HTML
  # -- so the identifiers it read are held in the socket and put into the params on
  # the way to the changeset.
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

    socket
    |> assign(:form, to_form(changeset, action: if(params != %{}, do: :validate)))
    |> assign(:filter_type, Ecto.Changeset.get_field(changeset, :filter_type))
    # Read back from the changeset rather than the form, which holds the string
    # the browser sent.
    |> assign(:language, Ecto.Changeset.get_field(changeset, :language))
    |> assign(:tags, (filter && filter.tags) || [])
    |> assign(:target_summary, target_summary(scope.product, changeset))
    # Kept because `phx-change` on a single input sends only that input; the
    # script picker needs the rest of the form to merge into.
    |> assign(:params, params)
    |> assign_new(:copied_script_id, fn -> "" end)
  end

  # What the chosen devices come to, recounted as the form changes. Only once the
  # filter is complete -- a tags filter with no operator chosen selects nothing
  # yet, rather than everything.
  defp target_summary(product, changeset) do
    filter_type = Ecto.Changeset.get_field(changeset, :filter_type)

    if filter_type && !Keyword.has_key?(changeset.errors, :filter) do
      ScriptRunners.target_summary(product, filter_type, Ecto.Changeset.get_field(changeset, :filter))
    end
  end

  # The group checklist sends an empty value alongside the boxes, so unchecking
  # the last one still clears the field. It is not an id, so it goes before the
  # changeset casts the list.
  defp drop_blank_group_ids(%{"filter" => %{"deployment_group_ids" => ids} = filter} = params) when is_list(ids) do
    Map.put(params, "filter", Map.put(filter, "deployment_group_ids", Enum.reject(ids, &(&1 == ""))))
  end

  defp drop_blank_group_ids(params), do: params

  defp selected_group_ids(filter) do
    (filter[:deployment_group_ids].value || [])
    |> List.wrap()
    |> Enum.reject(&(&1 in ["", nil]))
    |> Enum.map(fn
      id when is_binary(id) -> String.to_integer(id)
      id -> id
    end)
  end

  # The group filter only hides rows: a ticked group that is filtered out keeps its
  # checkbox in the form, so narrowing the list never drops it from the run.
  defp group_shown?(_group, ""), do: true

  defp group_shown?(group, query) do
    String.contains?(String.downcase(group.name), String.downcase(String.trim(query)))
  end

  # Under the checklist, once a group is ticked: how many, and the devices they
  # hold between them.
  defp groups_chosen(deployment_groups, filter) do
    case selected_group_ids(filter) do
      [] ->
        nil

      ids ->
        devices =
          deployment_groups
          |> Enum.filter(&(&1.id in ids))
          |> Enum.map(&(&1.device_count || 0))
          |> Enum.sum()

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

  # Three devices, two that match and one that does not, built from the tags the
  # operator typed, so each choice is shown with their own tags rather than
  # described in the abstract.
  defp tag_examples(_operator, []), do: []

  defp tag_examples(:and, [only]), do: [{[only], true}, {[only, "other-tag"], true}, {["other-tag"], false}]
  defp tag_examples(:and, [first | _] = tags), do: [{tags, true}, {tags ++ ["other-tag"], true}, {[first], false}]

  defp tag_examples(:or, [only]), do: [{[only], true}, {[only, "other-tag"], true}, {["other-tag"], false}]
  defp tag_examples(:or, [first | _] = tags), do: [{tags, true}, {[first], true}, {["other-tag"], false}]

  attr(:operator, :atom, required: true)
  attr(:tags, :list, required: true)

  # What a tag operator selects, named with the tags typed so far, so the choice
  # reads as a sentence about this run. Before any tag is typed it falls back to
  # the general description.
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

  # "a, b and c", with each tag set apart from the sentence around it.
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

  # Which filter values are required is decided by `filter_type`, so the
  # changeset hangs those errors on the embed as a whole rather than on one of its
  # fields, and `inputs_for` has nowhere to render them. They are surfaced only
  # once a run has actually been submitted -- while the form is still being filled
  # in, "at least one tag is required" is not yet news.
  defp filter_errors(%{source: %Ecto.Changeset{action: :insert} = changeset}) do
    for {:filter, {message, _opts}} <- changeset.errors, do: message
  end

  defp filter_errors(_form), do: []

  defp maybe_warn_unmatched(socket, []), do: socket

  # `:notice` rather than `:warning`: the flash group only renders `:notice`,
  # `:info` and `:error`, and this sits alongside the success flash.
  #
  # Only the first few are named. A flash goes into the session cookie, which
  # browsers cap at 4KB, and a CSV of mostly-unknown identifiers would otherwise
  # put every one of them in there -- 8,000 of them measured 147KB. The rest are
  # not shown anywhere: unmatched identifiers are not stored with the run, and its
  # page only counts the identifiers it was given.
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

  defp devices(1), do: "device"
  defp devices(_many), do: "devices"

  defp identifiers(1), do: "identifier"
  defp identifiers(_many), do: "identifiers"

  # The form posts the language as a string while it is being edited, and as an
  # atom when it comes back from the struct.
  defp syntax_hint(language) when language in [:shell, "shell"] do
    "Make sure this is valid shell and will not crash the device"
  end

  defp syntax_hint(_elixir) do
    "Make sure this is valid Elixir and will not crash the device"
  end
end
