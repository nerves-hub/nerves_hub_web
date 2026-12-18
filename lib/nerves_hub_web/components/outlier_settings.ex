defmodule NervesHubWeb.Components.OutlierSettings do
  @moduledoc """
  The Health signals page's settings for outliers: whether a product's
  devices are compared with their peers, on which metrics, and how far a
  device has to be from them to be flagged (`NervesHub.Insights.Outliers.settings/1`).

  Edited as a draft and saved whole (`Anomalies.save_outliers/3`) by a
  member with `product:update`, with the version the draft began from, so a
  save made meanwhile is refused rather than undone; anyone else who sees
  the page reads it. Turning it off asks first. Only a member who sees every
  device gets it, since every group is drawn from all of them.

  Each metric is a row under its family (CPU, memory, load, disk,
  temperature, then the product's own), with which way it's flagged and the
  least difference, in its unit. Beside each saved row is how many devices
  it flagged in the outliers the page has already found, or that its devices
  have gone quiet (`Outliers.last_reported/3`, read in a task). A metric is
  checked against last week's readings before it can be added, and a row
  whose settings change is checked again, both with `Outliers.last_week/3`,
  read once per metric in a task, which `Outliers.flagged_last_week/2`
  counts any setting from. If you save says what the draft would do from
  the open outliers in Postgres. Nothing is read while the platform has
  outliers off; with only the product's off, the checks still run, so a
  metric can be added first.

  A product can compare more than `Outliers.max_metrics/0` from before a
  family counted as a metric each. All are still compared, and nothing can
  be saved until the list is cut down.
  """

  use NervesHubWeb, :live_component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.MetricStats
  alias NervesHub.Insights.OutlierMetric
  alias NervesHub.Insights.Outliers
  alias NervesHub.Products
  alias NervesHubWeb.Components.CountsTowardHealth
  alias NervesHubWeb.Components.DateTimes
  alias NervesHubWeb.Components.Dialog
  alias NervesHubWeb.Components.HealthSignals, as: HealthSignalsView
  alias NervesHubWeb.Components.Outliers, as: OutliersView
  alias NervesHubWeb.Components.Switch
  alias Phoenix.LiveView.AsyncResult
  alias Phoenix.LiveView.JS

  @family_order ~w(cpu memory load disk temperature other)

  @family_labels %{
    "cpu" => "CPU",
    "memory" => "Memory",
    "load" => "Load average",
    "disk" => "Disk",
    "temperature" => "Temperature",
    "other" => "Your metrics"
  }

  # What a suggestion is "for", in a sentence.
  @family_nouns %{
    "cpu" => "CPU",
    "memory" => "memory",
    "load" => "load",
    "disk" => "disk",
    "temperature" => "temperature"
  }

  @descriptions %{
    "cpu_usage_percent" => "Percent busy",
    "mem_used_percent" => "Percent of memory used",
    "mem_used_mb" => "Megabytes used",
    "load_1min" => "1-minute average",
    "load_5min" => "5-minute average",
    "load_15min" => "15-minute average",
    "disk_used_percentage" => "Percent of the disk used",
    "cpu_temp" => "Processor temperature"
  }

  @directions [{"Higher than peers", "higher"}, {"Lower than peers", "lower"}, {"Higher or lower", "either"}]

  @largest_number 1.0e15

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    product = assigns.product

    socket =
      assign(socket, Map.take(assigns, [:id, :current_scope, :product, :found, :health_status_path, :time_zone]))

    cond do
      !socket.assigns[:loaded?] ->
        socket
        |> assign(:loaded?, true)
        |> assign(:labels, Products.custom_health_metrics_labels(product))
        |> assign(:adding, nil)
        |> assign(:confirm, nil)
        |> assign(:reported, nil)
        |> assign(:weeks, %{})
        |> assign(:recency, nil)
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

  defp saved(product) do
    %{enabled: product.outliers_enabled, settings: Outliers.settings(product), version: product.outlier_metrics_version}
  end

  defp reset_draft(socket, product) do
    saved = saved(product)

    socket
    |> assign(:saved, saved)
    |> assign(:enabled, saved.enabled)
    |> assign(:rows, Enum.map(saved.settings, &row/1))
    |> assign(:open, Anomalies.open_outliers(socket.assigns.current_scope, product))
    |> start_recency(product, saved)
  end

  # A row of the draft: a metric's settings as they're typed, the minimum
  # as text so a half-typed number isn't lost.
  defp row(%OutlierMetric{} = setting),
    do: %{key: setting.key, direction: setting.direction, least: input_number(setting.min_difference)}

  ## Events

  @impl Phoenix.LiveComponent
  @decorate requires_permission(:"product:update")
  def handle_event("change", %{"outliers" => outliers} = params, socket) do
    # The switch can't be moved while the platform has outliers off.
    enabled = if Outliers.available?(), do: outliers["enabled"] == "true", else: socket.assigns.enabled

    edits =
      params
      |> Map.get("metrics", %{})
      |> Map.values()
      |> Enum.filter(&is_map/1)
      |> Map.new(&{&1["key"], &1})

    rows =
      Enum.map(socket.assigns.rows, fn row ->
        case edits[row.key] do
          %{} = edit ->
            %{
              row
              | direction: direction(edit["direction"], row.direction),
                least: to_string(edit["least"] || row.least)
            }

          nil ->
            row
        end
      end)

    socket
    |> assign(:enabled, enabled)
    |> assign(:rows, rows)
    |> check_changed_rows()
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("change", _params, socket), do: noreply(socket)

  @decorate requires_permission(:"product:update")
  def handle_event("remove", %{"key" => key}, socket) do
    socket
    |> assign(:rows, Enum.reject(socket.assigns.rows, &(&1.key == key)))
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
  def handle_event("retry-week", %{"key" => key}, socket) do
    socket
    |> retry_week(key)
    |> noreply()
  end

  @decorate requires_permission(:"product:update")
  def handle_event("open-add", _params, socket) do
    if length(socket.assigns.rows) < Outliers.max_metrics() and Outliers.available?() do
      socket
      |> assign(:adding, %{key: nil, search: "", picking?: true, direction: :either, least: "", touched?: false})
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
  def handle_event("pick-metric", %{"key" => key}, socket) do
    if socket.assigns.adding && Enum.any?(picks(socket.assigns), fn {picked, _devices} -> picked == key end) do
      default = Outliers.default_setting(key)

      adding =
        Map.merge(socket.assigns.adding, %{
          key: key,
          picking?: false,
          direction: default.direction,
          least: input_number(default.min_difference),
          touched?: false
        })

      socket
      |> assign(:adding, suggest(adding, socket.assigns.weeks[key]))
      |> check_once(key)
      |> noreply()
    else
      noreply(socket)
    end
  end

  @decorate requires_permission(:"product:update")
  def handle_event("add-change", params, socket) do
    update_adding(socket, fn adding ->
      least = to_string(params["least"] || adding.least)

      %{
        adding
        | direction: direction(params["direction"], adding.direction),
          least: least,
          touched?: adding.touched? or least != adding.least
      }
    end)
  end

  @decorate requires_permission(:"product:update")
  def handle_event("retry-check", _params, socket) do
    case socket.assigns.adding do
      %{key: key} when not is_nil(key) -> socket |> retry_week(key) |> noreply()
      _adding -> noreply(socket)
    end
  end

  @decorate requires_permission(:"product:update")
  def handle_event("add-metric", _params, %{assigns: assigns} = socket) do
    with %{key: key} = adding when not is_nil(key) <- assigns.adding,
         true <- comparable?(assigns.weeks[key]),
         {:ok, _least} <- parse_least(adding.least),
         true <- length(assigns.rows) < Outliers.max_metrics(),
         false <- Enum.any?(assigns.rows, &(&1.key == key)) do
      socket
      |> assign(:rows, assigns.rows ++ [%{key: key, direction: adding.direction, least: String.trim(adding.least)}])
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
    with true <- savable?(assigns),
         {:ok, settings} <- draft_settings(assigns.rows) do
      case Anomalies.save_outliers(
             assigns.product,
             %{enabled: assigns.enabled, metrics: settings},
             assigns.current_scope.user,
             from: assigns.saved.version
           ) do
        {:ok, product} ->
          send(self(), {__MODULE__, :saved, product})

          socket
          |> assign(:confirm, nil)
          |> assign(:product, product)
          |> reset_draft(product)
          |> noreply()

        # The page reloads the product, so Discard starts from what they
        # saved rather than refusing the next save too.
        {:error, :stale} ->
          send(self(), {__MODULE__, :stale})

          socket
          |> assign(:confirm, nil)
          |> noreply()

        {:error, _error} ->
          send(self(), {__MODULE__, :flash, :error, "These settings couldn't be saved. Try again in a moment."})

          socket
          |> assign(:confirm, nil)
          |> noreply()
      end
    else
      _not_savable ->
        socket
        |> assign(:confirm, nil)
        |> noreply()
    end
  end

  defp update_adding(%{assigns: %{adding: nil}} = socket, _fun), do: noreply(socket)
  defp update_adding(socket, fun), do: socket |> assign(:adding, fun.(socket.assigns.adding)) |> noreply()

  defp direction("higher", _was), do: :higher
  defp direction("lower", _was), do: :lower
  defp direction("either", _was), do: :either
  defp direction(_other, was), do: was

  ## The draft

  # What saving the draft would change: `{:enabled, boolean}` if it turns
  # outliers on or off, then `{:added, key}` for each metric added,
  # `{:changed, key}` for each saved one whose settings changed, and
  # `{:removed, key}` for each taken off.
  defp changes(%{saved: saved, enabled: enabled, rows: rows}) do
    saved_settings = Map.new(saved.settings, &{&1.key, &1})
    keys = MapSet.new(rows, & &1.key)
    switched = if enabled == saved.enabled, do: [], else: [{:enabled, enabled}]

    edited =
      for row <- rows do
        case saved_settings[row.key] do
          nil -> {:added, row.key}
          setting -> if row_changed?(row, setting), do: {:changed, row.key}
        end
      end

    removed = for setting <- saved.settings, not MapSet.member?(keys, setting.key), do: {:removed, setting.key}

    switched ++ Enum.reject(edited, &is_nil/1) ++ removed
  end

  defp row_changed?(row, setting) do
    case parse_least(row.least) do
      {:ok, least} -> row.direction != setting.direction or least != setting.min_difference
      :error -> true
    end
  end

  defp savable?(assigns) do
    assigns.rows != [] and length(assigns.rows) <= Outliers.max_metrics() and changes(assigns) != [] and
      match?({:ok, _settings}, draft_settings(assigns.rows))
  end

  defp draft_settings(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, settings} ->
      case setting(row) do
        {:ok, setting} -> {:cont, {:ok, settings ++ [setting]}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp setting(row) do
    with {:ok, least} <- parse_least(row.least),
         do: {:ok, %OutlierMetric{key: row.key, direction: row.direction, min_difference: least}}
  end

  # Each row's settings as the draft has them, or as saved where what's
  # typed isn't a number yet: what If you save works out from.
  defp draft_by_key(rows, saved_settings) do
    saved = Map.new(saved_settings, &{&1.key, &1})

    Map.new(rows, fn row ->
      case setting(row) do
        {:ok, setting} -> {row.key, setting}
        :error -> {row.key, saved[row.key] || Outliers.default_setting(row.key)}
      end
    end)
  end

  # A minimum as typed: empty or 0 is none.
  defp parse_least(text) do
    text
    |> to_string()
    |> String.trim()
    |> without_thousands()
    |> case do
      "" ->
        {:ok, nil}

      trimmed ->
        case Float.parse(trimmed) do
          {value, ""} when value == 0 -> {:ok, nil}
          {value, ""} when value > 0 and value < @largest_number -> {:ok, value}
          _not_a_number -> :error
        end
    end
  end

  # "1,500" is 1500. Any other comma, such as the decimal comma in "0,5", is
  # left for `Float.parse/1` to refuse, so the field shows as invalid rather
  # than saving a number ten times larger.
  defp without_thousands(text) do
    if Regex.match?(~r/^\d{1,3}(,\d{3})+(\.\d+)?$/, text),
      do: String.replace(text, ",", ""),
      else: text
  end

  # A stored number as a person would type it: 5 rather than 5.0. Anything
  # else is its shortest exact form, which `parse_least/1` reads back as the
  # same number, so a saved minimum never looks changed.
  defp input_number(nil), do: ""
  defp input_number(value) when value == trunc(value), do: Integer.to_string(trunc(value))
  defp input_number(value), do: Float.to_string(value)

  # Each row with its family, grouped in the order the families are listed
  # and, within one, in the draft's order.
  defp grouped(rows) do
    rows
    |> Enum.with_index()
    |> Enum.group_by(fn {row, _index} -> Outliers.family(row.key) end)
    |> then(fn groups -> for family <- @family_order, Map.has_key?(groups, family), do: {family, groups[family]} end)
  end

  defp description(key, labels) do
    case Map.get(@descriptions, key) do
      nil -> if label = labels[key], do: label
      description -> description
    end
  end

  # The names reported last week that aren't in the draft, as `{key,
  # devices}`, grouped by family in the order they're listed, most reported
  # first.
  defp unlisted(%{reported: %{keys: keys}, rows: rows}) do
    listed = MapSet.new(rows, & &1.key)

    keys
    |> Enum.reject(fn {key, _devices} -> key in Outliers.size_metrics() or MapSet.member?(listed, key) end)
    |> Enum.sort_by(fn {key, devices} ->
      {Enum.find_index(@family_order, &(&1 == Outliers.family(key))), -devices, key}
    end)
  end

  defp unlisted(_assigns), do: []

  # The unlisted metrics the search matches, by key or by description.
  defp picks(%{adding: %{search: search}, labels: labels} = assigns) do
    search = String.downcase(search)

    assigns
    |> unlisted()
    |> Enum.filter(fn {key, _devices} ->
      search == "" or
        Enum.any?([key, description(key, labels) || ""], &String.contains?(String.downcase(&1), search))
    end)
  end

  defp picks(_assigns), do: []

  ## ClickHouse

  # How lately each saved metric was reported, for a product that compares
  # its devices: read once each time the saved settings are shown.
  defp start_recency(socket, product, saved) do
    if saved.enabled and Outliers.enabled?(product) do
      keys = Enum.map(saved.settings, & &1.key)

      socket
      |> assign(:recency, :loading)
      |> start_async(:recency, fn -> Outliers.last_reported(product, keys, DateTime.utc_now()) end)
    else
      assign(socket, :recency, nil)
    end
  end

  # A week of readings, read once while the dialog is open however often it
  # is opened.
  defp start_reported(%{assigns: %{reported: reported}} = socket) when is_map(reported) or reported == :loading,
    do: socket

  defp start_reported(%{assigns: %{product: product}} = socket) do
    socket
    |> assign(:reported, :loading)
    |> start_async(:reported, fn -> MetricStats.reported(product, DateTime.utc_now()) end)
  end

  # Every row added or changed is checked against last week, once.
  defp check_changed_rows(socket) do
    if Outliers.available?() do
      socket.assigns
      |> changes()
      |> Enum.reduce(socket, fn
        {kind, key}, socket when kind in [:added, :changed] -> check_once(socket, key)
        _change, socket -> socket
      end)
    else
      socket
    end
  end

  # Each check reads a week of the product's readings of one metric, so a
  # metric that's checked, or being checked, isn't read again however often
  # its settings change: any setting is counted from the one read. Retry
  # runs only once a check has failed.
  defp check_once(socket, key) do
    case socket.assigns.weeks[key] do
      week when week == :loading or is_map(week) -> socket
      _not_checked_or_failed -> start_week(socket, key)
    end
  end

  defp retry_week(socket, key) do
    if socket.assigns.weeks[key] == :failed, do: start_week(socket, key), else: socket
  end

  defp start_week(%{assigns: %{product: product}} = socket, key) do
    socket
    |> assign(:weeks, Map.put(socket.assigns.weeks, key, :loading))
    |> start_async({:week, key}, fn -> Outliers.last_week(product, key, DateTime.utc_now()) end)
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

  def handle_async(:recency, {:ok, recency}, socket) do
    socket
    |> assign(:recency, recency)
    |> noreply()
  end

  def handle_async(:recency, {:exit, _reason}, socket) do
    socket
    |> assign(:recency, :failed)
    |> noreply()
  end

  def handle_async({:week, key}, {:ok, week}, socket) do
    adding =
      case socket.assigns.adding do
        %{key: ^key} = adding -> suggest(adding, week)
        adding -> adding
      end

    socket
    |> assign(:weeks, Map.put(socket.assigns.weeks, key, week))
    |> assign(:adding, adding)
    |> noreply()
  end

  def handle_async({:week, key}, {:exit, _reason}, socket) do
    socket
    |> assign(:weeks, Map.put(socket.assigns.weeks, key, :failed))
    |> noreply()
  end

  defp comparable?(%{groups: groups}), do: groups > 0
  defp comparable?(_week), do: false

  # A metric a device names itself has no default minimum, so it's offered
  # one from last week once that's read: the round number at or above how
  # far most of its devices read from their peers. Not once it's been typed.
  defp suggest(%{key: key, touched?: false} = adding, %{usual: usual}) when is_number(usual) and usual > 0 do
    if Outliers.built_in?(key), do: adding, else: %{adding | least: input_number(round_up(usual))}
  end

  defp suggest(adding, _week), do: adding

  # The smallest of 1, 2 and 5 times a power of ten at or above `value`.
  defp round_up(value) do
    exponent = value |> :math.log10() |> floor()
    base = :math.pow(10, exponent)

    [1, 2, 5, 10]
    |> Enum.map(&Float.round(&1 * base, max(-exponent, 0)))
    |> Enum.find(&(&1 >= value * 0.999_999))
  end

  # The largest of 1, 2 and 5 times a power of ten below `value`, which the
  # dialog also counts at.
  defp round_down(value) do
    exponent = value |> :math.log10() |> floor()

    for(
      power <- [exponent, exponent - 1],
      step <- [5, 2, 1],
      do: Float.round(step * :math.pow(10, power), max(-power, 0))
    )
    |> Enum.find(&(&1 < value * 0.999_999))
  end

  ## What the section shows

  @impl Phoenix.LiveComponent
  def render(assigns) do
    available? = Outliers.available?()
    changes = changes(assigns)

    assigns =
      assigns
      |> assign(:editable?, authorized?(:"product:update", assigns.current_scope))
      |> assign(:available?, available?)
      |> assign(:changes, changes)
      |> assign(:savable?, savable?(assigns))
      |> assign(:max, Outliers.max_metrics())
      |> assign(:over, max(length(assigns.rows) - Outliers.max_metrics(), 0))
      |> assign(:flagged, flagged(assigns.found))
      |> assign(:level, assigns.product.health_status.outlier)
      |> assign(:states, row_states(changes))
      |> assign(:saved_by_key, Map.new(assigns.saved.settings, &{&1.key, &1}))
      |> assign(:draft, draft_by_key(assigns.rows, assigns.saved.settings))
      |> assign(:unparsed, for(row <- assigns.rows, parse_least(row.least) == :error, into: MapSet.new(), do: row.key))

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

      <form id="outlier-settings-form" phx-change="change" phx-submit="review-save" phx-target={@myself} class="flex flex-col gap-4">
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

        <section :if={@available?} id="outlier-metrics" class="flex flex-col overflow-hidden rounded-card border border-line-default bg-surface-raised">
          <div class="flex min-w-0 flex-col gap-0.5 border-b border-line-default px-5 py-3.5">
            <h3 class="text-group-title text-content-strong">Metrics compared</h3>
            <p :if={@enabled} class="text-xs/4.5 text-content-body">
              Each device is compared on the metrics below with the others on the same firmware and memory size. Up to {@max} metrics.
            </p>
            <p :if={!@enabled} class="text-xs/4.5 text-content-muted">
              Nothing is compared while it’s off. These settings are kept for when it’s on again.
            </p>
          </div>

          <div :if={@over > 0} id="outliers-over-limit" class="flex items-start gap-2.5 border-b border-line-default bg-warning-soft px-5 py-3 text-ui/5 text-warning-content">
            <span class="mt-0.75 lucide-circle-exclamation-point size-3.5" aria-hidden="true"></span>
            <span class="flex flex-col gap-0.5">
              <span class="font-medium">{length(@rows)} metrics are compared, {@over} over the limit</span>
              <span>
                They were saved when a family counted as one. All {length(@rows)} are still compared. To save any change, remove {@over} first.
              </span>
            </span>
          </div>

          <div role="table" aria-label="Metrics compared" class={[!@enabled && "opacity-60"]}>
            <div role="row" class="flex h-9 items-center gap-4 border-b border-line-default bg-surface-muted px-5 text-label text-content-muted uppercase max-sm:hidden @max-7xl:gap-3">
              <span role="columnheader" class="w-28 shrink-0 @max-7xl:w-24 @max-4xl:hidden">Family</span>
              <span role="columnheader" class="min-w-36 flex-1">Metric</span>
              <span role="columnheader" class="w-44 shrink-0 @max-7xl:w-36">Flag when it’s</span>
              <span role="columnheader" class="w-32 shrink-0 @max-7xl:w-28">By at least</span>
              <span role="columnheader" class="w-80 shrink-0 @max-7xl:w-56 @max-6xl:hidden">Flagged, {flagged_period(@found)}</span>
              <span :if={@editable? && @enabled} class="w-7 shrink-0"><span class="sr-only">Remove</span></span>
            </div>

            <%= for {family, rows} <- grouped(@rows), {{row, index}, position} <- Enum.with_index(rows) do %>
              <.metric_row
                row={row}
                index={index}
                family={if position == 0, do: Map.fetch!(family_labels(), family)}
                description={description(row.key, @labels)}
                state={Map.get(@states, row.key, :saved)}
                saved={@saved_by_key[row.key]}
                draft={@draft[row.key]}
                week={@weeks[row.key]}
                flagged={@flagged}
                recency={recency(@recency, row.key)}
                time_zone={@time_zone}
                enabled?={@enabled}
                editable?={@editable?}
                myself={@myself}
              />
            <% end %>

            <p :if={@rows == []} id="outlier-metrics-empty" class="border-b border-line-subtle px-5 py-4 text-xs text-content-muted">
              No metrics compared. Add one to save the list.
            </p>
          </div>

          <div :if={@editable? && @enabled} class="flex items-center gap-3 px-5 pt-3.5">
            <.button id="outliers-add-metric" type="button" size="sm" phx-click="open-add" phx-target={@myself} disabled={length(@rows) >= @max}>
              <span class="lucide-plus" aria-hidden="true"></span> Add metric
            </.button>
            <span id="outliers-metric-count" class="text-xs text-content-muted">
              <%= cond do %>
                <% @over > 0 -> %>
                  <span class="text-warning-content">{length(@rows)} of {@max}.</span> Remove {@over} to save a change.
                <% length(@rows) == @max -> %>
                  {@max} of {@max}. Remove one to add another.
                <% true -> %>
                  {length(@rows)} of {@max}
              <% end %>
            </span>
          </div>

          <div id="outliers-how" class="flex max-w-220 flex-col gap-1.5 px-5 pt-3.5 pb-4 text-xs/4.5">
            <p class="text-content-body">
              Every hour, each device’s hourly medians are set against the others on the same firmware and memory size. An hour counts when the device is 4 spreads or more from its group’s median, the way set, and by at least the difference set. It’s an outlier on a metric when at least half of its hours count, and it’s confirmed once that has lasted a day.
              A group under {Outliers.min_group()} devices isn’t compared{small_groups_clause(@found)}.
            </p>
            <p class="text-content-muted">
              This isn’t a threshold: thresholds hold every device to the same level whatever its peers read, and outliers hold a device to its peers. What a confirmed outlier does to a device’s status is set in
              <.link
                :if={@health_status_path}
                navigate={@health_status_path}
                class="text-notice-content hover:underline"
              >Health status</.link><span :if={!@health_status_path}>Health status</span>. A metric your devices start reporting isn’t compared until it’s added. Never offered: <span
                :for={{key, index} <- Enum.with_index(Outliers.size_metrics())}
                class="font-mono"
              >{key}{size_metric_separator(index)}</span>, which describe the board rather than what it’s doing.
            </p>
          </div>
        </section>
      </form>

      <div class="grid grid-cols-3 gap-4 @max-3xl:grid-cols-1">
        <section :if={@changes != []} id="outliers-if-you-save" class="col-span-2 flex flex-col gap-3 rounded-card border border-line-default bg-surface-raised px-5 py-4 @max-3xl:col-span-1">
          <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
            <h3 class="text-group-title text-content-strong">If you save</h3>
            <span :if={@open != []} class="text-xs text-content-muted">From what’s open now</span>
          </div>
          <div :if={@open != []} class="flex gap-10">
            <.figure id="outliers-if-you-save-open" label="Open" now={open_devices(@open, :any)} saved={open_devices(after_save(@open, @enabled, @draft, @saved_by_key), :any)} />
            <.figure
              id="outliers-if-you-save-confirmed"
              label="Confirmed"
              now={open_devices(@open, :confirmed)}
              saved={open_devices(after_save(@open, @enabled, @draft, @saved_by_key), :confirmed)}
            />
          </div>
          <ul class="flex flex-col gap-1.5 text-ui/5 text-content-body">
            <li :for={{key, text} <- if_you_save(@changes, @open, @weeks, @draft, @saved_by_key, @unparsed)}>
              <span :if={key} class="font-mono">{key}</span>{text}
            </li>
          </ul>
        </section>

        <CountsTowardHealth.card id="outliers-counts-toward-health" health_status_path={@health_status_path}>
          <CountsTowardHealth.level_chip level={@level} /> {if @level == :none, do: "even once confirmed", else: "once confirmed"}
          <:note :if={@level != :none && @product.anomalies != :on}>
            Counts once anomalies are on for this product, not while they’re off or in preview.
          </:note>
        </CountsTowardHealth.card>
      </div>

      <.add_dialog :if={@adding} adding={@adding} rows={@rows} labels={@labels} reported={@reported} weeks={@weeks} myself={@myself} />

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

  defp family_labels(), do: @family_labels

  # What each row's last column says: `:added` or `:changed` from the saved
  # settings, otherwise `:saved`.
  defp row_states(changes) do
    for {kind, key} <- changes, kind in [:added, :changed], into: %{}, do: {key, kind}
  end

  defp recency(%{} = recency, key), do: Map.get(recency, key)
  defp recency(_loading_or_failed, _key), do: nil

  attr(:row, :map, required: true)
  attr(:index, :integer, required: true)
  attr(:family, :string, default: nil, doc: "the family's name on its first row, nil on the others")
  attr(:description, :string, default: nil)
  attr(:state, :atom, required: true, values: [:saved, :added, :changed])
  attr(:saved, :any, required: true, doc: "the metric's saved settings, nil for one added")
  attr(:draft, :any, required: true, doc: "the metric's settings as the draft has them")
  attr(:week, :any, required: true)
  attr(:flagged, :any, required: true)
  attr(:recency, :any, required: true)
  attr(:time_zone, :string, default: nil)
  attr(:enabled?, :boolean, required: true)
  attr(:editable?, :boolean, required: true)
  attr(:myself, :any, required: true)

  defp metric_row(assigns) do
    invalid? = parse_least(assigns.row.least) == :error

    assigns =
      assign(assigns,
        controls?: assigns.editable? and assigns.enabled?,
        unit: OutliersView.difference_unit(assigns.row.key),
        invalid?: invalid?,
        least_changed?:
          assigns.state == :changed and
            (invalid? or assigns.draft.min_difference != assigns.saved.min_difference)
      )

    ~H"""
    <div
      id={row_id(@row.key)}
      role="row"
      class={[
        "flex min-h-13 items-center gap-4 border-b px-5 py-2 @max-7xl:gap-3 @max-6xl:flex-wrap @max-6xl:gap-y-1.5 @max-6xl:py-2.5",
        "max-sm:flex-wrap max-sm:gap-x-3 max-sm:gap-y-2",
        if(@family, do: "border-line-default", else: "border-line-subtle"),
        if(@state == :saved, do: "bg-surface-raised", else: "bg-warning-soft/40")
      ]}
    >
      <input type="hidden" name={"metrics[#{@index}][key]"} value={@row.key} />

      <div
        role="cell"
        class={[
          "w-28 shrink-0 text-ui font-medium text-content-strong @max-7xl:w-24",
          if(@family, do: "@max-4xl:w-full", else: "@max-4xl:hidden")
        ]}
      >
        {@family}
      </div>

      <div role="cell" class="flex min-w-36 flex-1 flex-col gap-0.5 max-sm:min-w-0 max-sm:basis-[calc(100%-2.5rem)]">
        <span class="truncate font-mono text-xs/4 text-content-strong">{@row.key}</span>
        <span :if={@description} class="truncate text-xs/4 text-content-muted">{@description}</span>
      </div>

      <button
        :if={@controls?}
        type="button"
        phx-click="remove"
        phx-value-key={@row.key}
        phx-target={@myself}
        aria-label={"Remove #{@row.key}"}
        class="order-last flex size-7 shrink-0 cursor-pointer items-center justify-center rounded text-content-muted hover:bg-surface-muted hover:text-content-strong max-sm:order-0 max-sm:self-start"
      >
        <span class="lucide-x size-4" aria-hidden="true"></span>
      </button>

      <div role="cell" class="w-44 shrink-0 max-sm:w-auto max-sm:grow max-sm:basis-0 @max-7xl:w-36">
        <label class={[
          "grid h-7.5 w-full grid-cols-1 rounded-sm border bg-surface-raised max-sm:h-10",
          if(@state == :changed and @draft.direction != @saved.direction, do: "border-warning light:border-amber-600", else: "border-line-control")
        ]}>
          <span class="sr-only">Flag {@row.key} when it’s</span>
          <select
            name={"metrics[#{@index}][direction]"}
            disabled={!@controls?}
            class="col-start-1 row-start-1 h-full cursor-pointer appearance-none border-0 bg-transparent bg-none py-0 pr-7 pl-2.5 text-xs text-content-strong focus:ring-0 disabled:cursor-default max-sm:pl-3 max-sm:text-sm"
          >
            {Phoenix.HTML.Form.options_for_select(directions(), Atom.to_string(@row.direction))}
          </select>
          <span class="pointer-events-none col-start-1 row-start-1 mr-2.5 lucide-chevron-down size-3 self-center justify-self-end text-content-muted" aria-hidden="true"></span>
        </label>
      </div>

      <div role="cell" class="w-32 shrink-0 max-sm:w-auto max-sm:grow max-sm:basis-0 @max-7xl:w-28">
        <label class={[
          "flex h-7.5 w-full items-center gap-1.5 rounded-sm border bg-surface-raised px-2.5 focus-within:border-primary max-sm:h-10 max-sm:px-3",
          cond do
            @invalid? -> "border-danger"
            @least_changed? -> "border-warning light:border-amber-600"
            true -> "border-line-control"
          end
        ]}>
          <span class="sr-only">Least difference for {@row.key}</span>
          <input
            type="text"
            inputmode="decimal"
            name={"metrics[#{@index}][least]"}
            value={@row.least}
            placeholder="No minimum"
            phx-debounce="300"
            autocomplete="off"
            disabled={!@controls?}
            aria-invalid={@invalid? && "true"}
            class="h-full w-0 min-w-0 flex-1 border-0 bg-transparent p-0 font-mono text-xs text-content-strong placeholder:font-sans placeholder:text-content-faint focus:ring-0 max-sm:text-sm"
          />
          <span :if={@unit} class="text-xs text-content-muted max-sm:text-sm">{@unit}</span>
        </label>
      </div>

      <div
        role="cell"
        id={"#{row_id(@row.key)}-flagged"}
        class={[
          "flex w-80 shrink-0 items-center justify-between gap-3 text-xs/4 text-content-body @max-7xl:w-56",
          "max-sm:w-full @max-6xl:order-last @max-6xl:w-auto @max-6xl:basis-full @max-6xl:pl-27 @max-4xl:pl-0"
        ]}
      >
        <%= if @enabled? do %>
          <.flagged_cell state={@state} row={@row} saved={@saved} draft={@draft} week={@week} flagged={@flagged} recency={@recency} time_zone={@time_zone} myself={@myself} />
          <span :if={@state != :saved} class="shrink-0 text-warning-content">{@state}</span>
        <% else %>
          <span class="text-content-faint" title="Not compared while it’s off">—</span>
        <% end %>
      </div>
    </div>
    """
  end

  defp directions(), do: @directions

  # What `NervesHubWeb.Components.Detections.outlier_setting_path/2` links to.
  defp row_id(key), do: "outlier-metric-" <> URI.encode(key, &URI.char_unreserved?/1)

  attr(:state, :atom, required: true)
  attr(:row, :map, required: true)
  attr(:saved, :any, required: true)
  attr(:draft, :any, required: true)
  attr(:week, :any, required: true)
  attr(:flagged, :any, required: true)
  attr(:recency, :any, required: true)
  attr(:time_zone, :string, default: nil)
  attr(:myself, :any, required: true)

  # A row added or changed: what last week says of the draft's settings.
  defp flagged_cell(%{state: state, week: :loading} = assigns) when state in [:added, :changed] do
    ~H"""
    <span class="text-content-muted">Checking last week…</span>
    """
  end

  defp flagged_cell(%{state: state, week: :failed} = assigns) when state in [:added, :changed] do
    ~H"""
    <span class="flex flex-col gap-0.5">
      <span>Can’t check last week</span>
      <button type="button" phx-click="retry-week" phx-value-key={@row.key} phx-target={@myself} class="cursor-pointer self-start font-medium text-notice-content hover:underline">
        Try again
      </button>
    </span>
    """
  end

  defp flagged_cell(%{state: state, week: %{devices: 0}} = assigns) when state in [:added, :changed] do
    ~H"""
    <span class="flex flex-col gap-0.5">
      <span>Can’t check last week</span>
      <span class="text-content-muted">No group of {Outliers.min_group()} or more reported it</span>
    </span>
    """
  end

  defp flagged_cell(%{state: state, week: %{} = week} = assigns) when state in [:added, :changed] do
    assigns = assign(assigns, :count, Outliers.flagged_last_week(week, assigns.draft))

    ~H"""
    <span class="flex flex-col gap-0.5">
      <span>Would have flagged {delimited(@count)} last week</span>
      <span class="text-content-muted">
        <%= if @state == :added do %>
          From the next hourly check
        <% else %>
          {delimited(Outliers.flagged_last_week(@week, @saved))} {as_saved(@saved, @draft)}, as saved
        <% end %>
      </span>
    </span>
    """
  end

  defp flagged_cell(%{state: state} = assigns) when state in [:added, :changed] do
    ~H"""
    <span class="text-content-muted">From the next hourly check</span>
    """
  end

  # A saved row whose devices have gone quiet.
  defp flagged_cell(%{recency: {:last, at}} = assigns) do
    assigns = assign(assigns, :at, at)

    ~H"""
    <span class="flex flex-col gap-0.5">
      <span>No readings in the last 24 hours</span>
      <span class="text-content-muted">
        Last reported <DateTimes.local_datetime at={@at} time_zone={@time_zone} format={:short_datetime} zone_label={false} />
      </span>
    </span>
    """
  end

  defp flagged_cell(%{recency: :none} = assigns) do
    ~H"""
    <span class="text-content-muted">No readings in the last 30 days</span>
    """
  end

  defp flagged_cell(%{flagged: :loading} = assigns) do
    ~H"""
    <span class="block h-1.5 w-32 animate-pulse rounded-full bg-line-subtle" aria-label="Loading"></span>
    """
  end

  defp flagged_cell(%{flagged: %{} = flagged} = assigns) do
    count = Enum.count(flagged.devices, &(assigns.row.key in &1))
    assigns = assign(assigns, count: count, compared: flagged.compared)

    ~H"""
    <span :if={@compared > 0}>
      {delimited(@count)} of {count_noun(@compared, "device", "devices")}<span :if={@count > 0}> · {percent(@count, @compared)}</span>
    </span>
    <span :if={@compared == 0} class="text-content-muted">No group of {Outliers.min_group()} or more</span>
    """
  end

  defp flagged_cell(assigns) do
    ~H"""
    <span class="text-content-faint" title="Not compared right now">—</span>
    """
  end

  # What the saved count was counted at: the minimum when only it changed,
  # otherwise the whole setting.
  defp as_saved(%OutlierMetric{direction: direction} = saved, %OutlierMetric{direction: direction}),
    do:
      if(saved.min_difference,
        do: "at #{OutliersView.amount(saved.key, saved.min_difference)}",
        else: "with no minimum"
      )

  defp as_saved(saved, _draft), do: "at #{OutliersView.setting(saved.key, saved.direction, saved.min_difference)}"

  # What the page's outliers say about each row: the metrics each flagged
  # device is out on, and how many devices the groups compared hold.
  defp flagged(%AsyncResult{result: %{groups: groups, devices: devices}}) do
    %{
      compared: groups |> Enum.filter(& &1.compared?) |> Enum.sum_by(& &1.devices),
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

  # The switch's line: what turning it the other way does, or why it can't
  # be turned.
  defp switch_line(false, _enabled, _open) do
    if Application.get_env(:nerves_hub, :analytics_enabled),
      do: "Turned off for this platform, so no product compares its devices. Ask whoever runs it.",
      else: "Needs analytics, which isn't enabled for your platform."
  end

  defp switch_line(true, false, _open),
    do:
      "It’s off, so no device is compared with its peers and nothing is flagged. Turning it back on compares devices from the next hourly check."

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

  # The open outliers left once the draft is saved and the next hourly check
  # has run: none if it's off, otherwise those of a metric still compared,
  # the way it's still flagged, and as far out as a raised minimum asks.
  defp after_save(_open, false, _draft, _saved), do: []

  defp after_save(open, true, draft, saved) do
    Enum.filter(open, fn outlier ->
      case draft[outlier.key] do
        nil -> false
        setting -> watched?(setting, outlier) and not under_raised?(outlier, setting, saved[outlier.key])
      end
    end)
  end

  defp watched?(setting, %{direction: :down}), do: OutlierMetric.flags?(setting, :low)
  defp watched?(setting, _up), do: OutlierMetric.flags?(setting, :high)

  # Whether an open outlier sits under a minimum raised in the draft, which
  # the next hourly check ends it for unless it has moved further.
  defp under_raised?(outlier, %OutlierMetric{min_difference: least}, saved) when is_number(least) do
    raised? = is_nil(saved) or least > (saved.min_difference || 0.0)
    raised? and is_number(outlier.latest) and is_number(outlier.typical) and distance(outlier) < least
  end

  defp under_raised?(_outlier, _setting, _saved), do: false

  defp distance(%{direction: :down} = outlier), do: outlier.typical - outlier.latest
  defp distance(outlier), do: outlier.latest - outlier.typical

  # What each change would do, as `{key, text}`: the key in mono, then the
  # rest of the sentence.
  defp if_you_save(changes, open, weeks, draft, saved, unparsed) do
    changes
    |> Enum.map(fn
      {:enabled, true} ->
        {nil, "Devices are compared with their peers again on every page, and kept from the next hourly check."}

      {:enabled, false} ->
        {nil, "No device is compared with its peers, on any page, and every open outlier ends as switched off."}

      {:added, key} ->
        {key, ", added, is compared from the next hourly check#{added_clause(weeks[key], draft[key])}."}

      {:removed, key} ->
        {key, ", removed, #{open |> Enum.filter(&(&1.key == key)) |> open_devices(:any) |> removed_clause()}."}

      # Until its minimum is a number there's nothing to say it would do,
      # and nothing can be saved.
      {:changed, key} ->
        if MapSet.member?(unparsed, key),
          do: {key, ", its minimum isn’t a number yet, so nothing can be saved until it is."},
          else: {key, ", #{changed_text(saved[key], draft[key], Enum.filter(open, &(&1.key == key)), weeks[key])}."}
    end)
  end

  defp added_clause(%{} = week, setting),
    do:
      "; last week it would have flagged #{count_noun(Outliers.flagged_last_week(week, setting), "device", "devices")}"

  defp added_clause(_week, _setting), do: ""

  defp removed_clause(0), do: "stops being compared"
  defp removed_clause(1), do: "has 1 open outlier, which ends as switched off"
  defp removed_clause(count), do: "has #{delimited(count)} open outliers, which end as switched off"

  defp changed_text(saved, draft, open, week) do
    what =
      Enum.reject(
        [
          draft.direction != saved.direction &&
            "#{direction_words(draft.direction)} instead of #{direction_words(saved.direction)}",
          draft.min_difference != saved.min_difference && least_words(draft, saved)
        ],
        &(&1 == false)
      )

    consequences =
      Enum.reject([direction_consequence(draft, open), least_consequence(draft, saved, open, week)], &is_nil/1)

    Enum.join(what, " and ") <> if(consequences == [], do: "", else: ": " <> Enum.join(consequences, "; "))
  end

  defp direction_words(:higher), do: "higher than peers"
  defp direction_words(:lower), do: "lower than peers"
  defp direction_words(:either), do: "higher or lower"

  defp least_words(%{min_difference: nil}, saved),
    do: "with no minimum, where it had #{OutliersView.amount(saved.key, saved.min_difference)}"

  defp least_words(draft, %{min_difference: nil}),
    do: "by at least #{OutliersView.amount(draft.key, draft.min_difference)}, where it had no minimum"

  defp least_words(draft, saved),
    do:
      "by at least #{OutliersView.amount(draft.key, draft.min_difference)} instead of #{OutliersView.plain(saved.min_difference)}"

  # The open outliers the other way from a metric now flagged one way only.
  defp direction_consequence(draft, open) do
    case Enum.reject(open, &watched?(draft, &1)) do
      [] ->
        nil

      [_one] = ended ->
        "its open outlier #{way(ended)} its peers ends as switched off"

      ended ->
        "its #{delimited(length(ended))} open outliers #{way(ended)} their peers end as switched off"
    end
  end

  defp way([%{direction: :down} | _rest]), do: "below"
  defp way(_up), do: "above"

  defp least_consequence(draft, saved, open, week) do
    if is_number(draft.min_difference) and draft.min_difference > (saved.min_difference || 0.0),
      do: raised_consequence(draft, saved, open, week),
      else: more_consequence(draft, saved, week)
  end

  # What a raised minimum does to the open outliers flagged the way it
  # still flags.
  defp raised_consequence(draft, saved, open, week) do
    watched = Enum.filter(open, &watched?(draft, &1))
    under = Enum.filter(watched, &under_raised?(&1, draft, saved))
    amount = OutliersView.amount(draft.key, draft.min_difference)

    case {length(under), length(watched)} do
      {_under, 0} when is_map(week) ->
        "fewer devices can be flagged from the next hourly check; last week it would have flagged #{count_noun(Outliers.flagged_last_week(week, draft), "device", "devices")}"

      {_under, 0} ->
        nil

      {0, _watched} ->
        "none of its open outliers sit under #{amount} from their peers now"

      {1, 1} ->
        "its open outlier sits under #{amount} from its peers now, so the next hourly check ends it as switched off unless it has moved further"

      {under, watched} ->
        "#{delimited(under)} of its #{delimited(watched)} open outliers sit under #{amount} from their peers now, so the next hourly check ends them as switched off unless they’ve moved further"
    end
  end

  # A lower minimum, or both ways where it was one, can flag devices that
  # weren't.
  defp more_consequence(draft, saved, week) do
    lowered? = (draft.min_difference || 0.0) < (saved.min_difference || 0.0)
    widened? = draft.direction == :either and saved.direction != :either

    if (lowered? or widened?) and is_map(week) do
      "more devices can be flagged from the next hourly check; last week it would have flagged #{count_noun(Outliers.flagged_last_week(week, draft), "device", "devices")}"
    end
  end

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

  ## Adding a metric

  attr(:adding, :map, required: true)
  attr(:rows, :list, required: true)
  attr(:labels, :map, required: true)
  attr(:reported, :any, required: true)
  attr(:weeks, :map, required: true)
  attr(:myself, :any, required: true)

  defp add_dialog(assigns) do
    %{adding: adding, weeks: weeks} = assigns
    week = if adding.key, do: weeks[adding.key]
    least = parse_least(adding.least)

    setting =
      if adding.key,
        do: %OutlierMetric{
          key: adding.key,
          direction: adding.direction,
          min_difference:
            case least do
              {:ok, value} -> value
              _error -> nil
            end
        }

    assigns =
      assign(assigns,
        week: week,
        setting: setting,
        invalid?: least == :error,
        picks: picks(assigns),
        devices: reported_by(assigns.reported, adding.key),
        unit: adding.key && OutliersView.difference_unit(adding.key)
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
              <%= if @adding.key do %>
                <span class="truncate font-mono text-ui text-content-strong">{@adding.key}</span>
                <span :if={description(@adding.key, @labels)} class="truncate text-xs text-content-muted">· {description(@adding.key, @labels)}</span>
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
                    <%= for {family, picks} <- Enum.chunk_by(@picks, &Outliers.family(elem(&1, 0))) |> Enum.map(&{Outliers.family(elem(hd(&1), 0)), &1}) do %>
                      <p class="px-3 pt-1.5 pb-0.5 text-xs font-medium text-content-strong">{Map.fetch!(family_labels(), family)}</p>
                      <button
                        :for={{key, devices} <- picks}
                        id={"outliers-pick-#{key}"}
                        type="button"
                        role="option"
                        phx-click="pick-metric"
                        phx-value-key={key}
                        phx-target={@myself}
                        aria-selected={to_string(key == @adding.key)}
                        class="flex cursor-pointer items-center gap-3 px-3 py-1.5 text-left hover:bg-surface-muted aria-selected:bg-surface-muted"
                      >
                        <span class="flex min-w-0 flex-1 items-baseline gap-2">
                          <span class="truncate font-mono text-xs/4.5 text-content-strong">{key}</span>
                          <span :if={description(key, @labels)} class="truncate text-xs text-content-muted">{description(key, @labels)}</span>
                        </span>
                        <span class="shrink-0 text-xs text-content-muted">{count_noun(devices, "device", "devices")}</span>
                      </button>
                    <% end %>
                    <p :if={@picks == []} class="px-3 py-1.5 text-xs text-content-muted">
                      {if @adding.search == "", do: "Every metric reported last week is compared.", else: "No metric reported last week matches."}
                    </p>
                    <div :if={@rows != []} class="mt-1 flex flex-col gap-0.5 border-t border-line-subtle px-3 pt-2.5 pb-1">
                      <p class="text-label text-content-muted uppercase">Already compared</p>
                      <p class="font-mono text-xs/4.5 text-content-muted">{Enum.map_join(@rows, ", ", & &1.key)}</p>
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
              The names this product’s devices reported in the last 7 days and don’t compare yet, with how many devices sent each. Memory size, disk size and free disk are never offered.
            <% end %>
          </p>
        </div>

        <form
          :if={@adding.key && !match?(%{groups: 0}, @week)}
          id="outliers-add-how"
          phx-change="add-change"
          phx-submit="add-metric"
          phx-target={@myself}
          class="flex flex-col gap-2"
        >
          <div class="flex gap-3 max-sm:flex-col">
            <label class="flex min-w-0 flex-1 flex-col gap-1.5">
              <span class="text-xs font-medium text-content-body">Flag when it’s</span>
              <span class="grid h-8.5 grid-cols-1 rounded border border-line-control bg-surface-raised max-sm:h-10">
                <select
                  id="outliers-add-direction"
                  name="direction"
                  class="col-start-1 row-start-1 h-full cursor-pointer appearance-none border-0 bg-transparent bg-none py-0 pr-7 pl-2.5 text-ui text-content-strong focus:ring-0"
                >
                  {Phoenix.HTML.Form.options_for_select(directions(), Atom.to_string(@adding.direction))}
                </select>
                <span class="pointer-events-none col-start-1 row-start-1 mr-2.5 lucide-chevron-down size-3 self-center justify-self-end text-content-muted" aria-hidden="true"></span>
              </span>
            </label>
            <label class="flex w-40 shrink-0 flex-col gap-1.5 max-sm:w-full">
              <span class="text-xs font-medium text-content-body">By at least</span>
              <span class={[
                "flex h-8.5 items-center gap-1.5 rounded border bg-surface-raised px-2.5 focus-within:border-primary max-sm:h-10",
                if(@invalid?, do: "border-danger", else: "border-line-control")
              ]}>
                <input
                  id="outliers-add-least"
                  type="text"
                  inputmode="decimal"
                  name="least"
                  value={@adding.least}
                  placeholder="No minimum"
                  phx-debounce="300"
                  autocomplete="off"
                  aria-invalid={@invalid? && "true"}
                  class="h-full w-0 min-w-0 flex-1 border-0 bg-transparent p-0 text-ui text-content-strong placeholder:text-content-faint focus:ring-0"
                />
                <span :if={@unit} class="text-xs text-content-muted">{@unit}</span>
              </span>
            </label>
          </div>
          <p id="outliers-add-suggestion" class="text-xs/4.5 text-content-muted">
            {if @invalid?, do: "Enter a number more than 0, or leave it empty for no minimum.", else: suggestion(@adding.key, @week)}
          </p>
        </form>

        <.check_callout :if={@adding.key} week={@week} setting={@setting} myself={@myself} />
      </Dialog.form_body>

      <Dialog.form_footer dialog="outliers-add">
        <.button id="outliers-add-confirm" style="primary" phx-click="add-metric" phx-target={@myself} disabled={!comparable?(@week) || @invalid?}>
          Add metric
        </.button>
      </Dialog.form_footer>
    </Dialog.form_dialog>
    """
  end

  # Why the minimum offered is what it is: a built-in metric's default, or
  # one from last week's readings.
  defp suggestion(key, week) do
    case {Outliers.built_in?(key), usual_clause(key, week)} do
      {true, nil} ->
        "Suggested for #{Map.fetch!(@family_nouns, Outliers.family(key))}."

      {true, usual} ->
        "Suggested for #{Map.fetch!(@family_nouns, Outliers.family(key))}. Last week #{usual}#{mounted(key)}."

      {false, nil} ->
        ""

      {false, usual} ->
        "Suggested from last week’s readings: #{usual}."
    end
  end

  defp usual_clause(key, %{usual: usual}) when is_number(usual) and usual > 0,
    do: "most devices read within #{usual_amount(key, usual)} of their peers"

  defp usual_clause(_key, _week), do: nil

  defp mounted(key) do
    if Outliers.family(key) == "temperature",
      do: ", and a few degrees warmer is usually where a board is mounted, not a fault",
      else: ""
  end

  defp usual_amount(key, usual) do
    case OutliersView.difference_unit(key) do
      nil -> OutliersView.number(key, usual)
      unit -> "#{OutliersView.number(key, usual)} #{unit}"
    end
  end

  # How many devices sent a metric last week, of how many sent any.
  defp reported_by(%{total: total, keys: keys}, key) when is_binary(key) do
    case Map.get(keys, key, 0) do
      0 -> nil
      devices -> {devices, total}
    end
  end

  defp reported_by(_reported, _key), do: nil

  attr(:week, :any, required: true)
  attr(:setting, :any, required: true)
  attr(:myself, :any, required: true)

  defp check_callout(%{week: :failed} = assigns) do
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

  defp check_callout(%{week: %{groups: 0}} = assigns) do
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

  defp check_callout(%{week: %{} = week, setting: setting} = assigns) do
    flagged = Outliers.flagged_last_week(week, setting)
    lower = setting.min_difference && round_down(setting.min_difference)

    assigns =
      assign(assigns,
        flagged: flagged,
        lower: lower,
        flagged_lower: lower && Outliers.flagged_last_week(week, %{setting | min_difference: lower})
      )

    ~H"""
    <div id="outliers-add-check" class="flex items-start gap-2.5 rounded-sm bg-success-soft px-3 py-2.5 text-ui/5 text-success-content">
      <span class="mt-0.75 lucide-circle-check size-3.5" aria-hidden="true"></span>
      <span class="flex flex-col gap-0.5">
        <span class="font-medium">Its devices can be compared</span>
        <span>
          {how_flagged(@setting)}, last week it would have flagged {delimited(@flagged)} of {count_noun(@week.devices, "device", "devices")} ({percent(
            @flagged,
            @week.devices
          )}), in {count_noun(@week.groups, "group", "groups")} of {Outliers.min_group()} or more.<span :if={@lower}> At {OutliersView.amount(@setting.key, @lower)} it would have been {delimited(
            @flagged_lower
          )}.</span>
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

  # "Higher than its peers by 15 °C or more".
  defp how_flagged(%OutlierMetric{} = setting) do
    way =
      case setting.direction do
        :higher -> "Higher than its peers"
        :lower -> "Lower than its peers"
        :either -> "Higher or lower than its peers"
      end

    if setting.min_difference,
      do: "#{way} by #{OutliersView.amount(setting.key, setting.min_difference)} or more",
      else: way
  end
end
