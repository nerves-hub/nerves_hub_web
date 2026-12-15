defmodule NervesHubWeb.Components.OutlierSettings do
  @moduledoc """
  The Health signals page's settings for outliers: whether a product's
  devices are compared with their peers, and on which metrics
  (`NervesHub.Insights.Outliers.metrics/1`).

  Edited as a draft and saved whole (`Anomalies.save_outliers/3`) by a
  member with `product:update`; anyone else who sees the page reads it.
  Turning it off asks first. Only a member who sees every device gets it,
  since every group is drawn from all of them.

  The metrics are listed a row each: a family (CPU, memory, load, disk,
  temperature), which compares all of its metrics, or a metric of the
  product's own. Beside each saved row is how many devices it flagged in the
  outliers the page has already found, and a metric is checked against last
  week's readings in a task before it can be added (`Outliers.last_week/3`).
  Neither reads anything while outliers are off for the product or the
  platform.
  """

  use NervesHubWeb, :live_component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.MetricStats
  alias NervesHub.Insights.Outliers
  alias NervesHub.Products
  alias NervesHubWeb.Components.Dialog
  alias NervesHubWeb.Components.HealthSignals, as: HealthSignalsView
  alias NervesHubWeb.Components.Outliers, as: OutliersView
  alias NervesHubWeb.Components.Switch
  alias Phoenix.LiveView.AsyncResult
  alias Phoenix.LiveView.JS

  @family_labels %{
    "cpu" => "CPU",
    "memory" => "Memory",
    "load" => "Load average",
    "disk" => "Disk",
    "temperature" => "Temperature"
  }

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    product = assigns.product
    socket = assign(socket, Map.take(assigns, [:id, :current_scope, :product, :found, :health_status_path]))

    cond do
      !socket.assigns[:loaded?] ->
        socket
        |> assign(:loaded?, true)
        |> assign(:labels, Products.custom_health_metrics_labels(product))
        |> assign(:adding, nil)
        |> assign(:confirm, nil)
        |> assign(:reported, nil)
        |> assign(:checks, %{})
        |> reset_draft(product)
        |> ok()

      # Saved elsewhere while this was open, with nothing changed here: show
      # what was saved.
      saved(product) != socket.assigns.saved and changes(socket.assigns) == [] ->
        socket
        |> reset_draft(product)
        |> ok()

      true ->
        ok(socket)
    end
  end

  defp saved(product), do: %{enabled: product.outliers_enabled, rows: Outliers.rows(Outliers.metrics(product))}

  defp reset_draft(socket, product) do
    saved = saved(product)

    socket
    |> assign(:saved, saved)
    |> assign(:enabled, saved.enabled)
    |> assign(:rows, saved.rows)
    |> assign(:open, Anomalies.open_outliers(socket.assigns.current_scope, product))
  end

  ## Events

  @impl Phoenix.LiveComponent
  @decorate requires_permission(:"product:update")
  def handle_event("change", %{"outliers" => %{"enabled" => enabled}}, socket) do
    # The switch can't be moved while the platform has outliers off.
    enabled = if Outliers.available?(), do: enabled == "true", else: socket.assigns.enabled

    socket
    |> assign(:enabled, enabled)
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("change", _params, socket), do: noreply(socket)

  @decorate requires_permission(:"product:update")
  def handle_event("remove", %{"row" => id}, socket) do
    socket
    |> assign(:rows, Enum.reject(socket.assigns.rows, &(row_id(&1) == id)))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("discard", _params, socket) do
    socket
    |> assign(:confirm, nil)
    |> reset_draft(socket.assigns.product)
    |> noreply()
  end

  @decorate requires_permission(:"product:update")
  def handle_event("open-add", _params, socket) do
    if length(socket.assigns.rows) < Outliers.max_metrics() and Outliers.available?() do
      socket
      |> assign(:adding, %{row: nil, search: "", picking?: true})
      |> start_reported()
      |> noreply()
    else
      noreply(socket)
    end
  end

  @decorate requires_membership()
  def handle_event("cancel-add", _params, socket) do
    socket
    |> assign(:adding, nil)
    |> noreply()
  end

  @decorate requires_permission(:"product:update")
  def handle_event("toggle-picker", _params, socket) do
    update_adding(socket, &%{&1 | picking?: not &1.picking?})
  end

  @decorate requires_membership()
  def handle_event("close-picker", _params, socket) do
    update_adding(socket, &%{&1 | picking?: false})
  end

  @decorate requires_permission(:"product:update")
  def handle_event("search-metrics", %{"search" => search}, socket) do
    update_adding(socket, &%{&1 | search: String.trim(to_string(search))})
  end

  @decorate requires_permission(:"product:update")
  def handle_event("pick-metric", %{"row" => id}, socket) do
    case Enum.find(picks(socket.assigns), fn {row, _devices} -> row_id(row) == id end) do
      {row, _devices} when not is_nil(socket.assigns.adding) ->
        socket
        |> assign(:adding, %{socket.assigns.adding | row: row, picking?: false})
        |> start_check(row)
        |> noreply()

      _not_offered ->
        noreply(socket)
    end
  end

  @decorate requires_permission(:"product:update")
  def handle_event("retry-check", _params, socket) do
    case socket.assigns.adding do
      %{row: row} when not is_nil(row) -> socket |> start_check(row) |> noreply()
      _adding -> noreply(socket)
    end
  end

  @decorate requires_permission(:"product:update")
  def handle_event("add-metric", _params, %{assigns: assigns} = socket) do
    with %{row: row} when not is_nil(row) <- assigns.adding,
         true <- comparable?(assigns.checks[row]),
         true <- length(assigns.rows) < Outliers.max_metrics() and row not in assigns.rows do
      socket
      |> assign(:rows, assigns.rows ++ [row])
      |> assign(:adding, nil)
      |> noreply()
    else
      _not_addable -> noreply(socket)
    end
  end

  # Turning it off takes peers off every page, so that asks first; anything
  # else saves.
  @decorate requires_permission(:"product:update")
  def handle_event("review-save", _params, %{assigns: assigns} = socket) do
    cond do
      not savable?(assigns) -> noreply(socket)
      assigns.saved.enabled and not assigns.enabled -> socket |> assign(:confirm, :off) |> noreply()
      true -> save(socket)
    end
  end

  @decorate requires_membership()
  def handle_event("cancel-save", _params, socket) do
    socket
    |> assign(:confirm, nil)
    |> noreply()
  end

  @decorate requires_permission(:"product:update")
  def handle_event("save", _params, socket), do: save(socket)

  defp save(%{assigns: assigns} = socket) do
    if savable?(assigns) do
      metrics = Enum.flat_map(assigns.rows, &Outliers.row_metrics/1)

      case Anomalies.save_outliers(
             assigns.product,
             %{enabled: assigns.enabled, metrics: metrics},
             assigns.current_scope.user
           ) do
        {:ok, product} ->
          send(self(), {__MODULE__, :saved, product})

          socket
          |> assign(:confirm, nil)
          |> assign(:product, product)
          |> reset_draft(product)
          |> noreply()

        {:error, _error} ->
          send(self(), {__MODULE__, :flash, :error, "These settings couldn't be saved. Try again in a moment."})

          socket
          |> assign(:confirm, nil)
          |> noreply()
      end
    else
      socket
      |> assign(:confirm, nil)
      |> noreply()
    end
  end

  defp update_adding(%{assigns: %{adding: nil}} = socket, _fun), do: noreply(socket)
  defp update_adding(socket, fun), do: socket |> assign(:adding, fun.(socket.assigns.adding)) |> noreply()

  ## The draft

  @doc """
  What saving the draft would change: `{:enabled, boolean}` if it turns
  outliers on or off, then `{:added, row}` for each row added and
  `{:removed, row}` for each taken off.
  """
  @spec changes(map()) :: [tuple()]
  def changes(%{saved: saved, enabled: enabled, rows: rows}) do
    switched = if enabled == saved.enabled, do: [], else: [{:enabled, enabled}]
    added = for row <- rows, row not in saved.rows, do: {:added, row}
    removed = for row <- saved.rows, row not in rows, do: {:removed, row}

    switched ++ added ++ removed
  end

  defp savable?(assigns), do: assigns.rows != [] and changes(assigns) != []

  @doc false
  def row_id({kind, name}), do: "#{kind}:#{name}"

  @doc "What a row of compared metrics is called: its family's name, or the metric's label."
  @spec row_label(Outliers.row(), map()) :: String.t()
  def row_label({:family, family}, _labels), do: Map.fetch!(@family_labels, family)
  def row_label({:key, key}, labels), do: OutliersView.label(key, labels)

  # The rows reported last week that aren't in the draft, as
  # `{row, devices}`, most reported first: a family as one row, sent by as
  # many devices as its most reported metric.
  defp unlisted(%{reported: %{keys: keys}, rows: rows, labels: labels}) do
    listed = MapSet.new(Enum.flat_map(rows, &Outliers.row_metrics/1))

    keys
    |> Map.keys()
    |> Enum.reject(&(&1 in Outliers.size_metrics() or MapSet.member?(listed, &1)))
    |> Enum.sort()
    |> Outliers.rows()
    |> Enum.map(fn row -> {row, row |> Outliers.row_metrics() |> Enum.map(&Map.get(keys, &1, 0)) |> Enum.max()} end)
    |> Enum.sort_by(fn {row, devices} -> {-devices, row_label(row, labels)} end)
  end

  defp unlisted(_assigns), do: []

  # The unlisted rows the search matches, by name or by key.
  defp picks(%{adding: %{search: search}, labels: labels} = assigns) do
    search = String.downcase(search)

    assigns
    |> unlisted()
    |> Enum.filter(fn {row, _devices} ->
      search == "" or
        Enum.any?([row_label(row, labels) | Outliers.row_metrics(row)], &String.contains?(String.downcase(&1), search))
    end)
  end

  defp picks(_assigns), do: []

  ## ClickHouse

  defp start_reported(%{assigns: %{reported: reported}} = socket) when is_map(reported), do: socket

  defp start_reported(%{assigns: %{product: product}} = socket) do
    socket
    |> assign(:reported, :loading)
    |> start_async(:reported, fn -> MetricStats.reported(product, DateTime.utc_now()) end)
  end

  defp start_check(%{assigns: %{product: product}} = socket, row) do
    socket
    |> assign(:checks, Map.put(socket.assigns.checks, row, :loading))
    |> start_async({:check, row_id(row)}, fn ->
      {row, Outliers.last_week(product, Outliers.row_metrics(row), DateTime.utc_now())}
    end)
  end

  @impl Phoenix.LiveComponent
  def handle_async(:reported, {:ok, {:ok, reported}}, socket) do
    socket
    |> assign(:reported, reported)
    |> noreply()
  end

  def handle_async(:reported, _failed, socket) do
    socket
    |> assign(:reported, :failed)
    |> noreply()
  end

  def handle_async({:check, _id}, {:ok, {row, check}}, socket) do
    socket
    |> assign(:checks, Map.put(socket.assigns.checks, row, check))
    |> noreply()
  end

  def handle_async({:check, id}, {:exit, _reason}, socket) do
    checks =
      Map.new(socket.assigns.checks, fn {row, check} ->
        if row_id(row) == id, do: {row, :failed}, else: {row, check}
      end)

    socket
    |> assign(:checks, checks)
    |> noreply()
  end

  defp comparable?(%{groups: groups}), do: groups > 0
  defp comparable?(_check), do: false

  ## What the section shows

  @impl Phoenix.LiveComponent
  def render(assigns) do
    available? = Outliers.available?()

    assigns =
      assigns
      |> assign(:editable?, authorized?(:"product:update", assigns.current_scope))
      |> assign(:available?, available?)
      |> assign(:changes, changes(assigns))
      |> assign(:savable?, savable?(assigns))
      |> assign(:max, Outliers.max_metrics())
      |> assign(:flagged, flagged(assigns.found))
      |> assign(:level, assigns.product.health_status.outlier)

    ~H"""
    <div id={@id} class="flex flex-col gap-4 px-6 pt-5 pb-8 max-sm:px-4 max-sm:pt-3">
      <div class="flex flex-wrap items-start justify-between gap-x-6 gap-y-3">
        <div class="flex min-w-0 flex-col gap-1">
          <h2 class="text-section-title text-content-strong">Outliers</h2>
          <p class="text-xs/4.5 text-content-body">
            Devices unlike the others on the same firmware and memory size.
            <span :if={@editable? && @changes != []} id="outliers-unsaved" class="font-medium text-warning-content">
              {count_noun(length(@changes), "unsaved change", "unsaved changes")}
            </span>
          </p>
        </div>
        <div :if={@editable?} class="flex shrink-0 gap-2">
          <.button size="sm" phx-click="discard" phx-target={@myself} disabled={@changes == []}>Discard</.button>
          <.button id="outliers-save" style="primary" size="sm" type="submit" form="outlier-settings-form" disabled={!@savable?}>
            Save
          </.button>
        </div>
      </div>

      <form id="outlier-settings-form" phx-change="change" phx-submit="review-save" phx-target={@myself}>
        <section class={[
          "flex items-center justify-between gap-6 rounded-card border border-line-default px-5 py-4",
          if(@enabled != @saved.enabled, do: "bg-warning-soft/40", else: "bg-surface-raised")
        ]}>
          <label for="outliers-enabled" class="flex min-w-0 flex-col gap-0.5">
            <span class="text-sm font-medium text-content-strong">Compare devices with their peers</span>
            <span id="outliers-switch-line" class="text-xs/4.5 text-content-muted">{switch_line(@available?, @saved.enabled, @open)}</span>
          </label>
          <div class="flex shrink-0 items-center gap-3">
            <span :if={@enabled != @saved.enabled} class="text-xs text-warning-content">was {if @saved.enabled, do: "on", else: "off"}</span>
            <input type="hidden" name="outliers[enabled]" value="false" />
            <Switch.switch
              id="outliers-enabled"
              name="outliers[enabled]"
              value="true"
              checked={@enabled && @available?}
              disabled={!@editable? || !@available?}
            />
          </div>
        </section>
      </form>

      <section
        :if={@available?}
        id="outlier-metrics"
        class={["flex flex-col overflow-hidden rounded-card border border-line-default bg-surface-raised", !@enabled && "opacity-60"]}
      >
        <div class="flex flex-wrap items-start justify-between gap-x-4 gap-y-1 border-b border-line-default px-5 py-3.5">
          <div class="flex min-w-0 flex-col gap-0.5">
            <h3 class="text-group-title text-content-strong">Metrics compared</h3>
            <p :if={@enabled} class="text-xs/4.5 text-content-body">
              Each device is compared on the metrics below with the others on the same firmware and memory size. Up to {@max} metrics.
            </p>
          </div>
          <span :if={!@enabled} class="text-xs text-content-muted">Nothing is compared while it’s off</span>
        </div>

        <div role="table" aria-label="Metrics compared">
          <div role="row" class="flex h-9 items-center gap-4 border-b border-line-default bg-surface-muted px-5 text-label text-content-muted uppercase max-sm:hidden">
            <span role="columnheader" class="min-w-0 flex-1">Metric</span>
            <span role="columnheader" class="w-90 shrink-0 @max-4xl:w-64">Devices flagged, {flagged_period(@found)}</span>
            <span :if={@editable?} class="w-7 shrink-0"><span class="sr-only">Remove</span></span>
          </div>

          <.metric_row
            :for={row <- @rows}
            row={row}
            label={row_label(row, @labels)}
            new?={row not in @saved.rows}
            check={@checks[row]}
            flagged={@flagged}
            editable?={@editable?}
            myself={@myself}
          />

          <p :if={@rows == []} id="outlier-metrics-empty" class="border-b border-line-subtle px-5 py-4 text-xs text-content-muted">
            No metrics compared. Add one to save the list.
          </p>
        </div>

        <div :if={@editable? && length(@rows) < @max} class="flex items-center gap-3 px-5 pt-3.5">
          <.button id="outliers-add-metric" size="sm" phx-click="open-add" phx-target={@myself}>
            <span class="lucide-plus" aria-hidden="true"></span> Add metric
          </.button>
          <span class="text-xs text-content-muted">{length(@rows)} of {@max}</span>
        </div>

        <div id="outliers-how" class="flex max-w-220 flex-col gap-1.5 px-5 pt-3.5 pb-4 text-xs/4.5">
          <p class="text-content-body">
            Every hour, each device’s hourly medians are set against the others on the same firmware and memory size. It’s an outlier on a metric when it’s far from its group in at least half of its hours, and it’s confirmed once that has lasted a day.
            A group under {Outliers.min_group()} devices isn’t compared{small_groups_clause(@found)}.
          </p>
          <p class="text-content-muted">
            A metric your devices start reporting isn’t compared until it’s added. Never offered: <span
              :for={{key, index} <- Enum.with_index(Outliers.size_metrics())}
              class="font-mono"
            >{key}{size_metric_separator(index)}</span>, which describe the board rather than what it’s doing.
          </p>
        </div>
      </section>

      <div class="grid grid-cols-3 gap-4 @max-3xl:grid-cols-1">
        <section :if={@changes != []} id="outliers-if-you-save" class="col-span-2 flex flex-col gap-3 rounded-card border border-line-default bg-surface-raised px-5 py-4 @max-3xl:col-span-1">
          <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
            <h3 class="text-group-title text-content-strong">If you save</h3>
            <span :if={@open != []} class="text-xs text-content-muted">From what’s open now</span>
          </div>
          <div :if={@open != []} class="flex gap-10">
            <.figure id="outliers-if-you-save-open" label="Open" now={open_devices(@open, :any)} saved={open_devices(after_save(@open, @enabled, @rows), :any)} />
            <.figure
              id="outliers-if-you-save-confirmed"
              label="Confirmed"
              now={open_devices(@open, :confirmed)}
              saved={open_devices(after_save(@open, @enabled, @rows), :confirmed)}
            />
          </div>
          <p class="text-ui/5 text-content-body">{if_you_save_text(@changes, @open, @checks, @labels)}</p>
        </section>

        <section id="outliers-counts-toward-health" class="flex flex-col gap-2 rounded-card border border-line-default bg-surface-raised px-4 py-3.5">
          <h3 class="text-ui/4.5 font-semibold text-content-strong">Counts toward health</h3>
          <p class="flex flex-wrap items-center gap-x-2 gap-y-1 text-ui/4.5 text-content-body">
            <.level_chip level={@level} /> {if @level == :none, do: "even once confirmed", else: "once confirmed"}
          </p>
          <p :if={@level != :none && @product.anomalies != :on} class="text-xs/4 text-content-muted">
            Counts once anomalies are on for this product, since outliers are kept only then.
          </p>
          <.link patch={@health_status_path} class="self-start text-xs font-medium text-primary hover:text-primary-hover">
            Change in Health status →
          </.link>
        </section>
      </div>

      <.add_dialog :if={@adding} adding={@adding} rows={@rows} labels={@labels} reported={@reported} checks={@checks} myself={@myself} />

      <Dialog.confirm :if={@confirm == :off} id="outliers-off-confirm" title={"Turn off outliers for #{@product.name}?"} on_cancel={JS.push("cancel-save", target: @myself)} wide>
        <p>
          Its devices stop being compared with their peers, for everyone{ends_clause(@open)}. Nothing is lost: outliers are worked out from metric history, so turning them back on brings them back within the hour, though a device waits a day again before its outlier is confirmed.
        </p>
        <ul class="flex flex-col gap-1.5 rounded-card bg-surface-muted px-3 py-2.5 text-content-body">
          <li class="flex gap-2"><span class="text-content-faint">•</span><span>Needs attention lists no outliers</span></li>
          <li class="flex gap-2"><span class="text-content-faint">•</span><span>Insights has no outliers section</span></li>
          <li class="flex gap-2"><span class="text-content-faint">•</span><span>A device’s Health tab doesn’t show its peers</span></li>
        </ul>
        <:actions>
          <.button id="outliers-off-confirm-save" style="contrast" phx-click="save" phx-target={@myself}>Turn off outliers</.button>
        </:actions>
      </Dialog.confirm>
    </div>
    """
  end

  attr(:row, :any, required: true)
  attr(:label, :string, required: true)
  attr(:new?, :boolean, required: true)
  attr(:check, :any, required: true)
  attr(:flagged, :any, required: true)
  attr(:editable?, :boolean, required: true)
  attr(:myself, :any, required: true)

  defp metric_row(assigns) do
    assigns = assign(assigns, :keys, Outliers.row_metrics(assigns.row))

    ~H"""
    <div
      id={"outlier-metric-#{row_id(@row)}"}
      role="row"
      class={[
        "flex min-h-14 items-center gap-4 border-b border-line-subtle px-5 py-2.5 max-sm:flex-wrap max-sm:gap-x-3 max-sm:gap-y-1",
        if(@new?, do: "bg-warning-soft/40", else: "bg-surface-raised")
      ]}
    >
      <div role="cell" class="flex min-w-0 flex-1 flex-col gap-0.75 max-sm:basis-[calc(100%-2.5rem)]">
        <span class="truncate text-ui/4 font-medium text-content-strong">{@label}</span>
        <span :if={@keys != [@label]} class="truncate font-mono text-xs text-content-muted">{Enum.join(@keys, " · ")}</span>
      </div>
      <div role="cell" class="flex w-90 shrink-0 items-center justify-between gap-3 text-xs/4 text-content-body max-sm:order-last max-sm:w-full @max-4xl:w-64">
        <%= if @new? do %>
          <span>{check_line(@check)}</span>
          <span class="shrink-0 text-warning-content">added</span>
        <% else %>
          <.flagged_cell flagged={@flagged} keys={@keys} />
        <% end %>
      </div>
      <button
        :if={@editable?}
        type="button"
        phx-click="remove"
        phx-value-row={row_id(@row)}
        phx-target={@myself}
        aria-label={"Remove #{@label}"}
        class="flex size-7 shrink-0 cursor-pointer items-center justify-center rounded text-content-muted hover:bg-surface-muted hover:text-content-strong"
      >
        <span class="lucide-x size-4" aria-hidden="true"></span>
      </button>
    </div>
    """
  end

  attr(:flagged, :any, required: true)
  attr(:keys, :list, required: true)

  defp flagged_cell(%{flagged: :loading} = assigns) do
    ~H"""
    <span class="block h-1.5 w-32 animate-pulse rounded-full bg-line-subtle" aria-label="Loading"></span>
    """
  end

  defp flagged_cell(%{flagged: %{} = flagged} = assigns) do
    count = Enum.count(flagged.devices, fn metrics -> Enum.any?(metrics, &(&1 in assigns.keys)) end)
    assigns = assign(assigns, count: count, compared: flagged.compared)

    ~H"""
    <span :if={@compared > 0}>{delimited(@count)} of {count_noun(@compared, "device", "devices")} · {percent(@count, @compared)}</span>
    <span :if={@compared == 0} class="text-content-muted">No group of {Outliers.min_group()} or more</span>
    """
  end

  defp flagged_cell(assigns) do
    ~H"""
    <span class="text-content-faint" title="Not compared right now">—</span>
    """
  end

  # What the page's outliers say about each row: how many devices each
  # flagged device is out on, by metric, and how many devices the groups
  # compared hold.
  defp flagged(%AsyncResult{result: %{groups: groups, devices: devices}}) do
    %{
      compared: groups |> Enum.filter(& &1.compared?) |> Enum.map(& &1.devices) |> Enum.sum(),
      devices: Enum.map(devices, fn device -> Enum.map(device.metrics, & &1.key) end)
    }
  end

  defp flagged(%AsyncResult{loading: loading}) when not is_nil(loading), do: :loading
  defp flagged(_found), do: nil

  defp flagged_period(%AsyncResult{result: %{period: period}}),
    do: period |> HealthSignalsView.period_label() |> String.downcase()

  defp flagged_period(_found), do: "last 24 hours"

  # The groups too small to compare, named as the Outliers tab names them.
  defp small_groups_clause(%AsyncResult{result: %{groups: groups}}) do
    groups
    |> Enum.reject(& &1.compared?)
    |> Enum.map(&OutliersView.group_label/1)
    |> case do
      [] -> ""
      [label] -> ": one of yours is, #{label}"
      labels -> ": #{count_word(length(labels))} of yours are, #{to_sentence(labels)}"
    end
  end

  defp small_groups_clause(_found), do: ""

  defp count_word(count) when count in 2..9, do: Enum.at(~w(two three four five six seven eight nine), count - 2)

  defp count_word(count), do: delimited(count)

  defp to_sentence([one]), do: one
  defp to_sentence(items), do: Enum.join(Enum.drop(items, -1), ", ") <> " and " <> List.last(items)

  defp size_metric_separator(index) do
    case length(Outliers.size_metrics()) - index do
      1 -> ""
      2 -> " and "
      _more -> ", "
    end
  end

  defp percent(count, total) do
    "#{:erlang.float_to_binary(count / total * 100, decimals: 1)}%"
  end

  defp check_line(%{groups: 0}), do: "Can’t be compared"

  defp check_line(%{flagged: flagged, devices: devices}),
    do: "Would have flagged #{delimited(flagged)} of #{count_noun(devices, "device", "devices")} last week"

  defp check_line(_loading_or_failed), do: "Compared from the next hourly check"

  # The switch's line: what turning it the other way does, or why it can't
  # be turned.
  defp switch_line(false, _enabled, _open) do
    if Application.get_env(:nerves_hub, :analytics_enabled),
      do: "Turned off for this server, so no product compares its devices.",
      else: "Needs analytics, which this server doesn’t have."
  end

  defp switch_line(true, false, _open), do: "Turning it on compares devices again at the next hourly check."

  defp switch_line(true, true, open) do
    ends =
      case open_devices(open, :any) do
        0 -> "Turning it off takes peers off every page."
        1 -> "Turning it off ends the open outlier and takes peers off every page."
        count -> "Turning it off ends the #{delimited(count)} open outliers and takes peers off every page."
      end

    ends <> " It’s on unless turned off here."
  end

  defp ends_clause(open) do
    case open_devices(open, :any) do
      0 -> ""
      1 -> ", and the open outlier ends"
      count -> ", and the #{delimited(count)} open outliers end"
    end
  end

  # How many devices have an open outlier, or a confirmed one.
  defp open_devices(open, :any), do: open |> Enum.uniq_by(& &1.device_id) |> length()

  defp open_devices(open, :confirmed),
    do: open |> Enum.filter(&(&1.stage == :confirmed)) |> Enum.uniq_by(& &1.device_id) |> length()

  # The open outliers left once the draft is saved.
  defp after_save(_open, false, _rows), do: []

  defp after_save(open, true, rows) do
    compared = Enum.flat_map(rows, &Outliers.row_metrics/1)
    Enum.filter(open, &(&1.key in compared))
  end

  defp if_you_save_text(changes, open, checks, labels) do
    Enum.map_join(changes, " ", fn
      {:enabled, true} ->
        "Devices are compared with their peers again on every page, and kept from the next hourly check."

      {:enabled, false} ->
        "No device is compared with its peers, on any page, and every open outlier ends as switched off."

      {:added, row} ->
        "#{row_label(row, labels)}, added, is compared from the next hourly check#{added_clause(checks[row])}."

      {:removed, row} ->
        keys = Outliers.row_metrics(row)

        "#{row_label(row, labels)}, removed, #{open |> Enum.filter(&(&1.key in keys)) |> open_devices(:any) |> removed_clause()}."
    end)
  end

  defp added_clause(%{flagged: flagged}),
    do: "; last week it would have flagged #{count_noun(flagged, "device", "devices")}"

  defp added_clause(_check), do: ""

  defp removed_clause(0), do: "stops being compared"
  defp removed_clause(1), do: "has 1 open outlier, which ends as switched off"
  defp removed_clause(count), do: "has #{delimited(count)} open outliers, which end as switched off"

  attr(:id, :string, required: true)
  attr(:label, :string, required: true)
  attr(:now, :integer, required: true)
  attr(:saved, :integer, required: true, doc: "how many there would be once saved")

  defp figure(assigns) do
    ~H"""
    <div id={@id} class="flex flex-col gap-1">
      <span class="text-label text-content-muted uppercase">{@label}</span>
      <span class="flex items-baseline gap-2">
        <span class="text-figure text-content-strong">{delimited(@saved)}</span>
        <span :if={@saved != @now} class="text-xs text-warning-content">was {delimited(@now)}</span>
      </span>
    </div>
    """
  end

  attr(:level, :atom, required: true)

  defp level_chip(%{level: :none} = assigns) do
    ~H"""
    <span class="inline-flex items-center gap-1.25 rounded-full bg-surface-muted px-1.75 py-px text-xs/4 font-medium text-content-body">
      <span class="size-1.5 rounded-full bg-content-faint"></span> Doesn’t count
    </span>
    """
  end

  defp level_chip(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center gap-1.25 rounded-full px-1.75 py-px text-xs/4 font-medium",
      if(@level == :unhealthy, do: "bg-alert-soft text-alert-content", else: "bg-warning-soft text-warning-content")
    ]}>
      <span class={["size-1.5 rounded-full", if(@level == :unhealthy, do: "bg-alert", else: "bg-warning")]}></span>
      {if @level == :unhealthy, do: "Unhealthy", else: "Warning"}
    </span>
    """
  end

  ## Adding a metric

  attr(:adding, :map, required: true)
  attr(:rows, :list, required: true)
  attr(:labels, :map, required: true)
  attr(:reported, :any, required: true)
  attr(:checks, :map, required: true)
  attr(:myself, :any, required: true)

  defp add_dialog(assigns) do
    %{adding: adding, checks: checks} = assigns
    check = if adding.row, do: checks[adding.row]

    assigns =
      assign(assigns,
        check: check,
        picks: picks(%{assigns | adding: adding}),
        devices: reported_by(assigns.reported, adding.row)
      )

    ~H"""
    <Dialog.form_dialog id="outliers-add" title="Add a metric" on_cancel={JS.push("cancel-add", target: @myself)}>
      <:icon><span class="lucide-users size-4 text-content-body" aria-hidden="true"></span></:icon>
      <:subtitle>Devices are compared on it from the next hourly check after you save.</:subtitle>

      <Dialog.form_body>
        <div class="flex flex-col gap-1.5">
          <span id="outliers-add-metric-label" class="text-xs font-medium text-content-body">Metric</span>
          <div class="relative" phx-click-away={@adding.picking? && JS.push("close-picker", target: @myself)}>
            <button
              id="outliers-add-picker-toggle"
              type="button"
              phx-click="toggle-picker"
              phx-target={@myself}
              aria-haspopup="listbox"
              aria-expanded={to_string(@adding.picking?)}
              aria-labelledby="outliers-add-metric-label outliers-add-picker-toggle"
              class="flex h-8.5 w-full cursor-pointer items-center gap-2 rounded border border-line-control bg-surface-raised px-2.5 text-left hover:border-line-strong max-sm:h-10"
            >
              <%= if @adding.row do %>
                <.pick_name row={@adding.row} labels={@labels} />
              <% else %>
                <span class="text-ui text-content-muted">Choose a metric</span>
              <% end %>
              <span
                class={[
                  "ml-auto size-3 shrink-0 text-content-muted",
                  if(@adding.picking?, do: "lucide-chevron-up", else: "lucide-chevron-down")
                ]}
                aria-hidden="true"
              ></span>
            </button>

            <div
              :if={@adding.picking?}
              id="outliers-add-picker"
              class="absolute inset-x-0 top-full z-30 mt-1 flex max-h-80 flex-col overflow-hidden rounded-md border border-line-default bg-surface-overlay shadow-overlay"
            >
              <form id="outliers-add-search" phx-change="search-metrics" phx-submit="search-metrics" phx-target={@myself} class="flex h-9 shrink-0 items-center gap-2 border-b border-line-subtle px-3">
                <span class="lucide-search size-3.5 text-content-muted" aria-hidden="true"></span>
                <input
                  type="search"
                  name="search"
                  value={@adding.search}
                  placeholder="Search metrics"
                  aria-label="Search metrics"
                  autocomplete="off"
                  phx-debounce="200"
                  class="h-full min-w-0 flex-1 border-0 bg-transparent p-0 text-ui text-content-strong placeholder:text-content-muted focus:ring-0 max-sm:text-base"
                />
              </form>
              <div role="listbox" aria-label="Metrics" class="flex flex-col overflow-y-auto pb-1">
                <%= case @reported do %>
                  <% :failed -> %>
                    <p class="px-3 py-2.5 text-xs text-content-muted">The metrics reported last week couldn’t be loaded. Try again in a minute.</p>
                  <% %{} -> %>
                    <p class="px-3 pt-2 pb-1 text-label text-content-muted uppercase">Reported last week</p>
                    <button
                      :for={{row, devices} <- @picks}
                      id={"outliers-pick-#{row_id(row)}"}
                      type="button"
                      role="option"
                      phx-click="pick-metric"
                      phx-value-row={row_id(row)}
                      phx-target={@myself}
                      aria-selected={to_string(row == @adding.row)}
                      class="flex cursor-pointer items-center gap-3 px-3 py-1.5 text-left hover:bg-surface-muted aria-selected:bg-surface-muted"
                    >
                      <span class="flex min-w-0 flex-1 flex-col">
                        <.pick_name row={row} labels={@labels} stacked />
                      </span>
                      <span class="shrink-0 text-xs text-content-muted">{count_noun(devices, "device", "devices")}</span>
                    </button>
                    <p :if={@picks == []} class="px-3 py-1.5 text-xs text-content-muted">
                      {if @adding.search == "", do: "Every metric reported last week is compared.", else: "No metric reported last week matches."}
                    </p>
                    <div :if={@rows != []} class="mt-1 flex flex-col gap-0.5 border-t border-line-subtle px-3 pt-2.5 pb-1">
                      <p class="text-label text-content-muted uppercase">Already compared</p>
                      <p class="text-ui/4.5 text-content-muted">{Enum.map_join(@rows, ", ", &row_label(&1, @labels))}</p>
                    </div>
                  <% _loading -> %>
                    <p class="px-3 py-2.5 text-xs text-content-muted">Loading the metrics reported last week…</p>
                <% end %>
              </div>
            </div>
          </div>
          <p class="text-xs/4 text-content-muted">
            <%= if @devices do %>
              Reported by {delimited(elem(@devices, 0))} of {count_noun(elem(@devices, 1), "device", "devices")} last week.
            <% else %>
              The names this product’s devices reported in the last 7 days, with how many devices sent each. Memory and disk size are never offered.
            <% end %>
          </p>
        </div>

        <.check_callout :if={@adding.row} check={@check} myself={@myself} />
      </Dialog.form_body>

      <Dialog.form_footer dialog="outliers-add">
        <.button id="outliers-add-confirm" style="primary" phx-click="add-metric" phx-target={@myself} disabled={!comparable?(@check)}>
          Add metric
        </.button>
      </Dialog.form_footer>
    </Dialog.form_dialog>
    """
  end

  attr(:row, :any, required: true)
  attr(:labels, :map, required: true)
  attr(:stacked, :boolean, default: false)

  # A family by its name over its metrics, a metric of the product's own by
  # its label over its key, or by its key alone when that's all it has.
  defp pick_name(assigns) do
    assigns =
      assign(assigns,
        label: row_label(assigns.row, assigns.labels),
        keys: Enum.join(Outliers.row_metrics(assigns.row), " · ")
      )

    ~H"""
    <%= cond do %>
      <% @label == @keys -> %>
        <span class={["truncate font-mono text-content-strong", if(@stacked, do: "text-xs/4.5", else: "text-ui")]}>{@keys}</span>
      <% @stacked -> %>
        <span class="truncate text-ui/4.5 text-content-strong">{@label}</span>
        <span class="truncate font-mono text-2xs/3.5 text-content-muted">{@keys}</span>
      <% true -> %>
        <span class="truncate text-ui text-content-strong">{@label}</span>
        <span class="truncate font-mono text-xs text-content-muted">{@keys}</span>
    <% end %>
    """
  end

  # How many devices sent a row's most reported metric last week, of how many sent any.
  defp reported_by(%{total: total, keys: keys}, row) when not is_nil(row) do
    row
    |> Outliers.row_metrics()
    |> Enum.map(&Map.get(keys, &1, 0))
    |> Enum.max()
    |> case do
      0 -> nil
      devices -> {devices, total}
    end
  end

  defp reported_by(_reported, _row), do: nil

  attr(:check, :any, required: true)
  attr(:myself, :any, required: true)

  defp check_callout(%{check: :failed} = assigns) do
    ~H"""
    <div id="outliers-add-check" class="flex items-start gap-2.5 rounded-sm bg-surface-muted px-3 py-2.5 text-ui/5 text-content-body">
      <span class="mt-0.75 lucide-circle-question-mark size-3.5 text-content-muted" aria-hidden="true"></span>
      <span class="flex flex-col gap-0.5">
        <span class="font-medium text-content-strong">It couldn’t be checked</span>
        <span>
          Last week’s readings couldn’t be loaded right now.
          <button type="button" phx-click="retry-check" phx-target={@myself} class="cursor-pointer font-medium text-notice-content hover:underline">Try again</button>
        </span>
      </span>
    </div>
    """
  end

  defp check_callout(%{check: %{groups: 0}} = assigns) do
    ~H"""
    <div id="outliers-add-check" class="flex items-start gap-2.5 rounded-sm bg-warning-soft px-3 py-2.5 text-ui/5 text-warning-content">
      <span class="mt-0.75 lucide-circle-exclamation-point size-3.5" aria-hidden="true"></span>
      <span class="flex flex-col gap-0.5">
        <span class="font-medium">It can’t be compared</span>
        <span>
          No {Outliers.min_group()} devices on the same firmware and memory size reported it last week, so there’s no group to compare them with.
        </span>
      </span>
    </div>
    """
  end

  defp check_callout(%{check: %{} = check} = assigns) do
    assigns = assign(assigns, check: check)

    ~H"""
    <div id="outliers-add-check" class="flex items-start gap-2.5 rounded-sm bg-success-soft px-3 py-2.5 text-ui/5 text-success-content">
      <span class="mt-0.75 lucide-circle-check size-3.5" aria-hidden="true"></span>
      <span class="flex flex-col gap-0.5">
        <span class="font-medium">Its devices can be compared</span>
        <span>
          Compared last week, it would have flagged {delimited(@check.flagged)} of {count_noun(@check.devices, "device", "devices")} ({percent(@check.flagged, @check.devices)}), in {count_noun(
            @check.groups,
            "group",
            "groups"
          )} of {Outliers.min_group()} or more.
        </span>
      </span>
    </div>
    """
  end

  defp check_callout(assigns) do
    ~H"""
    <div id="outliers-add-check" class="flex items-center gap-2.5 rounded-sm bg-surface-muted px-3 py-2.5 text-ui/5 text-content-body">
      <span class="size-3 shrink-0 animate-spin rounded-full border-2 border-line-default border-t-primary" aria-hidden="true"></span> Checking last week’s readings…
    </div>
    """
  end
end
