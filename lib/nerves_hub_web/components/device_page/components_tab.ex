defmodule NervesHubWeb.Components.DevicePage.ComponentsTab do
  @moduledoc """
  What the device is connected to, from its `components` snapshots: a
  microcontroller on a UART, Zigbee and Z-Wave nodes, a USB peripheral, the
  containers it runs.

  Components are grouped by namespace, missing ones first in each group, and
  shown as rows or as cards by the user's `component_view` preference. A row
  or card opens a side panel (`?component=<id>`) with why it needs attention,
  how its update is going, what it is, what has happened to it, and the two
  things a person can do about a missing one: ask the device to look again, or
  forget it.

  The list is read when the tab opens, and again as the device says anything
  about its components or their updates (`reread/1`), which the page holds to
  about once a second. Moving between components (↑ ↓, or a click) only
  changes `?component=`, so it reads the list from memory, and a panel being
  left cancels its ClickHouse read.

  Asking before Forget goes through `Dialog.confirm/1`, driven by
  `:forgetting_component`. Send a version asks the same way, driven by
  `:sending_version`.

  A component is Working, Missing, or somewhere in an update its deployment
  group's release or a person sent it (`ComponentStatuses`). Its readings and state show
  in the Reading column, the cards and the panel (`ComponentReadings`), but
  don't change its status. Error and Warning wait for thresholds and faults.

  A component's panel loads its history, its readings over the last few hours
  and its state over the last day from ClickHouse in one task. When a new
  reading or state change arrives for it, the panel loads them again once the
  analytics buffer has written them, and at most once in that time however
  many arrive.
  """

  use NervesHubWeb, tab_component: :components

  import NervesHubWeb.Components.ComponentPages, only: [model_path: 2, new_version: 1]

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Accounts.User.DisplayPreferences
  alias NervesHub.ComponentArtifacts
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentUpdates
  alias NervesHub.Devices.Components
  alias NervesHub.Devices.DeviceComponent
  alias NervesHubWeb.Components.DateTimes
  alias NervesHubWeb.Components.DeploymentGroups
  alias NervesHubWeb.Components.DevicePage.ComponentReadings
  alias NervesHubWeb.Components.DevicePage.ComponentStatuses
  alias NervesHubWeb.Components.DevicePage.TabNotice
  alias NervesHubWeb.Components.Dialog
  alias NervesHubWeb.Components.Fleet
  alias Phoenix.LiveView.Socket

  # How long after asking the device to look again another ask is refused.
  @refresh_interval_seconds 10

  def tab_params(params, _uri, socket) do
    socket
    |> assign_new(:component_filter, fn -> :all end)
    |> assign_new(:forgetting_component, fn -> nil end)
    |> assign_new(:sending_version, fn -> nil end)
    |> then(&if(Map.has_key?(&1.assigns, :components), do: &1, else: load_components(&1)))
    |> select_component(params["component"])
    |> cont()
  end

  # Only assigns this tab alone owns. `:component_dot` is the page's, since the
  # tab's dot shows on every tab.
  def cleanup() do
    [
      :components,
      :components_reported_at,
      :component_filter,
      :selected_component,
      :component_history,
      :component_series,
      :component_reload,
      :forgetting_component,
      :sending_version,
      :components_refreshed_at
    ]
  end

  defp load_components(socket) do
    %{rows: rows, reported_at: reported_at, dot: dot} =
      ComponentStatuses.load(socket.assigns.product, socket.assigns.device)

    socket
    |> assign(:components, rows)
    |> assign(:components_reported_at, reported_at)
    |> assign(:component_dot, dot)
  end

  defp select_component(socket, nil) do
    socket
    |> Phoenix.LiveView.cancel_async(:component_detail)
    |> assign(:selected_component, nil)
    |> assign(:component_history, nil)
    |> assign(:component_series, nil)
  end

  defp select_component(socket, id) do
    case Enum.find(socket.assigns.components, &(to_string(&1.component.id) == id)) do
      nil ->
        select_component(socket, nil)

      row ->
        socket
        |> assign(:selected_component, row)
        |> assign(:component_history, nil)
        |> assign(:component_series, nil)
        |> load_detail(row.component)
    end
  end

  # Everything the panel reads from ClickHouse, in one task. The window ends
  # when the task runs, so the timeline and its "now" agree. A read still
  # running for the component before is cancelled rather than left to finish.
  defp load_detail(socket, component) do
    socket
    |> Phoenix.LiveView.cancel_async(:component_detail)
    |> start_async(:component_detail, fn ->
      now = DateTime.utc_now()
      from = DateTime.add(now, -24, :hour)

      %{
        history: Components.history(component),
        series: %{
          readings: if(component.readings != %{}, do: Components.readings_history(component, now)),
          states: Components.state_history(component, from),
          from: from,
          now: now
        }
      }
    end)
  end

  def hooked_async(:component_detail, {:ok, %{history: history, series: series}}, socket) do
    socket
    |> assign(:component_history, history)
    |> assign(:component_series, series)
    |> halt()
  end

  # ClickHouse not answering leaves the Recent list and the charts empty
  # rather than the panel broken.
  def hooked_async(:component_detail, {:exit, _reason}, socket) do
    now = DateTime.utc_now()

    socket
    |> assign(:component_history, [])
    |> assign(:component_series, %{
      readings: %{window: :six_hours, series: %{}},
      states: %{},
      from: DateTime.add(now, -24, :hour),
      now: now
    })
    |> halt()
  end

  def hooked_async(_name, _result, socket), do: {:cont, socket}

  @decorate requires_membership()
  def hooked_event("set-component-view", %{"view" => view}, socket) do
    scope = socket.assigns.current_scope

    case Accounts.update_user_component_view(scope.user, view) do
      {:ok, user} -> socket |> assign(:current_scope, %{scope | user: user}) |> halt()
      {:error, _changeset} -> halt(socket)
    end
  end

  @decorate requires_membership()
  def hooked_event("set-component-filter", %{"filter" => filter}, socket)
      when filter in ["all", "attention", "updating"] do
    socket
    |> assign(:component_filter, String.to_existing_atom(filter))
    |> halt()
  end

  @decorate requires_membership()
  def hooked_event("close-component", _params, socket) do
    socket
    |> push_patch(to: tab_path(socket))
    |> halt()
  end

  # ↑ and ↓ step through the components the list shows, in its order.
  @decorate requires_membership()
  def hooked_event("step-component", %{"by" => by}, socket) when by in ["-1", "1"] do
    %{components: components, component_filter: filter, selected_component: selected} = socket.assigns
    shown = components |> groups(filter) |> Enum.flat_map(&elem(&1, 1))

    case selected && Enum.find_index(shown, &(&1.component.id == selected.component.id)) do
      nil ->
        halt(socket)

      index ->
        next = Enum.at(shown, max(index + String.to_integer(by), 0)) || Enum.at(shown, index)

        socket
        |> push_patch(to: tab_path(socket) <> "?component=#{next.component.id}", replace: true)
        |> halt()
    end
  end

  # The ask only reaches a connected device, and the device answers at its own
  # rate limit, so an offline device is told so and a second ask within
  # `@refresh_interval_seconds` isn't sent.
  @decorate requires_permission(:"device:update")
  def hooked_event("refresh-components", _params, socket) do
    asked_at = socket.assigns[:components_refreshed_at]
    now = System.monotonic_time(:second)

    cond do
      not device_connected?(socket) ->
        socket |> put_flash(:error, "The device isn't connected, so it can't look again.") |> halt()

      asked_at && now - asked_at < @refresh_interval_seconds ->
        socket |> put_flash(:info, "Already asked the device to look again.") |> halt()

      true ->
        :ok = Components.request_refresh(socket.assigns.device)

        socket
        |> assign(:components_refreshed_at, now)
        |> put_flash(:info, "Asked the device to look again.")
        |> halt()
    end
  end

  @decorate requires_permission(:"device:update")
  def hooked_event("confirm-forget-component", %{"id" => id}, socket) do
    socket
    |> assign(:forgetting_component, Components.get_for_device(socket.assigns.device, id))
    |> halt()
  end

  @decorate requires_membership()
  def hooked_event("cancel-forget-component", _params, socket) do
    socket
    |> assign(:forgetting_component, nil)
    |> halt()
  end

  @decorate requires_permission(:"device:update")
  def hooked_event("forget-component", %{"id" => id}, socket) do
    %{device: device, current_scope: scope} = socket.assigns
    socket = assign(socket, :forgetting_component, nil)

    with %DeviceComponent{} = component <- Components.get_for_device(device, id),
         :ok <- Components.forget(device, component.id, scope.user.name) do
      socket
      |> put_flash(:info, "Forgot #{DeviceComponent.display_name(component)}.")
      |> push_patch(to: tab_path(socket))
      |> halt()
    else
      _ -> socket |> put_flash(:error, "That component has already gone.") |> halt()
    end
  end

  @decorate requires_permission(:"device:push-update")
  def hooked_event(
        "confirm-send-version",
        %{"id" => id},
        %{assigns: %{device: %{deleted_at: nil} = device, product: product}} = socket
      ) do
    component = Components.get_for_device(device, id)
    sending = component && %{component: component, artifacts: ComponentArtifacts.list_for_model(product, component)}

    socket
    |> assign(:sending_version, sending)
    |> halt()
  end

  @decorate requires_membership()
  def hooked_event("cancel-send-version", _params, socket) do
    socket
    |> assign(:sending_version, nil)
    |> halt()
  end

  @decorate requires_permission(:"device:push-update")
  def hooked_event("send-version", %{"uuid" => uuid}, %{assigns: %{device: %{deleted_at: nil} = device}} = socket) do
    %{product: product, current_scope: scope, sending_version: sending} = socket.assigns
    socket = assign(socket, :sending_version, nil)

    with %{component: component} <- sending,
         %ComponentArtifact{} = artifact <- ComponentArtifacts.get(product, uuid),
         {:ok, device} <- ComponentUpdates.send_version(device, artifact, scope.user) do
      socket
      |> assign(:device, device)
      |> put_flash(
        :info,
        "Sent #{new_version(artifact)} to #{DeviceComponent.display_name(component)}. This device's updates are off until you turn them back on."
      )
      |> halt()
    else
      nil -> socket |> put_flash(:error, "Pick a version to send.") |> halt()
      {:error, :no_component} -> socket |> put_flash(:error, "That component has already gone.") |> halt()
    end
  end

  @decorate requires_no_permission()
  def hooked_event(_event, _params, socket), do: {:cont, socket}

  def hooked_info(:reload_component_detail, socket) do
    socket = assign(socket, :component_reload, false)

    case socket.assigns[:selected_component] do
      nil -> socket
      row -> load_detail(socket, row.component)
    end
    |> halt()
  end

  def hooked_info(_message, socket), do: {:cont, socket}

  @doc """
  Reads the list again, for the page to call when something about the
  device's components changed, and keeps the panel on the same component if
  it's still there.

  The panel's charts reload only when something of its own changed, so
  readings from the device's other components don't cost a ClickHouse read
  each.
  """
  @spec reread(Socket.t()) :: Socket.t()
  def reread(socket) do
    selected = socket.assigns[:selected_component]
    socket = load_components(socket)

    case selected && Enum.find(socket.assigns.components, &(&1.component.id == selected.component.id)) do
      nil ->
        select_component(socket, nil)

      row ->
        socket
        |> assign(:selected_component, row)
        |> then(&if(moved?(selected.component, row.component), do: schedule_reload(&1), else: &1))
    end
  end

  # What changed was written to the analytics buffer just before the
  # broadcast, and reaches ClickHouse up to the buffer's `max_delay` later, so
  # reading straight away would miss it. One reload covers every change in
  # that time, so a busy device costs one ClickHouse read a second at most.
  defp schedule_reload(%{assigns: %{component_reload: true}} = socket), do: socket

  defp schedule_reload(socket) do
    _ = Process.send_after(self(), :reload_component_detail, reload_delay())
    assign(socket, :component_reload, true)
  end

  defp reload_delay() do
    max_delay = Application.get_env(:nerves_hub, :analytics_buffer, [])[:max_delay] || 500
    max_delay + 500
  end

  defp moved?(before, now) do
    before.readings_at != now.readings_at or before.state != now.state or
      DeviceComponent.status(before) != DeviceComponent.status(now) or
      before.versions != now.versions
  end

  defp device_connected?(socket) do
    case socket.assigns[:device_connection] do
      %{status: :connected} -> true
      _ -> false
    end
  end

  defp tab_path(socket) do
    %{org: org, product: product, device: device} = socket.assigns
    ~p"/org/#{org}/#{product}/devices/#{device}/components"
  end

  def render(%{product: %{extensions: %{components: false}}} = assigns) do
    ~H"""
    <TabNotice.render title="Components aren't enabled for this product." detail="Please check the product settings." />
    """
  end

  def render(%{device: %{extensions: %{components: false}}} = assigns) do
    ~H"""
    <TabNotice.render title="Components aren't enabled for this device." detail="Please check the device settings." />
    """
  end

  def render(assigns) do
    assigns =
      assigns
      |> assign(:view, DisplayPreferences.component_view(assigns.current_scope.user.display_preferences))
      |> assign(:groups, groups(assigns.components, assigns.component_filter))
      |> assign(:attention, Enum.count(assigns.components, &ComponentStatuses.attention?/1))
      |> assign(:updating, Enum.count(assigns.components, &ComponentStatuses.updating?/1))
      |> assign(:base, ~p"/org/#{assigns.org}/#{assigns.product}/devices/#{assigns.device}/components")
      |> assign(:device_seen, device_seen(assigns[:device_connection]))
      |> assign(:away, ComponentStatuses.away(assigns[:device_connection], assigns.sleep_clock))

    ~H"""
    <div id="components-tab" class="tab-content flex w-full flex-col gap-4 p-4 sm:p-6">
      <div class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2">
        <div class="flex items-center gap-1.5">
          <button
            :for={
              {filter, label, count} <- [
                {:all, "All", length(@components)},
                {:attention, "Needs attention", @attention},
                {:updating, "Updating", @updating}
              ]
            }
            type="button"
            phx-click="set-component-filter"
            phx-value-filter={filter}
            aria-pressed={to_string(@component_filter == filter)}
            class="flex h-7 cursor-pointer items-center gap-1.5 rounded border border-line-default bg-surface-raised px-2.5 text-xs font-medium text-content-body aria-pressed:border-transparent aria-pressed:bg-content-strong aria-pressed:text-surface-raised"
          >
            <span :if={filter == :attention and count > 0} class="size-1.5 rounded-full bg-alert"></span>
            {label} <span class="text-content-faint">{count}</span>
          </button>
        </div>
        <div class="flex items-center gap-2.5">
          <ComponentStatuses.reported id="components-reported" at={@components_reported_at}>Reported by the device</ComponentStatuses.reported>
          <div role="group" aria-label="View" class="flex h-7 shrink-0 overflow-hidden rounded border border-line-control bg-surface-raised max-sm:hidden">
            <button
              :for={{value, icon, label} <- [{:list, "lucide-list", "List"}, {:grid, "lucide-layout-grid", "Grid"}]}
              type="button"
              phx-click="set-component-view"
              phx-value-view={value}
              aria-pressed={to_string(@view == value)}
              aria-label={label}
              title={label}
              class="flex w-7 cursor-pointer items-center justify-center text-content-faint not-last:border-r not-last:border-line-control hover:text-content-strong aria-pressed:bg-line-subtle aria-pressed:text-content-strong"
            >
              <span class={[icon, "size-3.5"]} aria-hidden="true"></span>
            </button>
          </div>
        </div>
      </div>

      <p :if={@components != [] and @away} id="components-away" class="text-xs text-content-body">{ComponentStatuses.away_note(@away)}</p>

      <div
        :if={@components == []}
        class="flex flex-col items-center justify-center gap-1 rounded-card border border-line-default bg-surface-raised p-14 text-center"
      >
        <span class="text-ui text-content-body">No components yet.</span>
        <span class="text-xs text-content-faint">They show here once the device sends its first components snapshot.</span>
      </div>

      <div :if={@components != [] and @groups == []} class="flex items-center justify-center rounded-card border border-line-default bg-surface-raised p-14">
        <span class="text-ui text-content-faint">{if @component_filter == :updating, do: "Nothing is updating.", else: "Nothing needs attention."}</span>
      </div>

      <div :if={@groups != [] and @view == :list} class="@container overflow-clip rounded-card border border-line-default bg-surface-raised shadow-card">
        <.list_view groups={@groups} base={@base} selected={@selected_component} device_seen={@device_seen} away={@away} time_zone={@time_zone} />
      </div>
      <.grid_view
        :if={@groups != [] and @view == :grid}
        groups={@groups}
        base={@base}
        selected={@selected_component}
        device_seen={@device_seen}
        away={@away}
        time_zone={@time_zone}
      />

      <.panel
        :if={@selected_component}
        row={@selected_component}
        deleted?={!!@device.deleted_at}
        history={@component_history}
        series={@component_series}
        away={@away}
        current_scope={@current_scope}
        time_zone={@time_zone}
      />

      <.forget_dialog :if={@forgetting_component} component={@forgetting_component} />
      <.send_version_dialog :if={@sending_version} sending={@sending_version} model_path={model_path(@current_scope, @sending_version.component)} />
    </div>
    """
  end

  attr(:component, DeviceComponent, required: true)

  defp forget_dialog(assigns) do
    ~H"""
    <Dialog.confirm id="forget-component-dialog" title={"Forget #{DeviceComponent.display_name(@component)}?"} on_cancel={JS.push("cancel-forget-component")}>
      <:subtitle><span class="font-mono">{@component.namespace} · {@component.serial}</span></:subtitle>
      <p>
        It's removed from this list and from the product's counts. Its history stays, and it comes back as a new component if the device lists it again.
      </p>
      <:actions>
        <.button style="danger-solid" phx-click="forget-component" phx-value-id={@component.id}>Forget component</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  attr(:sending, :map, required: true)
  attr(:model_path, :string, required: true)

  defp send_version_dialog(assigns) do
    ~H"""
    <Dialog.confirm id="send-version-dialog" title={"Send a version to #{DeviceComponent.display_name(@sending.component)}"} on_cancel={JS.push("cancel-send-version")}>
      <:subtitle><span class="font-mono">{DeviceComponent.model_label(@sending.component)}</span></:subtitle>
      <form :if={@sending.artifacts != []} id="send-version-form" phx-submit="send-version" class="flex flex-col gap-3">
        <label for="send-version-uuid" class="text-ui/4 font-medium text-content-strong">Version</label>
        <DeploymentGroups.select_control id="send-version-uuid" name="uuid">
          <option :for={artifact <- @sending.artifacts} value={artifact.uuid}>{artifact.key} {new_version(artifact)}</option>
        </DeploymentGroups.select_control>
        <p>
          This turns the device's updates off, so it gets nothing from its release, firmware included, until you turn them back on.
        </p>
      </form>
      <p :if={@sending.artifacts == []}>
        No version of this model has been uploaded. Upload one on <.link navigate={@model_path} class="font-medium text-content-strong underline">its page</.link> first.
      </p>
      <:actions>
        <.button :if={@sending.artifacts != []} style="primary" type="submit" form="send-version-form">Send version</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  attr(:groups, :list, required: true)
  attr(:base, :string, required: true)
  attr(:selected, :any, required: true)
  attr(:device_seen, :any, required: true)
  attr(:away, :atom, required: true)
  attr(:time_zone, :string, required: true)

  defp list_view(assigns) do
    ~H"""
    <%!-- Positioned, so the screen reader labels past its edge are clipped with
          the rest, rather than widening the page. --%>
    <div class="relative overflow-x-auto max-sm:overflow-visible">
      <table id="components-list" class="w-full min-w-5xl table-fixed text-left max-sm:block max-sm:min-w-0">
        <%!-- Component has the room the rest leave, and says why an update
              failed, so on a narrower page the others give way first. --%>
        <colgroup class="max-sm:hidden">
          <col class="w-40 @max-6xl:w-36" />
          <col />
          <col class="w-54 @max-6xl:w-36" />
          <col class="w-41.5 @max-6xl:w-36" />
          <col class="w-46.5" />
          <col class="w-28" />
          <col class="w-10" />
        </colgroup>
        <thead class="max-sm:hidden">
          <tr class="text-label text-content-faint uppercase">
            <th class="h-8 px-4 font-medium">Status</th>
            <th class="h-8 pr-4 font-medium">Component</th>
            <th class="h-8 pr-4 font-medium">Serial</th>
            <th class="h-8 pr-4 font-medium">Version</th>
            <th class="h-8 pr-4 font-medium">Reading</th>
            <th class="h-8 pr-4 font-medium">Last seen</th>
            <th class="h-8"><span class="sr-only">Details</span></th>
          </tr>
        </thead>
        <tbody :for={{namespace, rows} <- @groups} class="max-sm:block">
          <tr class="border-t border-line-subtle bg-surface-muted max-sm:block">
            <td colspan="7" class="h-8 px-4 text-xs text-content-muted max-sm:flex max-sm:items-center">
              <.group_heading namespace={namespace} count={length(rows)} />
            </td>
          </tr>
          <tr
            :for={%{component: component} = row <- rows}
            id={"component-#{component.id}"}
            phx-click={JS.patch("#{@base}?component=#{component.id}")}
            class={[
              "h-15 cursor-pointer border-t border-line-subtle hover:bg-surface-muted",
              "max-sm:grid max-sm:h-auto max-sm:grid-cols-[minmax(0,1fr)_auto] max-sm:gap-1.5 max-sm:px-4 max-sm:py-3",
              selected?(@selected, component) && "bg-surface-muted shadow-[inset_2px_0_0_var(--color-content-muted)]"
            ]}
          >
            <td class="px-4 max-sm:p-0">
              <div class="flex flex-col items-start gap-1.5 max-sm:flex-row max-sm:items-center max-sm:gap-2.5">
                <ComponentStatuses.pill status={row.status} away={@away} />
                <ComponentStatuses.progress_line update={row.update} away={@away} class="w-19 bg-line-subtle" />
              </div>
            </td>
            <td class="py-2.5 pr-4 max-sm:col-span-2 max-sm:p-0">
              <div class={["truncate text-ui/4 font-medium", if(missing?(row), do: "text-content-muted", else: "text-content-strong")]}>
                {DeviceComponent.display_name(component)}
              </div>
              <div class="truncate pt-0.75 text-xs text-content-muted">{subtitle(component)}</div>
              <ComponentStatuses.note row={row} away={@away} time_zone={@time_zone} class="pt-0.75" />
            </td>
            <td
              class={["truncate pr-4 font-mono text-xs max-sm:hidden", if(missing?(row), do: "text-content-faint", else: "text-content-body")]}
              title={component.serial}
            >
              {component.serial}
            </td>
            <%!-- A phone has no room for every version, only for one an update is
                  changing or failed to. --%>
            <td class={[
              "pr-4 font-mono text-xs max-sm:col-span-2 max-sm:p-0",
              if(missing?(row), do: "text-content-faint", else: "text-content-strong"),
              if(ComponentStatuses.change(row) || ComponentStatuses.not_installed(row), do: "max-sm:flex max-sm:gap-2", else: "max-sm:hidden")
            ]}>
              <ComponentStatuses.versions row={row} />
              <div :if={ComponentStatuses.not_installed(row)} class="truncate font-sans text-content-faint sm:pt-0.5">{ComponentStatuses.not_installed(row)}</div>
            </td>
            <%!-- Its dash marks the column, which a phone doesn't have. --%>
            <td class={["pr-4 max-sm:col-span-2 max-sm:p-0", !ComponentReadings.any?(component) && "max-sm:hidden"]}>
              <ComponentReadings.reading_cell component={component} />
            </td>
            <td class="pr-4 text-xs text-content-muted max-sm:hidden">{last_seen(component, @device_seen)}</td>
            <td class="max-sm:col-start-2 max-sm:row-start-1">
              <.link patch={"#{@base}?component=#{component.id}"} class="flex text-content-faint hover:text-content-body">
                <span class="lucide-chevron-right size-4" aria-hidden="true"></span>
                <span class="sr-only">Details for {DeviceComponent.display_name(component)}</span>
              </.link>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr(:groups, :list, required: true)
  attr(:base, :string, required: true)
  attr(:selected, :any, required: true)
  attr(:device_seen, :any, required: true)
  attr(:away, :atom, required: true)
  attr(:time_zone, :string, required: true)

  defp grid_view(assigns) do
    ~H"""
    <div id="components-grid" class="flex flex-col gap-5">
      <section :for={{namespace, rows} <- @groups} class="flex flex-col gap-2.5">
        <div class="text-ui text-content-muted"><.group_heading namespace={namespace} count={length(rows)} /></div>
        <div class="grid grid-cols-1 gap-3 md:grid-cols-2 lg:grid-cols-3">
          <.link
            :for={%{component: component} = row <- rows}
            id={"component-card-#{component.id}"}
            patch={"#{@base}?component=#{component.id}"}
            class={["flex min-w-0 flex-col gap-3.5 rounded-card border px-4 py-3.5", card_color(row), selected?(@selected, component) && "ring-2 ring-focus-ring"]}
          >
            <div class="flex items-center justify-between gap-2">
              <%!-- A failed card is tinted red, which the pill's own tint would be lost in. --%>
              <ComponentStatuses.pill status={row.status} away={@away} class={row.status == :failed && "light:bg-red-100"} />
              <span class="text-xs text-content-faint">{last_seen(component, @device_seen)}</span>
            </div>
            <div class="flex min-w-0 flex-col gap-0.75">
              <span class={["truncate text-sm/5 font-medium", if(missing?(row), do: "text-content-muted", else: "text-content-strong")]}>
                {DeviceComponent.display_name(component)}
              </span>
              <span class="truncate text-xs text-content-muted">{subtitle(component)}</span>
              <ComponentStatuses.note :if={missing?(row)} row={row} away={@away} time_zone={@time_zone} class="pt-2" />
            </div>
            <ComponentReadings.card_value :if={component.readings != %{} or component.state != %{}} component={component} />
            <ComponentStatuses.card_update :if={row.update} row={row} away={@away} time_zone={@time_zone} />
            <div class={[
              "mt-auto flex min-w-0 items-center gap-2 border-t pt-2.5 font-mono text-xs",
              if(row.status == :failed, do: "border-alert-soft", else: "border-line-subtle"),
              if(missing?(row), do: "text-content-faint", else: "text-content-body")
            ]}>
              <ComponentStatuses.versions row={row} />
              <span class="text-content-faint" aria-hidden="true">·</span>
              <span class={["truncate", !missing?(row) && "text-content-muted"]}>{component.serial}</span>
            </div>
          </.link>
        </div>
      </section>
    </div>
    """
  end

  defp card_color(%{status: :missing}), do: "border-dashed border-line-strong"

  defp card_color(%{status: :failed}),
    do:
      "border-alert/30 bg-[color-mix(in_oklab,var(--color-alert)_3%,var(--color-surface-raised))] shadow-[inset_3px_0_0_var(--color-alert)] hover:border-alert/60"

  defp card_color(_row), do: "border-line-default bg-surface-raised shadow-card hover:border-line-strong"

  defp selected?(nil, _component), do: false
  defp selected?(%{component: %{id: id}}, component), do: component.id == id

  attr(:namespace, :string, required: true)
  attr(:count, :integer, required: true)

  defp group_heading(assigns) do
    ~H"""
    <span class="font-semibold text-content-strong">{DeviceComponent.namespace_label(@namespace)}</span>
    <span class="ml-1.5 font-mono text-2xs text-content-faint">{@namespace}</span>
    <span class="ml-1.5">· {@count}</span>
    """
  end

  attr(:row, :map, required: true, doc: "from `ComponentStatuses.rows/2`")
  attr(:deleted?, :boolean, required: true)
  attr(:history, :any, required: true)
  attr(:series, :any, required: true, doc: "readings and state history, `nil` while it loads")
  attr(:away, :atom, required: true)
  attr(:current_scope, :any, required: true)
  attr(:time_zone, :string, required: true)

  defp panel(assigns) do
    %{row: %{component: component}, current_scope: scope} = assigns

    assigns =
      assign(assigns,
        component: component,
        retry_path: retry_path(scope, component),
        can_send?: not assigns.deleted? and authorized?(:"device:push-update", scope),
        can_update?: authorized?(:"device:update", scope)
      )

    ~H"""
    <div class="fixed inset-0 z-50 bg-backdrop sm:hidden" phx-click="close-component" aria-hidden="true"></div>
    <div phx-window-keydown="step-component" phx-key="ArrowUp" phx-value-by="-1" phx-throttle="150" class="hidden"></div>
    <div phx-window-keydown="step-component" phx-key="ArrowDown" phx-value-by="1" phx-throttle="150" class="hidden"></div>
    <aside
      id="component-panel"
      aria-labelledby="component-panel-title"
      phx-window-keydown="close-component"
      phx-key="Escape"
      class={[
        "fixed top-(--topbar-height) right-0 bottom-0 z-40 flex w-150 max-w-full flex-col border-l border-line-default bg-surface-raised shadow-[-12px_0_32px_-12px_rgb(0_0_0/0.18)]",
        "max-sm:top-auto max-sm:left-0 max-sm:z-50 max-sm:max-h-[88dvh] max-sm:w-full max-sm:rounded-t-xl max-sm:border-t max-sm:border-l-0"
      ]}
    >
      <div class="min-h-0 flex-1 overflow-y-auto">
        <header class="border-b border-line-default px-6 pt-5 pb-4.5 max-sm:px-4">
          <div class="flex items-center gap-3">
            <ComponentStatuses.headline_dot row={@row} away={@away} />
            <h2 id="component-panel-title" class="min-w-0 truncate text-xl/6.5 font-semibold text-content-strong">
              {DeviceComponent.display_name(@component)}
            </h2>
            <.button type="button" size="sm" square aria-label="Close" title="Close" phx-click="close-component" class="ml-auto shrink-0">
              <span class="lucide-x size-3.5" aria-hidden="true"></span>
            </.button>
          </div>
          <p class="mt-2 flex flex-wrap items-center gap-x-2 gap-y-1 pl-5 text-ui/4 text-content-muted">
            <ComponentStatuses.headline row={@row} away={@away} />
            <span class="text-content-faint" aria-hidden="true">·</span>
            <span>{DeviceComponent.model_label(@component)}</span>
            <span class="text-content-faint" aria-hidden="true">·</span>
            <span class="font-mono text-xs">{@component.namespace}</span>
            <span :if={DeviceComponent.version(@component)} class="text-content-faint" aria-hidden="true">·</span>
            <span :if={DeviceComponent.version(@component)} class="font-mono text-xs">
              {DeviceComponent.version(@component)}
            </span>
          </p>
        </header>

        <section :if={missing?(@row)} id="component-why" class="border-b border-line-default px-6 py-5 max-sm:px-4">
          <p class="text-label font-medium text-content-muted uppercase">Why it needs attention</p>
          <p class="mt-1.5 text-base/5.5 font-semibold text-content-strong">{why(@component, @time_zone)}</p>
          <p class="mt-3 text-xs text-content-muted">
            A component the device can't reach, or stops listing, stays here as missing until it comes back or you forget it.
          </p>
        </section>

        <ComponentStatuses.update_sections row={@row} away={@away} time_zone={@time_zone} retry_path={@retry_path} />

        <ComponentReadings.state_section
          component={@component}
          history={@series && @series.states}
          from={(@series && @series.from) || DateTime.add(DateTime.utc_now(), -24, :hour)}
          now={(@series && @series.now) || DateTime.utc_now()}
          time_zone={@time_zone}
        />
        <ComponentReadings.readings_section component={@component} history={@series && @series.readings} />

        <section :if={@can_send? or @can_update?} id="component-actions" class="border-b border-line-default px-6 py-5 max-sm:px-4">
          <p class="text-label font-medium text-content-muted uppercase">Actions</p>
          <div class="mt-3 flex flex-wrap gap-2">
            <.button :if={@can_send?} type="button" size="sm" phx-click="confirm-send-version" phx-value-id={@component.id}>
              <span class="lucide-send size-3.5" aria-hidden="true"></span> Send a version
            </.button>
            <.button :if={@can_update?} type="button" size="sm" phx-click="refresh-components">
              <span class="lucide-refresh-cw size-3.5" aria-hidden="true"></span> Ask the device to look again
            </.button>
            <.button :if={@can_update?} type="button" size="sm" style="danger" phx-click="confirm-forget-component" phx-value-id={@component.id}>
              <span class="lucide-trash size-3.5" aria-hidden="true"></span> Forget component
            </.button>
          </div>
          <p :if={@can_update?} class="mt-3 text-xs text-content-muted">
            Forgetting removes it from this list and from the product's counts. Its history stays, and it comes back if the device lists it again.
          </p>
        </section>

        <section class="border-b border-line-default px-6 py-5 max-sm:px-4">
          <p class="text-label font-medium text-content-muted uppercase">Identity</p>
          <dl class="mt-2 text-ui/4 [&>div]:flex [&>div]:min-h-7 [&>div]:items-center [&>div]:gap-3">
            <div>
              <dt class="w-36 shrink-0 text-content-muted">Type</dt>
              <dd class="font-mono text-xs text-content-strong">{@component.namespace}</dd>
            </div>
            <div>
              <dt class="w-36 shrink-0 text-content-muted">Vendor · model</dt>
              <dd class="flex min-w-0 items-baseline gap-2">
                <span class="truncate text-content-strong">{DeviceComponent.model_label(@component)}</span>
                <span class="truncate font-mono text-xs text-content-faint">{@component.vendor} · {@component.model}</span>
              </dd>
            </div>
            <div>
              <dt class="w-36 shrink-0 text-content-muted">Serial</dt>
              <dd class="min-w-0 font-mono text-xs break-all text-content-strong">{@component.serial}</dd>
            </div>
            <div :if={@component.address}>
              <dt class="w-36 shrink-0 text-content-muted">Address</dt>
              <dd class="text-content-strong">{@component.address}</dd>
            </div>
            <div :if={@component.hardware_revision}>
              <dt class="w-36 shrink-0 text-content-muted">Hardware revision</dt>
              <dd class="font-mono text-xs text-content-strong">{@component.hardware_revision}</dd>
            </div>
            <div>
              <dt class="w-36 shrink-0 text-content-muted">{DeviceComponent.version_label(DeviceComponent.version_key(@component.namespace))}</dt>
              <dd class="min-w-0 text-xs text-content-faint">
                <span class="font-mono text-content-strong">{DeviceComponent.version(@component) || "—"}</span>
                <.sends row={@row} key={DeviceComponent.version_key(@component.namespace)} />
              </dd>
            </div>
            <div :for={{key, version} <- DeviceComponent.other_versions(@component)} id={"component-version-#{key}"}>
              <dt class="w-36 shrink-0 truncate font-mono text-xs text-content-muted" title={key}>{key}</dt>
              <dd class="min-w-0 text-xs text-content-faint">
                <span class="font-mono break-all text-content-strong">{version}</span>
                <.sends row={@row} key={key} />
              </dd>
            </div>
            <div>
              <dt class="w-36 shrink-0 text-content-muted">First seen</dt>
              <dd class="text-content-strong">{DateTimes.to_local_string(@component.first_seen_at, @time_zone, :medium_date, false)}</dd>
            </div>
          </dl>
        </section>

        <section class="px-6 py-5 max-sm:px-4">
          <p class="text-label font-medium text-content-muted uppercase">Recent</p>
          <ul :if={is_nil(@history)} class="mt-3 flex flex-col gap-3" aria-hidden="true">
            <li :for={_ <- 1..3} class="h-4 w-2/3 animate-pulse rounded bg-surface-muted"></li>
          </ul>
          <p :if={@history == []} class="mt-3 text-ui/4 text-content-faint">Nothing recorded yet.</p>
          <ul :if={@history not in [nil, []]} id="component-history" class="mt-2 flex flex-col">
            <li :for={entry <- @history} class="flex min-h-7 items-center gap-2.5">
              <span class={["size-1.5 shrink-0 rounded-full", history_dot(entry.event)]} aria-hidden="true"></span>
              <span class="min-w-0 grow truncate text-ui/4 text-content-body">{history_line(entry)}</span>
              <span class="shrink-0 font-mono text-xs whitespace-nowrap text-content-faint">
                {DateTimes.to_local_string(entry.timestamp, @time_zone, :short_datetime, false)}
              </span>
            </li>
          </ul>
        </section>
      </div>

      <footer class="flex h-10 shrink-0 items-center gap-5 border-t border-line-default px-6 text-xs text-content-muted max-sm:hidden">
        <span class="flex items-center gap-1.5"><.kbd>↑</.kbd><.kbd>↓</.kbd>
        Next component</span>
        <span class="flex items-center gap-1.5"><.kbd>esc</.kbd>
        Close</span>
      </footer>
    </aside>
    """
  end

  attr(:row, :map, required: true)
  attr(:key, :string, required: true)

  # What the group's release or a person sent for a version the component reports.
  defp sends(assigns) do
    assigns = assign(assigns, :sends, ComponentStatuses.sends(assigns.row, assigns.key))

    ~H"""
    <span :if={@sends}>· {sends_text(@sends)}</span>
    """
  end

  defp sends_text({nil, version}), do: "#{version} sent by hand"
  defp sends_text({release, version}), do: "release #{release} sends #{version}"

  # A model's page is where its failed updates are retried, for a member who
  # can and who sees every device, as that page does.
  defp retry_path(scope, component) do
    if authorized?(:"deployment_group:release:manage", scope) and not Scope.devices_limited?(scope),
      do: model_path(scope, component) <> "#model-failures"
  end

  slot(:inner_block, required: true)

  defp kbd(assigns) do
    ~H"""
    <kbd class="inline-flex h-4.5 min-w-4.5 items-center justify-center rounded border border-line-default px-1 font-sans text-2xs/3.5 text-content-muted">
      {render_slot(@inner_block)}
    </kbd>
    """
  end

  # Grouped by namespace, in the order the list query gave, with the filter
  # applied. A namespace the filter empties isn't shown.
  defp groups(rows, filter) do
    rows
    |> Enum.filter(&shown?(&1, filter))
    |> Enum.chunk_by(& &1.component.namespace)
    |> Enum.map(fn [first | _] = group -> {first.component.namespace, group} end)
  end

  defp shown?(_row, :all), do: true
  defp shown?(row, :attention), do: ComponentStatuses.attention?(row)
  defp shown?(row, :updating), do: ComponentStatuses.updating?(row)

  defp missing?(row), do: row.status == :missing

  # The model, and where it is on its bus when the device said.
  defp subtitle(%DeviceComponent{address: nil} = component), do: DeviceComponent.model_label(component)
  defp subtitle(component), do: "#{DeviceComponent.model_label(component)} · #{component.address}"

  defp why(component, time_zone) do
    heard =
      if component.last_seen_at,
        do: " It last heard from it at #{ComponentStatuses.time(component.last_seen_at, time_zone)}.",
        else: ""

    case DeviceComponent.missing_reason(component) do
      :unreachable ->
        "The device can't reach this component." <> heard

      :unlisted ->
        "The device stopped listing this component at #{ComponentStatuses.time(component.missing_since, time_zone)}." <>
          heard
    end
  end

  # When the device was last seen, or `:now` while it's connected. A
  # connection's `last_seen_at` only moves on a heartbeat, so a connected
  # device's can be minutes old.
  defp device_seen(%{status: :connected}), do: :now
  defp device_seen(%{last_seen_at: at}), do: at
  defp device_seen(nil), do: nil

  # The device's word where it gave a time. Otherwise, as docs/components.md
  # promises client authors, when it went missing for a missing component,
  # and for one still working, now while the device is connected and when
  # the device itself was last seen otherwise: the device listed it
  # reachable then.
  defp last_seen(%DeviceComponent{last_seen_at: %DateTime{} = at}, _device_seen), do: ago(at)

  defp last_seen(%DeviceComponent{} = component, device_seen) do
    case {DeviceComponent.status(component), component.missing_since, device_seen} do
      {:missing, %DateTime{} = at, _device_seen} -> ago(at)
      {:working, _missing_since, :now} -> "Now"
      {:working, _missing_since, %DateTime{} = at} -> ago(at)
      _unknown -> "—"
    end
  end

  defp ago(at) do
    case DateTime.diff(DateTime.utc_now(), at) do
      seconds when seconds < 60 -> "Just now"
      seconds -> "#{Fleet.duration(seconds)} ago"
    end
  end

  defp history_line(%{event: "appeared"}), do: "Appeared"
  defp history_line(%{event: "missing", detail: "unreachable"}), do: "Device can't reach it"
  defp history_line(%{event: "missing"}), do: "Device stopped listing it"
  defp history_line(%{event: "returned"}), do: "Came back"

  # When the version the component shows moved, the line tells that alone: a
  # container's new image moves its digests too, which would crowd it out.
  defp history_line(%{event: "version_changed", namespace: namespace, previous_versions: previous, versions: versions}) do
    key = DeviceComponent.version_key(namespace)
    moved = if Map.has_key?(previous, key), do: Map.take(previous, [key]), else: previous

    moved
    |> Enum.sort()
    |> Enum.map_join(", ", fn {key, from} ->
      "#{DeviceComponent.version_label(key)} #{from} → #{Map.get(versions, key, "?")}"
    end)
  end

  defp history_line(%{event: "forgotten", detail: ""}), do: "Forgotten"
  defp history_line(%{event: "forgotten", detail: who}), do: "Forgotten by #{who}"

  # "Unlocked by keypad, user 3", as the device's detail reads after the value.
  defp history_line(%{event: "state_changed", value: value, detail: ""}), do: ComponentReadings.state_value(value)

  defp history_line(%{event: "state_changed", value: value, detail: detail}),
    do: "#{ComponentReadings.state_value(value)} #{detail}"

  defp history_line(%{event: event}), do: event

  defp history_dot("missing"), do: "border border-content-faint"
  defp history_dot("returned"), do: "bg-status-online"
  defp history_dot("version_changed"), do: "bg-primary"
  defp history_dot("state_changed"), do: "bg-content-strong"
  defp history_dot(_event), do: "bg-content-faint"
end
