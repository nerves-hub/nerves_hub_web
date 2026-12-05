defmodule NervesHubWeb.Live.Product.ComponentModel do
  @moduledoc """
  One component model in a product, opened from its Components page: how
  many there are and how many are missing, then its versions.

  The model is in the path as its components report it, namespace, vendor
  and model, so a model with a `/` in it (a container's repository) is one
  encoded segment; a model no device in the product reports, or any model
  while the product's components are off, is not found. Versions are listed
  by the `versions` key they fill: under each, the files uploaded for it
  (`NervesHub.ComponentArtifacts`), newest first, each with how many of the
  model's components run it and which deployment groups' current releases
  send it, then any version components report that nobody uploaded. Under
  the versions come the components whose update failed on their group's
  current release (`NervesHub.ComponentUpdates.failures/3`), which a member
  who can manage releases can send again, all at once. `?upload=version`
  opens the upload dialog (`NervesHubWeb.Components.ComponentArtifactUpload`).
  Built from every device in the product, as the Components page is, so a
  member who sees only some devices doesn't get it (`RequireEveryDevice`).
  """

  use NervesHubWeb, :live_view

  import NervesHubWeb.Components.ComponentPages, only: [bar: 1, model_path: 2, percent: 2, spread: 1]
  import NervesHubWeb.Components.Fleet, only: [delimited: 1, count_noun: 3]
  import NervesHubWeb.Components.ProductList, only: [format_megabytes: 1, short_uuid: 1, uploaded_label: 2]

  alias NervesHub.ComponentArtifacts
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentUpdates
  alias NervesHub.ComponentUpdates.ComponentStatus
  alias NervesHub.Devices.Components
  alias NervesHub.Devices.DeviceComponent
  alias NervesHubWeb.Components.ComponentArtifactUpload
  alias NervesHubWeb.Components.Dialog
  alias NervesHubWeb.Mounts.RequireEveryDevice

  on_mount(RequireEveryDevice)

  # How many failed components the page lists; Retry all sends every one.
  @failures_shown 10

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def mount(%{"namespace" => namespace, "vendor" => vendor, "model" => model}, _session, socket) do
    %{current_scope: scope} = socket.assigns
    product = scope.product

    # With components off, the product has no Components pages to reach.
    summary =
      (product.extensions.components &&
         Components.model_summary(product, %{namespace: namespace, vendor: vendor, model: model})) ||
        raise Ecto.NoResultsError, queryable: DeviceComponent

    socket
    |> assign(:product, product)
    |> assign(:model, summary)
    |> assign(:page_title, "#{DeviceComponent.model_label(summary)} · #{product.name} Components")
    |> sidebar_tab(:components)
    |> assign(:deleting, nil)
    |> load_versions_when_connected()
    |> ok()
  end

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def handle_params(params, _uri, socket) do
    uploading? =
      params["upload"] == "version" and authorized?(:"component_artifact:upload", socket.assigns.current_scope)

    if Map.get(socket.assigns, :uploading?, false) and !uploading?, do: ComponentArtifactUpload.discard_closed_uploads()

    socket
    |> assign(:uploading?, uploading?)
    |> noreply()
  end

  @impl Phoenix.LiveView
  @decorate requires_permission(:"component_artifact:delete")
  def handle_event("confirm-delete", %{"uuid" => uuid}, socket) do
    socket
    |> assign(:deleting, ComponentArtifacts.get(socket.assigns.product, uuid))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("cancel-delete", _params, socket) do
    socket
    |> assign(:deleting, nil)
    |> noreply()
  end

  @decorate requires_permission(:"component_artifact:delete")
  def handle_event("delete", _params, %{assigns: %{deleting: %ComponentArtifact{} = artifact}} = socket) do
    case ComponentArtifacts.delete(artifact) do
      {:ok, _artifact} ->
        socket
        |> assign(:deleting, nil)
        |> load_versions()
        |> put_flash(:info, "Version #{ComponentArtifact.display_version(artifact)} deleted.")
        |> noreply()

      {:error, :in_release} ->
        socket
        |> assign(:deleting, nil)
        |> put_flash(
          :error,
          "Version #{ComponentArtifact.display_version(artifact)} is in a release, so it can't be deleted."
        )
        |> noreply()

      {:error, :already_deleted} ->
        socket
        |> assign(:deleting, nil)
        |> load_versions()
        |> put_flash(:info, "Version #{ComponentArtifact.display_version(artifact)} was already deleted.")
        |> noreply()

      {:error, _reason} ->
        socket
        |> assign(:deleting, nil)
        |> put_flash(:error, "The version couldn't be deleted. Try again.")
        |> noreply()
    end
  end

  @decorate requires_permission(:"component_artifact:delete")
  def handle_event("delete", _params, socket) do
    socket
    |> assign(:deleting, nil)
    |> noreply()
  end

  @decorate requires_permission(:"deployment_group:release:manage")
  def handle_event("retry-failures", _params, socket) do
    %{product: product, model: model, current_scope: scope} = socket.assigns
    {:ok, devices} = ComponentUpdates.retry_failures(product, model, scope.user)

    message =
      case devices do
        0 -> "Nothing to retry. Each failed update was already sent again or no longer applies."
        devices -> "Sent again to #{count_noun(devices, "device", "devices")}."
      end

    socket
    |> load_versions()
    |> put_flash(:info, message)
    |> noreply()
  end

  # Counting what the model's components run reads every one of them, so
  # the first render, before the page connects, leaves the versions out.
  defp load_versions_when_connected(socket) do
    if connected?(socket), do: load_versions(socket), else: assign(socket, :loaded?, false)
  end

  defp load_versions(socket) do
    %{product: product, model: model} = socket.assigns

    running = Components.model_versions(product, model)
    artifacts = ComponentArtifacts.list_for_model(product, model)

    socket
    |> assign(:loaded?, true)
    |> assign(:running, running)
    |> assign(:artifacts, artifacts)
    |> assign(:sent_by, ComponentArtifacts.sent_by(artifacts))
    |> assign(:sections, sections(running, artifacts))
    |> assign(:failures, ComponentUpdates.failures(product, model, @failures_shown))
  end

  # One section per key, `firmware` first: the files uploaded for it, newest
  # first, then the versions components report that nobody uploaded, most
  # common first.
  defp sections(running, artifacts) do
    by_key = Enum.group_by(artifacts, & &1.key)

    (Map.keys(running) ++ Map.keys(by_key))
    |> Enum.uniq()
    |> Enum.sort_by(&{&1 != "firmware", &1})
    |> Enum.map(fn key ->
      reported = Map.get(running, key, [])
      counts = Map.new(reported)
      uploaded = Map.get(by_key, key, [])
      uploaded_versions = MapSet.new(uploaded, & &1.version)

      %{
        key: key,
        uploaded: Enum.map(uploaded, &{&1, Map.get(counts, &1.version, 0)}),
        reported: Enum.reject(reported, fn {version, _count} -> MapSet.member?(uploaded_versions, version) end),
        running: length(reported)
      }
    end)
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <NervesHubWeb.Layouts.sidebar flash={@flash} current_scope={@current_scope} sidebar_tab={@sidebar_tab}>
      <:top_bar>
        <.breadcrumb navigate={~p"/org/#{@current_scope.org}/#{@product}/components"} root_label="Components">
          <:crumb>{DeviceComponent.model_label(@model)}</:crumb>
          <:note>{@model.namespace} · {@model.vendor} · {@model.model}</:note>
        </.breadcrumb>

        <div :if={authorized?(:"component_artifact:upload", @current_scope)} class="flex shrink-0 items-center gap-2 sm:mr-6">
          <.button style="primary" type="link" patch={model_path(@current_scope, @model) <> "?upload=version"}>
            <span class="lucide-upload" aria-hidden="true"></span><span class="max-sm:hidden">Upload version</span>
          </.button>
        </div>
      </:top_bar>

      <div class="@container h-0 flex-1 overflow-y-auto overscroll-y-none">
        <div class="flex flex-col gap-5 p-4 sm:p-6">
          <div class="flex flex-wrap items-baseline justify-between gap-x-6 gap-y-1">
            <p class="text-ui text-content-body">{String.capitalize(spread(@model))}.</p>
            <p id="model-total" class="text-xs text-content-muted">
              {delimited(@model.count)} on {count_noun(@model.devices, "device", "devices")}
            </p>
          </div>

          <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <div id="model-working" class="flex flex-col gap-1.5 rounded-card border border-line-default bg-surface-raised px-4 py-3.5">
              <span class="text-label font-semibold text-content-muted uppercase">Working</span>
              <span class="text-figure text-content-strong">{delimited(@model.working)}</span>
              <span class="text-xs text-content-muted">{percent(@model.working, @model.count)} of them</span>
            </div>
            <div
              id="model-missing"
              class={[
                "flex flex-col gap-1.5 rounded-card border px-4 py-3.5",
                if(@model.missing > 0, do: "border-alert/30 bg-alert-soft", else: "border-line-default bg-surface-raised")
              ]}
            >
              <span class={["flex items-center gap-1.5 text-label font-semibold uppercase", if(@model.missing > 0, do: "text-alert-content", else: "text-content-muted")]}>
                <span :if={@model.missing > 0} class="size-1.5 rounded-full bg-alert"></span> Missing
              </span>
              <span class="text-figure text-content-strong">{delimited(@model.missing)}</span>
              <span :if={@model.missing == 0} class="text-xs text-content-muted">None missing</span>
              <span :if={@model.missing > 0} class="text-xs text-content-muted">on {count_noun(@model.missing_devices, "device", "devices")}</span>
            </div>
          </div>

          <div :if={@loaded?} id="model-versions" class="flex flex-col overflow-clip rounded-card border border-line-default bg-surface-raised">
            <div class="flex flex-wrap items-start justify-between gap-x-8 gap-y-3 border-b border-line-default px-4 py-3.5">
              <div class="flex max-w-xl min-w-0 flex-col gap-1">
                <div class="flex flex-wrap items-baseline gap-x-2">
                  <h2 class="text-card-title text-content-strong">Versions</h2>
                  <span :for={section <- @sections} class="font-mono text-xs text-content-muted">{section.key}</span>
                  <span class="text-xs text-content-muted">· {length(@artifacts)} uploaded</span>
                </div>
                <p class="text-xs/4 text-content-muted">
                  Each file sets one of the versions this model reports.
                </p>
              </div>
              <.distribution versions={Map.get(@running, "firmware", [])} total={@model.count} />
            </div>

            <div class="flex h-9 items-center gap-4 border-b border-line-default bg-surface-muted px-4 text-label text-content-muted uppercase @max-3xl:hidden">
              <span class="w-40 shrink-0">Version</span>
              <span class="grow">File</span>
              <span class="w-48 shrink-0">Running on</span>
              <span class="w-36 shrink-0">Sent by</span>
              <span class="w-18 shrink-0">Size</span>
              <span class="w-24 shrink-0">Uploaded</span>
              <span class="w-7 shrink-0"></span>
            </div>

            <p :if={@sections == []} id="model-no-versions" class="px-4 py-6 text-ui text-content-muted">
              Its components don't report any versions yet, and nothing's uploaded for it.
            </p>

            <section :for={section <- @sections} id={"versions-#{section.key}"}>
              <div class="flex h-8.5 items-center gap-2 border-b border-line-subtle bg-surface-muted px-4 text-xs">
                <span class="font-mono font-semibold text-content-strong">{section.key}</span>
                <span class="text-content-muted">{length(section.uploaded)} uploaded · {section.running} running</span>
              </div>

              <div
                :for={{{artifact, count}, index} <- Enum.with_index(section.uploaded)}
                id={"artifact-#{artifact.uuid}"}
                class="flex min-h-13 items-center gap-4 border-b border-line-subtle px-4 py-2.5 @max-3xl:flex-wrap @max-3xl:gap-y-2"
              >
                <div class="flex w-40 shrink-0 items-baseline gap-2">
                  <span class="truncate font-mono text-ui/4 text-content-strong">{ComponentArtifact.display_version(artifact)}</span>
                  <span :if={artifact.label} class="truncate font-mono text-xs text-content-muted">{artifact.version}</span>
                  <.badge :if={index == 0 and length(section.uploaded) > 1} tone="notice">Newest</.badge>
                </div>
                <div class="flex min-w-0 grow basis-0 flex-col gap-0.5">
                  <span class="truncate font-mono text-xs text-content-body">{artifact.filename}</span>
                  <span class="truncate font-mono text-2xs text-content-muted">sha256 {short_uuid(artifact.sha256)}</span>
                </div>
                <.running_on count={count} total={@model.count} />
                <.sent_by sent_by={Map.fetch!(@sent_by, artifact.id)} />
                <span class="w-18 shrink-0 font-mono text-xs text-content-body">{format_megabytes(artifact.size)}</span>
                <span class="w-24 shrink-0 text-xs text-content-body">{uploaded_label(DateTime.to_naive(artifact.inserted_at), @time_zone)}</span>
                <span class="flex w-7 shrink-0 justify-end">
                  <.button
                    :if={authorized?(:"component_artifact:delete", @current_scope)}
                    size="sm"
                    square
                    aria-label={"Delete #{ComponentArtifact.display_version(artifact)}"}
                    phx-click="confirm-delete"
                    phx-value-uuid={artifact.uuid}
                  >
                    <span class="lucide-trash" aria-hidden="true"></span>
                  </.button>
                </span>
              </div>

              <div
                :for={{version, count} <- section.reported}
                class="flex min-h-11 items-center gap-4 border-b border-line-subtle px-4 py-2 text-content-muted @max-3xl:flex-wrap @max-3xl:gap-y-2"
              >
                <span class="w-40 shrink-0 truncate font-mono text-ui/4">{version}</span>
                <span class="grow basis-0 text-xs">Not uploaded</span>
                <span class="flex w-48 shrink-0 items-center gap-2">
                  <span class="font-mono text-ui/4 text-content-body">{delimited(count)}</span>
                  <span class="text-xs">as reported</span>
                </span>
                <span class="w-36 shrink-0"></span>
                <span class="w-18 shrink-0"></span>
                <span class="w-24 shrink-0"></span>
                <span class="w-7 shrink-0"></span>
              </div>
            </section>
          </div>

          <.failures :if={@loaded?} failures={@failures} model={@model} current_scope={@current_scope} />
        </div>
      </div>

      <.live_component
        :if={@uploading?}
        module={ComponentArtifactUpload}
        id="component-artifact-upload"
        current_scope={@current_scope}
        models={[@model]}
        fixed_model={true}
        title={"Upload a version of #{DeviceComponent.model_label(@model)}"}
        hint={upload_hint(@model)}
        on_cancel={JS.patch(model_path(@current_scope, @model))}
      >
        <:subtitle>
          <span class="font-mono">{@model.namespace} · {@model.vendor} · {@model.model}</span>. Nothing is sent to a device until a release includes it.
        </:subtitle>
      </.live_component>

      <Dialog.confirm :if={@deleting} id="delete-artifact" title={"Delete #{ComponentArtifact.display_version(@deleting)}?"} on_cancel={JS.push("cancel-delete")}>
        <p class="text-ui/5 text-content-body">
          The file <span class="font-mono">{@deleting.filename}</span> is deleted, and no release can send it. Components already running it keep it.
        </p>
        <:actions>
          <.button style="danger-solid" phx-click="delete">Delete</.button>
        </:actions>
      </Dialog.confirm>
    </NervesHubWeb.Layouts.sidebar>
    """
  end

  defp upload_hint(%{namespace: "zigbee"}), do: "A Zigbee OTA file for this model"
  defp upload_hint(%{namespace: "mcu"}), do: "A .uf2 file, or any file the device flashes"
  defp upload_hint(_model), do: "Any file the device installs on this model"

  attr(:sent_by, :map, required: true)

  defp sent_by(%{sent_by: %{groups: [group]}} = assigns) do
    assigns = assign(assigns, :group, group)

    ~H"""
    <span class="flex w-36 shrink-0 flex-col gap-0.5">
      <span class="truncate text-ui/4 text-content-body">{@group.name}</span>
      <span class="truncate text-xs text-content-muted">current release <span class="font-mono">{@group.version}</span></span>
    </span>
    """
  end

  defp sent_by(%{sent_by: %{groups: [first | rest]}} = assigns) do
    assigns = assign(assigns, first: first, rest: length(rest))

    ~H"""
    <span class="flex w-36 shrink-0 flex-col gap-0.5">
      <span class="truncate text-ui/4 text-content-body">{@first.name} and {@rest} more</span>
      <span class="truncate text-xs text-content-muted">their current releases</span>
    </span>
    """
  end

  defp sent_by(%{sent_by: %{released?: true}} = assigns) do
    ~H"""
    <span class="w-36 shrink-0 text-xs text-content-muted">Earlier releases only</span>
    """
  end

  defp sent_by(assigns) do
    ~H"""
    <span class="w-36 shrink-0 text-xs text-content-muted">No release yet</span>
    """
  end

  attr(:failures, :any, required: true, doc: "`{rows, total}`")
  attr(:model, :map, required: true)
  attr(:current_scope, :map, required: true)

  defp failures(%{failures: {_rows, 0}} = assigns), do: ~H""

  defp failures(assigns) do
    {rows, total} = assigns.failures
    assigns = assign(assigns, rows: rows, total: total)

    ~H"""
    <section id="model-failures" aria-labelledby="model-failures-title" class="flex flex-col overflow-clip rounded-card border border-line-default bg-surface-raised">
      <div class="flex flex-wrap items-center justify-between gap-x-4 gap-y-1 border-b border-line-subtle px-4 py-3.5">
        <div class="flex min-w-0 flex-wrap items-baseline gap-x-2.5 gap-y-1">
          <h2 id="model-failures-title" class="text-card-title text-content-strong">Didn’t update</h2>
          <p class="text-xs/4 text-content-muted">Updates that failed. Other components on each device aren’t affected.</p>
        </div>
        <button
          :if={authorized?(:"deployment_group:release:manage", @current_scope)}
          type="button"
          phx-click="retry-failures"
          class="shrink-0 cursor-pointer text-ui/4.5 text-notice-content hover:underline"
        >
          Retry all {delimited(@total)}
        </button>
      </div>

      <div
        :for={failure <- @rows}
        id={"failure-#{failure.status.id}"}
        class="flex items-center gap-4 border-b border-line-subtle px-4 py-3 last:border-b-0 @max-3xl:flex-wrap @max-3xl:gap-y-1"
      >
        <span class="flex w-42.5 min-w-0 shrink-0 flex-col gap-0.5">
          <.link
            navigate={~p"/org/#{@current_scope.org}/#{@current_scope.product}/devices/#{failure.device.identifier}"}
            class="truncate font-mono text-xs/4 text-content-strong hover:underline"
          >
            {failure.device.identifier}
          </.link>
          <span class="truncate font-mono text-2xs text-content-muted">{failure.component.serial}</span>
        </span>
        <%!-- A long group name gives way before the versions do. --%>
        <span class="flex w-62.5 min-w-0 shrink-0 items-baseline gap-1 text-ui/4.5 text-content-body">
          <span class="min-w-0 truncate">{failure.deployment_group.name}</span>
          <span class="shrink-0 text-content-faint">·</span>
          <span class="shrink-0 font-mono text-xs whitespace-nowrap">
            <span :if={failure.artifact.key != "firmware"} class="text-content-muted">{failure.artifact.key}</span>
            <.version_change failure={failure} />
          </span>
        </span>
        <span class="min-w-0 grow basis-0 text-ui/4.5 text-alert-content @max-3xl:basis-full">{failure_text(failure.status)}</span>
        <span class="w-30 shrink-0 text-right text-ui/4.5 text-content-muted @max-3xl:hidden">{from_now(failure.status.updated_at)}</span>
      </div>

      <p :if={@total > length(@rows)} class="px-4 py-3 text-xs text-content-muted">
        And {delimited(@total - length(@rows))} more<span :if={authorized?(:"deployment_group:release:manage", @current_scope)}>, which Retry all sends again too</span>.
      </p>
    </section>
    """
  end

  attr(:failure, :map, required: true)

  defp version_change(assigns) do
    assigns = assign(assigns, :from, Map.get(assigns.failure.component.versions, assigns.failure.artifact.key))

    ~H"""
    <span :if={@from}>{@from} →</span> {ComponentArtifact.display_version(@failure.artifact)}
    """
  end

  # What went wrong, as the device said or as the next snapshot showed.
  defp failure_text(%ComponentStatus{reported_version: reported}) when is_binary(reported),
    do: "Installed, then still reported #{reported}"

  defp failure_text(%ComponentStatus{reason: reason, detail: detail}) when is_binary(detail),
    do: "#{reason_label(reason)}: #{detail}"

  defp failure_text(%ComponentStatus{reason: reason}), do: reason_label(reason)

  defp reason_label(:not_applicable), do: "Can’t take this file"
  defp reason_label(:download_failed), do: "Couldn’t download it"
  defp reason_label(:checksum_mismatch), do: "Checksum mismatch"
  defp reason_label(:rejected), do: "The component refused it"
  defp reason_label(:install_failed), do: "Install failed"
  defp reason_label(:rolled_back), do: "Rolled back"
  defp reason_label(:unreachable), do: "Stopped answering"
  defp reason_label(:cancelled), do: "Cancelled"
  defp reason_label(:interrupted), do: "Interrupted"
  defp reason_label(_reason), do: "Failed"

  attr(:count, :integer, required: true)
  attr(:total, :integer, required: true)

  defp running_on(assigns) do
    ~H"""
    <span class="flex w-48 shrink-0 items-center gap-2.5">
      <span class="w-12 shrink-0 font-mono text-ui/4 text-content-strong">{delimited(@count)}</span>
      <span class="w-16 shrink-0"><.bar segments={[{@count, "bg-success"}]} total={max(@total, 1)} /></span>
      <span class="font-mono text-2xs text-content-muted">{percent(@count, @total)}</span>
    </span>
    """
  end

  attr(:versions, :list, required: true)
  attr(:total, :integer, required: true)

  # How the model's components split by firmware: the three most common
  # versions, darkest first, then the rest.
  defp distribution(assigns) do
    {top, rest} = Enum.split(assigns.versions, 3)
    shades = ["bg-content-strong", "bg-content-faint", "bg-line-strong"]

    assigns =
      assigns
      |> assign(:legend, Enum.zip(top, shades))
      |> assign(:rest, Enum.sum_by(rest, &elem(&1, 1)))

    ~H"""
    <div :if={@versions != []} id="model-distribution" class="flex w-full max-w-105 flex-col gap-2">
      <div class="flex items-baseline justify-between gap-4 text-xs text-content-muted">
        <span><span class="font-mono text-content-strong">{delimited(@total)}</span> in this product, by <span class="font-mono">firmware</span></span>
        <span>{count_noun(length(@versions), "version", "versions")} running</span>
      </div>
      <.bar segments={Enum.map(@legend, fn {{_version, count}, shade} -> {count, shade} end) ++ [{@rest, "bg-line-default"}]} total={@total} />
      <div class="flex flex-wrap gap-x-3 gap-y-1 font-mono text-2xs text-content-muted">
        <span :for={{{version, count}, shade} <- @legend} class="flex items-center gap-1.5">
          <span class={["size-2 rounded-xs", shade]}></span>
          <span class="text-content-body">{version}</span> {delimited(count)}
        </span>
      </div>
    </div>
    """
  end
end
