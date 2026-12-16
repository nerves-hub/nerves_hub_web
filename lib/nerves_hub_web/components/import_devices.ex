defmodule NervesHubWeb.Components.ImportDevices do
  @moduledoc """
  The Import devices dialog over a product's devices list, at
  `/devices/import`.

  It reads the devices CSV that the list's export downloads
  (`NervesHub.Devices.DeviceCSV`), from this product, another one or another
  instance, and creates its devices with their description, tags and, when
  the file has them, certificates. It does that as `POST .../devices/import`
  does: the file is read before anything starts, and a file that can't be
  read is refused with what's wrong with it, before any device is created.
  The devices are then created in the background, and a notification on the
  product says how many were created and how many failed.

  The list (`NervesHubWeb.Live.Devices.Index`) owns the URL: closing the
  dialog patches back to it.
  """
  use NervesHubWeb, :live_component

  alias NervesHub.Branding
  alias NervesHub.Devices.BulkActions
  alias NervesHub.Devices.BulkImport
  alias NervesHubWeb.Components.Dialog
  alias Phoenix.LiveView.JS

  # Problems listed before the rest are counted.
  @shown_problems 8

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    socket
    |> assign(assigns)
    |> init()
    |> ok()
  end

  defp init(%{assigns: %{problems: _}} = socket), do: socket

  defp init(socket) do
    socket
    |> assign_problems([])
    |> allow_upload(:devices_csv, accept: ~w(.csv), max_entries: 1, max_file_size: BulkImport.max_csv_bytes())
  end

  @impl Phoenix.LiveComponent
  @decorate requires_permission(:"device:create")
  def handle_event("validate", _params, socket) do
    socket
    |> assign_problems([])
    |> noreply()
  end

  @decorate requires_permission(:"device:create")
  def handle_event("cancel-file", %{"ref" => ref}, socket) do
    socket
    |> assign_problems([])
    |> cancel_upload(:devices_csv, ref)
    |> noreply()
  end

  # A file still uploading, or refused as too large or not a .csv, isn't
  # done, and consuming it would raise, so it's answered with a problem.
  @decorate requires_permission(:"device:create")
  def handle_event("import", _params, socket) do
    case uploaded_entries(socket, :devices_csv) do
      {[_file], []} ->
        import_file(socket)

      {[], []} ->
        assign_problems(socket, [{"file", "Choose a devices CSV to import."}])

      _not_uploaded ->
        assign_problems(socket, [{"file", "The file hasn't uploaded. Wait for it, or remove it and choose another."}])
    end
    |> noreply()
  end

  defp import_file(socket) do
    %{current_scope: %{org: org}, product: product} = socket.assigns

    socket
    |> consume_uploaded_entries(:devices_csv, fn %{path: path}, _entry ->
      {:ok, BulkActions.async_bulk_create(org.id, product.id, File.read!(path), BulkImport.csv_format())}
    end)
    |> case do
      [{:ok, _pid}] ->
        socket
        |> put_flash(:info, "Importing devices. A notification will say how many were created.")
        |> push_patch(to: socket.assigns.return_to)

      [{:error, {:invalid_manifest, problems}}] ->
        assign_problems(socket, problems)

      [{:error, _reason}] ->
        put_flash(socket, :error, "The import couldn't start. Please contact support if this happens again.")
    end
  end

  # A file can have a problem in every row, so only the ones shown are kept,
  # and the rest counted.
  defp assign_problems(socket, problems) do
    {shown, rest} = Enum.split(problems, @shown_problems)

    socket
    |> assign(:problems, shown)
    |> assign(:more_problems, length(rest))
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <Dialog.form_dialog id={"#{@id}-dialog"} title="Import devices" on_cancel={JS.patch(@return_to)}>
        <:subtitle>From the CSV a devices list exports, here or on another {Branding.friendly_platform_name()} instance</:subtitle>
        <.form for={%{}} as={:import} id={"#{@id}-form"} phx-change="validate" phx-submit="import" phx-target={@myself}>
          <Dialog.form_body>
            <p class="text-ui/5 text-content-body">
              Each device is added to this product with its description, tags and, when the file has them, its certificates. The product and org columns are ignored.
            </p>
            <p class="text-ui/5 text-content-muted">
              Identifiers are unique across {Branding.friendly_platform_name()}, deleted devices included, so a device that's already here, in any product, isn't added again.
            </p>

            <div class="flex flex-col gap-1.5" phx-drop-target={@uploads.devices_csv.ref}>
              <div :for={entry <- @uploads.devices_csv.entries} data-devices-file class="flex h-8 items-center gap-2 rounded border border-line-default bg-surface-raised px-2.5">
                <span class="lucide-file-spreadsheet size-3.5 text-content-muted" aria-hidden="true"></span>
                <span class="min-w-0 flex-1 truncate font-mono text-xs text-content-body">{entry.client_name}</span>
                <button
                  type="button"
                  phx-click="cancel-file"
                  phx-value-ref={entry.ref}
                  phx-target={@myself}
                  aria-label={"Remove #{entry.client_name}"}
                  class="flex cursor-pointer text-content-faint hover:text-content-strong"
                >
                  <span class="lucide-x size-3.5" aria-hidden="true"></span>
                </button>
              </div>
              <.button :if={@uploads.devices_csv.entries == []} type="label" size="sm" for={@uploads.devices_csv.ref} class="self-start max-sm:h-10 max-sm:text-sm">
                <span class="lucide-upload" aria-hidden="true"></span> Choose a CSV file
              </.button>
              <.live_file_input upload={@uploads.devices_csv} class="hidden" />
              <.error :for={error <- upload_errors(@uploads.devices_csv)}>{upload_error(error)}</.error>
              <.error :for={entry <- @uploads.devices_csv.entries} :if={upload_errors(@uploads.devices_csv, entry) != []}>
                {Enum.map_join(upload_errors(@uploads.devices_csv, entry), " ", &upload_error/1)}
              </.error>
            </div>

            <div :if={@problems != []} id={"#{@id}-problems"} class="flex flex-col gap-1">
              <p class="text-ui/5 font-medium text-content-strong">Nothing was imported. Fix the file and try again:</p>
              <ul class="flex flex-col gap-0.5">
                <li :for={{path, message} <- @problems} class="text-ui/5 text-content-body">
                  <span class="font-medium">{problem_place(path)}</span> {problem_message(message)}
                </li>
              </ul>
              <p :if={@more_problems > 0} class="text-ui/5 text-content-muted">And {@more_problems} more.</p>
            </div>
          </Dialog.form_body>
          <Dialog.form_footer dialog={"#{@id}-dialog"}>
            <.button type="submit" style="primary" disabled={not uploaded?(@uploads.devices_csv)} phx-disable-with="Reading the file...">
              Import
            </.button>
          </Dialog.form_footer>
        </.form>
      </Dialog.form_dialog>
    </div>
    """
  end

  # Whether the file has finished uploading and was accepted, so Import can
  # read it.
  defp uploaded?(%{entries: [_ | _] = entries}), do: Enum.all?(entries, &(&1.valid? and &1.done?))
  defp uploaded?(_upload), do: false

  # A message naming another entry, such as a repeated identifier, names its
  # row instead.
  defp problem_message(message) do
    Regex.replace(~r/entries\[(\d+)\]/, message, fn _, index -> "row #{String.to_integer(index) + 2}" end)
  end

  # A row counted as a spreadsheet would, the header being the first.
  defp problem_place("entries[" <> rest) do
    case Integer.parse(rest) do
      {index, "]." <> column} -> "Row #{index + 2}, #{column}:"
      {index, "]"} -> "Row #{index + 2}:"
      _ -> "entries[#{rest}:"
    end
  end

  defp problem_place("header"), do: "The header row"
  defp problem_place("entries"), do: "The file"
  defp problem_place("file"), do: ""
  defp problem_place(path), do: "#{path}:"

  defp upload_error(:too_large),
    do:
      "This file is over #{div(BulkImport.max_csv_bytes(), 1_000_000)} MB. Split it into smaller files and import each."

  defp upload_error(:not_accepted), do: "Choose a .csv file."
  defp upload_error(:too_many_files), do: "Choose one file."
  defp upload_error(_error), do: "This file couldn't be uploaded."
end
