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

  A container model's page offers three sources, as docs/containers.md lays
  them out: an image in its registry, looked up as the reference is typed
  (`ComponentArtifacts.look_up_image/4`, run off the LiveView's process, once
  `ComponentArtifacts.parse_image_reference/2` reads it as the model's image)
  and added with `ComponentArtifacts.add_image/5`; an uploaded image archive,
  read as any file is; or, for a private image a lookup can't read, its
  index: the file `docker buildx imagetools inspect --raw` saves, read by
  `ComponentArtifacts.image_from_index/4` without asking the registry
  anything. Every way, the version is the digest the image is checked
  against, never typed, and the label starts as its tag.
  """
  use NervesHubWeb, :live_component

  import NervesHubWeb.Components.ComponentPages, only: [model_path: 2, short_digest: 1]
  import NervesHubWeb.Components.Fleet, only: [delimited: 1, count_noun: 3]
  import NervesHubWeb.Components.ProductList, only: [format_megabytes: 1, short_uuid: 1]

  alias NervesHub.ComponentArtifacts
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentArtifacts.ImageRegistry
  alias NervesHub.ComponentArtifacts.UF2
  alias NervesHub.Devices.Components
  alias NervesHub.Devices.DeviceComponent
  alias NervesHubWeb.Components.DeploymentGroups
  alias NervesHubWeb.Components.Dialog
  alias NervesHubWeb.CoreComponents
  alias NervesHubWeb.Plugs.Attack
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
    |> assign_new(:architectures, fn -> [] end)
    |> assign_container()
    |> allow_artifact_upload()
    |> ok()
  end

  # A container model's own page adds an image from its registry, by
  # default, or from an uploaded archive.
  defp assign_container(socket) do
    case socket.assigns do
      %{source: _source} ->
        socket

      %{fixed_model: true, models: [%{namespace: "container"} = model]} ->
        socket
        |> assign(source: :registry, reference: "", looking_up: nil, image: nil, lookup_error: nil)
        |> assign(index_body: nil, index_filename: nil, index_error: nil, filled_label: nil)
        |> assign(:running, Components.model_versions(socket.assigns.current_scope.product, model))
        |> assign(:image_form, image_form(nil, %{}, nil))

      _other ->
        assign(socket, :source, :file)
    end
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
        |> allow_index_upload()

      true ->
        socket
    end
  end

  # A container model's image index: a few KiB of JSON, read whole.
  defp allow_index_upload(%{assigns: %{source: source}} = socket) when source != :file do
    allow_upload(socket, :index,
      accept: :any,
      max_entries: 1,
      auto_upload: true,
      max_file_size: ImageRegistry.max_manifest_size(),
      progress: &handle_progress/3,
      writer: fn _name, _entry, _socket -> {NervesHubWeb.BrieflyUploadWriter, parent: self()} end
    )
  end

  defp allow_index_upload(socket), do: socket

  defp max_file_size() do
    Application.get_env(:nerves_hub, NervesHub.Uploads, [])[:max_size]
  end

  # The file goes up as soon as it's picked; `handle_progress/3` takes it
  # from there.
  @impl Phoenix.LiveComponent
  @decorate requires_permission(:"component_artifact:upload")
  def handle_event("validate-file", _params, socket), do: noreply(socket)

  @decorate requires_permission(:"component_artifact:upload")
  def handle_event("source", %{"source" => source}, %{assigns: %{source: current}} = socket) when current != :file do
    source =
      case source do
        "archive" -> :archive
        "index" -> :index
        _registry -> :registry
      end

    if source == socket.assigns.source do
      noreply(socket)
    else
      socket
      |> switch_source(source)
      |> noreply()
    end
  end

  @decorate requires_permission(:"component_artifact:upload")
  def handle_event("source", _params, socket), do: noreply(socket)

  # The reference is looked up once it stops changing; the label and notes
  # are only kept. They're hidden while there's no image, so what was typed
  # in them is kept until there is one.
  @decorate requires_permission(:"component_artifact:upload")
  def handle_event("look-up", %{"image" => params}, %{assigns: %{source: :registry}} = socket) do
    params = Map.merge(socket.assigns.image_form.params, params)
    reference = params |> Map.get("reference", "") |> String.trim()

    socket
    |> assign(:image_form, image_form(socket.assigns.image, params, nil))
    |> look_up(reference)
    |> noreply()
  end

  @decorate requires_permission(:"component_artifact:upload")
  def handle_event("look-up", _params, socket), do: noreply(socket)

  # The tag or digest typed beside an index is only checked against it, so
  # the index is read again as it changes. The label and notes are hidden
  # while the index can't be read, so what was typed in them is kept.
  @decorate requires_permission(:"component_artifact:upload")
  def handle_event("index-change", %{"image" => params}, %{assigns: %{source: :index}} = socket) do
    params = Map.merge(socket.assigns.image_form.params, params)
    reference = params |> Map.get("reference", "") |> String.trim()

    socket
    |> assign(:image_form, image_form(socket.assigns.image, params, nil))
    |> assign(:reference, reference)
    |> read_index()
    |> noreply()
  end

  @decorate requires_permission(:"component_artifact:upload")
  def handle_event("index-change", _params, socket), do: noreply(socket)

  @decorate requires_permission(:"component_artifact:upload")
  def handle_event("add-image", %{"image" => params}, %{assigns: %{source: source, image: %{} = image}} = socket)
      when source in [:registry, :index] do
    %{current_scope: scope, models: [model]} = socket.assigns

    case ComponentArtifacts.add_image(scope.product, scope.user, model, image, params) do
      {:ok, artifact} ->
        socket
        |> put_flash(:info, "Version #{ComponentArtifact.display_version(artifact)} added.")
        |> push_navigate(to: model_path(scope, artifact))
        |> noreply()

      {:error, %Ecto.Changeset{} = changeset} ->
        socket
        |> assign(:image_form, to_form(changeset, as: :image))
        |> assign(:save_error, changeset_error(changeset))
        |> noreply()

      {:error, reason} ->
        socket
        |> assign(:image_form, image_form(image, params, :validate))
        |> assign(:save_error, save_error(reason, model))
        |> noreply()
    end
  end

  @decorate requires_permission(:"component_artifact:upload")
  def handle_event("add-image", _params, socket), do: noreply(socket)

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
        done = if ComponentArtifact.image?(artifact), do: "added", else: "uploaded"

        socket
        |> put_flash(:info, "Version #{ComponentArtifact.display_version(artifact)} #{done}.")
        |> push_navigate(to: model_path(scope, artifact))
        |> noreply()

      # An archive's version can't be edited, so its form shows no field
      # for the error to sit under.
      {:error, %Ecto.Changeset{} = changeset} ->
        socket
        |> assign(:form, to_form(changeset, as: :component_artifact))
        |> assign(:save_error, changeset_error(changeset))
        |> noreply()

      {:error, reason} ->
        socket
        |> assign(:save_error, save_error(reason, model))
        |> assign(:form, form(file, params, :validate))
        |> noreply()
    end
  end

  @decorate requires_permission(:"component_artifact:upload")
  def handle_progress(:index, %{done?: true} = entry, socket) do
    [body] =
      consume_uploaded_entries(socket, :index, fn %{path: path}, _entry ->
        body = File.read!(path)
        _ = File.rm(path)
        {:ok, body}
      end)

    socket
    |> assign(index_body: body, index_filename: entry.client_name)
    |> read_index()
    |> noreply()
  end

  @decorate requires_permission(:"component_artifact:upload")
  def handle_progress(:index, _entry, socket), do: noreply(socket)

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

  @impl Phoenix.LiveComponent
  def handle_async(:look_up_image, {:ok, {reference, result}}, %{assigns: %{looking_up: reference}} = socket) do
    socket = assign(socket, :looking_up, nil)

    case result do
      {:ok, image} ->
        socket
        |> put_image(image)
        |> assign(:lookup_error, nil)
        |> noreply()

      {:error, reason} ->
        socket
        |> assign(:lookup_error, lookup_error(reason, hd(socket.assigns.models)))
        |> noreply()
    end
  end

  # Cancelled for a newer lookup, or because the field was emptied.
  def handle_async(:look_up_image, {:exit, {:shutdown, :cancel}}, socket), do: noreply(socket)

  def handle_async(:look_up_image, {:exit, _reason}, socket) do
    socket
    |> assign(looking_up: nil, lookup_error: "The lookup stopped before it finished. Try again.")
    |> noreply()
  end

  # A lookup for a reference that has since changed.
  def handle_async(:look_up_image, _result, socket), do: noreply(socket)

  # The same reference again is only looked up again if its lookup failed.
  # Starting one cancels the one in flight, so a socket runs one at a time
  # however fast the events come.
  defp look_up(%{assigns: %{reference: reference, lookup_error: nil}} = socket, reference), do: socket

  defp look_up(socket, "") do
    socket
    |> Phoenix.LiveView.cancel_async(:look_up_image)
    |> assign(reference: "", looking_up: nil, image: nil, lookup_error: nil)
  end

  # A reference that isn't the model's image is turned away here, without
  # counting against the member's lookups.
  defp look_up(socket, input) do
    %{current_scope: scope, models: [model]} = socket.assigns
    product = scope.product

    socket =
      socket
      |> Phoenix.LiveView.cancel_async(:look_up_image)
      |> assign(reference: input, looking_up: nil, image: nil, save_error: nil)

    with {:ok, reference} <- ComponentArtifacts.parse_image_reference(model, input),
         {:allow, _data} <- Attack.image_lookup_throttle(scope.user.id) do
      socket
      |> assign(looking_up: input, lookup_error: nil)
      |> start_async(:look_up_image, fn -> {input, ComponentArtifacts.look_up_image(product, model, reference)} end)
    else
      {:error, reason} -> assign(socket, :lookup_error, lookup_error(reason, model))
      {:block, _data} -> assign(socket, :lookup_error, lookup_error(:too_many_lookups, model))
    end
  end

  # An image found one way is never added from another: switching drops it,
  # and the lookup in flight, keeping only the label and notes (a label
  # filled in from its tag stays only with its image, see `put_image/2`). An
  # index already picked is read again on the way back to it.
  defp switch_source(socket, source) do
    params = Map.take(socket.assigns.image_form.params, ["label", "notes"])

    socket
    |> Phoenix.LiveView.cancel_async(:look_up_image)
    |> assign(source: source, reference: "", looking_up: nil, image: nil)
    |> assign(lookup_error: nil, index_error: nil, save_error: nil)
    |> assign(:image_form, image_form(nil, params, nil))
    |> then(&if(source == :index, do: read_index(&1), else: &1))
  end

  # Reads the index held, with the tag or digest typed, as the model's image.
  # Nothing is sent anywhere, so it isn't throttled as a lookup is.
  defp read_index(%{assigns: %{index_body: nil}} = socket), do: socket

  defp read_index(socket) do
    %{current_scope: scope, models: [model], index_body: body, reference: reference} = socket.assigns

    case ComponentArtifacts.image_from_index(scope.product, model, reference, body) do
      {:ok, image} ->
        socket
        |> put_image(image)
        |> assign(:index_error, nil)

      {:error, reason} ->
        assign(socket, image: nil, index_error: index_error(reason, model))
    end
  end

  # The label starts as the image's tag. One filled in that way stays with
  # its image: another image gets its own tag, or no label, so only a label
  # somebody typed is kept for whichever image is added.
  defp put_image(socket, image) do
    %{image_form: %{params: params}, filled_label: filled} = socket.assigns
    typed? = typed_label?(params, filled)

    label =
      cond do
        typed? -> params["label"]
        image.tag -> ComponentArtifact.label_from_tag(image.tag)
        filled && filled.digest == image.digest -> filled.label
        true -> nil
      end

    filled = if label && !typed?, do: %{label: label, digest: image.digest}

    socket
    |> assign(image: image, filled_label: filled, save_error: nil)
    |> assign(:image_form, image_form(image, Map.put(params, "label", label), nil))
  end

  defp typed_label?(params, filled) do
    not blank?(params["label"]) and params["label"] != (filled && filled.label)
  end

  defp image_form(image, params, action) do
    %ComponentArtifact{
      format: :image_reference,
      key: "image_digest",
      version: image && image.digest
    }
    |> ComponentArtifact.changeset(Map.take(params, ["label", "notes"]))
    |> Map.put(:action, action)
    |> to_form(as: :image)
  end

  defp blank?(value), do: value in [nil, ""]

  defp changeset_error(changeset) do
    case Keyword.get(changeset.errors, :version) do
      {"is already added", _opts} -> "This image is already added to this model."
      _other -> nil
    end
  end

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
            |> assign_architectures()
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
          else: socket |> assign(:model_index, index) |> load_model() |> assign_architectures()

      _other ->
        socket
    end
  end

  defp selected_model(%{candidates: candidates, model_index: index}), do: Enum.at(candidates, index)

  # Which of the model's devices an archive's one platform leaves out.
  defp assign_architectures(%{assigns: %{file: %{format: :docker_archive}}} = socket) do
    architectures =
      ComponentArtifacts.device_architectures(socket.assigns.current_scope.product, selected_model(socket.assigns))

    assign(socket, :architectures, architectures)
  end

  defp assign_architectures(socket), do: socket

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
      "version" => assigns.file.suggested_version || "",
      "label" => assigns.file.suggested_label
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

  defp read_error(:not_oci_layout),
    do:
      "It's an image archive without an index.json, as Docker wrote them before 25. Save it again with Docker 25 or later, or with podman save --format oci-archive."

  defp read_error(:not_gzipped), do: "It's an image archive, but it isn't gzipped. Gzip it first: docker save … | gzip."
  defp read_error(:several_images), do: "It holds more than one image. Save one image to an archive."

  defp read_error(:several_platforms),
    do: "It holds more than one platform's image. Save one, such as with docker save --platform linux/arm64."

  defp read_error(:too_large),
    do:
      "It's an image archive too big to read: more than 10,000 files, 4 GB unpacked, or 32 MB of manifests and configs."

  defp read_error(:malformed),
    do: "It reads as an image archive, but something in it doesn't match what it says. It may have been cut short."

  defp read_error(_reason), do: "That file couldn't be read. Try again."

  defp lookup_error(:bad_reference, _model), do: "That isn't an image reference, a tag or a digest."

  defp lookup_error({:other_image, name}, model),
    do: "That's #{name}, and this model is #{model.vendor}/#{model.model}. Give a tag or digest of it instead."

  defp lookup_error(:local_image, _model),
    do:
      "This model's images are built on the device, so there's no registry to look one up in. Upload an archive instead."

  defp lookup_error(:not_found, model), do: "#{model.vendor} has no such tag or digest of #{model.model}."

  defp lookup_error(:needs_credentials, model),
    do:
      "#{model.vendor} wants credentials to read #{model.model}, and #{friendly_platform_name()} keeps none. Add it from its index instead."

  defp lookup_error(:digest_mismatch, model), do: "What #{model.vendor} sent doesn't match that digest."

  defp lookup_error(:not_an_image, model),
    do: "What #{model.vendor} sent isn't an image #{friendly_platform_name()} can read."

  defp lookup_error({:unreachable, message}, model), do: "Couldn't look it up in #{model.vendor}: #{message}."

  defp lookup_error(:too_many_lookups, _model), do: "Too many lookups. Wait a few minutes, then try again."

  defp index_error(:not_an_index, _model),
    do:
      "That's one platform's manifest, which doesn't say its platform. Save the index the tag points to: docker buildx imagetools inspect --raw."

  defp index_error(:not_an_image, _model),
    do: "That isn't an image index #{friendly_platform_name()} can read, or it lists no platform."

  defp index_error(:digest_mismatch, _model),
    do: "That index isn't the digest you gave. It has to be the file exactly as saved, with nothing added."

  defp index_error(reason, model), do: lookup_error(reason, model)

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

  defp save_error(:image_not_container, model),
    do: "An image archive is for a container model, and #{DeviceComponent.model_label(model)} isn't one."

  defp save_error(:container_needs_image, _model),
    do: "A container is updated with an image, and this isn't an image archive. Gzip the output of docker save."

  defp save_error(:other_image, model), do: "That image isn't #{model.vendor}/#{model.model}. Look it up again."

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
        <form
          id="component-artifact-file-form"
          class={[(@file != nil or @source in [:registry, :index]) && "hidden"]}
          phx-change="validate-file"
          phx-submit="validate-file"
          phx-target={@myself}
        >
          <Dialog.form_body>
            <%!-- Only in the form that shows, as each has one: the hidden
                  form's would repeat the ids. --%>
            <.source_toggle :if={@source == :archive and @file == nil} source={@source} myself={@myself} />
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
            <.button style="primary" type="submit" disabled>
              <span class="lucide-plus" aria-hidden="true"></span> {if @source == :file, do: "Upload", else: "Add version"}
            </.button>
          </Dialog.form_footer>
        </form>

        <.form
          :let={f}
          :if={@file != nil and @source != :registry}
          for={@form}
          id="component-artifact-form"
          phx-change="validate"
          phx-submit="save"
          phx-target={@myself}
        >
          <Dialog.form_body>
            <.source_toggle :if={@source != :file} source={@source} myself={@myself} />
            <.file_card file={@file} myself={@myself} />

            <.file_details file={@file} model={selected_model(assigns)} architectures={@architectures} />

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

            <.field :if={@file.format not in [:zigbee_ota, :docker_archive]} field={f[:key]} label="What it updates">
              <:help>
                Which of the versions {DeviceComponent.model_label(selected_model(assigns))} reports this file sets.
                <span :if={@file.format == :uf2}>A UF2 file doesn't say, so it's <span class="font-mono">firmware</span> unless you pick another.</span>
              </:help>
              <DeploymentGroups.select_control id={f[:key].id} name={f[:key].name} error={error?(f[:key])} aria-describedby={"#{f[:key].id}-hint"}>
                {Phoenix.HTML.Form.options_for_select(@keys, f[:key].value)}
              </DeploymentGroups.select_control>
            </.field>

            <.read_only_version :if={@file.format == :docker_archive} id={f[:version].id} version={@file.suggested_version}>
              The image ID, which is what a device reports as <span class="font-mono">image_id</span>
              once it loads this archive. A loaded image has no digest. <.running_now running={Map.get(@running, "image", [])} />
            </.read_only_version>

            <.field :if={@file.format != :docker_archive} field={f[:version]} label="Version">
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
              <:help :if={@file.format == :docker_archive}>
                <span :if={@file.suggested_label}>From the tag saved in the archive.</span> Shown in place of the image ID wherever this version is listed. An update is still checked against the image ID.
              </:help>
              <:help :if={@file.format != :docker_archive}>
                Shown in place of the version wherever this file is listed. An update is still checked against the version.
              </:help>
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
            <.button :if={@source == :file} style="primary" type="submit" phx-disable-with="Uploading…">
              <span class="lucide-plus" aria-hidden="true"></span> Upload
            </.button>
            <.button :if={@source != :file} style="primary" type="submit" phx-disable-with="Adding…">
              <span class="lucide-plus" aria-hidden="true"></span> Add version
            </.button>
          </Dialog.form_footer>
        </.form>

        <.form
          :let={f}
          :if={@source == :registry}
          for={@image_form}
          id="component-artifact-image-form"
          phx-change="look-up"
          phx-submit="add-image"
          phx-target={@myself}
        >
          <Dialog.form_body>
            <.source_toggle source={@source} myself={@myself} />

            <div class="flex flex-col gap-2">
              <label for="image_reference" class="text-ui/4 font-medium text-content-body">Image reference</label>
              <input
                type="text"
                id="image_reference"
                name="image[reference]"
                value={@reference}
                placeholder={"#{hd(@models).vendor}/#{hd(@models).model}:latest"}
                autocomplete="off"
                spellcheck="false"
                phx-debounce="600"
                aria-describedby="image_reference-hint"
                class={DeploymentGroups.field_class(@lookup_error != nil, "font-mono")}
              />
              <DeploymentGroups.field_error :if={@lookup_error}>
                <span id="component-artifact-lookup-error">{@lookup_error}</span>
              </DeploymentGroups.field_error>
              <p id="image_reference-hint" class="text-xs/4 text-content-muted">
                A tag, a digest or a whole reference. A tag is looked up once, now, and the version keeps the digest it points to, so moving the tag later changes nothing. Devices pull with their own registry credentials.
              </p>
            </div>

            <p :if={@looking_up} id="component-artifact-looking-up" class="flex items-center gap-2 text-ui/4 text-content-muted">
              <span class="lucide-loader-circle size-4 animate-spin" aria-hidden="true"></span> Looking it up in {hd(@models).vendor}…
            </p>

            <.image_details :if={@image} image={@image} />

            <.read_only_version :if={@image} id="image_version" version={@image.digest}>
              The digest, which is what a device reports as <span class="font-mono">image_digest</span>
              once it runs this image, compared as written. <.running_now running={Map.get(@running, "image", [])} />
            </.read_only_version>

            <.field :if={@image} field={f[:label]} label="Label" optional>
              <:help>
                <span :if={@image.tag}>From the tag.</span> Shown in place of the digest wherever this version is listed. An update is still checked against the digest.
              </:help>
              <input
                type="text"
                id={f[:label].id}
                name={f[:label].name}
                value={f[:label].value}
                maxlength={ComponentArtifact.max_label_length()}
                autocomplete="off"
                aria-describedby={"#{f[:label].id}-hint"}
                class={DeploymentGroups.field_class(error?(f[:label]), "font-mono")}
              />
            </.field>

            <.field :if={@image} field={f[:notes]} label="Notes" optional>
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
            <.button style="primary" type="submit" disabled={@image == nil} phx-disable-with="Adding…">
              <span class="lucide-plus" aria-hidden="true"></span> Add version
            </.button>
          </Dialog.form_footer>
        </.form>

        <.form
          :let={f}
          :if={@source == :index}
          for={@image_form}
          id="component-artifact-index-form"
          phx-change="index-change"
          phx-submit="add-image"
          phx-target={@myself}
        >
          <Dialog.form_body>
            <.source_toggle source={@source} myself={@myself} />

            <div class="flex flex-col gap-2">
              <span class="text-ui/4 font-medium text-content-body">Index</span>
              <label
                for={@uploads.index.ref}
                phx-drop-target={@uploads.index.ref}
                class="flex cursor-pointer flex-col items-center gap-2 rounded-card border border-dashed border-line-strong p-6 text-center hover:bg-surface-muted"
              >
                <span class="lucide-file-braces size-5 text-content-muted" aria-hidden="true"></span>
                <span :if={@index_filename == nil} class="text-ui/4 font-medium text-content-strong">Choose the index, or drop it here</span>
                <span :if={@index_filename} id="component-artifact-index-filename" class="font-mono text-ui/4 text-content-strong">{@index_filename}</span>
                <span class="text-xs/4 text-content-muted">Saved by somebody who can pull the image, with</span>
                <code class="font-mono text-xs/4 text-content-body">docker buildx imagetools inspect &lt;image&gt;:&lt;tag&gt; --raw</code>
              </label>
              <.live_file_input upload={@uploads.index} class="sr-only" />
              <%= for entry <- @uploads.index.entries, error <- upload_errors(@uploads.index, entry) do %>
                <DeploymentGroups.field_error>{index_upload_error(error)}</DeploymentGroups.field_error>
              <% end %>
              <DeploymentGroups.field_error :if={@index_error}>
                <span id="component-artifact-index-error">{@index_error}</span>
              </DeploymentGroups.field_error>
            </div>

            <div class="flex flex-col gap-2">
              <label for="index_reference" class="text-ui/4 font-medium text-content-body">
                Tag or digest <span class="font-normal text-content-muted">(optional)</span>
              </label>
              <input
                type="text"
                id="index_reference"
                name="image[reference]"
                value={@reference}
                placeholder="latest"
                autocomplete="off"
                spellcheck="false"
                phx-debounce="300"
                aria-describedby="index_reference-hint"
                class={DeploymentGroups.field_class(false, "font-mono")}
              />
              <p id="index_reference-hint" class="text-xs/4 text-content-muted">
                The tag it was saved from, for the label. A digest is checked against the index, so a file changed since it was saved is refused.
              </p>
            </div>

            <.image_details :if={@image} image={@image} title="Read from the index" />

            <.read_only_version :if={@image} id="index_version" version={@image.digest}>
              The digest of the index, which is what a device reports as <span class="font-mono">image_digest</span>
              once it runs this image, compared as written. <.running_now running={Map.get(@running, "image", [])} />
            </.read_only_version>

            <.field :if={@image} field={f[:label]} label="Label" optional>
              <:help>
                <span :if={@image.tag}>From the tag.</span> Shown in place of the digest wherever this version is listed. An update is still checked against the digest.
              </:help>
              <input
                type="text"
                id={f[:label].id}
                name={f[:label].name}
                value={f[:label].value}
                maxlength={ComponentArtifact.max_label_length()}
                autocomplete="off"
                aria-describedby={"#{f[:label].id}-hint"}
                class={DeploymentGroups.field_class(error?(f[:label]), "font-mono")}
              />
            </.field>

            <.field :if={@image} field={f[:notes]} label="Notes" optional>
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
            <.button style="primary" type="submit" disabled={@image == nil} phx-disable-with="Adding…">
              <span class="lucide-plus" aria-hidden="true"></span> Add version
            </.button>
          </Dialog.form_footer>
        </.form>
      </Dialog.form_dialog>
    </div>
    """
  end

  attr(:source, :atom, required: true)
  attr(:myself, :any, required: true)

  # Where a container image comes from, picked before anything else.
  defp source_toggle(assigns) do
    ~H"""
    <div class="flex flex-col gap-2">
      <span id="component-artifact-source-label" class="text-ui/4 font-medium text-content-body">Where devices get it</span>
      <div class="flex gap-0.5 rounded-md bg-surface-muted p-0.5" role="group" aria-labelledby="component-artifact-source-label">
        <button
          :for={
            {source, title, text} <- [
              {:registry, "From its registry", "Store a reference. Devices pull it."},
              {:index, "From its index", "For a private image. Devices pull it."},
              {:archive, "From an uploaded archive", "A docker save file, hosted here."}
            ]
          }
          type="button"
          id={"component-artifact-source-#{source}"}
          phx-click="source"
          phx-value-source={source}
          phx-target={@myself}
          aria-pressed={to_string(@source == source)}
          class={[
            "group flex flex-1 cursor-pointer flex-col gap-0.5 rounded px-2.5 py-2 text-left",
            "aria-pressed:bg-surface-raised aria-pressed:shadow-control aria-pressed:ring-1 aria-pressed:ring-line-default",
            "focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-focus-ring"
          ]}
        >
          <span class="text-ui/4 font-medium text-content-body group-aria-pressed:text-content-strong">{title}</span>
          <span class="text-xs/4 text-content-muted group-aria-pressed:text-content-body">{text}</span>
        </button>
      </div>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:version, :string, required: true)
  slot(:inner_block, required: true)

  # A container image's version is its digest, read rather than typed, so it
  # is shown and never sent.
  defp read_only_version(assigns) do
    ~H"""
    <div class="flex flex-col gap-2">
      <span class="text-ui/4 font-medium text-content-body">Version</span>
      <div
        id={@id}
        title={@version}
        class="flex h-8 items-center rounded border border-line-default bg-surface-muted px-2.5 font-mono text-ui/4 text-content-strong"
      >
        {short_digest(@version)}
      </div>
      <p class="text-xs/4 text-content-muted">{render_slot(@inner_block)}</p>
    </div>
    """
  end

  attr(:image, :map, required: true)
  attr(:title, :string, default: "Read from the registry")

  defp image_details(assigns) do
    ~H"""
    <.details_table title={@title} id="component-artifact-image">
      <:row label="Digest"><span class="font-mono" title={@image.digest}>{short_digest(@image.digest)}</span></:row>
      <:row label="Platforms"><span class="font-mono">{Enum.join(@image.platforms, ", ")}</span></:row>
      <:row label="Matches"><.matches platforms={@image.platforms} architectures={@image.architectures} unsupported={@image.unsupported} /></:row>
      <:row label="Updates">
        <span class="font-mono">image_digest</span> <span class="text-content-muted">always, for a reference</span>
      </:row>
    </.details_table>
    """
  end

  attr(:platforms, :list, required: true)
  attr(:architectures, :list, required: true)
  attr(:unsupported, :list, required: true)

  # Whether the image has a platform for every architecture the devices
  # with this model run, and which devices it leaves out.
  defp matches(%{architectures: []} = assigns) do
    ~H"""
    <span class="text-content-muted">Can't tell. No device with this model says which architecture it runs.</span>
    """
  end

  defp matches(%{unsupported: []} = assigns) do
    ~H"""
    <span class="text-success-content">{every_architecture(length(@architectures))}</span>
    """
  end

  defp matches(assigns) do
    ~H"""
    <span class="text-warning-content">{cant_run(@unsupported)}</span>
    """
  end

  defp every_architecture(1), do: "The architecture this model's devices run"
  defp every_architecture(2), do: "Both architectures this model's devices run"
  defp every_architecture(count), do: "All #{count} architectures this model's devices run"

  # "The 14 amd64 devices can't run it."
  defp cant_run(unsupported) do
    devices = Enum.map_join(unsupported, " and ", &"#{delimited(&1.devices)} #{&1.architecture}")

    total = Enum.sum_by(unsupported, & &1.devices)
    "The #{devices} #{if total == 1, do: "device", else: "devices"} can't run it."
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
  defp format_label(:docker_archive), do: "Image archive"

  attr(:file, :map, required: true)
  attr(:model, :map, required: true)
  attr(:architectures, :list, default: [], doc: "`ComponentArtifacts.device_architectures/2`, for an image archive")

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

  defp file_details(%{file: %{format: :docker_archive}} = assigns) do
    assigns =
      assign(
        assigns,
        :unsupported,
        ComponentArtifacts.unsupported([assigns.file.details.platform], assigns.architectures)
      )

    ~H"""
    <.details_table title="Read from the archive" id="component-artifact-image">
      <:row label="Image ID">
        <span class="font-mono" title={@file.details.config_digest}>{short_digest(@file.details.config_digest)}</span>
      </:row>
      <:row label="Tag">
        <span :if={@file.details.tag} class="font-mono">{saved_as(@file.details)}</span>
        <span :if={!@file.details.tag} class="text-content-muted">Not saved in the archive</span>
      </:row>
      <:row label="Platform">
        <span :if={@unsupported == []} class="font-mono">{@file.details.platform}</span>
        <span :if={@unsupported != []} class="text-warning-content">
          <span class="font-mono">{@file.details.platform}</span> only. {cant_run(@unsupported)}
        </span>
      </:row>
      <:row label="Updates">
        <span class="font-mono">image_id</span> <span class="text-content-muted">always, for an archive</span>
      </:row>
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

  defp saved_as(%{name: name, tag: tag}) when is_binary(name), do: "#{name}:#{tag}"
  defp saved_as(%{tag: tag}), do: tag

  attr(:title, :string, required: true)
  attr(:id, :string, default: nil)

  slot :row, required: true do
    attr(:label, :string, required: true)
  end

  defp details_table(assigns) do
    ~H"""
    <div id={@id} class="flex flex-col gap-2">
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

  defp index_upload_error(:too_large),
    do: "That file is larger than #{format_megabytes(ImageRegistry.max_manifest_size())}, so it isn't an index."

  defp index_upload_error(error), do: upload_error(error)
end
