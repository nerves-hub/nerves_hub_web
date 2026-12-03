defmodule NervesHubWeb.Components.ComponentArtifactUpload do
  @moduledoc """
  The dialog a component artifact is uploaded in: a version of one thing a
  component model holds.

  It opens on a file picker. The file goes up as soon as it's picked and
  `NervesHub.ComponentArtifacts.inspect_file/2` reads it, so the dialog shows
  what's in it (a Zigbee OTA file's header, a UF2 file's family) and suggests
  the version before anything is stored. `models` are the models it can be
  for: a model's page passes just its own, and the Components page passes
  every model, which the dialog narrows to those the file can be for
  (`ComponentArtifacts.matching_models/2`, by a Zigbee OTA file's
  manufacturer or a UF2 file's chip), asking which when more than one is
  left. Saving stores it with `ComponentArtifacts.create/6` and opens the
  model's page, where the new version is listed. A file it refuses or lets
  go of is removed at once, and a page that shows the dialog calls
  `discard_closed_uploads/0` as it closes.
  """
  use NervesHubWeb, :live_component

  import NervesHubWeb.Components.ComponentPages, only: [model_path: 2]
  import NervesHubWeb.Components.Fleet, only: [delimited: 1, count_noun: 3]
  import NervesHubWeb.Components.ProductList, only: [format_megabytes: 1, short_uuid: 1]

  alias NervesHub.ComponentArtifacts
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentArtifacts.UF2
  alias NervesHub.Devices.Components
  alias NervesHub.Devices.DeviceComponent
  alias NervesHubWeb.Components.DeploymentGroups
  alias NervesHubWeb.Components.Dialog
  alias NervesHubWeb.CoreComponents
  alias Phoenix.HTML.FormField

  @dialog "upload-component-artifact"

  @doc """
  Removes the files picked in a dialog that has just closed.

  A picked file is a temporary file the page's process holds until the page
  exits, and closing the dialog doesn't end the page, so a page calls this
  as the dialog closes. It removes every temporary file the process holds,
  which on a page with this dialog are only the dialog's. Never call it
  while rendering the page before it connects: that runs in the request's
  process, and in a test that's the test's own.
  """
  @spec discard_closed_uploads() :: :ok
  def discard_closed_uploads() do
    _ = Briefly.cleanup()
    :ok
  end

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    socket
    |> assign(assigns)
    |> assign_new(:file, fn -> nil end)
    |> assign_new(:path, fn -> nil end)
    |> assign_new(:file_error, fn -> nil end)
    |> assign_new(:candidates, fn -> [] end)
    |> assign_new(:model_index, fn -> 0 end)
    |> assign_new(:keys, fn -> [] end)
    |> assign_new(:running, fn -> %{} end)
    |> assign_new(:form, fn -> nil end)
    |> assign_new(:save_error, fn -> nil end)
    |> allow_artifact_upload()
    |> ok()
  end

  # Only a member who may upload gets an upload configured, so nobody else's
  # browser can send a file at all. Configured once: an update while a file
  # is halfway up would drop it.
  defp allow_artifact_upload(socket) do
    cond do
      Map.has_key?(socket.assigns[:uploads] || %{}, :artifact) ->
        socket

      authorized?(:"component_artifact:upload", socket.assigns.current_scope) ->
        allow_upload(socket, :artifact,
          accept: :any,
          max_entries: 1,
          auto_upload: true,
          max_file_size: max_file_size(),
          progress: &handle_progress/3,
          writer: fn _name, _entry, _socket -> {NervesHubWeb.BrieflyUploadWriter, parent: self()} end
        )

      true ->
        socket
    end
  end

  defp max_file_size() do
    Application.get_env(:nerves_hub, NervesHub.Uploads, [])[:max_size]
  end

  # The file goes up as soon as it's picked; `handle_progress/3` takes it
  # from there.
  @impl Phoenix.LiveComponent
  @decorate requires_permission(:"component_artifact:upload")
  def handle_event("validate-file", _params, socket), do: noreply(socket)

  @decorate requires_permission(:"component_artifact:upload")
  def handle_event("choose-another", _params, socket) do
    socket
    |> drop_file()
    |> assign(:file_error, nil)
    |> noreply()
  end

  @decorate requires_permission(:"component_artifact:upload")
  def handle_event("validate", %{"component_artifact" => params} = all, socket) do
    socket
    |> pick_model(all["model"])
    |> assign(:form, form(socket.assigns.file, params, :validate))
    |> noreply()
  end

  @decorate requires_permission(:"component_artifact:upload")
  def handle_event("save", %{"component_artifact" => params} = all, socket) do
    socket = pick_model(socket, all["model"])
    %{current_scope: scope, file: file, path: path} = socket.assigns
    model = selected_model(socket.assigns)

    case ComponentArtifacts.create(scope.product, scope.user, model, file, path, params) do
      {:ok, artifact} ->
        socket
        |> put_flash(:info, "Version #{ComponentArtifact.display_version(artifact)} uploaded.")
        |> push_navigate(to: model_path(scope, artifact))
        |> noreply()

      {:error, %Ecto.Changeset{} = changeset} ->
        socket
        |> assign(:form, to_form(changeset, as: :component_artifact))
        |> noreply()

      {:error, reason} ->
        socket
        |> assign(:save_error, save_error(reason, model))
        |> assign(:form, form(file, params, :validate))
        |> noreply()
    end
  end

  @decorate requires_permission(:"component_artifact:upload")
  def handle_progress(:artifact, entry, socket) do
    if entry.done? do
      [path] = consume_uploaded_entries(socket, :artifact, fn %{path: path}, _entry -> {:ok, path} end)

      # The picker is only hidden while a file is held, so a browser can
      # still send another over it.
      socket
      |> drop_file()
      |> read_file(path, entry.client_name)
      |> noreply()
    else
      noreply(socket)
    end
  end

  # A file it can't use is removed at once, like one it lets go of.
  defp read_file(socket, path, filename) do
    case ComponentArtifacts.inspect_file(path, filename) do
      {:ok, file} ->
        case ComponentArtifacts.matching_models(file, socket.assigns.models) do
          [] ->
            _ = File.rm(path)
            assign(socket, :file_error, no_match_error(file, socket.assigns.models))

          candidates ->
            socket
            |> assign(file: file, path: path, file_error: nil, save_error: nil, candidates: candidates, model_index: 0)
            |> load_model()
            |> then(&assign(&1, :form, form(file, initial_params(&1.assigns), nil)))
        end

      {:error, reason} ->
        _ = File.rm(path)
        assign(socket, :file_error, read_error(reason))
    end
  end

  # Lets go of the file the dialog holds. Briefly would remove it only when
  # the page's process exits, so a member picking file after file in one
  # visit would fill the node's disk.
  defp drop_file(%{assigns: %{path: nil}} = socket), do: socket

  defp drop_file(socket) do
    _ = File.rm(socket.assigns.path)
    assign(socket, file: nil, path: nil, candidates: [], form: nil, save_error: nil)
  end

  defp pick_model(socket, nil), do: socket

  defp pick_model(socket, index) do
    case Integer.parse(index) do
      {index, ""} when index >= 0 and index < length(socket.assigns.candidates) ->
        if index == socket.assigns.model_index,
          do: socket,
          else: socket |> assign(:model_index, index) |> load_model()

      _other ->
        socket
    end
  end

  defp selected_model(%{candidates: candidates, model_index: index}), do: Enum.at(candidates, index)

  # The keys the chosen model's components report, and the versions each
  # runs, for the key picker and the version's hint.
  defp load_model(socket) do
    running = Components.model_versions(socket.assigns.current_scope.product, selected_model(socket.assigns))
    keys = running |> Map.keys() |> then(&["firmware" | &1]) |> Enum.uniq() |> Enum.sort_by(&{&1 != "firmware", &1})

    assign(socket, keys: keys, running: running)
  end

  defp initial_params(assigns) do
    %{
      "key" => assigns.file.suggested_key || "firmware",
      "version" => assigns.file.suggested_version || ""
    }
  end

  defp form(file, params, action) do
    file
    |> ComponentArtifacts.change(params)
    |> Map.put(:action, action)
    |> to_form(as: :component_artifact)
  end

  defp read_error(:empty), do: "That file is empty."
  defp read_error(:not_uf2), do: "It starts as a UF2 file, but its blocks don't add up. It may have been cut short."

  defp read_error(:too_many_families),
    do: "It's a UF2 file whose blocks name more chip families than any real one does, so it can't be read."

  defp read_error(:truncated), do: "It starts as a Zigbee OTA file, but its header is cut short."

  defp read_error(:size_mismatch),
    do: "Its Zigbee OTA header gives a different size from the file's. It may have been cut short."

  defp read_error(_reason), do: "That file couldn't be read. Try again."

  # Why no model can take the file. With one model, it's why that one can't.
  defp no_match_error(file, [model]) do
    {:error, reason} = ComponentArtifacts.check_model(file, model)
    save_error(reason, model)
  end

  defp no_match_error(%{format: :zigbee_ota, details: details}, _models),
    do: "No Zigbee model here is from manufacturer #{details.manufacturer_code}, which this file is for."

  defp no_match_error(%{format: :uf2, details: details}, _models),
    do: "No model here is #{family_names(details.families)}, which this file is for."

  defp no_match_error(_file, _models), do: "No model here can take this file."

  defp save_error(:zigbee_ota_not_zigbee, model),
    do: "A Zigbee OTA file is for a Zigbee model, and #{DeviceComponent.model_label(model)} isn't one."

  defp save_error({:other_manufacturer, code}, model),
    do: "This file is for manufacturer #{code}, and #{DeviceComponent.model_label(model)} is from #{model.vendor}."

  defp save_error(:zigbee_needs_ota, _model), do: "Zigbee nodes are updated with Zigbee OTA files, and this isn't one."

  defp save_error({:other_family, families}, model),
    do: "This file is for #{family_names(families)}, and #{DeviceComponent.model_label(model)} is #{model.model}."

  defp save_error(:unknown_model, model),
    do: "No device reports #{DeviceComponent.model_label(model)} any more, so it can't be updated."

  defp save_error(_reason, _model), do: "The file couldn't be stored. Try again."

  defp family_names(families) do
    families
    |> Enum.map(&(UF2.family_name(&1) || &1))
    |> Enum.uniq()
    |> Enum.join(" or ")
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, :dialog, @dialog)

    ~H"""
    <div>
      <Dialog.form_dialog id={@dialog} title={@title} on_cancel={@on_cancel}>
        <:subtitle>{render_slot(@subtitle)}</:subtitle>

        <%!-- Kept once a file is read, only hidden: the upload's input lives
              here, and removing it would drop the upload's entry. --%>
        <form id="component-artifact-file-form" class={[@file != nil && "hidden"]} phx-change="validate-file" phx-submit="validate-file" phx-target={@myself}>
          <Dialog.form_body>
            <label
              for={@uploads.artifact.ref}
              phx-drop-target={@uploads.artifact.ref}
              class="flex cursor-pointer flex-col items-center gap-2 rounded-card border border-dashed border-line-strong px-6 py-10 text-center hover:bg-surface-muted"
            >
              <span class="lucide-upload size-5 text-content-muted" aria-hidden="true"></span>
              <span class="text-ui/4 font-medium text-content-strong">Choose a file, or drop it here</span>
              <span class="text-xs/4 text-content-muted">{@hint}</span>
            </label>
            <.live_file_input upload={@uploads.artifact} class="sr-only" />

            <div :for={entry <- @uploads.artifact.entries} class="flex flex-col gap-1.5">
              <div class="flex items-center justify-between gap-4 text-xs text-content-muted">
                <span class="truncate font-mono text-content-body">{entry.client_name}</span>
                <span class="font-mono tabular-nums">{entry.progress}%</span>
              </div>
              <div class="h-1 overflow-clip rounded-full bg-surface-muted">
                <div class="h-full bg-primary" style={"width: #{entry.progress}%"}></div>
              </div>
              <DeploymentGroups.field_error :for={error <- upload_errors(@uploads.artifact, entry)}>{upload_error(error)}</DeploymentGroups.field_error>
            </div>

            <DeploymentGroups.field_error :if={@file_error}>
              <span id="component-artifact-file-error">{@file_error}</span>
            </DeploymentGroups.field_error>
          </Dialog.form_body>
          <Dialog.form_footer dialog={@dialog}>
            <.button style="primary" type="submit" disabled><span class="lucide-plus" aria-hidden="true"></span> Upload</.button>
          </Dialog.form_footer>
        </form>

        <.form :let={f} :if={@file != nil} for={@form} id="component-artifact-form" phx-change="validate" phx-submit="save" phx-target={@myself}>
          <Dialog.form_body>
            <.file_card file={@file} myself={@myself} />

            <.file_details file={@file} model={selected_model(assigns)} />

            <div :if={length(@candidates) > 1 or @fixed_model == false} class="flex flex-col gap-2">
              <span class="text-ui/4 font-medium text-content-body">For</span>
              <.model_card :if={length(@candidates) == 1} model={hd(@candidates)} />
              <DeploymentGroups.select_control :if={length(@candidates) > 1} id="component-artifact-model" name="model">
                <option :for={{model, index} <- Enum.with_index(@candidates)} value={index} selected={index == @model_index}>
                  {DeviceComponent.model_label(model)} · {model.vendor}:{model.model}
                </option>
              </DeploymentGroups.select_control>
              <p :if={@file.format == :zigbee_ota} class="text-xs/4 text-content-muted">
                Matched by the manufacturer its header names, {@file.details.manufacturer_code}.
              </p>
            </div>

            <.field :if={@file.format != :zigbee_ota} field={f[:key]} label="What it updates">
              <:help>
                Which of the versions {DeviceComponent.model_label(selected_model(assigns))} reports this file sets.
                <span :if={@file.format == :uf2}>A UF2 file doesn't say, so it's <span class="font-mono">firmware</span> unless you pick another.</span>
              </:help>
              <DeploymentGroups.select_control id={f[:key].id} name={f[:key].name} error={error?(f[:key])} aria-describedby={"#{f[:key].id}-hint"}>
                {Phoenix.HTML.Form.options_for_select(@keys, f[:key].value)}
              </DeploymentGroups.select_control>
            </.field>

            <.field field={f[:version]} label="Version">
              <:help>
                <.version_hint file={@file} key={key_value(f)} running={Map.get(@running, key_value(f), [])} />
              </:help>
              <input
                type="text"
                id={f[:version].id}
                name={f[:version].name}
                value={f[:version].value}
                maxlength={ComponentArtifact.max_version_length()}
                autocomplete="off"
                spellcheck="false"
                aria-describedby={"#{f[:version].id}-hint"}
                class={DeploymentGroups.field_class(error?(f[:version]), "font-mono")}
              />
            </.field>

            <.field field={f[:label]} label="Label" optional>
              <:help>Shown in place of the version wherever this file is listed. An update is still checked against the version.</:help>
              <input
                type="text"
                id={f[:label].id}
                name={f[:label].name}
                value={f[:label].value}
                maxlength={ComponentArtifact.max_label_length()}
                placeholder="Such as a release name"
                autocomplete="off"
                aria-describedby={"#{f[:label].id}-hint"}
                class={DeploymentGroups.field_class(error?(f[:label]))}
              />
            </.field>

            <.field field={f[:notes]} label="Notes" optional>
              <textarea
                id={f[:notes].id}
                name={f[:notes].name}
                rows="2"
                maxlength={ComponentArtifact.max_notes_length()}
                class={DeploymentGroups.textarea_class(error?(f[:notes]))}
              >{Phoenix.HTML.Form.normalize_value("textarea", f[:notes].value)}</textarea>
            </.field>

            <DeploymentGroups.field_error :if={@save_error}>
              <span id="component-artifact-save-error">{@save_error}</span>
            </DeploymentGroups.field_error>
          </Dialog.form_body>
          <Dialog.form_footer dialog={@dialog}>
            <.button style="primary" type="submit" phx-disable-with="Uploading…">
              <span class="lucide-plus" aria-hidden="true"></span> Upload
            </.button>
          </Dialog.form_footer>
        </.form>
      </Dialog.form_dialog>
    </div>
    """
  end

  defp key_value(form), do: form[:key].value || "firmware"

  attr(:file, :map, required: true)
  attr(:myself, :any, required: true)

  defp file_card(assigns) do
    ~H"""
    <div id="component-artifact-file" class="flex items-center gap-3 rounded-card border border-line-default p-3">
      <span class="flex size-9 shrink-0 items-center justify-center rounded-md bg-surface-muted">
        <span class="lucide-file size-4 text-content-muted" aria-hidden="true"></span>
      </span>
      <div class="flex min-w-0 flex-1 flex-col gap-0.5">
        <span class="truncate font-mono text-ui/4 text-content-strong">{@file.filename}</span>
        <span class="truncate text-xs/4 text-content-muted">
          {format_megabytes(@file.size)} · sha256 <span class="font-mono">{short_uuid(@file.sha256)}</span>
        </span>
      </div>
      <span class="flex shrink-0 items-center gap-1.5 text-xs text-content-body">
        <span class="lucide-check--bold size-3.5 text-success" aria-hidden="true"></span> {format_label(@file.format)}
      </span>
      <button
        type="button"
        phx-click="choose-another"
        phx-target={@myself}
        class="shrink-0 cursor-pointer text-xs font-medium text-notice-content hover:underline"
      >
        Change
      </button>
    </div>
    """
  end

  defp format_label(:zigbee_ota), do: "Zigbee OTA file"
  defp format_label(:uf2), do: "UF2 file"
  defp format_label(:binary), do: "File"

  attr(:file, :map, required: true)
  attr(:model, :map, required: true)

  defp file_details(%{file: %{format: :zigbee_ota}} = assigns) do
    ~H"""
    <.details_table title="Read from its header">
      <:row label="Manufacturer">
        <span class="font-mono">{@file.details.manufacturer_code}</span>
        <span :if={@model.vendor_name} class="text-content-muted">{@model.vendor_name}</span>
      </:row>
      <:row label="Image type"><span class="font-mono">0x{@file.details.image_type}</span></:row>
      <:row label="File version"><span class="font-mono">{@file.details.file_version}</span></:row>
      <:row label="Updates">
        <span class="font-mono">firmware</span> <span class="text-content-muted">always, for a Zigbee OTA file</span>
      </:row>
      <:row :if={@file.details.header_string != ""} label="Header string">
        <span class="font-mono">{@file.details.header_string}</span>
      </:row>
    </.details_table>
    """
  end

  defp file_details(%{file: %{format: :uf2}} = assigns) do
    ~H"""
    <.details_table title="Read from the file">
      <:row label="Family">
        <span :if={@file.details.families == []} class="text-content-muted">Not given</span>
        <span :for={family <- @file.details.families} class="mr-2">
          <span class="font-mono">{family}</span>
          <span :if={UF2.family_name(family)} class="text-content-muted">{UF2.family_name(family)}</span>
        </span>
      </:row>
      <:row label="Blocks">
        <span class="font-mono">{delimited(@file.details.blocks)}</span><span :if={@file.details.start_address}>, written from
        <span class="font-mono">{UF2.format_address(@file.details.start_address)}</span></span>
      </:row>
      <:row label="Matches">
        <%= case UF2.check_model(@file.details.families, @model.model) do %>
          <% :match -> %>
            <span class="text-success-content">The {@model.model} this model is</span>
          <% _unknown -> %>
            <span class="text-content-muted">Can't tell from its family. The device checks it before flashing.</span>
        <% end %>
      </:row>
      <:row label="Version"><span class="text-content-muted">Not in the file. A UF2 file doesn't carry one.</span></:row>
    </.details_table>
    """
  end

  defp file_details(assigns) do
    ~H"""
    <p class="text-xs/4 text-content-muted">
      Not a format {friendly_platform_name()} reads, so it's handed to the device as it is.
    </p>
    """
  end

  defp friendly_platform_name(), do: NervesHub.Branding.friendly_platform_name()

  attr(:title, :string, required: true)

  slot :row, required: true do
    attr(:label, :string, required: true)
  end

  defp details_table(assigns) do
    ~H"""
    <div class="flex flex-col gap-2">
      <span class="text-ui/4 font-medium text-content-body">{@title}</span>
      <dl class="flex flex-col rounded-card border border-line-default">
        <div :for={row <- @row} class="flex items-baseline gap-4 border-b border-line-subtle px-3 py-2 text-ui/4 last:border-b-0">
          <dt class="w-32 shrink-0 text-content-body">{row.label}</dt>
          <dd class="min-w-0 text-content-strong">{render_slot(row)}</dd>
        </div>
      </dl>
    </div>
    """
  end

  attr(:model, :map, required: true)

  defp model_card(assigns) do
    ~H"""
    <div id="component-artifact-model" class="flex items-center justify-between gap-4 rounded-card border border-line-default bg-surface-muted px-3 py-2.5">
      <div class="flex min-w-0 flex-col gap-0.5">
        <span class="truncate text-ui/4 font-medium text-content-strong">{DeviceComponent.model_label(@model)}</span>
        <span class="truncate font-mono text-2xs text-content-muted">{@model.namespace} · {@model.vendor}:{@model.model}</span>
      </div>
      <span class="shrink-0 text-xs text-content-body">
        {delimited(@model.count)} on {count_noun(@model.devices, "device", "devices")}
      </span>
    </div>
    """
  end

  attr(:file, :map, required: true)
  attr(:key, :string, required: true)
  attr(:running, :list, required: true)

  defp version_hint(%{file: %{format: :zigbee_ota}} = assigns) do
    ~H"""
    The header's file version, which is what an updated node reports as <span class="font-mono">firmware</span>, compared as written. <.running_now running={@running} />
    """
  end

  defp version_hint(assigns) do
    ~H"""
    Exactly what the component will report as <span class="font-mono">{@key}</span>
    once it runs this file, compared as written. If it reports something else, the update counts as failed. <span :if={@file.suggested_version}>Taken from the file name.</span>
    <.running_now running={@running} />
    """
  end

  attr(:running, :list, required: true)

  defp running_now(assigns) do
    assigns = assign(assigns, :versions, assigns.running |> Enum.take(4) |> Enum.map(&elem(&1, 0)))

    ~H"""
    <span :if={@versions != []}>
      Running now: <span :for={{version, index} <- Enum.with_index(@versions)}><span :if={index > 0}>, </span><span class="font-mono">{version}</span></span>.
    </span>
    """
  end

  attr(:field, FormField, required: true)
  attr(:label, :string, required: true)
  attr(:optional, :boolean, default: false)
  slot(:help)
  slot(:inner_block, required: true)

  # A label over the control, the field's errors once it's been used, and
  # what to know about it underneath, as the release dialog draws a field.
  defp field(assigns) do
    ~H"""
    <div class="flex flex-col gap-2">
      <label for={@field.id} class="text-ui/4 font-medium text-content-body">
        {@label}<span :if={@optional} class="font-normal text-content-muted"> · optional</span>
      </label>
      {render_slot(@inner_block)}
      <DeploymentGroups.field_error :for={message <- field_errors(@field)}>{message}</DeploymentGroups.field_error>
      <p :for={help <- @help} id={"#{@field.id}-hint"} class="text-xs/4 text-content-muted">{render_slot(help)}</p>
    </div>
    """
  end

  defp field_errors(field) do
    if Phoenix.Component.used_input?(field),
      do: Enum.map(field.errors, &CoreComponents.translate_error/1),
      else: []
  end

  defp error?(field), do: field_errors(field) != []

  defp upload_error(:too_large), do: "That file is larger than #{format_megabytes(max_file_size())}."
  defp upload_error(:too_many_files), do: "Choose one file at a time."
  defp upload_error(_error), do: "That file couldn't be uploaded. Try again."
end
