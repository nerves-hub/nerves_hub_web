defmodule NervesHubWeb.Live.Product.Insights do
  use NervesHubWeb, :live_view

  import NervesHubWeb.Components.Fleet, only: [delimited: 1]
  import NervesHubWeb.CoreComponents, only: [switch: 1]

  alias NervesHub.Anomalies
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.Health
  alias NervesHub.Devices.Updates
  alias NervesHub.Helpers.RelativeTime
  alias NervesHub.Insights
  alias NervesHub.Insights.Outliers
  alias NervesHub.Insights.Trends
  alias NervesHub.ProductNotifications
  alias NervesHub.Products
  alias NervesHubWeb.Components.FleetComposition
  alias NervesHubWeb.Components.FleetTrends
  alias NervesHubWeb.Components.Outliers, as: OutliersView
  alias NervesHubWeb.Mounts.RequireEveryDevice
  alias Phoenix.LiveView.AsyncResult

  on_mount(RequireEveryDevice)

  # The lists under the charts are "look at these" lists, not indexes: past a
  # few rows the link to the full list is the better answer.
  @failing_updates_list_size 3
  @notifications_list_size 3
  @flapping_list_size 5

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def mount(params, _session, %{assigns: %{current_scope: scope}} = socket) do
    product = Products.load_shared_secret_auth(scope.product)

    socket
    |> assign(:product, product)
    |> assign(:devices_path, ~p"/org/#{scope.org}/#{scope.product}/devices")
    |> assign(:composition_unit, :count)
    |> assign(:trends_period, "14d")
    |> assign(:adoption_view, :stacked)
    |> assign(:release_annotations, true)
    |> assign(:trends, nil)
    |> update_information()
    |> assign(:outliers_period, Outliers.default_period())
    |> assign(:outlier_group, requested_group(params))
    |> assign(:outlier_spread, AsyncResult.loading())
    |> assign(:outlier_spread_reading, nil)
    |> maybe_find_outliers()
    |> assign_notifications()
    |> maybe_assign_flapping()
    |> assign(:page_title, "#{scope.product.name} Insights")
    |> sidebar_tab(:insights)
    |> ok()
  end

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def handle_event("toggle-auto-refresh", _params, %{assigns: %{polling_pid: nil}} = socket) do
    socket
    |> update_information()
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("toggle-auto-refresh", _params, %{assigns: %{polling_pid: polling_pid}} = socket) do
    _ = Process.cancel_timer(polling_pid)

    socket
    |> assign(:polling_pid, nil)
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("set-trends-period", %{"value" => period}, socket) do
    if period in Trends.periods() do
      socket
      |> assign(:trends_period, period)
      |> maybe_assign_trends()
      |> noreply()
    else
      noreply(socket)
    end
  end

  @decorate requires_membership()
  def handle_event("set-adoption-view", %{"value" => view}, socket) when view in ~w(stacked lines) do
    socket
    |> assign(:adoption_view, String.to_existing_atom(view))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("toggle-release-annotations", _params, socket) do
    socket
    |> update(:release_annotations, &(!&1))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("set-composition-unit", %{"unit" => unit}, socket) when unit in ~w(count percent) do
    socket
    |> assign(:composition_unit, String.to_existing_atom(unit))
    |> noreply()
  end

  # One search at a time: a newer one doesn't stop the one before, whose
  # query ClickHouse keeps running, and a week of a product's readings
  # takes seconds. The period buttons are dimmed until it ends.
  @decorate requires_membership()
  def handle_event("set-outliers-period", %{"value" => period}, socket) do
    if period in Outliers.periods() and period != socket.assigns.outliers_period and
         not searching?(socket.assigns.outliers) do
      socket
      |> assign(:outliers_period, period)
      |> maybe_find_outliers()
      |> noreply()
    else
      noreply(socket)
    end
  end

  # Only a group that was compared can be picked, so its strips have
  # something to show.
  @decorate requires_membership()
  def handle_event("pick-outlier-group", %{"firmware" => firmware_uuid, "ram" => ram}, socket) do
    with %AsyncResult{result: %{} = result} <- socket.assigns.outliers,
         {ram_mb, ""} <- Integer.parse(to_string(ram)),
         group = {firmware_uuid, ram_mb},
         true <- group != socket.assigns.outlier_group and OutliersView.compared?(result, group) do
      socket
      |> assign(:outlier_group, group)
      |> assign(:outlier_spread, AsyncResult.loading())
      |> load_outlier_spread()
      |> noreply()
    else
      _ -> noreply(socket)
    end
  end

  # A value the page never sends changes nothing, as with the period.
  @decorate requires_membership()
  def handle_event(event, _params, socket) when event in ~w(set-adoption-view set-composition-unit), do: noreply(socket)

  @impl Phoenix.LiveView
  def handle_async(:trends, {:ok, trends}, socket) do
    socket
    |> assign(:trends, trends)
    |> noreply()
  end

  # Trends that failed to load leave the last ones up, or none, rather than
  # taking the page down.
  def handle_async(:trends, {:exit, _reason}, socket), do: noreply(socket)

  # LiveView keeps only the latest of each: what a request since replaced
  # finds never arrives here.
  def handle_async(:outliers, {:ok, found}, socket) do
    group =
      if OutliersView.compared?(found, socket.assigns.outlier_group),
        do: socket.assigns.outlier_group,
        else: OutliersView.default_group(found)

    # A different group's strips start empty, rather than show the last
    # group's devices under it until its own arrive.
    socket =
      if group == socket.assigns.outlier_group,
        do: socket,
        else: assign(socket, :outlier_spread, AsyncResult.loading())

    socket
    |> assign(:outliers, AsyncResult.ok(socket.assigns.outliers, found))
    |> assign(:outlier_group, group)
    |> load_outlier_spread()
    |> noreply()
  end

  # Outliers that couldn't be found leave the last ones up, at the period
  # they were found over, or say so if there were none.
  def handle_async(:outliers, {:exit, reason}, %{assigns: %{outliers: outliers}} = socket) do
    socket
    |> assign(:outliers, AsyncResult.failed(outliers, {:exit, reason}))
    |> assign(:outliers_period, (outliers.result && outliers.result.period) || socket.assigns.outliers_period)
    |> noreply()
  end

  # A spread is for the group, period and metrics `outlier_spread_reading`
  # names. One for a group or period since left, or metrics the strips no
  # longer draw, is dropped, and what's wanted now is read in its place.
  def handle_async(:outlier_spread, result, %{assigns: assigns} = socket) do
    socket = assign(socket, :outlier_spread_reading, nil)

    if assigns.outlier_spread_reading == spread_wanted(assigns) do
      socket
      |> assign(:outlier_spread, spread_result(assigns.outlier_spread, result))
      |> noreply()
    else
      socket
      |> load_outlier_spread()
      |> noreply()
    end
  end

  @impl Phoenix.LiveView
  def handle_info(:poll_device_counts, socket) do
    socket
    |> update_information()
    |> noreply()
  end

  defp update_information(%{assigns: %{current_scope: scope}} = socket) do
    polling_pid = Process.send_after(self(), :poll_device_counts, to_timeout(minute: 1))
    product = scope.product

    socket
    |> assign(:polling_pid, polling_pid)
    |> assign(:updated_at, DateTime.utc_now())
    |> assign_composition(product)
    |> assign_failing_updates()
    |> maybe_assign_trends()
  end

  # Like the devices list, once when the page opens rather than on every
  # poll: a week of a product's readings is too much to read every minute.
  # Again only when the period changes, keeping what's shown until the new
  # ones arrive. The dead render shows where they'll go. With outliers off for
  # the product, or for the platform, there's no section and nothing is read.
  defp maybe_find_outliers(%{assigns: %{current_scope: scope}} = socket) do
    if Outliers.enabled?(scope.product) and socket.assigns.fleet_size > 0 do
      outliers = socket.assigns[:outliers]
      socket = assign(socket, :outliers, if(outliers, do: AsyncResult.loading(outliers), else: AsyncResult.loading()))

      if connected?(socket) do
        product = scope.product
        period = socket.assigns.outliers_period
        start_async(socket, :outliers, fn -> Outliers.find(product, period) end)
      else
        socket
      end
    else
      assign(socket, :outliers, nil)
    end
  end

  defp searching?(%AsyncResult{loading: loading}), do: not is_nil(loading)
  defp searching?(_outliers), do: false

  # A device's Health tab links to its own group's strips. One that wasn't
  # compared is passed over once the outliers are found.
  defp requested_group(%{"firmware" => firmware_uuid, "ram" => ram}) when is_binary(firmware_uuid) and is_binary(ram) do
    case Integer.parse(ram) do
      {ram_mb, ""} -> {firmware_uuid, ram_mb}
      _ -> nil
    end
  end

  defp requested_group(_params), do: nil

  # Where each device of the group picked sits, over the same period. A new
  # group starts from nothing; a new period keeps the old strips up, dimmed.
  #
  # One read at a time: a newer one doesn't stop ClickHouse running the one
  # before, and a group's week of readings takes a while. A group picked
  # while one runs waits for it, and then whichever group is picked by then
  # is read.
  defp load_outlier_spread(%{assigns: %{outlier_group: nil}} = socket), do: socket

  defp load_outlier_spread(%{assigns: %{outlier_spread_reading: {_group, _period, _keys}}} = socket),
    do: update(socket, :outlier_spread, &AsyncResult.loading/1)

  defp load_outlier_spread(%{assigns: %{current_scope: scope}} = socket) do
    case spread_wanted(socket.assigns) do
      nil ->
        socket

      {group, period, keys} = wanted ->
        product = scope.product

        socket
        |> assign(:outlier_spread_reading, wanted)
        |> update(:outlier_spread, &AsyncResult.loading/1)
        |> start_async(:outlier_spread, fn -> Outliers.spread(product, group, period, keys) end)
    end
  end

  # The group, period and metrics the strips draw: only those are read, as
  # a device names its own metrics. Nil until outliers have been found.
  defp spread_wanted(%{outliers: %AsyncResult{result: %{} = found}, outlier_group: group, outliers_period: period})
       when not is_nil(group), do: {group, period, OutliersView.strip_keys(found, group)}

  defp spread_wanted(_assigns), do: nil

  defp spread_result(spread, {:ok, result}), do: AsyncResult.ok(spread, result)
  defp spread_result(spread, {:exit, reason}), do: AsyncResult.failed(spread, {:exit, reason})

  # PostgreSQL alone, like the failing updates below, so the composition shows
  # whether or not the deployment runs analytics. One query, rerun on every
  # poll.
  defp assign_composition(socket, product) do
    composition = Insights.composition(product)

    socket
    |> assign(:composition, composition)
    |> assign(:fleet_size, composition.total)
    |> assign(:version_rows, Insights.versions(composition))
    |> assign(:stands_out, Insights.stands_out(composition))
  end

  # Only on the connected mount: the dead render has no client time zone to
  # bucket days in, and would run the ClickHouse queries twice per page load.
  # Rerun with every poll, so the charts end on the figures above them. The
  # queries run in a task, so a slow ClickHouse holds up the charts and not
  # the page; the last trends stay up until the new ones arrive, and a newer
  # request wins over one still running.
  defp maybe_assign_trends(%{assigns: %{current_scope: scope}} = socket) do
    if connected?(socket) and Application.get_env(:nerves_hub, :analytics_enabled) and socket.assigns.fleet_size > 0 do
      %{composition: composition, trends_period: period, time_zone: time_zone} = socket.assigns
      product = scope.product

      start_async(socket, :trends, fn -> Trends.trends(product, composition, period, time_zone) end)
    else
      assign(socket, :trends, nil)
    end
  end

  # PostgreSQL alone, so unlike the charts above this list is there whether
  # or not the deployment runs analytics. A device failing to take its firmware is
  # an operational fact rather than a statistic, and the count beside it has to
  # be exact. See `NervesHub.Devices.UpdateHistory`.
  defp assign_failing_updates(%{assigns: %{current_scope: scope}} = socket) do
    socket
    |> assign(:failing_devices, Updates.failing_updates(scope.product, @failing_updates_list_size))
    |> assign(:failing_count, Updates.failing_updates_count(scope.product))
  end

  # Connections and health flapping in one list, the busiest first. Both come
  # from ClickHouse, so the list is only there where analytics is.
  defp maybe_assign_flapping(%{assigns: %{current_scope: scope}} = socket) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      connections =
        for {device, count} <- Connections.flapping_connections(scope.product) do
          %{
            device: device,
            kind: "connection",
            count: count,
            path: ~p"/org/#{scope.org}/#{scope.product}/devices/#{device.identifier}"
          }
        end

      health =
        for {device, count} <- Health.flapping_health(scope.product) do
          %{
            device: device,
            kind: "health",
            count: count,
            path: ~p"/org/#{scope.org}/#{scope.product}/devices/#{device.identifier}/health"
          }
        end

      flapping =
        (connections ++ health)
        |> Enum.sort_by(& &1.count, :desc)
        |> Enum.take(@flapping_list_size)

      socket
      |> assign(:flapping, flapping)
      |> assign(:flapping_enabled, true)
    else
      assign(socket, :flapping_enabled, false)
    end
  end

  defp assign_notifications(%{assigns: %{current_scope: scope}} = socket) do
    {notifications, result_meta, _before} = ProductNotifications.list_cards(scope.product, 1, @notifications_list_size)

    socket
    |> assign(:notifications, notifications)
    |> assign(:notification_count, result_meta.total_count)
  end

  @doc """
  How long the device has been failing, in the failing updates list's short
  form: minutes under an hour, hours under a day, then days, each floored.

  The span runs from the first failure of the current run to now. The list
  answers "an afternoon or a fortnight?", which one unit does. A device whose
  run began before the `first_update_failure_at` column existed shows a dash.
  """
  def failing_for(%{first_update_failure_at: nil}), do: "—"

  def failing_for(%{first_update_failure_at: started_at}) do
    short_span(DateTime.diff(DateTime.utc_now(), started_at, :second))
  end

  @doc """
  When a notification last happened, as the notifications list shows it:
  "now", minutes or hours on the same day, "Yesterday", then the date, with
  the year only when it isn't this one. Days follow `time_zone`.
  """
  def occurred(at, time_zone, now \\ DateTime.utc_now()) do
    {at, now} = in_zone(at, now, time_zone)
    seconds = DateTime.diff(now, at, :second)
    days = Date.diff(DateTime.to_date(now), DateTime.to_date(at))

    cond do
      seconds < 60 -> "now"
      days == 0 -> short_span(seconds)
      days == 1 -> "Yesterday"
      at.year == now.year -> Calendar.strftime(at, "%b %-d")
      true -> Calendar.strftime(at, "%b %-d, %Y")
    end
  end

  defp in_zone(at, now, time_zone) do
    with {:ok, at} <- DateTime.shift_zone(at, time_zone),
         {:ok, now} <- DateTime.shift_zone(now, time_zone) do
      {at, now}
    else
      _ -> {at, now}
    end
  end

  defp short_span(seconds) when seconds < 3600, do: "#{max(div(seconds, 60), 1)} min"
  defp short_span(seconds) when seconds < 86_400, do: "#{div(seconds, 3600)} h"
  defp short_span(seconds), do: "#{div(seconds, 86_400)} d"

  defp devices_count(1), do: "1 device"
  defp devices_count(count), do: "#{delimited(count)} devices"

  attr(:id, :string, required: true)
  attr(:title, :string, required: true)
  attr(:meta, :any, required: true, doc: "the figure or note at the right of the heading")
  slot(:inner_block, required: true)

  slot :footer do
    attr(:class, :any)
  end

  # One of the lists under the charts: a heading over a rule, then rows
  # divided by a lighter one, the last row without.
  defp list_column(assigns) do
    ~H"""
    <section id={@id} class="flex min-w-0 flex-1 flex-col text-xs">
      <div class="flex items-baseline justify-between gap-3 border-b border-line-default pb-2 sm:pb-2.5">
        <h2 class="text-sm/5 font-semibold text-content-strong sm:text-ui/4.5">{@title}</h2>
        <span class="text-content-faint">{@meta}</span>
      </div>
      <div class="flex flex-col [&>*:not(:last-child)]:border-b [&>*:not(:last-child)]:border-line-subtle">
        {render_slot(@inner_block)}
        <div :for={footer <- @footer} class={["flex items-center gap-3 pt-2.5 sm:py-2.25", footer[:class]]}>
          {render_slot(footer)}
        </div>
      </div>
    </section>
    """
  end

  attr(:navigate, :string, default: nil)
  attr(:class, :any, default: nil)
  slot(:inner_block, required: true)

  defp list_row(%{navigate: nil} = assigns) do
    ~H"""
    <div class={["flex h-10 items-center gap-2.5 sm:h-auto sm:gap-3 sm:py-2.25", @class]}>
      {render_slot(@inner_block)}
    </div>
    """
  end

  defp list_row(assigns) do
    ~H"""
    <.link navigate={@navigate} class={["group flex h-10 items-center gap-2.5 hover:*:first:underline sm:h-auto sm:gap-3 sm:py-2.25", @class]}>
      {render_slot(@inner_block)}
    </.link>
    """
  end

  slot(:inner_block, required: true)

  defp list_empty(assigns) do
    ~H"""
    <p class="py-2.25 text-content-faint">{render_slot(@inner_block)}</p>
    """
  end

  attr(:id, :string, required: true)
  attr(:updated_at, DateTime, required: true)

  defp updated_at(assigns) do
    ~H"""
    <span class="shrink-0 text-xs text-content-faint">
      Updated
      <time id={@id} phx-hook="UpdatingTimeAgo" datetime={DateTime.to_iso8601(DateTime.truncate(@updated_at, :second))}>
        {RelativeTime.from_now(@updated_at)}
      </time>
    </span>
    """
  end

  defp onboarding_nhl_host() do
    Application.get_env(:nerves_hub, :devices_websocket_url) || URI.parse(NervesHubWeb.Endpoint.url()).host
  end
end
