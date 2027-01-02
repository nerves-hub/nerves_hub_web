defmodule NervesHubWeb.Components.DevicePage.FilesTab do
  @moduledoc """
  The files a device sent, is sending, or asked to send (docs/device_files.md).

  They're listed newest first, a page at a time, under a filter for each status.
  The filter, the page and the file open beside the list are all in the address
  (`?status=`, `?page_number=`, `?page_size=`, `?file=`), so any of it can be
  linked to. A file opens in a side panel, from the list when it's on the page and
  from the database when it isn't.

  The list is read when the tab opens, when its filter or page changes, and as the
  device's files change (`reread/1`), which the page holds to about once a second.
  Opening a file or moving between them (↑ ↓) reads nothing.

  Anyone who can see the device sees the list and each file's details.
  `device:files:download` is what shows Download, previews and thumbnails, all of
  which go through `DeviceController.download_file/2`, and `device:files:delete`
  shows Delete.
  """

  use NervesHubWeb, tab_component: :files

  alias NervesHub.DeviceFiles
  alias NervesHub.DeviceFiles.DeviceFile
  alias NervesHub.Extensions.FileUploads
  alias NervesHub.ListQuery
  alias NervesHubWeb.Components.DeviceFiles, as: Display
  alias NervesHubWeb.Components.DeviceList
  alias NervesHubWeb.Components.DevicePage.TabNotice
  alias NervesHubWeb.Components.Dialog
  alias Phoenix.LiveView.Socket

  @docs_url "https://github.com/nerves-hub/nerves_hub_web/blob/main/docs/device_files.md"

  @default_page_size 25
  @page_sizes [25, 50, 100]

  # An image is fetched whole to be drawn at any size, so a large one gets no
  # preview, and the list, which can show a page of them at once, draws an icon
  # for all but small ones.
  @max_preview_bytes 20_000_000
  @max_thumbnail_bytes 2_000_000

  @filters [
    {:all, "All", nil},
    {:stored, "Stored", "bg-success"},
    {:uploading, "Uploading", "bg-notice"},
    {:failed, "Failed", "bg-alert"},
    {:refused, "Refused", "bg-alert"}
  ]

  @statuses Map.new(@filters, fn {status, _label, _dot} -> {to_string(status), status} end)

  def tab_params(params, _uri, socket) do
    query = query(params)

    socket
    |> assign_new(:deleting_file, fn -> nil end)
    |> then(&if(&1.assigns[:files_query] == query, do: &1, else: &1 |> assign(:files_query, query) |> load_files()))
    |> select_file(params["file"])
    |> cont()
  end

  def cleanup() do
    [:files_query, :files, :files_pager, :files_summary, :files_limits, :selected_file, :deleting_file]
  end

  defp query(params) do
    page_size = ListQuery.positive_integer(params["page_size"], @default_page_size)

    %{
      status: Map.get(@statuses, params["status"], :all),
      page: ListQuery.positive_integer(params["page_number"], 1),
      page_size: if(page_size in @page_sizes, do: page_size, else: @default_page_size)
    }
  end

  defp load_files(socket) do
    %{device: device, product: product, files_query: query} = socket.assigns
    {files, pager} = list(device, query)

    socket
    |> assign(:files, files)
    |> assign(:files_pager, pager)
    |> assign(:files_summary, DeviceFiles.summary(device))
    |> assign(:files_limits, DeviceFiles.limits(product.org_id))
  end

  # A page past the end, such as the last one once its files are deleted, shows
  # the last there is.
  defp list(device, %{status: status, page: page} = query) do
    case DeviceFiles.list(device, status, Map.take(query, [:page, :page_size])) do
      {[], %{total_pages: pages}} when pages > 0 and page > pages -> list(device, %{query | page: pages})
      {files, meta} -> {files, Map.take(meta, [:current_page, :page_size, :total_count, :total_pages])}
    end
  end

  defp select_file(socket, nil), do: assign(socket, :selected_file, nil)

  defp select_file(%{assigns: %{files: files, device: device}} = socket, id) do
    file =
      with nil <- Enum.find(files, &(&1.id == id)),
           {:error, :not_found} <- DeviceFiles.fetch(device, id) do
        nil
      else
        {:ok, file} -> file
        file -> file
      end

    assign(socket, :selected_file, file)
  end

  @doc """
  Reads the list again, for the page to call when the device's files changed, and
  keeps the panel on the same file if it's still there.
  """
  @spec reread(Socket.t()) :: Socket.t()
  def reread(socket) do
    selected = socket.assigns[:selected_file]

    socket
    |> load_files()
    |> select_file(selected && selected.id)
  end

  @decorate requires_membership()
  def hooked_event("paginate", %{"page" => page}, socket) do
    patch_to(socket, page: ListQuery.positive_integer(page, 1))
  end

  @decorate requires_membership()
  def hooked_event("set-paginate-opts", %{"page-size" => page_size}, socket) do
    patch_to(socket, page: 1, page_size: ListQuery.positive_integer(page_size, @default_page_size))
  end

  @decorate requires_membership()
  def hooked_event("close-file", _params, socket), do: patch_to(socket, [])

  # ↑ and ↓ step through the files on this page, in its order.
  @decorate requires_membership()
  def hooked_event("step-file", %{"by" => by}, socket) when by in ["-1", "1"] do
    %{files: files, selected_file: selected} = socket.assigns

    with %DeviceFile{id: id} <- selected,
         index when is_integer(index) <- Enum.find_index(files, &(&1.id == id)),
         %DeviceFile{id: next} when next != id <- Enum.at(files, max(index + String.to_integer(by), 0)) do
      socket |> push_patch(to: files_path(socket.assigns, file: next), replace: true) |> halt()
    else
      _nowhere_to_go -> halt(socket)
    end
  end

  @decorate requires_permission(:"device:files:delete")
  def hooked_event("confirm-delete-file", %{"id" => id}, socket) do
    case DeviceFiles.fetch(socket.assigns.device, id) do
      {:ok, file} -> socket |> assign(:deleting_file, file) |> halt()
      {:error, :not_found} -> already_gone(socket)
    end
  end

  @decorate requires_membership()
  def hooked_event("cancel-delete-file", _params, socket) do
    socket |> assign(:deleting_file, nil) |> halt()
  end

  @decorate requires_permission(:"device:files:delete")
  def hooked_event("delete-file", %{"id" => id}, socket) do
    %{device: device, current_scope: %{user: user}} = socket.assigns
    socket = assign(socket, :deleting_file, nil)

    with {:ok, file} <- DeviceFiles.fetch(device, id),
         {:ok, file} <- DeviceFiles.delete(user, device, file) do
      socket
      |> put_flash(
        :info,
        if(DeviceFile.counted_together?(file), do: "Deleted the entry.", else: "Deleted #{file.name}.")
      )
      |> load_files()
      |> patch_to([])
    else
      {:error, :not_found} -> already_gone(socket)
    end
  end

  @decorate requires_no_permission()
  def hooked_event(_event, _params, socket), do: {:cont, socket}

  def hooked_info(_event, socket), do: {:cont, socket}

  def hooked_async(_name, _result, socket), do: {:cont, socket}

  # Deleted by someone else meanwhile, or asked for again and now uploading,
  # which can't be deleted.
  defp already_gone(socket) do
    socket
    |> put_flash(:error, "That file has changed since this page showed it, so it wasn't deleted.")
    |> reread()
    |> halt()
  end

  defp patch_to(socket, changes), do: socket |> push_patch(to: files_path(socket.assigns, changes)) |> halt()

  # The tab's address with the filter and page it's on, other than as `changes`
  # says. What's at its default is left out. The page is the one shown, which
  # isn't the one asked for when that was past the end.
  defp files_path(%{org: org, product: product, device: device} = assigns, changes) do
    shown = %{assigns.files_query | page: assigns.files_pager.current_page || 1}
    {file, changes} = Keyword.pop(changes, :file)
    %{status: status, page: page, page_size: page_size} = Map.merge(shown, Map.new(changes))

    params =
      for {key, value, default} <- [
            {"status", status, :all},
            {"page_number", page, 1},
            {"page_size", page_size, @default_page_size},
            {"file", file, nil}
          ],
          value != default,
          do: {key, value}

    ~p"/org/#{org}/#{product}/devices/#{device}/files?#{params}"
  end

  # With nothing to list, whichever setting is stopping files says so. Files
  # already here stay listed, whatever is turned off.
  def render(%{files_summary: %{counts: %{all: 0}}} = assigns) do
    assigns =
      assign(assigns,
        off: turned_off(assigns.product, assigns.device),
        kept_for: Display.days(assigns.product.device_file_days_to_keep),
        docs_url: @docs_url
      )

    ~H"""
    <TabNotice.render :if={@off == :platform} title="Files aren't enabled for your platform." detail="Check with your Ops team for more information." />
    <TabNotice.render :if={@off == :product} title="File uploads aren't enabled for this product." detail="Please check the product settings." />
    <TabNotice.render :if={@off == :device} title="File uploads aren't enabled for this device." detail="Please check the device settings." />
    <div :if={is_nil(@off)} id="files-tab" class="tab-content flex w-full flex-col gap-4 p-4 sm:p-6">
      <p class="text-right text-xs text-content-faint max-sm:text-left">Stored files are kept for {@kept_for}</p>
      <div id="files-empty" class="flex flex-col items-center gap-3 rounded-card border border-dashed border-line-control px-6 py-12 text-center">
        <span class="flex size-10 shrink-0 items-center justify-center rounded-full bg-surface-muted">
          <span class="lucide-file-up size-5 text-content-faint" aria-hidden="true"></span>
        </span>
        <div class="flex flex-col gap-1">
          <p class="text-card-title font-medium text-content-strong">No files yet</p>
          <p class="text-ui/4.5 text-content-faint">Files this device sends, such as logs, crash dumps and images, show up here.</p>
        </div>
        <.button type="link" href={@docs_url}>How to send files from a device</.button>
      </div>
    </div>
    """
  end

  def render(assigns) do
    assigns =
      assign(assigns,
        filters: @filters,
        can_download: authorized?(:"device:files:download", assigns.current_scope),
        can_delete: authorized?(:"device:files:delete", assigns.current_scope)
      )

    ~H"""
    <div id="files-tab" class="tab-content flex w-full flex-col gap-4 p-4 max-sm:gap-3 sm:p-6">
      <p id="files-stored" class="text-right text-xs text-content-faint max-sm:text-left">
        {Display.size(@files_summary.stored_bytes)} stored, kept for {Display.days(@product.device_file_days_to_keep)}
      </p>

      <div>
        <div class="overflow-clip rounded-card border border-line-default bg-surface-raised shadow-card">
          <nav id="file-filters" aria-label="Filter files" class="scrollbar-none flex h-11 gap-6 overflow-x-auto px-4 max-sm:gap-5.5">
            <.link
              :for={{status, label, dot} <- @filters}
              id={"file-filter-#{status}"}
              patch={files_path(assigns, status: status, page: 1)}
              aria-current={status == @files_query.status && "page"}
              class={[
                "flex shrink-0 items-center gap-1.75 border-y-2 border-t-transparent text-ui/4.5",
                if(status == @files_query.status,
                  do: "border-b-primary font-semibold text-content-strong light:border-b-indigo-600",
                  else: "border-b-transparent text-content-body hover:text-content-strong"
                )
              ]}
            >
              <.status_dot :if={dot} class={["size-1.5", dot]} />
              {label} <span class="font-mono text-xs font-normal text-content-muted">{delimited(@files_summary.counts[status])}</span>
            </.link>
          </nav>

          <div :if={@files == []} id="files-none-match" class="flex flex-col items-center gap-1 border-t border-line-subtle p-14 text-center">
            <span class="text-ui text-content-body">No {@files_query.status} files</span>
            <.link patch={files_path(assigns, status: :all, page: 1)} class="text-xs text-primary hover:underline light:text-indigo-600">Show all files</.link>
          </div>

          <.files_table
            :if={@files != []}
            files={@files}
            selected={@selected_file}
            can_download={@can_download}
            paths={Map.new(@files, &{&1.id, files_path(assigns, file: &1.id)})}
            downloads={Map.new(@files, &{&1.id, download_path(assigns, &1)})}
            product={@product}
            limits={@files_limits}
            time_zone={@time_zone}
          />
        </div>

        <DeviceList.pager id="files-pager" pager={@files_pager} noun={if(@files_pager.total_count == 1, do: "file", else: "files")} />
      </div>

      <.panel
        :if={@selected_file}
        file={@selected_file}
        download={@can_download && @selected_file.status == :stored && download_path(assigns, @selected_file)}
        can_delete={@can_delete && @selected_file.status != :uploading}
        asking={not is_nil(@deleting_file)}
        product={@product}
        limits={@files_limits}
        time_zone={@time_zone}
      />

      <.delete_dialog :if={@deleting_file} file={@deleting_file} />
    </div>
    """
  end

  attr(:files, :list, required: true)
  attr(:selected, :any, required: true)
  attr(:can_download, :boolean, required: true)
  attr(:paths, :map, required: true, doc: "each file's own address, by its id")
  attr(:downloads, :map, required: true)
  attr(:product, :map, required: true)
  attr(:limits, :map, required: true)
  attr(:time_zone, :string, required: true)

  defp files_table(assigns) do
    ~H"""
    <%!-- Positioned, so the screen reader labels past its edge are clipped with
          the rest, rather than widening the page. --%>
    <div class="relative overflow-x-auto border-t border-line-subtle max-sm:overflow-visible">
      <table id="files-list" class="w-full min-w-3xl table-fixed text-left max-sm:block max-sm:min-w-0">
        <colgroup class="max-sm:hidden">
          <col />
          <col class="w-28" />
          <col class="w-48" />
          <col class="w-28" />
          <col class="w-19" />
        </colgroup>
        <thead class="max-sm:hidden">
          <tr class="text-label text-content-faint uppercase">
            <th class="h-8 px-4 font-medium">File</th>
            <th class="h-8 pr-4 font-medium">Size</th>
            <th class="h-8 pr-4 font-medium">Received</th>
            <th class="h-8 pr-4 font-medium">Kept until</th>
            <th class="h-8"><span class="sr-only">Actions</span></th>
          </tr>
        </thead>
        <tbody class="max-sm:block">
          <%!-- Each cell opens the file but the last, so a click on Download only
                downloads. --%>
          <tr
            :for={file <- @files}
            id={"file-#{file.id}"}
            data-status={file.status}
            class={[
              "h-15 border-t border-line-subtle hover:bg-surface-muted max-sm:flex max-sm:h-auto max-sm:items-center max-sm:gap-3 max-sm:py-3 max-sm:pr-3 max-sm:pl-4 max-sm:first:border-t-0",
              @selected && @selected.id == file.id && "bg-surface-muted shadow-[inset_2px_0_0_var(--color-content-muted)]"
            ]}
          >
            <td phx-click={JS.patch(@paths[file.id])} class="cursor-pointer px-4 py-2.75 max-sm:min-w-0 max-sm:flex-1 max-sm:p-0">
              <div class="flex items-center gap-3">
                <.tile file={file} download={@can_download && file.status == :stored && file.size <= max_thumbnail_bytes() && @downloads[file.id]} />
                <div class="flex min-w-0 flex-col items-start gap-0.75 max-sm:gap-1">
                  <.status_badge file={file} class="sm:hidden" />
                  <span class={["max-w-full truncate text-ui/4.5 font-medium text-content-strong", file.ref && "font-mono"]} title={file.name}>
                    {title(file)}
                  </span>
                  <%!-- A phone has no columns for its size and when it came. --%>
                  <span class="text-xs text-content-faint sm:hidden">{phone_line(file, @time_zone)}</span>
                  <span :if={Display.why(file)} class="max-w-full text-xs text-alert-content sm:truncate">{Display.why(file)}</span>
                  <span :if={is_nil(Display.why(file))} class="flex max-w-full items-center gap-3.5 overflow-hidden text-xs whitespace-nowrap text-content-faint">
                    <span class="max-sm:hidden">{Display.type_label(file)}</span>
                    <span :for={{key, value} <- file.metadata |> metadata() |> Enum.take(3)} class="flex min-w-0 items-center gap-1.5">
                      {key} <span class="truncate font-mono text-content-strong">{value}</span>
                    </span>
                  </span>
                </div>
              </div>
            </td>
            <td phx-click={JS.patch(@paths[file.id])} class="cursor-pointer pr-4 font-mono text-xs text-content-body max-sm:hidden">
              {if file.size, do: Display.size(file.size), else: "–"}
            </td>
            <td phx-click={JS.patch(@paths[file.id])} class="cursor-pointer pr-4 max-sm:hidden">
              <div :if={file.status == :stored} class="flex items-baseline gap-2">
                <span class="text-ui/4.5 font-medium text-content-strong">{day_label(file.stored_at, @time_zone)}</span>
                <.local_datetime at={file.stored_at} time_zone={@time_zone} format={:time_seconds} zone_label={false} class="text-xs text-content-faint" />
              </div>
              <div :if={file.status != :stored} class="flex flex-col items-start gap-0.75">
                <.status_badge file={file} />
                <span class="text-xs text-content-faint">{when_asked(file, @time_zone)}</span>
              </div>
            </td>
            <td phx-click={JS.patch(@paths[file.id])} class="cursor-pointer pr-4 text-xs text-content-muted max-sm:hidden">
              {kept_until(file, @product, @limits, &day_label(&1, @time_zone))}
            </td>
            <td class="pr-4 max-sm:p-0">
              <div class="flex items-center justify-end gap-4">
                <.button
                  :if={@can_download && file.status == :stored}
                  type="link"
                  size="sm"
                  square
                  href={@downloads[file.id]}
                  aria-label={"Download #{file.name}"}
                  title="Download"
                  class="max-sm:hidden"
                >
                  <span class="lucide-download--bold" aria-hidden="true"></span>
                </.button>
                <.link patch={@paths[file.id]} class="flex text-content-faint hover:text-content-body">
                  <span class="lucide-chevron-right size-4 max-sm:size-4.5" aria-hidden="true"></span>
                  <span class="sr-only">Details for {title(file)}</span>
                </.link>
              </div>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr(:file, DeviceFile, required: true)
  attr(:download, :any, required: true, doc: "where to fetch it, or false for its icon alone")

  # A stored image's own picture, or the icon for the kind of file it is, paler
  # for one that isn't here.
  defp tile(assigns) do
    ~H"""
    <span
      :if={@download && Display.image?(@file)}
      data-thumbnail
      class="flex size-9 shrink-0 overflow-clip rounded border border-line-default bg-surface-muted"
    >
      <img src={@download} alt="" loading="lazy" decoding="async" class="size-full object-cover" />
    </span>
    <span :if={!(@download && Display.image?(@file))} class="flex size-9 shrink-0 items-center justify-center rounded bg-surface-muted">
      <span
        class={[Display.icon(@file), "size-4.5", if(@file.status in [:failed, :refused], do: "text-content-faint", else: "text-content-muted")]}
        aria-hidden="true"
      ></span>
    </span>
    """
  end

  attr(:file, DeviceFile, required: true)
  attr(:class, :any, default: nil)

  # Nearly every file is stored, so that goes without saying.
  defp status_badge(assigns) do
    ~H"""
    <.badge :if={@file.status == :uploading} tone="notice" dot class={@class}>Uploading</.badge>
    <.badge :if={@file.status == :failed} tone="alert" dot class={@class}>Upload failed</.badge>
    <.badge :if={@file.status == :refused} tone="alert" dot class={@class}>Refused</.badge>
    """
  end

  attr(:file, DeviceFile, required: true)
  attr(:download, :any, required: true, doc: "where to fetch it, or false when it isn't here or can't be had")
  attr(:can_delete, :boolean, required: true)
  attr(:asking, :boolean, required: true, doc: "whether the delete dialog is open, which has the keys to itself")
  attr(:product, :map, required: true)
  attr(:limits, :map, required: true)
  attr(:time_zone, :string, required: true)

  defp panel(assigns) do
    file = assigns.file

    assigns =
      assign(assigns,
        preview: assigns.download && Display.image?(file) && file.size <= @max_preview_bytes,
        happened: what_happened(file),
        metadata: metadata(file.metadata)
      )

    ~H"""
    <div class="fixed inset-0 z-50 bg-backdrop sm:hidden" phx-click="close-file" aria-hidden="true"></div>
    <div :if={!@asking} id="file-step-up" phx-window-keydown="step-file" phx-key="ArrowUp" phx-value-by="-1" phx-throttle="150" class="hidden"></div>
    <div :if={!@asking} id="file-step-down" phx-window-keydown="step-file" phx-key="ArrowDown" phx-value-by="1" phx-throttle="150" class="hidden"></div>
    <aside
      id="file-panel"
      aria-labelledby="file-panel-title"
      phx-window-keydown={!@asking && "close-file"}
      phx-key="Escape"
      class={[
        "fixed top-(--topbar-height) right-0 bottom-0 z-40 flex w-150 max-w-full flex-col border-l border-line-default bg-surface-raised shadow-[-12px_0_32px_-12px_rgb(0_0_0/0.18)]",
        "max-sm:top-auto max-sm:left-0 max-sm:z-50 max-sm:max-h-[88dvh] max-sm:w-full max-sm:rounded-t-xl max-sm:border-t max-sm:border-l-0"
      ]}
    >
      <div class="flex shrink-0 justify-center pt-2 pb-1 sm:hidden" aria-hidden="true">
        <span class="h-1 w-9 rounded-full bg-line-control"></span>
      </div>
      <div class="min-h-0 flex-1 overflow-y-auto max-sm:pb-6">
        <%!-- The buttons sit beside the name, or under the preview on a phone, so
              the two share a grid with what's between them. --%>
        <div class="grid grid-cols-[minmax(0,1fr)_auto_auto] pb-4.5 max-sm:pb-3">
          <h2
            id="file-panel-title"
            class={[
              "col-start-1 row-start-1 self-center pt-5 pr-4 pl-6 text-lg/6.5 font-semibold wrap-anywhere text-content-strong max-sm:col-span-2 max-sm:pt-2.5 max-sm:pl-4 max-sm:text-base/6",
              @file.ref && "font-mono"
            ]}
          >
            {title(@file)}
          </h2>

          <div :if={@download || @can_delete} class="col-start-2 row-start-1 flex gap-1.5 self-start pt-5 max-sm:col-span-3 max-sm:col-start-1 max-sm:row-start-5 max-sm:gap-2 max-sm:px-4 max-sm:pt-3">
            <.button :if={@download} id="download-file" type="link" size="sm" href={@download} class="max-sm:h-11 max-sm:flex-1 max-sm:rounded-md max-sm:text-sm">
              <span class="lucide-download--bold" aria-hidden="true"></span> Download
            </.button>
            <.button
              :if={@can_delete}
              size="sm"
              phx-click="confirm-delete-file"
              phx-value-id={@file.id}
              class={["text-alert-content max-sm:h-11 max-sm:rounded-md max-sm:text-sm light:text-red-700", if(@download, do: "max-sm:w-28", else: "max-sm:flex-1")]}
            >
              Delete…
            </.button>
          </div>

          <div class="col-start-3 row-start-1 self-start pt-5 pr-6 pl-1.5 max-sm:row-span-2 max-sm:self-center max-sm:pt-2.5 max-sm:pr-4">
            <button
              type="button"
              phx-click="close-file"
              aria-label="Close"
              title="Close"
              class="flex size-7 cursor-pointer items-center justify-center rounded text-content-muted hover:bg-surface-muted hover:text-content-strong focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-focus-ring max-sm:size-8 max-sm:rounded-full max-sm:bg-surface-muted"
            >
              <span class="lucide-x size-4 max-sm:size-3.5" aria-hidden="true"></span>
            </button>
          </div>

          <p class="col-span-3 row-start-2 flex flex-wrap items-center gap-x-2 gap-y-1 px-6 pt-2.5 text-ui/4 text-content-muted max-sm:col-span-2 max-sm:px-4 max-sm:pt-0.5">
            <.status_badge file={@file} />
            <span :if={@file.ref}>{Display.type_label(@file)}</span>
            <.separator :if={@file.ref} />
            <span :if={@file.ref} class="font-mono text-xs">{Display.size(@file.size)}</span>
            <.separator :if={@file.status == :stored} />
            <span :if={@file.status == :stored}><span class="max-sm:hidden">received</span> {ago(@file.stored_at)}</span>
          </p>

          <p :if={explanation(@file)} id="file-why" class="col-span-3 row-start-3 px-6 pt-2.5 text-ui/5 text-content-body max-sm:px-4">{explanation(@file)}</p>

          <section
            :if={@preview}
            id="file-preview"
            class="col-span-3 row-start-4 mt-4.5 flex flex-col gap-2.5 border-t border-line-subtle px-6 pt-4.5 max-sm:mt-3.5 max-sm:border-t-0 max-sm:px-4 max-sm:pt-0"
          >
            <.section_label class="max-sm:hidden">Preview</.section_label>
            <%!-- Keyed on the file, so stepping to the next image doesn't leave the
                  last one's picture up while it loads. --%>
            <div id={"file-preview-#{@file.id}"} class="flex justify-center overflow-clip rounded border border-line-default bg-surface-muted">
              <img src={@download} alt={"Preview of #{@file.name}"} class="max-h-96 min-h-20 max-w-full object-contain" />
            </div>
          </section>
        </div>

        <.section :if={@happened != []} id="file-happened" label="What happened">
          <.fact :for={{at, what} <- @happened} label={happened_at(at, @happened, @time_zone)}>{what}</.fact>
        </.section>

        <.section :if={@metadata != []} id="file-metadata" label="From the device">
          <.fact :for={{key, value} <- @metadata} label={key} mono>{value}</.fact>
        </.section>

        <.section id="file-details" label="Details">
          <.fact :if={@file.made_at} label="Made on the device">{date_and_time(@file.made_at, @time_zone)}</.fact>
          <.fact :if={@file.stored_at} label="Received">{date_and_time(@file.stored_at, @time_zone)}</.fact>
          <.fact :if={@file.status != :uploading} label="Kept until">
            {kept_until(@file, @product, @limits, &to_local_string(&1, @time_zone, :medium_date, false))}
          </.fact>
          <.fact :if={@file.content_type} label="Content type" value_mono>{@file.content_type}</.fact>
          <.fact :if={@file.ref} label="Reference" value_mono>{@file.ref}</.fact>
          <.fact :if={@file.sha256} label="SHA-256" value_mono>{@file.sha256}</.fact>
        </.section>
      </div>

      <footer class="flex h-10 shrink-0 items-center gap-4 border-t border-line-subtle bg-surface px-6 text-2xs text-content-faint max-sm:hidden">
        <span class="flex items-center gap-1.5"><.kbd>↑ ↓</.kbd>
        Next file</span>
        <span class="flex items-center gap-1.5"><.kbd>esc</.kbd>
        Close</span>
      </footer>
    </aside>
    """
  end

  defp separator(assigns) do
    ~H"""
    <span class="text-line-control" aria-hidden="true">·</span>
    """
  end

  attr(:class, :any, default: nil)
  slot(:inner_block, required: true)

  defp section_label(assigns) do
    ~H"""
    <h3 class={["text-label font-semibold text-content-faint uppercase", @class]}>{render_slot(@inner_block)}</h3>
    """
  end

  attr(:id, :string, required: true)
  attr(:label, :string, required: true)
  slot(:inner_block, required: true)

  defp section(assigns) do
    ~H"""
    <section id={@id} class="flex flex-col gap-2.5 border-t border-line-subtle px-6 py-4.5 max-sm:p-4">
      <.section_label>{@label}</.section_label>
      <dl class="flex flex-col gap-2 text-xs max-sm:text-ui/4.5">{render_slot(@inner_block)}</dl>
    </section>
    """
  end

  attr(:label, :string, required: true)
  attr(:mono, :boolean, default: false, doc: "set the label and the value in mono")
  attr(:value_mono, :boolean, default: false)
  slot(:inner_block, required: true)

  defp fact(assigns) do
    ~H"""
    <div class="flex items-start gap-3">
      <dt class={["w-32 shrink-0 wrap-anywhere text-content-faint", @mono && "font-mono"]}>{@label}</dt>
      <dd class={["min-w-0 flex-1 wrap-anywhere text-content-strong", (@mono || @value_mono) && "font-mono"]}>{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  slot(:inner_block, required: true)

  defp kbd(assigns) do
    ~H"""
    <kbd class="inline-flex items-center rounded-xs border border-line-control px-1.25 py-px font-mono text-2xs/3.5 text-content-body">{render_slot(@inner_block)}</kbd>
    """
  end

  attr(:file, DeviceFile, required: true)

  # Only a stored file is anywhere but in this list.
  defp delete_dialog(%{file: %{status: :stored}} = assigns) do
    ~H"""
    <Dialog.confirm id="delete-file-dialog" title={"Delete #{@file.name}?"} on_cancel={JS.push("cancel-delete-file")}>
      <p>
        This deletes the copy {NervesHub.Branding.friendly_platform_name()} has, and can't be undone. Devices usually delete their own copy once a file is stored.
      </p>
      <:actions>
        <.button style="danger-solid" phx-click="delete-file" phx-value-id={@file.id}>Delete file</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  defp delete_dialog(assigns) do
    ~H"""
    <Dialog.confirm
      id="delete-file-dialog"
      title={if DeviceFile.counted_together?(@file), do: "Delete this entry?", else: "Delete the entry for #{@file.name}?"}
      on_cancel={JS.push("cancel-delete-file")}
    >
      <p>This takes it off the list, and can't be undone. {NervesHub.Branding.friendly_platform_name()} never had the file, so there's nothing else to delete.</p>
      <:actions>
        <.button style="danger-solid" phx-click="delete-file" phx-value-id={@file.id}>Delete entry</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  defp turned_off(product, device) do
    cond do
      not FileUploads.enabled?() -> :platform
      not product.extensions.file_uploads -> :product
      not device.extensions.file_uploads -> :device
      true -> nil
    end
  end

  defp download_path(%{org: org, product: product, device: device}, file) do
    ~p"/org/#{org}/#{product}/devices/#{device}/files/#{file.id}/download"
  end

  defp max_thumbnail_bytes(), do: @max_thumbnail_bytes

  # The ones counted together came after the ones with a row each.
  defp title(%DeviceFile{ref: nil, refused_count: 1}), do: "Refused 1 more time"
  defp title(%DeviceFile{ref: nil, refused_count: count}), do: "Refused #{delimited(count)} more times"
  defp title(%DeviceFile{name: name}), do: name

  # What the device said about the file, each value as text.
  defp metadata(metadata) do
    metadata
    |> Enum.sort()
    |> Enum.map(fn
      {key, value} when is_binary(value) -> {key, value}
      {key, value} -> {key, Jason.encode!(value)}
    end)
  end

  defp when_asked(%DeviceFile{status: :uploading, asked_at: at}, _time_zone), do: "Started #{ago(at)}"

  # From the first refusal counted to the last.
  defp when_asked(%DeviceFile{ref: nil, inserted_at: first, asked_at: last}, time_zone) do
    first_day = day_label(first, time_zone)
    last_day = day_label(last, time_zone)
    last_time = to_local_string(last, time_zone, :time, false)

    "#{first_day}, #{to_local_string(first, time_zone, :time, false)} to " <>
      if(first_day == last_day, do: last_time, else: "#{last_day}, #{last_time}")
  end

  defp when_asked(%DeviceFile{asked_at: at}, time_zone),
    do: "#{day_label(at, time_zone)}, #{to_local_string(at, time_zone, :time_seconds, false)}"

  # "6.8 MB · today, 2:15 PM", with the day mid-sentence.
  defp phone_line(%DeviceFile{ref: nil} = file, time_zone), do: when_asked(file, time_zone)

  defp phone_line(%DeviceFile{status: :uploading} = file, _time_zone),
    do: "#{Display.size(file.size)} · started #{ago(file.asked_at)}"

  defp phone_line(file, time_zone) do
    at = file.stored_at || file.asked_at

    day =
      case day_label(at, time_zone) do
        day when day in ["Today", "Yesterday"] -> String.downcase(day)
        day -> day
      end

    "#{Display.size(file.size)} · #{day}, #{to_local_string(at, time_zone, :time, false)}"
  end

  defp kept_until(%DeviceFile{status: :uploading}, _product, _limits, _format), do: "—"

  defp kept_until(file, product, limits, format) do
    case DeviceFiles.kept_until(file, product, limits) do
      nil -> "No end date"
      at -> format.(at)
    end
  end

  defp date_and_time(at, time_zone), do: to_local_string(at, time_zone, :medium_datetime_seconds, false)

  # The panel's sentence on what a file's status means, where it isn't stored.
  defp explanation(%DeviceFile{status: :stored}), do: nil

  defp explanation(%DeviceFile{status: :uploading}),
    do: "The device is sending it. It can be opened once all of it has arrived."

  defp explanation(%DeviceFile{reason: :not_received}),
    do:
      "The file never arrived. If the device still has it, it can ask to send it again and this entry picks up from there."

  defp explanation(%DeviceFile{reason: :size_mismatch}) do
    "What arrived wasn't the size the device said it would be, so it wasn't kept. " <>
      "If the device still has the file, it can ask to send it again and this entry picks up from there."
  end

  defp explanation(%DeviceFile{ref: nil} = file) do
    "#{Display.why(file)}. The first #{DeviceFiles.max_refused_records_a_day()} files refused in 24 hours each have an entry, " <>
      "and this counts the rest."
  end

  defp explanation(%DeviceFile{reason: :too_large} = file), do: "#{Display.why(file)}, so it wasn't sent."

  defp explanation(%DeviceFile{status: :refused} = file),
    do:
      "#{Display.why(file)}. The device was told when it can ask again, and this entry picks up from there if it does."

  # Only for one that isn't stored: for one that is, when it arrived says it all.
  defp what_happened(%DeviceFile{status: :stored}), do: []

  defp what_happened(%DeviceFile{ref: nil} = file),
    do: [{file.inserted_at, "The first of these was refused"}, {file.asked_at, "The last of them was"}]

  defp what_happened(%DeviceFile{status: :refused} = file),
    do: [{file.asked_at, "The device asked to send the file, and was refused"}]

  defp what_happened(%DeviceFile{status: :uploading} = file), do: asked(file)

  defp what_happened(%DeviceFile{status: :failed} = file) do
    expired =
      if file.url_expires_at && DateTime.before?(file.url_expires_at, file.failed_at),
        do: [{file.url_expires_at, "The upload link expired"}],
        else: []

    failed =
      if file.reason == :size_mismatch,
        do: "The wrong size had arrived, so it was deleted and marked as failed",
        else: "Nothing had arrived, so it was marked as failed"

    asked(file) ++ expired ++ [{file.failed_at, failed}]
  end

  # A device asks again for one it didn't get sent, which keeps when it first did.
  defp asked(%DeviceFile{accepted_at: first, asked_at: last}) do
    if is_nil(first) or DateTime.diff(last, first) == 0,
      do: [{last, "The device asked to send the file"}],
      else: [{first, "The device asked to send the file"}, {last, "It asked again"}]
  end

  # The time alone while all of it was today, as the list's own days have it.
  defp happened_at(at, happened, time_zone) do
    format =
      if Enum.all?(happened, fn {at, _what} -> day_label(at, time_zone) == "Today" end),
        do: :time_seconds,
        else: :short_datetime_seconds

    to_local_string(at, time_zone, format, false)
  end

  defp delimited(count), do: Number.Delimit.number_to_delimited(count, precision: 0)

  defp ago(at) do
    case from_now(at) do
      "now" -> "just now"
      ago -> ago
    end
  end
end
