defmodule NervesHubWeb.Live.Product.Anomalies do
  @moduledoc """
  A product's open and ended anomalies, where a member says whether an ended one was useful.

  Shown only where `NervesHub.Anomalies.visible?/2` allows, so in preview only
  to server admins; anywhere else the page isn't found. Every read takes the
  member's scope, so a member who sees only some devices sees only theirs, and
  the peers detector's episodes are left out because the devices list shows
  them. Rows come from PostgreSQL; each open one's last day and when the usual
  ranges were last worked out come from ClickHouse in tasks, and a sparkline
  shows a dash if it doesn't answer. Filters live in the URL, and the rows are
  read again every minute.
  """

  use NervesHubWeb, :live_view

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Anomalies.BasicDetector
  alias NervesHub.Devices.Device
  alias NervesHubWeb.Components.AnomalyDismissal
  alias NervesHubWeb.Components.DeviceSleep
  alias NervesHubWeb.Components.Dialog
  alias NervesHubWeb.Components.ProductList
  alias NervesHubWeb.Helpers.Timezone

  @page_sizes [25, 50, 100]

  # "Ended" counts and previews the anomalies that ended in this many days.
  @recent_days 7
  @ended_preview 5

  @refresh_every to_timeout(minute: 1)

  # How long after a run is due the ranges line keeps looking for it.
  @ranges_late_for 60 * 60

  # The sparklines are 15-minute means, so they're read again only when the
  # rows change or a new quarter-hour may have come in.
  @last_day_fresh_for 15 * 60

  # The order the Ended header counts them in, and how it says each.
  @endings [
    recovered: "back in range",
    dismissed: "marked expected or not a problem",
    reset: "reset by an update",
    offline: "went offline",
    switched_off: "ended when anomalies were switched off",
    moved: "moved to another product"
  ]

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def mount(_params, _session, %{assigns: %{current_scope: scope}} = socket) do
    if Anomalies.visible?(scope, scope.product) do
      if connected?(socket), do: schedule_refresh()

      socket
      |> assign(:product, scope.product)
      |> assign(:page_title, "#{scope.product.name} Anomalies")
      |> assign(:dismissing, nil)
      |> assign(:last_day, %{})
      |> assign(:last_day_for, nil)
      |> assign(:ranges, nil)
      |> assign(:ranges_due_at, nil)
      |> sidebar_tab(:anomalies)
      |> start_ranges()
      |> ok()
    else
      # The same answer as a page that doesn't exist, rather than one that
      # admits the product has anomalies only server admins see.
      raise NervesHubWeb.NotFoundError
    end
  end

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def handle_params(params, _uri, socket) do
    tab = if params["tab"] == "ended", do: :ended, else: :open

    socket
    |> assign(:tab, tab)
    |> assign(:filters, parse_filters(params, tab))
    |> assign(:page_number, integer_param(params, "page", 1))
    |> assign(:page_size, page_size_param(params))
    |> load()
    |> noreply()
  end

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def handle_event("filter", params, socket) do
    filters = socket.assigns.filters

    socket
    |> patch_to(%{
      "stage" => Map.get(params, "stage", to_param(filters.stage)),
      "ending" => Map.get(params, "ending", to_param(filters.ending)),
      "firmware" => Map.get(params, "firmware", filters.firmware),
      "search" => Map.get(params, "search", filters.search),
      "page" => "1"
    })
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("paginate", %{"page" => page}, socket) do
    socket
    |> patch_to(%{"page" => page})
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("set-paginate-opts", %{"page-size" => page_size}, socket) do
    socket
    |> patch_to(%{"page_size" => page_size, "page" => "1"})
    |> noreply()
  end

  # Expected change and Not a problem, from an open one's menu, ask "What
  # was it?" with that answer picked.
  @decorate requires_permission(:"anomaly:dismiss")
  def handle_event("dismiss-open", %{"id" => id, "feedback" => feedback}, socket) do
    anomaly = Enum.find(socket.assigns.anomalies, &(Integer.to_string(&1.id) == to_string(id) and is_nil(&1.ended_at)))

    if anomaly && match?({:ok, _}, AnomalyDismissal.feedback(feedback)) do
      socket
      |> assign(:dismissing, %{anomaly: anomaly, feedback: feedback, note: ""})
      |> noreply()
    else
      noreply(socket)
    end
  end

  # Keeps the answer and the note as they change, so the minute's reload
  # doesn't put back what the menu picked.
  @decorate requires_permission(:"anomaly:dismiss")
  def handle_event("dismiss-change", params, socket) do
    case socket.assigns.dismissing do
      %{anomaly: %Anomaly{id: id}} = dismissing ->
        if params["anomaly_id"] == Integer.to_string(id) do
          socket
          |> assign(:dismissing, AnomalyDismissal.change(dismissing, params))
          |> noreply()
        else
          noreply(socket)
        end

      nil ->
        noreply(socket)
    end
  end

  @decorate requires_membership()
  def handle_event("dismiss-cancel", _params, socket) do
    socket
    |> assign(:dismissing, nil)
    |> noreply()
  end

  @decorate requires_permission(:"anomaly:dismiss")
  def handle_event("dismiss", %{"anomaly_id" => id, "feedback" => feedback} = params, socket) do
    with {id, ""} <- Integer.parse(to_string(id)),
         {:ok, feedback} <- AnomalyDismissal.feedback(feedback),
         {:ok, _anomaly} <- Anomalies.dismiss(socket.assigns.current_scope, id, feedback, params["note"]) do
      socket
      |> assign(:dismissing, nil)
      |> put_flash(:info, "Anomaly dismissed.")
      |> load()
      |> noreply()
    else
      {:error, %Ecto.Changeset{}} ->
        socket
        |> put_flash(:error, "A note can be up to #{Anomaly.note_max_length()} characters.")
        |> noreply()

      _not_found ->
        socket
        |> assign(:dismissing, nil)
        |> put_flash(:error, "That anomaly has already ended.")
        |> load()
        |> noreply()
    end
  end

  @decorate requires_permission(:"anomaly:feedback")
  def handle_event("rate", %{"id" => id, "rating" => rating}, socket) do
    with {id, ""} <- Integer.parse(to_string(id)),
         {:ok, rating} <- rating(rating),
         {:ok, _anomaly} <- Anomalies.rate(socket.assigns.current_scope, id, rating) do
      socket
      |> load()
      |> noreply()
    else
      {:error, :already_rated} ->
        socket
        |> put_flash(:info, "Someone has already said whether that one was useful.")
        |> load()
        |> noreply()

      _not_found ->
        socket
        |> load()
        |> noreply()
    end
  end

  @impl Phoenix.LiveView
  def handle_info(:refresh, socket) do
    schedule_refresh()

    socket
    |> load()
    |> refresh_ranges()
    |> noreply()
  end

  defp schedule_refresh() do
    _ = Process.send_after(self(), :refresh, @refresh_every)
    :ok
  end

  @impl Phoenix.LiveView
  def handle_async(:last_day, {:ok, {ids, {:ok, points}}}, socket) do
    # A result for rows that are no longer on screen is dropped.
    if ids == socket.assigns.last_day_for do
      socket
      |> assign(:last_day, points)
      |> noreply()
    else
      noreply(socket)
    end
  end

  # Not drawn as a flat line: no readings and "ClickHouse didn't answer" are
  # different facts.
  def handle_async(:last_day, {:ok, {ids, {:error, _error}}}, socket) do
    if ids == socket.assigns.last_day_for do
      socket
      |> assign(:last_day, :failed)
      |> assign(:last_day_for, nil)
      |> noreply()
    else
      noreply(socket)
    end
  end

  def handle_async(:last_day, {:exit, _reason}, socket) do
    socket
    |> assign(:last_day, :failed)
    |> assign(:last_day_for, nil)
    |> noreply()
  end

  def handle_async(:ranges, {:ok, {:ok, at}}, socket) do
    socket
    |> assign(:ranges, {:ok, at})
    |> assign(:ranges_due_at, ranges_due_at(at, DateTime.utc_now()))
    |> noreply()
  end

  # The line about the ranges only says when they're worked out, so when it
  # can't be told, it isn't shown until the next run.
  def handle_async(:ranges, _failed, socket) do
    socket
    |> assign(:ranges, nil)
    |> assign(:ranges_due_at, BasicDetector.next_ranges_at(DateTime.utc_now()))
    |> noreply()
  end

  defp load(%{assigns: assigns} = socket) do
    %{current_scope: scope, product: product, tab: tab, filters: filters} = assigns
    now = DateTime.truncate(DateTime.utc_now(), :second)
    since = DateTime.add(now, -@recent_days, :day)

    page = Anomalies.page(scope, product, tab, query_filters(filters), assigns.page_number, assigns.page_size)
    last_page = max(ceil(page.total / assigns.page_size), 1)

    if page.entries == [] and assigns.page_number > last_page do
      # Past the last page, which dismissing the only row on it leaves you:
      # show the last page there is.
      socket
      |> assign(:page_number, last_page)
      |> load()
    else
      recent_ended = recent_ended(scope, product, tab, filters, since)
      shown = page.entries ++ recent_ended
      judging? = BasicDetector.raises_in?(product.anomalies)

      socket
      |> assign(:now, now)
      |> assign(:anomalies, page.entries)
      |> assign(:total, page.total)
      |> assign(:recent_ended, recent_ended)
      |> assign(:counts, Anomalies.page_counts(scope, product, since))
      |> assign(:facets, Anomalies.facets(scope, product, tab, query_filters(filters)))
      |> assign(:versions, Anomalies.firmware_versions(product, shown))
      |> assign(:reset_versions, Anomalies.reset_versions(shown))
      |> assign(:judging?, judging?)
      |> assign(
        :recently_updated,
        if(judging? and tab == :open, do: Anomalies.recently_updated(scope, product, now), else: [])
      )
      |> start_last_day(now)
    end
  end

  # On the Open tab with no filters, the first few that ended lately, under
  # the open ones.
  defp recent_ended(scope, product, :open, filters, since) do
    if filtering?(filters) do
      []
    else
      Anomalies.page(scope, product, :ended, %{ended_since: since}, 1, @ended_preview).entries
    end
  end

  defp recent_ended(_scope, _product, :ended, _filters, _since), do: []

  defp start_last_day(%{assigns: %{tab: :open, anomalies: [_ | _] = anomalies}} = socket, now) do
    ids = Enum.map(anomalies, & &1.id)

    if fresh_last_day?(socket.assigns, ids, now) do
      socket
    else
      product = socket.assigns.product

      socket
      |> assign(:last_day, if(socket.assigns.last_day_for == ids, do: socket.assigns.last_day, else: :loading))
      |> assign(:last_day_for, ids)
      |> assign(:last_day_at, now)
      |> start_async(:last_day, fn -> {ids, Anomalies.last_day(product, anomalies, now)} end)
    end
  end

  defp start_last_day(socket, _now) do
    socket
    |> assign(:last_day, %{})
    |> assign(:last_day_for, nil)
  end

  defp fresh_last_day?(%{last_day_for: ids, last_day: last_day} = assigns, ids, now) when is_map(last_day) do
    DateTime.diff(now, assigns.last_day_at) < @last_day_fresh_for
  end

  defp fresh_last_day?(_assigns, _ids, _now), do: false

  # When the basic detector last worked out the ranges, for the line beside
  # the tabs. Only where it judges the product, and only with analytics on.
  defp start_ranges(%{assigns: %{product: product}} = socket) do
    if BasicDetector.raises_in?(product.anomalies) and analytics_enabled?() do
      start_async(socket, :ranges, fn -> BasicDetector.ranges_worked_out_at(product.id) end)
    else
      socket
    end
  end

  defp refresh_ranges(%{assigns: %{ranges_due_at: %DateTime{} = due_at}} = socket) do
    if DateTime.after?(DateTime.utc_now(), due_at), do: start_ranges(socket), else: socket
  end

  defp refresh_ranges(socket), do: socket

  @doc """
  When the ranges line should be read again, given when the ranges were last
  worked out (`at`, nil if never) and `now`: at the next run, or at once while
  the last run hasn't landed and is under an hour late, so the minute's reload
  picks it up when it does.
  """
  @spec ranges_due_at(DateTime.t() | nil, DateTime.t()) :: DateTime.t()
  def ranges_due_at(at, now) do
    last_run = BasicDetector.last_ranges_at(now)

    if (is_nil(at) or DateTime.before?(at, last_run)) and DateTime.diff(now, last_run) < @ranges_late_for do
      now
    else
      BasicDetector.next_ranges_at(now)
    end
  end

  defp parse_filters(params, tab) do
    %{
      metric: one_of(params["metric"], Enum.map(Anomalies.metric_families(), &elem(&1, 0)) ++ ["other"]),
      stage: if(tab == :open, do: atom_param(params["stage"], Anomaly.stages())),
      ending: if(tab == :ended, do: atom_param(params["ending"], Anomaly.end_reasons())),
      firmware: params |> Map.get("firmware", "") |> to_string() |> String.trim(),
      search: params |> Map.get("search", "") |> to_string() |> String.trim()
    }
  end

  defp query_filters(filters), do: filters |> Enum.reject(fn {_key, value} -> value in [nil, ""] end) |> Map.new()

  defp one_of(value, allowed), do: if(value in allowed, do: value)

  defp atom_param(value, allowed), do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp integer_param(params, key, default) do
    case Integer.parse(to_string(Map.get(params, key, ""))) do
      {value, ""} when value > 0 -> value
      _ -> default
    end
  end

  defp page_size_param(params) do
    size = integer_param(params, "page_size", 25)
    if size in @page_sizes, do: size, else: 25
  end

  defp filtering?(filters), do: Enum.any?(filters, fn {_key, value} -> value not in [nil, ""] end)

  defp patch_to(%{assigns: assigns} = socket, overrides) do
    push_patch(socket, to: list_path(assigns, Map.merge(current_params(assigns), overrides)))
  end

  @doc false
  def list_path(assigns, params) do
    scope = assigns.current_scope
    ~p"/org/#{scope.org}/#{scope.product}/anomalies?#{compact(params)}"
  end

  # The URL of the page as it is, with `overrides`, back on its first page.
  defp path_with(assigns, overrides) do
    list_path(assigns, assigns |> current_params() |> Map.put("page", "1") |> Map.merge(overrides))
  end

  # A tab's URL: its own filters don't carry over.
  defp tab_path(assigns, tab) do
    list_path(assigns, %{"tab" => Atom.to_string(tab), "page_size" => to_string(assigns.page_size)})
  end

  defp current_params(%{filters: filters} = assigns) do
    %{
      "tab" => Atom.to_string(assigns.tab),
      "metric" => filters.metric,
      "stage" => to_param(filters.stage),
      "ending" => to_param(filters.ending),
      "firmware" => filters.firmware,
      "search" => filters.search,
      "page" => to_string(assigns.page_number),
      "page_size" => to_string(assigns.page_size)
    }
  end

  defp to_param(nil), do: nil
  defp to_param(atom), do: Atom.to_string(atom)

  defp compact(params) do
    params
    |> Enum.reject(fn {key, value} ->
      value in [nil, ""] or {key, value} in [{"tab", "open"}, {"page", "1"}, {"page_size", "25"}]
    end)
    |> Map.new()
  end

  defp rating("useful"), do: {:ok, :useful}
  defp rating("not_useful"), do: {:ok, :not_useful}
  defp rating(_other), do: :error

  ## What the template shows

  @doc false
  def pager(assigns) do
    %{
      current_page: assigns.page_number,
      page_size: assigns.page_size,
      total_count: assigns.total,
      total_pages: ceil(assigns.total / assigns.page_size)
    }
  end

  @doc false
  def metric_options(facets) do
    families = [{"all", "All metrics"} | Anomalies.metric_families()]
    other = Map.get(facets.metrics, "other", 0)

    families
    |> Enum.map(fn {family, label} -> {family, label, Map.get(facets.metrics, family, 0)} end)
    |> then(&if(other > 0, do: &1 ++ [{"other", "Other", other}], else: &1))
  end

  @doc false
  def stage_options(), do: [{"Any stage", ""}, {"Confirmed", "confirmed"}, {"Suspected", "suspected"}]

  @doc false
  def ending_options() do
    [
      {"Any ending", ""},
      {"Back in range", "recovered"},
      {"Reset by an update", "reset"},
      {"Went offline", "offline"},
      {"Dismissed", "dismissed"},
      {"Switched off", "switched_off"},
      {"Moved", "moved"}
    ]
  end

  @doc false
  def firmware_options(versions, selected) do
    versions = if selected != "" and selected not in versions, do: [selected | versions], else: versions
    [{"Any firmware", ""} | Enum.map(versions, &{&1, &1})]
  end

  @doc "The Ended header's breakdown: \"6 back in range, 3 marked expected or not a problem, ...\""
  def ended_breakdown(ended_by) do
    @endings
    |> Enum.flat_map(fn {reason, words} ->
      case Map.get(ended_by, reason, 0) do
        0 -> []
        count -> ["#{delimited(count)} #{words}"]
      end
    end)
    |> Enum.join(", ")
  end

  @doc false
  def ranges_line({:ok, nil}, now, time_zone) do
    "Usual ranges not worked out yet · first #{next_at(BasicDetector.next_ranges_at(now), now, time_zone)}"
  end

  def ranges_line({:ok, at}, now, time_zone) do
    "Usual ranges worked out #{at_text(at, time_zone)} · next #{next_at(BasicDetector.next_ranges_at(now), now, time_zone)}"
  end

  def ranges_line(_ranges, _now, _time_zone), do: nil

  defp at_text(at, time_zone) do
    time = to_local_string(at, time_zone, :time, false)

    case day_label(at, time_zone) do
      "Today" -> "today at #{time}"
      "Yesterday" -> "yesterday at #{time}"
      day -> "#{day} at #{time}"
    end
  end

  defp next_at(at, now, time_zone) do
    time = to_local_string(at, time_zone, :time, false)

    case Date.diff(local_date(at, time_zone), local_date(now, time_zone)) do
      0 -> "at #{time}"
      1 -> "tomorrow at #{time}"
      _ -> "#{to_local_string(at, time_zone, :short_date, false)} at #{time}"
    end
  end

  defp local_date(at, time_zone) do
    at |> DateTime.shift_zone!(Timezone.resolve(time_zone)) |> DateTime.to_date()
  end

  @doc false
  def footer_text() do
    "Each device is judged against its own usual range, worked out twice a day from its last " <>
      "#{BasicDetector.history_days()} days. An anomaly is suspected after " <>
      "#{BasicDetector.suspect_after_minutes()} minutes out of its range and confirmed after " <>
      "#{BasicDetector.confirm_after_hours()} hours."
  end

  @doc false
  def not_judged_text([{version, count} | rest]) do
    others = Enum.map_join(rest, fn {version, count} -> " and #{delimited(count)} to #{version}" end)
    "#{count_noun(count, "device", "devices")} updated to #{version}#{others} in the last day."
  end

  ## Rows

  attr(:anomaly, Anomaly, required: true)
  attr(:versions, :map, required: true)
  attr(:last_day, :any, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  # An open anomaly: its device, what changed, its stage, when it started,
  # the firmware it was raised on, its last day, and a menu.
  def open_row(assigns) do
    ~H"""
    <div
      id={"anomaly-#{@anomaly.id}"}
      role="row"
      class={[
        "group/row relative flex h-14 items-center gap-4 border-b border-line-subtle px-6 hover:bg-surface-muted",
        "@max-4xl:mx-4 @max-4xl:mb-2 @max-4xl:h-auto @max-4xl:flex-wrap @max-4xl:gap-x-3 @max-4xl:gap-y-2 @max-4xl:rounded-card @max-4xl:border @max-4xl:border-line-default @max-4xl:bg-surface-raised @max-4xl:p-3"
      ]}
    >
      <.device_cell device={@anomaly.device} now={@now} current_scope={@current_scope} />

      <div role="cell" class="flex min-w-0 flex-1 flex-col gap-0.75 @max-4xl:order-1 @max-4xl:basis-full">
        <span class="text-ui/4 font-medium text-content-strong">{Anomalies.metric_name(@anomaly.key)}</span>
        <span class="truncate text-xs text-content-body">{now_text(@anomaly)}, usually {usual(@anomaly)}</span>
      </div>

      <div role="cell" class="flex w-23 shrink-0 @max-4xl:w-auto">
        <.stage_pill stage={@anomaly.stage} />
      </div>

      <div role="cell" class="flex w-32 shrink-0 flex-col gap-0.75 text-xs @max-4xl:order-2 @max-4xl:w-auto @max-4xl:flex-row @max-4xl:gap-1">
        <span class="text-content-body">{started(@anomaly.started_at, @time_zone)}</span>
        <span class="text-content-muted"><span class="@4xl:hidden">· </span>{Anomalies.format_duration(DateTime.diff(@now, @anomaly.started_at))}</span>
      </div>

      <div
        role="cell"
        class={[
          "w-18 shrink-0 truncate font-mono text-xs text-content-body @max-4xl:order-2 @max-4xl:w-auto",
          !Map.has_key?(@versions, @anomaly.firmware_uuid) && "@max-4xl:hidden"
        ]}
      >
        <span class="font-sans text-content-muted @4xl:hidden">on </span>{Map.get(@versions, @anomaly.firmware_uuid, "—")}
      </div>

      <div role="cell" class="w-33 shrink-0 @max-5xl:hidden">
        <%= case @last_day do %>
          <% :loading -> %>
            <span class="block h-1.5 w-32 animate-pulse rounded-full bg-line-subtle" aria-label="Loading"></span>
          <% :failed -> %>
            <span class="text-content-faint" title="Couldn’t load this right now">—</span>
          <% points -> %>
            <.sparkline anomaly={@anomaly} points={Map.get(points, {@anomaly.device_id, @anomaly.key}, [])} now={@now} />
        <% end %>
      </div>

      <div role="cell" class="relative z-10 w-7 shrink-0 @max-4xl:-my-1 @max-4xl:-mr-1">
        <button
          type="button"
          id={"anomaly-#{@anomaly.id}-menu-toggle"}
          phx-click={toggle_menu(@anomaly.id)}
          aria-haspopup="menu"
          aria-label={"Actions for the #{Anomalies.metric_name(@anomaly.key)} anomaly on #{@anomaly.device.identifier}"}
          aria-expanded="false"
          class="flex size-7 items-center justify-center rounded text-content-muted hover:cursor-pointer hover:bg-surface-muted hover:text-content-strong aria-expanded:bg-surface-muted aria-expanded:text-content-strong"
        >
          <span class="lucide-ellipsis size-4" aria-hidden="true"></span>
        </button>
        <div id={"anomaly-#{@anomaly.id}-menu"} class="hidden" phx-click-away={hide_menu(@anomaly.id)} phx-window-keydown={hide_menu(@anomaly.id)} phx-key="escape">
          <div role="menu" class="absolute top-8 right-0 z-30 flex w-56 flex-col rounded-md border border-line-default bg-surface-overlay p-1 shadow-overlay">
            <.link
              role="menuitem"
              navigate={health_path(@current_scope, @anomaly.device)}
              class="flex h-8 items-center gap-2 rounded px-2 text-ui/4 text-content-body hover:bg-surface-muted"
            >
              <span class="lucide-activity size-3.5 text-content-muted" aria-hidden="true"></span> Open the device’s health
            </.link>
            <%= if authorized?(:"anomaly:dismiss", @current_scope) do %>
              <button
                :for={{feedback, label, icon} <- [{"expected", "Expected change", "lucide-check"}, {"not_a_problem", "Not a problem", "lucide-x"}]}
                type="button"
                role="menuitem"
                phx-click={hide_menu(@anomaly.id) |> JS.push("dismiss-open", value: %{id: @anomaly.id, feedback: feedback})}
                class="flex h-8 items-center gap-2 rounded px-2 text-left text-ui/4 text-content-body hover:cursor-pointer hover:bg-surface-muted"
              >
                <span class={[icon, "size-3.5 text-content-muted"]} aria-hidden="true"></span> {label}…
              </button>
            <% end %>
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr(:border_top, :boolean, default: false)

  # The column headers over `ended_row/1`, whose cells' widths they share: the
  # Ended tab's and the recently ended section's.
  def ended_header(assigns) do
    ~H"""
    <div
      role="row"
      class={[
        "flex h-9 shrink-0 items-center gap-4 border-b border-line-default bg-surface-muted px-6 text-label text-content-muted uppercase @max-4xl:hidden",
        @border_top && "border-t"
      ]}
    >
      <span role="columnheader" class="w-49 shrink-0">Device</span>
      <span role="columnheader" class="min-w-0 flex-1">Change</span>
      <span role="columnheader" class="w-70 shrink-0 @max-6xl:w-56">How it ended</span>
      <span role="columnheader" class="w-36 shrink-0 @max-6xl:hidden">Lasted</span>
      <span role="columnheader" class="w-50 shrink-0">Feedback</span>
    </div>
    """
  end

  attr(:anomaly, Anomaly, required: true)
  attr(:reset_versions, :map, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  # An anomaly that has ended: its device, how far it went, how it ended, how
  # long it lasted, and whether it was useful.
  def ended_row(assigns) do
    ~H"""
    <div
      id={"anomaly-#{@anomaly.id}"}
      role="row"
      class={[
        "flex h-14 items-center gap-4 border-b border-line-subtle px-6",
        "@max-4xl:mx-4 @max-4xl:mb-2 @max-4xl:h-auto @max-4xl:flex-wrap @max-4xl:gap-x-3 @max-4xl:gap-y-2 @max-4xl:rounded-card @max-4xl:border @max-4xl:border-line-default @max-4xl:bg-surface-raised @max-4xl:p-3"
      ]}
    >
      <.device_cell device={@anomaly.device} now={@now} current_scope={@current_scope} />

      <div role="cell" class="flex min-w-0 flex-1 flex-col gap-0.75 @max-4xl:basis-full">
        <span class="text-ui/4 font-medium text-content-strong">{Anomalies.metric_name(@anomaly.key)}</span>
        <span class="truncate text-xs text-content-body">
          {Anomalies.format_value(@anomaly.key, @anomaly.peak)} at its peak, usually {usual(@anomaly)}
        </span>
      </div>

      <div role="cell" class="flex w-70 shrink-0 items-start gap-2 @max-6xl:w-56 @max-4xl:w-auto @max-4xl:basis-full">
        <% {icon, color, title, detail} = ending(@anomaly, @reset_versions) %>
        <span class="flex pt-px"><span class={[icon, "size-3.75", color]} aria-hidden="true"></span></span>
        <span class="flex min-w-0 flex-col gap-0.75">
          <span class="text-xs font-medium text-content-strong">{title}</span>
          <span :if={detail} class="truncate text-xs text-content-muted" title={detail}>{detail}</span>
        </span>
      </div>

      <div role="cell" class="flex w-36 shrink-0 flex-col gap-0.75 text-xs whitespace-nowrap @max-6xl:hidden @max-4xl:flex @max-4xl:w-auto @max-4xl:flex-row @max-4xl:gap-1">
        <span class="text-content-body">{Anomalies.format_duration(DateTime.diff(@anomaly.ended_at, @anomaly.started_at))}</span>
        <span class="text-content-muted">
          <span class="@4xl:hidden">· </span>ended {to_local_string(@anomaly.ended_at, @time_zone, :short_datetime, false)}
        </span>
      </div>

      <div role="cell" class="flex w-50 shrink-0 items-center gap-1.5 @max-4xl:w-auto @max-4xl:basis-full">
        <.feedback anomaly={@anomaly} current_scope={@current_scope} />
      </div>
    </div>
    """
  end

  attr(:device, Device, required: true)
  attr(:now, DateTime, required: true)
  attr(:current_scope, :any, required: true)

  defp device_cell(assigns) do
    ~H"""
    <div role="cell" class="flex w-49 shrink-0 items-center gap-1.25 @max-4xl:w-auto @max-4xl:min-w-0 @max-4xl:flex-1">
      <DeviceSleep.status_mark status={DeviceSleep.list_status(@device.latest_connection, @now)} connection={@device.latest_connection} />
      <.link navigate={health_path(@current_scope, @device)} class="min-w-0 truncate font-mono text-ui/4 text-content-strong hover:underline">
        {@device.identifier}
      </.link>
    </div>
    """
  end

  attr(:stage, :atom, required: true)

  defp stage_pill(%{stage: :confirmed} = assigns) do
    ~H"""
    <span class="flex h-5 shrink-0 items-center rounded-full bg-anomaly-strong px-1.75 text-xs font-medium text-white">Confirmed</span>
    """
  end

  defp stage_pill(assigns) do
    ~H"""
    <span class="flex h-5 shrink-0 items-center rounded-full border border-anomaly-line bg-surface-raised px-1.75 text-xs font-medium text-anomaly-content">
      Suspected
    </span>
    """
  end

  attr(:anomaly, Anomaly, required: true)
  attr(:current_scope, :any, required: true)

  # What a person said of it: the answer they gave when dismissing it, or
  # whether it was useful, and who said so. With nothing said yet, the two
  # buttons that say it, for a member who may.
  defp feedback(%{anomaly: %Anomaly{end_reason: :dismissed}} = assigns) do
    ~H"""
    <.feedback_chip
      icon={if @anomaly.feedback == :expected, do: "lucide-check", else: "lucide-x"}
      label={if @anomaly.feedback == :expected, do: "Expected", else: "Not a problem"}
      by={@anomaly.feedback_by}
    />
    """
  end

  defp feedback(%{anomaly: %Anomaly{rating: rating}} = assigns) when not is_nil(rating) do
    ~H"""
    <.feedback_chip
      icon={if @anomaly.rating == :useful, do: "lucide-thumbs-up", else: "lucide-thumbs-down"}
      label={if @anomaly.rating == :useful, do: "Useful", else: "Not useful"}
      by={@anomaly.rated_by}
    />
    """
  end

  defp feedback(assigns) do
    ~H"""
    <%= if authorized?(:"anomaly:feedback", @current_scope) do %>
      <button
        :for={{rating, label, icon} <- [{"useful", "Useful", "lucide-thumbs-up"}, {"not_useful", "Not useful", "lucide-thumbs-down"}]}
        type="button"
        phx-click="rate"
        phx-value-id={@anomaly.id}
        phx-value-rating={rating}
        class="flex h-6 items-center gap-1.25 rounded border border-line-control bg-surface-raised px-2 text-xs text-content-body hover:cursor-pointer hover:border-line-strong hover:text-content-strong"
      >
        <span class={[icon, "pointer-events-none size-3.25 text-content-muted"]} aria-hidden="true"></span> {label}
      </button>
    <% else %>
      <span class="text-xs text-content-faint">—</span>
    <% end %>
    """
  end

  attr(:icon, :string, required: true)
  attr(:label, :string, required: true)
  attr(:by, :any, required: true)

  defp feedback_chip(assigns) do
    ~H"""
    <span class="flex h-5.5 max-w-full min-w-0 items-center gap-1.25 rounded bg-surface-muted px-1.75 text-xs text-content-body">
      <span class={[@icon, "size-3.25 shrink-0 text-content-muted"]} aria-hidden="true"></span>
      <span class="truncate">{@label}<span :if={@by}> · {short_name(@by)}</span></span>
    </span>
    """
  end

  attr(:anomaly, Anomaly, required: true)
  attr(:points, :list, required: true, doc: "`{at, mean}`, oldest first")
  attr(:now, DateTime, required: true)

  # The last day of the metric, in the chart's blue, over its usual range,
  # with the time since it started shaded.
  defp sparkline(%{points: []} = assigns) do
    ~H"""
    <span class="text-xs text-content-faint" title="No readings in the last day">—</span>
    """
  end

  defp sparkline(assigns) do
    %{anomaly: anomaly, points: points, now: now} = assigns
    from = DateTime.add(now, -1, :day)
    values = Enum.map(points, &elem(&1, 1))
    low = Enum.min([anomaly.usual_low | values])
    high = Enum.max([anomaly.usual_high | values])
    span = max(high - low, 1.0e-9)

    x = fn at -> Float.round(min(max(DateTime.diff(at, from) / 86_400, 0.0), 1.0) * 128, 1) end
    y = fn value -> Float.round(24 - (value - low) / span * 20, 1) end

    path =
      points
      |> Enum.with_index()
      |> Enum.map_join(" ", fn {{at, value}, index} -> "#{if index == 0, do: "M", else: "L"}#{x.(at)} #{y.(value)}" end)

    {last_at, last_value} = List.last(points)
    band_top = y.(anomaly.usual_high)

    assigns =
      assign(assigns,
        path: path,
        window: x.(anomaly.started_at),
        band_top: band_top,
        band_height: max(Float.round(y.(anomaly.usual_low) - band_top, 1), 1.0),
        end_x: x.(last_at),
        end_y: y.(last_value)
      )

    ~H"""
    <svg viewBox="0 0 132 28" width="132" height="28" aria-hidden="true" class="block">
      <rect x={@window} y="0" width={128 - @window} height="28" class="fill-anomaly/8" />
      <rect x="0" y={@band_top} width="128" height={@band_height} class="fill-anomaly/18" />
      <path d={@path} fill="none" stroke-width="1.5" stroke-linejoin="round" class="stroke-(--color-chart-1)" />
      <circle cx={@end_x} cy={@end_y} r="2" class="fill-(--color-chart-1)" />
    </svg>
    """
  end

  defp toggle_menu(id) do
    [
      to: "#anomaly-#{id}-menu",
      in: {"ease-out duration-150", "opacity-0", "opacity-100"},
      out: {"ease-out duration-150", "opacity-100", "opacity-0"}
    ]
    |> JS.toggle()
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "#anomaly-#{id}-menu-toggle")
  end

  defp hide_menu(js \\ %JS{}, id) do
    js
    |> JS.hide(to: "#anomaly-#{id}-menu", transition: {"ease-out duration-150", "opacity-100", "opacity-0"})
    |> JS.set_attribute({"aria-expanded", "false"}, to: "#anomaly-#{id}-menu-toggle")
  end

  defp health_path(scope, %Device{} = device), do: ~p"/org/#{scope.org}/#{device.product}/devices/#{device}/health"

  # "1,288 MB now", or for a share of something used, "26% used".
  defp now_text(%Anomaly{key: key, latest: latest}) when key in ["disk_used_percentage", "mem_used_percent"],
    do: "#{Anomalies.format_value(key, latest)} used"

  defp now_text(%Anomaly{key: key, latest: latest}), do: "#{Anomalies.format_value(key, latest)} now"

  defp usual(%Anomaly{key: key, usual_low: low, usual_high: high}), do: Anomalies.format_range(key, low, high)

  # Today's start is a time; any other day's, its date and time.
  defp started(at, time_zone) do
    if day_label(at, time_zone) == "Today",
      do: to_local_string(at, time_zone, :time, false),
      else: to_local_string(at, time_zone, :short_datetime, false)
  end

  # How it ended: an icon, its colour, what happened, and a detail.
  defp ending(%Anomaly{end_reason: :recovered} = anomaly, _reset_versions) do
    {"lucide-circle-check", "text-success", "Back in its usual range",
     "at #{Anomalies.format_value(anomaly.key, anomaly.latest)} when it came back"}
  end

  defp ending(%Anomaly{end_reason: :reset} = anomaly, reset_versions) do
    detail =
      case Map.get(reset_versions, anomaly.id) do
        nil -> "judged again after a day on the new firmware"
        version -> "to #{version}; judged again after a day on it"
      end

    {"lucide-download", "text-content-muted", "Reset by an update", detail}
  end

  defp ending(%Anomaly{end_reason: :dismissed} = anomaly, _reset_versions) do
    title = if anomaly.feedback == :expected, do: "Marked as an expected change", else: "Marked as not a problem"
    {"lucide-circle-minus", "text-content-muted", title, anomaly.note && "“#{anomaly.note}”"}
  end

  defp ending(%Anomaly{end_reason: :offline} = anomaly, _reset_versions) do
    detail =
      if DeviceSleep.list_status(anomaly.device.latest_connection) == "online",
        do: "back online now",
        else: "still offline"

    {"lucide-wifi-off", "text-content-muted", "Device went offline", detail}
  end

  defp ending(%Anomaly{end_reason: :switched_off}, _reset_versions) do
    {"lucide-power-off", "text-content-muted", "Anomalies switched off", "for this product"}
  end

  defp ending(%Anomaly{end_reason: :moved}, _reset_versions) do
    {"lucide-arrow-right-left", "text-content-muted", "Moved to another product", "judged there from its own readings"}
  end

  # "Sam R." for Sam Rivera.
  defp short_name(%{name: name}) when is_binary(name) do
    case String.split(name) do
      [first, _ | _] = words -> "#{first} #{words |> List.last() |> String.first()}."
      _one -> name
    end
  end

  defp short_name(_user), do: nil

  @doc false
  def dialog(assigns) do
    ~H"""
    <Dialog.confirm id="anomaly-dismiss" title="What was it?" on_cancel={JS.push("dismiss-cancel")}>
      <:subtitle>
        {Anomalies.metric_name(@dismissing.anomaly.key)} on <span class="font-mono">{@dismissing.anomaly.device.identifier}</span>
      </:subtitle>
      <form id="anomaly-dismiss-form" phx-change="dismiss-change" phx-submit="dismiss" class="flex flex-col gap-3">
        <input type="hidden" name="anomaly_id" value={@dismissing.anomaly.id} />
        <div role="radiogroup" aria-label="What was it?" class="flex flex-col gap-1">
          <label :for={{value, title, detail} <- AnomalyDismissal.options()} class="flex cursor-pointer items-start gap-2.5 py-1.5">
            <span class="flex h-4.5 shrink-0 items-center">
              <input
                type="radio"
                name="feedback"
                value={value}
                checked={@dismissing.feedback == value}
                class="size-4 border-line-strong bg-surface-raised text-primary checked:border-current checked:bg-current checked:bg-none checked:inset-ring-3 checked:inset-ring-surface-raised focus:ring-0 focus:ring-offset-0 focus-visible:ring-2 focus-visible:ring-focus-ring light:text-indigo-600"
              />
            </span>
            <span class="flex flex-col gap-0.5">
              <span class="text-ui/4.5 font-medium text-content-strong">{title}</span>
              <span class="text-xs text-content-muted">{detail}</span>
            </span>
          </label>
        </div>
        <textarea
          name="note"
          phx-debounce="300"
          maxlength={Anomaly.note_max_length()}
          aria-label="Note"
          placeholder="Add a note (optional)"
          class="h-16 w-full resize-none rounded border border-line-control border-b-line-strong bg-surface-raised px-2.5 py-2 text-ui/4.5 text-content-strong placeholder:text-content-faint focus:border-primary focus:ring-3 focus:ring-primary/20 focus:outline-none max-sm:text-base"
        >{@dismissing.note}</textarea>
      </form>
      <:actions>
        <.button style="primary" type="submit" form="anomaly-dismiss-form">Dismiss</.button>
      </:actions>
    </Dialog.confirm>
    """
  end
end
