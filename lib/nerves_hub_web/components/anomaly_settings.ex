defmodule NervesHubWeb.Components.AnomalySettings do
  @moduledoc """
  The Health signals page's Anomalies settings: whether a product watches for
  anomalies, and the metrics they watch, each when it rises or when it falls,
  and how far it has to move.

  The switch and the list are edited as one draft and saved after a dialog
  that says what the save does: the list first (`Anomalies.save_metrics/4`),
  then the switch (`Anomalies.switch/2`). A member with `product:update`
  moves the switch, which isn't there while a server admin has the product
  in preview. A member with `anomaly:configure` edits the list, and so does
  a server admin while the product is in preview; anyone else who sees the
  page reads it. A draft keeps the version of the list it started from, so a
  save made by someone else in the meantime is refused rather than undone.

  Beside each metric is how wide each device's usual range of it was last
  week, and a new one is checked against last week's readings before it can
  be added (`NervesHub.Anomalies.MetricStats`). Both are read from ClickHouse
  in tasks, show a dash if it doesn't answer, and are drawn from every device,
  so a member who sees only some devices doesn't get them.
  """

  use NervesHubWeb, :live_component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]

  alias NervesHub.Accounts.Scope
  alias NervesHub.Accounts.User
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.BasicDetector
  alias NervesHub.Anomalies.MetricStats
  alias NervesHub.Products
  alias NervesHub.Products.Product
  alias NervesHubWeb.Components.CountsTowardHealth
  alias NervesHubWeb.Components.Dialog
  alias NervesHubWeb.Components.EarlyRelease
  alias NervesHubWeb.Components.Switch
  alias Phoenix.LiveView.JS

  # A minimum change has to be a number below this, as `Metric` takes.
  @largest_number 1.0e15

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    product = assigns.product
    socket = assign(socket, Map.take(assigns, [:id, :current_scope, :product, :health_status_path]))

    cond do
      !socket.assigns[:loaded?] ->
        socket
        |> assign(:loaded?, true)
        |> assign(:labels, Products.custom_health_metrics_labels(product))
        |> assign(:sees_every_device?, not Scope.devices_limited?(socket.assigns.current_scope))
        |> assign(:adding, nil)
        |> assign(:confirm, nil)
        |> reset_draft(product)
        |> start_stats()
        |> ok()

      # Someone saved while this was open: with nothing changed here, show
      # what they saved. With changes, keep them, and saving says why it can't.
      saved_elsewhere?(product, socket.assigns) and pending(socket.assigns) == [] ->
        socket
        |> reset_draft(product)
        |> start_widths()
        |> ok()

      true ->
        ok(socket)
    end
  end

  # The product's metrics or switch were saved since this draft began.
  defp saved_elsewhere?(product, assigns),
    do: product.anomaly_metrics_version != assigns.saved_version or product.anomalies != assigns.saved_mode

  defp reset_draft(socket, %Product{} = product) do
    saved = Anomalies.metrics(product)

    socket
    |> assign(:saved, saved)
    |> assign(:saved_version, product.anomaly_metrics_version)
    |> assign(:saved_mode, product.anomalies)
    |> assign(:on, product.anomalies == :on)
    |> assign(:rows, Enum.map(saved, &row/1))
  end

  defp row(metric) do
    %{
      key: metric.key,
      direction: metric.direction,
      min_change: plain(metric.min_change),
      # A metric saved before steps were kept has only its resolution.
      step: metric.step || metric.resolution,
      new?: false
    }
  end

  ## Events

  # The switch is part of the draft, saved with the list. It isn't there in
  # preview, and can't turn on what the server has off or can't check.
  @impl Phoenix.LiveComponent
  @decorate requires_permission(:"product:update")
  def handle_event("switch", %{"anomalies" => %{"on" => on}}, socket) do
    on = if switchable?(socket.assigns.product), do: on == "true", else: socket.assigns.on

    socket
    |> assign(:on, on)
    |> noreply()
  end

  @decorate authorizes_in_body(:anomaly_settings)
  def handle_event("change", %{"metrics" => metrics}, socket) do
    authorize!(socket)
    chosen = Map.new(Map.values(metrics), &{&1["key"], &1})

    rows =
      Enum.map(socket.assigns.rows, fn row ->
        case chosen[row.key] do
          nil ->
            row

          params ->
            %{
              row
              | direction: direction(params["direction"], row.direction),
                min_change: String.trim(to_string(params["min_change"] || row.min_change))
            }
        end
      end)

    socket
    |> assign(:rows, rows)
    |> noreply()
  end

  # Nothing in the form to change once every metric is removed.
  @decorate requires_membership()
  def handle_event("change", _params, socket), do: noreply(socket)

  @decorate authorizes_in_body(:anomaly_settings)
  def handle_event("remove", %{"key" => key}, socket) do
    authorize!(socket)

    socket
    |> assign(:rows, Enum.reject(socket.assigns.rows, &(&1.key == key)))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("discard", _params, socket) do
    socket
    |> assign(:confirm, nil)
    |> reset_draft(socket.assigns.product)
    |> start_widths()
    |> noreply()
  end

  @decorate authorizes_in_body(:anomaly_settings)
  def handle_event("open-add", _params, socket) do
    authorize!(socket)

    if length(socket.assigns.rows) < Product.max_anomaly_metrics() do
      socket
      |> assign(:adding, %{key: nil, search: "", picking?: true, check: nil, direction: :up, min_change: ""})
      |> retry_reported()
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

  @decorate authorizes_in_body(:anomaly_settings)
  def handle_event("toggle-picker", _params, socket) do
    authorize!(socket)
    update_adding(socket, &%{&1 | picking?: not &1.picking?})
  end

  @decorate requires_membership()
  def handle_event("close-picker", _params, socket) do
    update_adding(socket, &%{&1 | picking?: false})
  end

  @decorate authorizes_in_body(:anomaly_settings)
  def handle_event("search-metrics", %{"search" => search}, socket) do
    authorize!(socket)
    update_adding(socket, &%{&1 | search: String.trim(to_string(search))})
  end

  @decorate authorizes_in_body(:anomaly_settings)
  def handle_event("pick-metric", %{"key" => key}, socket) do
    authorize!(socket)

    if socket.assigns.adding && key in unlisted(socket.assigns) do
      socket
      |> assign(:adding, %{socket.assigns.adding | key: key, picking?: false, check: :loading, min_change: ""})
      |> start_check(key)
      |> noreply()
    else
      noreply(socket)
    end
  end

  @decorate authorizes_in_body(:anomaly_settings)
  def handle_event("retry-check", _params, socket) do
    authorize!(socket)

    case socket.assigns.adding do
      %{key: key, check: :failed} = adding when is_binary(key) ->
        socket
        |> assign(:adding, %{adding | check: :loading})
        |> start_check(key)
        |> noreply()

      _adding ->
        noreply(socket)
    end
  end

  @decorate authorizes_in_body(:anomaly_settings)
  def handle_event("add-change", params, socket) do
    authorize!(socket)

    update_adding(socket, fn adding ->
      %{
        adding
        | direction: direction(params["direction"], adding.direction),
          min_change: String.trim(to_string(params["min_change"] || adding.min_change))
      }
    end)
  end

  @decorate authorizes_in_body(:anomaly_settings)
  def handle_event("add-metric", params, socket) do
    authorize!(socket)
    %{adding: adding, rows: rows} = socket.assigns
    direction = direction(params["direction"], adding && adding.direction)
    min_change = String.trim(to_string(params["min_change"] || ""))

    with %{key: key, check: %{verdict: verdict} = check} when verdict in [:moves, :steady] <- adding,
         true <- length(rows) < Product.max_anomaly_metrics() and not Enum.any?(rows, &(&1.key == key)),
         {:ok, _value} <- parse_amount(min_change) do
      row = %{key: key, direction: direction, min_change: min_change, step: check.resolution, new?: true}

      socket
      |> assign(:rows, rows ++ [row])
      |> assign(:adding, nil)
      |> add_width(key, check)
      |> noreply()
    else
      _not_addable -> noreply(socket)
    end
  end

  @decorate authorizes_in_body(:anomaly_settings)
  def handle_event("review-save", _params, socket) do
    authorize_save!(socket)
    %{current_scope: scope, product: product} = socket.assigns

    if savable?(socket.assigns) do
      socket
      |> assign(:confirm, %{
        changes: changes(socket.assigns),
        switch: switched_to(socket.assigns),
        open: Anomalies.open_counts(scope, product)
      })
      |> noreply()
    else
      noreply(socket)
    end
  end

  @decorate requires_membership()
  def handle_event("cancel-save", _params, socket) do
    socket
    |> assign(:confirm, nil)
    |> noreply()
  end

  @decorate authorizes_in_body(:anomaly_settings)
  def handle_event("save", _params, socket) do
    authorize_save!(socket)
    %{product: product} = assigns = socket.assigns
    switch = switched_to(assigns)

    with true <- savable?(assigns),
         {:list, {:ok, product}} <- {:list, save_list(product, assigns)},
         {:switch, {:ok, product}} <- {:switch, save_switch(product, switch)} do
      send(self(), {__MODULE__, :saved, product, saved_message(switch)})

      socket
      |> assign(:confirm, nil)
      |> assign(:product, product)
      |> reset_draft(product)
      |> noreply()
    else
      false ->
        noreply(socket)

      # The page reloads the product, so Discard starts from what they
      # saved rather than refusing the next save too.
      {:list, {:error, :stale}} ->
        send(self(), {__MODULE__, :stale})

        socket
        |> assign(:confirm, nil)
        |> noreply()

      {:list, {:error, %Ecto.Changeset{}}} ->
        flash(:error, "These metrics couldn't be saved. Check each minimum change is a number above zero.")

        socket
        |> assign(:confirm, nil)
        |> noreply()

      {:list, {:error, _reason}} ->
        flash(:error, "These metrics couldn't be saved. Try again in a moment.")

        socket
        |> assign(:confirm, nil)
        |> noreply()

      # Any list saved before it is kept. The page reloads the product, or
      # it would hand this the one from before the list was saved.
      {:switch, {:error, reason}} ->
        product = Products.get_product!(product.id)
        send(self(), {__MODULE__, :switch_refused, switch_refused_message(reason, switch)})

        socket
        |> assign(:confirm, nil)
        |> assign(:product, product)
        |> reset_draft(product)
        |> noreply()
    end
  end

  # The list, if it changed.
  defp save_list(product, %{rows: rows, saved_version: version} = assigns) do
    if changes(assigns) == [],
      do: {:ok, product},
      else: Anomalies.save_metrics(product, Enum.map(rows, &to_metric/1), assigns.current_scope.user, version: version)
  end

  defp save_switch(product, nil), do: {:ok, product}
  defp save_switch(product, mode), do: Anomalies.switch(product, mode)

  defp switch_refused_message(:in_preview, switch),
    do: "A server admin is trying this product in preview, so anomalies can't be turned #{switch} here."

  defp switch_refused_message(:disabled, _switch),
    do: "Anomalies are off for this platform, so they can't be turned on."

  defp switch_refused_message(_reason, switch),
    do: "Anomalies couldn't be turned #{switch}. Please contact support if this problem persists."

  defp saved_message(:on), do: "Watching for anomalies. Each device's usual ranges are being worked out."
  defp saved_message(:off), do: "Stopped watching for anomalies."
  defp saved_message(nil), do: "Saved. Each device's usual ranges are being worked out again with the new list."

  # A component's own flash only reaches the page when it navigates, so the
  # page shows it.
  defp flash(kind, message), do: send(self(), {__MODULE__, :flash, kind, message})

  defp update_adding(%{assigns: %{adding: nil}} = socket, _fun), do: noreply(socket)
  defp update_adding(socket, fun), do: socket |> assign(:adding, fun.(socket.assigns.adding)) |> noreply()

  ## Who may change it

  @doc """
  Whether `scope` may change the metrics anomalies watch in `product`: a
  member with `anomaly:configure`, or a server admin while the product is in
  preview. Either way only one who sees every device, since the list's
  numbers are drawn from all of them.
  """
  @spec editable?(Scope.t(), Product.t()) :: boolean()
  def editable?(%Scope{} = scope, %Product{} = product) do
    not Scope.devices_limited?(scope) and
      (authorized?(:"anomaly:configure", scope) or
         (product.anomalies == :preview and match?(%Scope{user: %User{server_role: :admin}}, scope)))
  end

  defp authorize!(%{assigns: %{current_scope: scope, product: product}}) do
    editable?(scope, product) || raise NervesHubWeb.UnauthorizedError
  end

  # Saving needs what each part of the draft needs: the list `editable?/2`,
  # the switch `product:update`.
  defp authorize_save!(%{assigns: %{current_scope: scope, product: product} = assigns}) do
    allowed? =
      (changes(assigns) == [] or editable?(scope, product)) and
        (is_nil(switched_to(assigns)) or authorized?(:"product:update", scope))

    allowed? || raise NervesHubWeb.UnauthorizedError
  end

  @doc """
  Whether a product's anomalies can be switched on or off from here: not
  while a server admin has it in preview, and not on a server without them
  or without analytics, which their checks read.
  """
  @spec switchable?(Product.t()) :: boolean()
  def switchable?(%Product{} = product), do: switch_shown?(product) and analytics?()

  # Without analytics the switch is still there, turned off, saying why.
  defp switch_shown?(product), do: Anomalies.enabled?() and product.anomalies != :preview

  defp analytics?(), do: Application.get_env(:nerves_hub, :analytics_enabled, false) == true

  ## ClickHouse

  defp start_stats(%{assigns: %{sees_every_device?: false}} = socket) do
    socket
    |> assign(:reported, :hidden)
    |> assign(:widths, :hidden)
  end

  defp start_stats(socket) do
    socket
    |> start_reported()
    |> start_widths()
  end

  defp retry_reported(%{assigns: %{reported: :failed}} = socket), do: start_reported(socket)
  defp retry_reported(socket), do: socket

  defp start_reported(%{assigns: %{product: product}} = socket) do
    socket
    |> assign(:reported, :loading)
    |> start_async(:reported, fn -> MetricStats.reported(product, DateTime.utc_now()) end)
  end

  defp start_widths(%{assigns: %{sees_every_device?: false}} = socket), do: socket

  defp start_widths(socket) do
    product = socket.assigns.product
    keys = Enum.map(socket.assigns.rows, & &1.key)

    socket
    |> assign(:widths, :loading)
    |> assign(:widths_for, keys)
    |> start_async(:widths, fn -> {keys, MetricStats.widths(product, keys, DateTime.utc_now())} end)
  end

  defp start_check(socket, key) do
    product = socket.assigns.product
    start_async(socket, {:check, key}, fn -> MetricStats.check(product, key, DateTime.utc_now()) end)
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

  # A result for a list that has changed since is dropped.
  def handle_async(:widths, {:ok, {keys, result}}, socket) do
    if keys == socket.assigns.widths_for do
      widths =
        case result do
          {:ok, widths} -> widths
          _error -> :failed
        end

      socket
      |> assign(:widths, merge_widths(socket.assigns.widths, widths))
      |> noreply()
    else
      noreply(socket)
    end
  end

  def handle_async(:widths, {:exit, _reason}, socket) do
    socket
    |> assign(:widths, :failed)
    |> noreply()
  end

  def handle_async({:check, key}, result, socket) do
    case socket.assigns.adding do
      %{key: ^key} = adding ->
        check =
          case result do
            {:ok, {:ok, check}} -> check
            _failed -> :failed
          end

        # Only a metric that can be watched gets a suggestion.
        min_change =
          case check do
            %{verdict: verdict, min_change: suggested} when verdict in [:moves, :steady] and adding.min_change == "" ->
              plain(suggested)

            _refused_or_typed ->
              adding.min_change
          end

        socket
        |> assign(:adding, %{adding | check: check, min_change: min_change})
        |> noreply()

      _closed_or_another ->
        noreply(socket)
    end
  end

  # Widths for metrics added since the read began came with their check.
  defp merge_widths(current, widths) when is_map(current) and is_map(widths), do: Map.merge(current, widths)
  defp merge_widths(_current, widths), do: widths

  # An added metric's check found its width, so it shows at once. While the
  # tab's own read is still out, or failed, that read starts again with the
  # metric in it, since its result would leave the metric out.
  defp add_width(%{assigns: %{widths: widths}} = socket, key, %{median_width: median, widest: widest})
       when is_map(widths) and is_number(median),
       do: assign(socket, :widths, Map.put(widths, key, %{median: median, widest: widest}))

  defp add_width(%{assigns: %{widths: widths}} = socket, _key, _check) when is_map(widths), do: socket
  defp add_width(socket, _key, _check), do: start_widths(socket)

  ## The draft

  @doc """
  What saving the draft would change, in its order, then what it removes:
  `{:added, row}`, `{:direction, row}`, `{:min_change, row, was}` or
  `{:removed, metric}`.
  """
  @spec changes(map()) :: [tuple()]
  def changes(%{saved: saved, rows: rows}) do
    saved_by_key = Map.new(saved, &{&1.key, &1})
    kept = MapSet.new(rows, & &1.key)

    changed =
      Enum.flat_map(rows, fn row ->
        case saved_by_key[row.key] do
          nil ->
            [{:added, row}]

          metric ->
            direction = if row.direction == metric.direction, do: [], else: [{:direction, row}]

            min_change =
              case parse_amount(row.min_change) do
                {:ok, value} when value == metric.min_change -> []
                _changed_or_invalid -> [{:min_change, row, metric.min_change}]
              end

            direction ++ min_change
        end
      end)

    removed = for metric <- saved, not MapSet.member?(kept, metric.key), do: {:removed, metric}

    changed ++ removed
  end

  defp savable?(assigns) do
    assigns.rows != [] and Enum.all?(assigns.rows, &match?({:ok, _}, parse_amount(&1.min_change))) and
      pending(assigns) != []
  end

  # `:on` or `:off` if the draft moves the switch, else nil.
  defp switched_to(%{on: on, saved_mode: saved_mode}) do
    cond do
      on == (saved_mode == :on) -> nil
      on -> :on
      true -> :off
    end
  end

  # Everything the draft would save: the switch, then the list's changes.
  defp pending(assigns) do
    case switched_to(assigns) do
      nil -> changes(assigns)
      mode -> [{:switch, mode} | changes(assigns)]
    end
  end

  defp to_metric(row) do
    {:ok, min_change} = parse_amount(row.min_change)

    %{
      key: row.key,
      direction: row.direction,
      min_change: min_change,
      resolution: Anomalies.resolution_for(row.key, min_change, row.step),
      step: row.step
    }
  end

  defp direction("down", _default), do: :down
  defp direction("up", _default), do: :up
  defp direction(_other, default), do: default || :up

  # A minimum change as a person typed it: a number above zero, with or
  # without thousands separators.
  defp parse_amount(text) do
    case Float.parse(String.replace(to_string(text), ",", "")) do
      {value, ""} when value > 0 and value < @largest_number -> {:ok, value}
      _not_a_number -> :error
    end
  end

  # A stored number as a person would type it: 5 rather than 5.0.
  defp plain(value) when is_float(value) do
    if value == Float.round(value), do: Integer.to_string(round(value)), else: Float.to_string(value)
  end

  defp plain(value), do: to_string(value)

  # The names the product's devices reported last week that aren't in the
  # list yet, most reported first.
  defp unlisted(%{reported: %{keys: keys}, rows: rows}) do
    listed = MapSet.new(rows, & &1.key)

    keys
    |> Enum.reject(fn {key, _devices} -> MapSet.member?(listed, key) end)
    |> Enum.sort_by(fn {key, devices} -> {-devices, key} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp unlisted(_assigns), do: []

  ## What the tab shows

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assigns
      |> assign(:editable?, editable?(assigns.current_scope, assigns.product))
      |> assign(:switch_editable?, authorized?(:"product:update", assigns.current_scope))
      |> assign(:switch_shown?, switch_shown?(assigns.product))
      |> assign(:switchable?, switchable?(assigns.product))
      |> assign(:switch, switched_to(assigns))
      |> assign(:pending, pending(assigns))
      |> assign(:savable?, savable?(assigns))
      |> assign(:max, Product.max_anomaly_metrics())
      # The timings are the basic detector's, so they're given only where it
      # raises anomalies, or would once turned on. Elsewhere a detector in
      # another application in the cluster does, with its own timings, which
      # aren't known here.
      |> assign(:basic?, BasicDetector.raises_in?(judged_mode(assigns.product)))
      |> assign(:level, assigns.product.health_status.anomaly)

    ~H"""
    <div id={@id} class="flex min-h-full flex-col">
      <div class="flex flex-col gap-4 px-6 pt-5 pb-8 max-sm:px-0 max-sm:pt-3">
        <div class="flex min-w-0 flex-col gap-1 max-sm:px-4">
          <h2 class="text-section-title text-content-strong">Anomalies</h2>
          <p class="text-xs/4.5 text-content-body">
            Finds a device’s metric leaving the range it usually reads, judged against its own history.
            <span :if={(@editable? || @switch_editable?) && @pending != []} id="anomalies-unsaved" class="font-medium text-warning-content">
              {count_noun(length(@pending), "unsaved change", "unsaved changes")}
            </span>
          </p>
        </div>

        <form :if={@switch_shown?} id="anomalies-switch-form" phx-change="switch" phx-target={@myself} class="max-sm:mx-4">
          <section class={[
            "flex items-center justify-between gap-6 rounded-card border border-line-default px-5 py-4",
            if(@switch, do: "bg-warning-soft/40", else: "bg-surface-raised")
          ]}>
            <div class="flex min-w-0 flex-col gap-0.5">
              <div class="flex items-center gap-2">
                <label for="anomalies-on" class="text-sm font-medium text-content-strong">Watch for anomalies</label>
                <EarlyRelease.badge id="anomalies-switch-early-release" feature="Anomalies" />
              </div>
              <span :if={@switchable?} id="anomalies-watch" class="text-xs/4.5 text-content-muted">{watch_text(@product, @labels)}</span>
              <span :if={!@switchable?} id="anomalies-needs-analytics" class="text-xs/4.5 text-content-muted">
                Needs analytics, which isn't enabled for your platform.
              </span>
            </div>
            <div class="flex shrink-0 items-center gap-3">
              <span :if={@switch} class="text-xs text-warning-content">was {if @switch == :on, do: "off", else: "on"}</span>
              <input type="hidden" name="anomalies[on]" value="false" />
              <Switch.switch
                id="anomalies-on"
                name="anomalies[on]"
                value="true"
                checked={@on}
                disabled={!@switch_editable? or !@switchable?}
              />
            </div>
          </section>
        </form>

        <section
          id="anomaly-metrics-card"
          class={["flex flex-col sm:rounded-card sm:border sm:border-line-default sm:bg-surface-raised", @switch_shown? && !@on && "opacity-60"]}
        >
          <div class="flex max-w-220 flex-col gap-1 px-5 pt-4 pb-3.5 max-sm:px-4">
            <h3 class="text-group-title text-content-strong">Metrics watched</h3>
            <p class="text-xs/4.5 text-content-body">
              Each device is judged against its own usual range of each metric below<span :if={@basic?}>, learned from its last {BasicDetector.history_days()} days</span>. Up to {@max} metrics.
              <span :if={@editable? && @basic?}>Saving works out new usual ranges straight away, and nothing is judged until they’re ready.</span>
              <span :if={@editable? && !@basic?}>Saving has new usual ranges worked out, and nothing is judged until they’re ready.</span>
            </p>
          </div>

          <form id="anomaly-metrics" phx-change="change" phx-submit="review-save" phx-target={@myself} role="table" aria-label="Metrics watched" class="flex flex-col sm:border-t sm:border-line-default">
            <div
              role="row"
              class="flex h-9 shrink-0 items-center gap-4 border-b border-line-default bg-surface-muted px-6 text-label text-content-muted uppercase max-sm:hidden"
            >
              <span role="columnheader" class="min-w-0 flex-1">Metric</span>
              <span role="columnheader" class="w-33 shrink-0">Alert when it</span>
              <span role="columnheader" class="w-40 shrink-0">Minimum change</span>
              <span :if={@sees_every_device?} role="columnheader" class="w-70 shrink-0 @max-6xl:hidden">Usual range last week</span>
              <span :if={@editable?} class="w-7 shrink-0"><span class="sr-only">Remove</span></span>
            </div>

            <.metric_row
              :for={{row, index} <- Enum.with_index(@rows)}
              row={row}
              index={index}
              label={Anomalies.metric_label(row.key, @labels)}
              editable?={@editable?}
              sees_every_device?={@sees_every_device?}
              widths={@widths}
              reported={@reported}
              myself={@myself}
            />

            <p :if={@rows == []} id="anomaly-metrics-empty" class="border-b border-line-subtle px-6 py-4 text-xs text-content-muted max-sm:px-4">
              No metrics watched. Add one to save the list.
            </p>
          </form>

          <div :if={@editable? && length(@rows) < @max} class="flex items-center gap-3 px-6 py-3.5 max-sm:flex-col max-sm:items-stretch max-sm:gap-2 max-sm:px-4">
            <.button id="anomaly-add-metric" size="sm" phx-click="open-add" phx-target={@myself} class="max-sm:h-10 max-sm:text-sm">
              <span class="lucide-plus" aria-hidden="true"></span> Add metric
            </.button>
            <span class="text-xs text-content-muted max-sm:text-center">{length(@rows)} of {@max}</span>
          </div>

          <div id="anomalies-how" class="flex max-w-220 flex-col gap-1.5 px-6 pt-4.5 pb-5 text-xs/4.5 max-sm:px-4 max-sm:pb-0">
            <p class="text-content-body">
              <span :if={@basic?}>
                A device’s metric is suspected after {BasicDetector.suspect_after_minutes()} minutes past its usual range by at least the minimum change, and confirmed after {BasicDetector.confirm_after_hours()} hours.
              </span>
              <span :if={!@basic?}>
                A device’s metric is suspected after a short time past its usual range by at least the minimum change, and confirmed once it has stayed out long enough.
              </span>
              A metric a device doesn’t report isn’t judged on that device. Both suspected and confirmed ones show here and on the device’s Health tab.
            </p>
            <p class="text-content-muted">
              Minimum change is in the metric’s own unit.<span :if={@sees_every_device?}> Usual range last week is the median width of each device’s own range, to size the minimum change against.</span>
            </p>
          </div>
        </section>

        <div class="grid grid-cols-3 gap-4 max-sm:px-4 @max-3xl:grid-cols-1">
          <section :if={@switch} id="anomalies-if-you-save" class="col-span-2 flex flex-col gap-3 rounded-card border border-line-default bg-surface-raised px-5 py-4 @max-3xl:col-span-1">
            <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
              <h3 class="text-group-title text-content-strong">If you save</h3>
              <span class="text-xs text-content-muted">Asks first when you save</span>
            </div>
            <p class="text-ui/5 text-content-body">{switch_text(@switch, @basic?)}</p>
          </section>

          <CountsTowardHealth.card id="anomalies-counts-toward-health" health_status_path={@health_status_path}>
            <CountsTowardHealth.level_chip level={@level} /> {if @level == :none, do: "even once confirmed", else: "once confirmed"}
            <:note :if={@level != :none && @product.anomalies != :on}>
              Counts once anomalies are on for this product, not while they’re off or in preview.
            </:note>
          </CountsTowardHealth.card>
        </div>
      </div>

      <div
        :if={(@editable? || @switch_editable?) && @pending != []}
        id="anomaly-metrics-save"
        class="sticky bottom-0 z-10 mt-auto flex items-center gap-3 border-t border-line-default bg-surface-raised px-6 py-3 max-sm:flex-col max-sm:items-stretch max-sm:gap-2.5 max-sm:bg-surface max-sm:px-4 max-sm:pt-3 max-sm:pb-7.5"
      >
        <p class="flex min-w-0 flex-1 items-center gap-2 text-xs text-content-body">
          <span class="size-1.75 shrink-0 rounded-full bg-primary" aria-hidden="true"></span>
          <span class="truncate">
            <span class="font-medium text-content-strong">{count_noun(length(@pending), "unsaved change", "unsaved changes")}:</span>
            {summary(@pending, @labels)}
          </span>
        </p>
        <div class="flex shrink-0 gap-2">
          <.button size="sm" phx-click="discard" phx-target={@myself} class="max-sm:h-11 max-sm:px-4 max-sm:text-sm">Discard</.button>
          <.button
            id="anomaly-metrics-review"
            style="primary"
            size="sm"
            type="submit"
            form="anomaly-metrics"
            disabled={!@savable?}
            class="max-sm:h-11 max-sm:grow max-sm:text-sm"
          >
            Save
          </.button>
        </div>
      </div>

      <.add_dialog :if={@adding} adding={@adding} rows={@rows} labels={@labels} reported={@reported} myself={@myself} />
      <.save_dialog :if={@confirm} confirm={@confirm} product={@product} rows={@rows} labels={@labels} basic?={@basic?} myself={@myself} />
    </div>
    """
  end

  attr(:row, :map, required: true)
  attr(:index, :integer, required: true)
  attr(:label, :string, required: true)
  attr(:editable?, :boolean, required: true)
  attr(:sees_every_device?, :boolean, required: true)
  attr(:widths, :any, required: true)
  attr(:reported, :any, required: true)
  attr(:myself, :any, required: true)

  defp metric_row(assigns) do
    assigns =
      assign(assigns,
        unit: Anomalies.metric_unit(assigns.row.key),
        last_week: last_week_state(assigns.row, assigns.widths, assigns.reported),
        invalid?: parse_amount(assigns.row.min_change) == :error
      )

    ~H"""
    <div
      id={"anomaly-metric-#{@index}"}
      role="row"
      class={[
        "flex items-center gap-4 border-b border-line-subtle bg-surface-raised px-6",
        if(@editable?, do: "h-14", else: "h-13"),
        "max-sm:mx-4 max-sm:mb-2 max-sm:h-auto max-sm:flex-wrap max-sm:gap-2.5 max-sm:rounded-sm max-sm:border max-sm:border-line-default max-sm:p-3"
      ]}
    >
      <input type="hidden" name={"metrics[#{@index}][key]"} value={@row.key} />

      <div role="cell" class={["flex min-w-0 flex-1 flex-col gap-0.75", if(@editable?, do: "max-sm:basis-[calc(100%-2.875rem)]", else: "max-sm:basis-full")]}>
        <span class="flex min-w-0 items-center gap-2">
          <span class="truncate text-ui/4 font-medium text-content-strong max-sm:text-sm/4.5">{@label}</span>
          <span
            :if={@row.new?}
            class="flex h-4.5 shrink-0 items-center rounded-full bg-surface-muted px-1.5 text-2xs font-medium text-content-body inset-ring inset-ring-line-default"
          >
            Not saved
          </span>
        </span>
        <span :if={@label != @row.key} class="truncate font-mono text-xs text-content-muted">{@row.key}</span>
      </div>

      <button
        :if={@editable?}
        type="button"
        phx-click="remove"
        phx-value-key={@row.key}
        phx-target={@myself}
        aria-label={"Remove #{@label}"}
        class="order-last flex size-7 shrink-0 cursor-pointer items-center justify-center rounded text-content-muted hover:bg-surface-muted hover:text-content-strong max-sm:order-0 max-sm:-mt-1.5 max-sm:-mr-1.5 max-sm:size-9 max-sm:self-start"
      >
        <span class="lucide-x size-4" aria-hidden="true"></span>
      </button>

      <div role="cell" class="w-33 shrink-0 max-sm:w-auto max-sm:grow max-sm:basis-0">
        <%= if @editable? do %>
          <label class="grid h-7.5 w-27 grid-cols-1 rounded-sm border border-line-control bg-surface-raised max-sm:h-10 max-sm:w-full">
            <span class="sr-only">Alert when {@label}</span>
            <select
              name={"metrics[#{@index}][direction]"}
              class="col-start-1 row-start-1 h-full cursor-pointer appearance-none border-0 bg-transparent bg-none py-0 pr-7 pl-2.5 text-xs text-content-strong focus:ring-0 max-sm:pl-3 max-sm:text-sm"
            >
              {Phoenix.HTML.Form.options_for_select([{"Rises", "up"}, {"Falls", "down"}], Atom.to_string(@row.direction))}
            </select>
            <span class="pointer-events-none col-start-1 row-start-1 mr-2.5 lucide-chevron-down size-3 self-center justify-self-end text-content-muted" aria-hidden="true"></span>
          </label>
        <% else %>
          <span class="text-ui text-content-body">{if @row.direction == :down, do: "Falls", else: "Rises"}</span>
        <% end %>
      </div>

      <div role="cell" class="w-40 shrink-0 max-sm:w-auto max-sm:grow max-sm:basis-0">
        <%= if @editable? do %>
          <label class={[
            "flex h-7.5 w-30 items-center gap-1.5 rounded-sm border bg-surface-raised px-2.5 focus-within:border-primary max-sm:h-10 max-sm:w-full max-sm:px-3",
            cond do
              @invalid? -> "border-danger"
              match?({:warn, _median, _widest, _devices}, @last_week) -> "border-warning light:border-amber-600"
              true -> "border-line-control"
            end
          ]}>
            <span class="text-ui text-content-muted sm:hidden">At least</span>
            <span class="sr-only">Minimum change for {@label}</span>
            <input
              type="text"
              inputmode="decimal"
              name={"metrics[#{@index}][min_change]"}
              value={@row.min_change}
              phx-debounce="300"
              autocomplete="off"
              aria-invalid={@invalid? && "true"}
              class="h-full w-0 min-w-0 flex-1 border-0 bg-transparent p-0 font-mono text-xs text-content-strong focus:ring-0 max-sm:text-sm"
            />
            <span :if={@unit != ""} class="text-xs text-content-muted max-sm:text-sm">{@unit}</span>
          </label>
        <% else %>
          <span class="font-mono text-xs text-content-body">{min_change_text(@row)}</span>
        <% end %>
      </div>

      <div :if={@sees_every_device?} role="cell" class="w-70 shrink-0 text-xs/4 text-content-body max-sm:flex! max-sm:w-auto max-sm:basis-full @max-6xl:hidden">
        <.last_week last_week={@last_week} row={@row} />
      </div>
    </div>
    """
  end

  attr(:last_week, :any, required: true)
  attr(:row, :map, required: true)

  defp last_week(%{last_week: :loading} = assigns) do
    ~H"""
    <span class="block h-1.5 w-32 animate-pulse rounded-full bg-line-subtle" aria-label="Loading"></span>
    """
  end

  defp last_week(%{last_week: :failed} = assigns) do
    ~H"""
    <span class="text-content-faint" title="Couldn’t load this right now">—</span>
    """
  end

  defp last_week(%{last_week: :not_reported} = assigns) do
    ~H"""
    <span class="text-content-muted">Not reported last week</span>
    """
  end

  defp last_week(%{last_week: :too_few} = assigns) do
    ~H"""
    <span class="text-content-muted">No device has a day of readings yet</span>
    """
  end

  defp last_week(%{last_week: {:warn, median, widest, _devices}} = assigns) do
    assigns = assign(assigns, median: median, widest: widest)

    ~H"""
    <span class="flex items-start gap-1.5 text-warning-content">
      <span class="mt-px lucide-triangle-exclamation-point size-3.5" aria-hidden="true"></span>
      <span>
        About {Anomalies.format_amount(@row.key, @median)} wide, and {Anomalies.format_amount(@row.key, @widest)} at the widest. At {min_change_text(@row)}, only a move far past any device’s usual range alerts.
      </span>
    </span>
    """
  end

  defp last_week(%{last_week: {:still, _devices}} = assigns) do
    ~H"""
    <span class="text-content-muted">Didn’t move on any device last week</span>
    """
  end

  defp last_week(%{last_week: {:ok, median, devices}} = assigns) do
    assigns = assign(assigns, median: median, devices: devices)

    ~H"""
    <span>
      <span class="sm:hidden">Usual ranges last week about</span><span class="max-sm:hidden">About</span>
      {Anomalies.format_amount(@row.key, @median)} wide<span :if={@devices}>, on {delimited(elem(@devices, 0))} of {delimited(elem(@devices, 1))} devices</span>
    </span>
    """
  end

  # What a row's last week cell says: still loading, failed, nothing to show,
  # or the median width, with how many devices reported it when not all did,
  # and whether its minimum change is wider than any device's range.
  defp last_week_state(_row, widths, _reported) when widths in [:loading, :failed, :hidden], do: widths

  defp last_week_state(%{key: key} = row, widths, reported) do
    devices =
      case reported do
        %{total: total, keys: %{^key => count}} when count < total -> {count, total}
        _all_or_unknown -> nil
      end

    case widths do
      # No device's range has any width to size the minimum change against.
      %{^key => %{widest: widest}} when widest == 0 ->
        {:still, devices}

      %{^key => %{median: median, widest: widest}} ->
        case parse_amount(row.min_change) do
          {:ok, min_change} when min_change > widest -> {:warn, median, widest, devices}
          _within -> {:ok, median, devices}
        end

      _no_width ->
        no_width(key, reported)
    end
  end

  # A metric with no width: no device reported it, or none has a day of
  # readings yet. Which it is waits on the names reported, read in a task of
  # their own.
  defp no_width(_key, reported) when reported in [:loading, :failed], do: reported
  defp no_width(key, %{keys: keys}) when not is_map_key(keys, key), do: :not_reported
  defp no_width(_key, _reported), do: :too_few

  defp min_change_text(row) do
    case parse_amount(row.min_change) do
      {:ok, value} -> Anomalies.format_amount(row.key, value)
      :error -> row.min_change
    end
  end

  # "watching for anomalies turned on, Wi-Fi signal added, CPU removed"
  defp summary(changes, labels) do
    Enum.map_join(changes, ", ", fn
      {:switch, mode} -> "watching for anomalies turned #{mode}"
      {:added, row} -> "#{Anomalies.metric_label(row.key, labels)} added"
      {:removed, metric} -> "#{Anomalies.metric_label(metric.key, labels)} removed"
      {:direction, row} -> "#{Anomalies.metric_label(row.key, labels)} now alerts when it #{verb(row.direction)}"
      {:min_change, row, _was} -> "#{Anomalies.metric_label(row.key, labels)} minimum change"
    end)
  end

  defp verb(:down), do: "falls"
  defp verb(:up), do: "rises"

  # "Alerts when it falls at least 6 below a device's usual range."
  defp alerts_text(key, direction, min_change) do
    side = if direction == :down, do: "below", else: "above"

    "Alerts when it #{verb(direction)} at least #{Anomalies.format_amount(key, min_change)} #{side} a device’s usual range."
  end

  ## Adding a metric

  attr(:adding, :map, required: true)
  attr(:rows, :list, required: true)
  attr(:labels, :map, required: true)
  attr(:reported, :any, required: true)
  attr(:myself, :any, required: true)

  defp add_dialog(assigns) do
    %{adding: adding, reported: reported} = assigns
    check = adding.check
    addable? = is_map(check) and check.verdict in [:moves, :steady]

    assigns =
      assign(assigns,
        check: check,
        addable?: addable?,
        valid?: addable? and match?({:ok, _}, parse_amount(adding.min_change)),
        picks: picks(assigns),
        unit: if(adding.key, do: Anomalies.metric_unit(adding.key), else: ""),
        devices: reported_by(reported, adding.key)
      )

    ~H"""
    <Dialog.form_dialog id="anomaly-add" title="Add a metric" on_cancel={JS.push("cancel-add", target: @myself)}>
      <:icon><span class="lucide-activity size-4 text-content-body" aria-hidden="true"></span></:icon>
      <:subtitle>Devices are judged on it once you save and their usual ranges are worked out again.</:subtitle>

      <Dialog.form_body>
        <div class="flex flex-col gap-1.5">
          <span id="anomaly-add-metric-label" class="text-xs font-medium text-content-body">Metric</span>
          <div class="relative" phx-click-away={@adding.picking? && JS.push("close-picker", target: @myself)}>
            <button
              id="anomaly-add-picker-toggle"
              type="button"
              phx-click="toggle-picker"
              phx-target={@myself}
              aria-haspopup="listbox"
              aria-expanded={to_string(@adding.picking?)}
              aria-labelledby="anomaly-add-metric-label anomaly-add-picker-toggle"
              class="flex h-8.5 w-full cursor-pointer items-center gap-2 rounded border border-line-control bg-surface-raised px-2.5 text-left hover:border-line-strong max-sm:h-10"
            >
              <%= if @adding.key do %>
                <span class="truncate text-ui text-content-strong">{Anomalies.metric_label(@adding.key, @labels)}</span>
                <span :if={Anomalies.metric_label(@adding.key, @labels) != @adding.key} class="truncate font-mono text-xs text-content-muted">
                  {@adding.key}
                </span>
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
              id="anomaly-add-picker"
              class="absolute inset-x-0 top-full z-30 mt-1 flex max-h-80 flex-col overflow-hidden rounded-md border border-line-default bg-surface-overlay shadow-overlay"
            >
              <form id="anomaly-add-search" phx-change="search-metrics" phx-submit="search-metrics" phx-target={@myself} class="flex h-9 shrink-0 items-center gap-2 border-b border-line-subtle px-3">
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
                  <% :loading -> %>
                    <p class="px-3 py-2.5 text-xs text-content-muted">Loading the metrics reported last week…</p>
                  <% :failed -> %>
                    <p class="px-3 py-2.5 text-xs text-content-muted">The metrics reported last week couldn’t be loaded. Try again in a minute.</p>
                  <% _reported -> %>
                    <p class="px-3 pt-2 pb-1 text-label text-content-muted uppercase">Reported last week</p>
                    <button
                      :for={{key, devices} <- @picks}
                      type="button"
                      role="option"
                      phx-click="pick-metric"
                      phx-value-key={key}
                      phx-target={@myself}
                      aria-selected={to_string(key == @adding.key)}
                      class="flex cursor-pointer items-center gap-3 px-3 py-1.5 text-left hover:bg-surface-muted aria-selected:bg-surface-muted"
                    >
                      <span class="flex min-w-0 flex-1 flex-col">
                        <%= if Anomalies.metric_label(key, @labels) != key do %>
                          <span class="truncate text-ui/4.5 text-content-strong">{Anomalies.metric_label(key, @labels)}</span>
                          <span class="truncate font-mono text-2xs/3.5 text-content-muted">{key}</span>
                        <% else %>
                          <span class="truncate font-mono text-xs/4.5 text-content-strong">{key}</span>
                        <% end %>
                      </span>
                      <span class="shrink-0 text-xs text-content-muted">{count_noun(devices, "device", "devices")}</span>
                    </button>
                    <p :if={@picks == []} class="px-3 py-1.5 text-xs text-content-muted">
                      {if @adding.search == "", do: "Every metric reported last week is in the list.", else: "No metric reported last week matches."}
                    </p>
                    <div :if={@rows != []} class="mt-1 flex flex-col gap-0.5 border-t border-line-subtle px-3 pt-2.5 pb-1">
                      <p class="text-label text-content-muted uppercase">Already watched</p>
                      <p class="text-ui/4.5 text-content-muted">{Enum.map_join(@rows, ", ", &Anomalies.metric_label(&1.key, @labels))}</p>
                    </div>
                <% end %>
              </div>
            </div>
          </div>
          <p class="text-xs/4 text-content-muted">
            <%= if @devices do %>
              Reported by {delimited(elem(@devices, 0))} of {delimited(elem(@devices, 1))} devices last week.
            <% else %>
              The names this product’s devices reported in the last {BasicDetector.history_days()} days, with how many devices sent each. A name without a label in the product’s health settings shows as sent.
            <% end %>
          </p>
        </div>

        <.check_callout :if={@adding.key} check={@check} key={@adding.key} myself={@myself} />

        <form id="anomaly-add-form" phx-change="add-change" phx-submit="add-metric" phx-target={@myself} class={["flex flex-col gap-5", !@addable? && "opacity-45"]}>
          <fieldset class="flex flex-col gap-1.5" disabled={!@addable?}>
            <legend class="pb-1.5 text-xs font-medium text-content-body">Alert when it</legend>
            <div class="flex w-fit rounded border border-line-control bg-surface-raised max-sm:w-full">
              <label
                :for={{value, label} <- [{"up", "Rises"}, {"down", "Falls"}]}
                class="flex h-7.5 cursor-pointer items-center border-r border-line-control px-3.5 text-xs text-content-body last:border-r-0 has-checked:bg-surface-muted has-checked:font-medium has-checked:text-content-strong max-sm:h-10 max-sm:flex-1 max-sm:justify-center max-sm:text-sm"
              >
                <input type="radio" name="direction" value={value} checked={Atom.to_string(@adding.direction) == value} class="sr-only" />
                {label}
              </label>
            </div>
            <p class="text-xs/4 text-content-muted">Only this way is watched. A device that moves the other way is left alone.</p>
          </fieldset>

          <div class="flex flex-col gap-1.5">
            <label for="anomaly-add-min-change" class="text-xs font-medium text-content-body">Minimum change</label>
            <span class="flex h-8.5 w-35 items-center gap-1.5 rounded border border-line-control bg-surface-raised px-2.5 focus-within:border-primary max-sm:h-10 max-sm:w-full">
              <input
                id="anomaly-add-min-change"
                type="text"
                inputmode="decimal"
                name="min_change"
                value={@adding.min_change}
                disabled={!@addable?}
                autocomplete="off"
                phx-debounce="300"
                class="h-full w-0 min-w-0 flex-1 border-0 bg-transparent p-0 font-mono text-ui text-content-strong focus:ring-0 max-sm:text-base"
              />
              <span :if={@unit != ""} class="text-xs text-content-muted">{@unit}</span>
            </span>
            <p class="text-xs/4 text-content-muted">
              <%= if @addable? do %>
                Suggested from last week. A device has to {if @adding.direction == :down,
                  do: "fall at least this far below",
                  else: "rise at least this far above"} its usual range before it’s suspected.
              <% else %>
                Suggested once the metric passes the check.
              <% end %>
            </p>
          </div>
        </form>
      </Dialog.form_body>

      <Dialog.form_footer dialog="anomaly-add">
        <.button style="primary" type="submit" form="anomaly-add-form" disabled={!@valid?}>Add metric</.button>
      </Dialog.form_footer>
    </Dialog.form_dialog>
    """
  end

  defp reported_by(%{total: total, keys: keys}, key) when is_map_key(keys, key), do: {keys[key], total}
  defp reported_by(_reported, _key), do: nil

  # The reported names not in the list that match the search, as `{key, devices}`.
  defp picks(%{reported: %{keys: keys}, adding: adding, labels: labels} = assigns) do
    search = String.downcase(adding.search)

    assigns
    |> unlisted()
    |> Enum.filter(fn key ->
      search == "" or String.contains?(String.downcase(key), search) or
        String.contains?(String.downcase(Anomalies.metric_label(key, labels)), search)
    end)
    |> Enum.map(&{&1, keys[&1]})
  end

  defp picks(_assigns), do: []

  attr(:check, :any, required: true)
  attr(:key, :string, required: true)
  attr(:myself, :any, required: true)

  defp check_callout(%{check: :loading} = assigns) do
    ~H"""
    <div id="anomaly-add-check" class="flex items-center gap-2.5 rounded-sm bg-surface-muted px-3 py-2.5 text-ui/5 text-content-body">
      <span class="size-3 shrink-0 animate-spin rounded-full border-2 border-line-default border-t-primary" aria-hidden="true"></span> Checking last week’s readings…
    </div>
    """
  end

  defp check_callout(%{check: :failed} = assigns) do
    ~H"""
    <div id="anomaly-add-check" class="flex items-start gap-2.5 rounded-sm bg-surface-muted px-3 py-2.5 text-ui/5 text-content-body">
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

  defp check_callout(%{check: %{verdict: verdict}} = assigns) when verdict in [:moves, :steady] do
    ~H"""
    <div id="anomaly-add-check" class="flex items-start gap-2.5 rounded-sm bg-success-soft px-3 py-2.5 text-ui/5 text-success-content">
      <span class="mt-0.75 lucide-circle-check size-3.5" aria-hidden="true"></span>
      <span class="flex flex-col gap-0.5">
        <span class="font-medium">It has a usual range to watch</span>
        <span>{check_text(@check, @key)}</span>
      </span>
    </div>
    """
  end

  defp check_callout(assigns) do
    ~H"""
    <div id="anomaly-add-check" class="flex items-start gap-2.5 rounded-sm bg-warning-soft px-3 py-2.5 text-ui/5 text-warning-content">
      <span class="mt-0.75 lucide-circle-exclamation-point size-3.5" aria-hidden="true"></span>
      <span class="flex flex-col gap-0.5">
        <span class="font-medium">It can’t be watched</span>
        <span>{check_text(@check, @key)}</span>
      </span>
    </div>
    """
  end

  defp check_text(%{verdict: :moves, median_width: median}, key) when is_number(median) do
    "It moved both up and down on most devices last week, within ranges about #{Anomalies.format_amount(key, median)} wide."
  end

  defp check_text(%{verdict: :moves}, _key), do: "It moved both up and down on most devices last week."

  defp check_text(%{verdict: :steady}, _key) do
    "It held steady on most devices last week, so a device is judged on moving at least the minimum change from where it sits."
  end

  defp check_text(%{verdict: :running_total, every?: every?}, _key) do
    "It only went up on #{if every?, do: "every device", else: "almost every device"} last week, so it’s a running total with no usual range to leave. " <>
      "Report how much it grew since the last report instead, and add that."
  end

  defp check_text(%{verdict: :daily_count}, _key) do
    "It dropped to about zero once a day on most devices last week, so it’s a daily count with no usual range to leave. " <>
      "Report how much it grew since the last report instead, and add that."
  end

  defp check_text(%{verdict: :no_readings}, _key) do
    "No device reported it in the last #{BasicDetector.history_days()} days, so there’s nothing to learn a usual range from."
  end

  ## Saving

  attr(:confirm, :map, required: true)
  attr(:product, Product, required: true)
  attr(:rows, :list, required: true)
  attr(:labels, :map, required: true)
  attr(:basic?, :boolean, required: true)
  attr(:myself, :any, required: true)

  # Turning anomalies on or off asks first, listing any change to the
  # metrics under it.
  defp save_dialog(%{confirm: %{switch: :on}} = assigns) do
    ~H"""
    <Dialog.confirm id="anomaly-metrics-confirm" title={"Watch for anomalies in #{@product.name}?"} on_cancel={JS.push("cancel-save", target: @myself)} wide>
      <p>{turn_on_text(@rows, @labels)}</p>
      <ul class="flex flex-col gap-1.5 rounded-card bg-surface-muted px-3 py-2.5 text-content-body">
        <li class="flex gap-2"><span class="text-content-faint">•</span><span>A device needs a day of readings on its firmware before it has a usual range</span></li>
        <li class="flex gap-2"><span class="text-content-faint">•</span><span>Members who can dismiss anomalies mark each one as expected or not a problem</span></li>
      </ul>
      <.change_list :if={@confirm.changes != []} confirm={@confirm} labels={@labels} />
      <:actions>
        <.button id="anomaly-metrics-save-confirm" style="primary" phx-click="save" phx-target={@myself}>Turn on</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  defp save_dialog(%{confirm: %{switch: :off}} = assigns) do
    ~H"""
    <Dialog.confirm id="anomaly-metrics-confirm" title="Stop watching for anomalies?" on_cancel={JS.push("cancel-save", target: @myself)} wide={@confirm.changes != []}>
      <p>Checks stop, and any anomaly still open ends. The ones already found no longer show. They’re kept, and show again if it’s turned back on.</p>
      <.change_list :if={@confirm.changes != []} confirm={@confirm} labels={@labels} />
      <:actions>
        <.button id="anomaly-metrics-save-confirm" style="contrast" phx-click="save" phx-target={@myself}>Turn off</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  defp save_dialog(assigns) do
    ~H"""
    <Dialog.confirm id="anomaly-metrics-confirm" title="Save these metrics?" on_cancel={JS.push("cancel-save", target: @myself)} wide>
      <p>
        Every device’s usual ranges are worked out again with the new list. Nothing new is suspected until they’re ready{if @basic?, do: ", usually within a few minutes"}.
      </p>
      <.change_list confirm={@confirm} labels={@labels} />
      <:actions>
        <.button id="anomaly-metrics-save-confirm" style="primary" phx-click="save" phx-target={@myself}>Save and update ranges</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  attr(:confirm, :map, required: true)
  attr(:labels, :map, required: true)

  defp change_list(assigns) do
    ~H"""
    <ul class="flex flex-col divide-y divide-line-subtle rounded-card border border-line-default">
      <li :for={change <- @confirm.changes} class="flex items-start gap-2.5 px-3 py-2.5">
        <% {icon, title, detail} = change_text(change, @confirm.open, @labels) %>
        <span class={[icon, "mt-0.75 size-3.5 shrink-0 text-content-muted"]} aria-hidden="true"></span>
        <span class="flex min-w-0 flex-col gap-0.5">
          <span class="text-ui/5 font-medium text-content-strong">{title}</span>
          <span class="text-xs/4 text-content-muted">{detail}</span>
        </span>
      </li>
    </ul>
    """
  end

  ## The switch

  # Which mode's detector judges the product, or would once it's turned on.
  defp judged_mode(%Product{anomalies: :off}), do: :on
  defp judged_mode(%Product{anomalies: mode}), do: mode

  # What turning the switch does, once saved.
  defp switch_text(:on, basic?) do
    checks =
      if basic?,
        do:
          "Each device’s usual ranges are worked out straight away, from its last #{BasicDetector.history_days()} days, and checks run every 15 minutes once they’re ready.",
        else: "Each device’s usual ranges are worked out straight away, and checks run once they’re ready."

    checks <>
      " Turning it off later ends any anomaly still open; the ones found are kept and show again if it’s turned back on."
  end

  defp switch_text(:off, _basic?) do
    "Checks stop, and any anomaly still open ends. The ones already found no longer show. They’re kept, and show again if it’s turned back on."
  end

  # "CPU and memory climbing above, or Wi-Fi signal falling below, a
  # device's usual range shows on its Health tab and in its Activity", from
  # the metrics the product watches.
  defp watch_text(product, labels) do
    {up, down} = product |> Anomalies.metrics() |> Enum.split_with(&(&1.direction == :up))

    phrase =
      case {up, down} do
        {up, []} ->
          "#{metric_names(up, labels, :start)} climbing above"

        {[], down} ->
          "#{metric_names(down, labels, :start)} falling below"

        {up, down} ->
          "#{metric_names(up, labels, :start)} climbing above, or #{metric_names(down, labels)} falling below,"
      end

    phrase <> " a device’s usual range shows on its Health tab and in its Activity."
  end

  # "Each device's CPU and memory are checked ...", for the dialog that turns
  # anomalies on, from the draft's metrics, which it saves with it.
  defp turn_on_text(metrics, labels) do
    verb = if length(metrics) == 1, do: "is", else: "are"

    leaves =
      metrics
      |> Enum.map(& &1.direction)
      |> Enum.uniq()
      |> case do
        [:up] -> "climbs above it"
        [:down] -> "falls below it"
        _both -> "moves past it the way it’s watched"
      end

    "Each device’s #{metric_names(metrics, labels)} #{verb} checked every 15 minutes " <>
      "against the range it usually reads. One that #{leaves} shows on the device’s Health tab and in its Activity."
  end

  # "CPU, memory and Wi-Fi signal". With `:start`, the first name begins the
  # sentence: "Memory", but a name the product sent or labelled as it did.
  defp metric_names(metrics, labels, at \\ :mid)

  defp metric_names([first | rest], labels, :start),
    do: to_sentence([Anomalies.metric_label(first.key, labels) | Enum.map(rest, &in_sentence(&1.key, labels))])

  defp metric_names(metrics, labels, :mid), do: metrics |> Enum.map(&in_sentence(&1.key, labels)) |> to_sentence()

  # A metric's name mid-sentence: "memory", but "CPU", and a product's own
  # label as it wrote it.
  defp in_sentence(key, labels) do
    name = Anomalies.metric_label(key, labels)

    if Anomalies.metric_name(key) == name and name != key and name != String.upcase(name),
      do: lcfirst(name),
      else: name
  end

  defp lcfirst(<<first::utf8, rest::binary>>), do: String.downcase(<<first::utf8>>) <> rest

  defp to_sentence([one]), do: one
  defp to_sentence(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  defp change_text({:added, row}, _open, labels) do
    {:ok, min_change} = parse_amount(row.min_change)
    {"lucide-plus", "#{Anomalies.metric_label(row.key, labels)} added", alerts_text(row.key, row.direction, min_change)}
  end

  defp change_text({:removed, metric}, open, labels) do
    {"lucide-minus", "#{Anomalies.metric_label(metric.key, labels)} removed",
     ending_text(open[{metric.key, metric.direction}])}
  end

  defp change_text({:direction, row}, open, labels) do
    {:ok, min_change} = parse_amount(row.min_change)
    was = if row.direction == :down, do: :up, else: :down
    ended = open[{row.key, was}]

    detail =
      alerts_text(row.key, row.direction, min_change) <> if(ended, do: " " <> ending_text(ended), else: "")

    {"lucide-arrow-up-down", "#{Anomalies.metric_label(row.key, labels)} now alerts when it #{verb(row.direction)}",
     detail}
  end

  defp change_text({:min_change, row, was}, _open, labels) do
    {:ok, min_change} = parse_amount(row.min_change)

    {"lucide-pencil",
     "#{Anomalies.metric_label(row.key, labels)} minimum change #{Anomalies.format_amount(row.key, was)} → #{Anomalies.format_amount(row.key, min_change)}",
     alerts_text(row.key, row.direction, min_change) <> " Anomalies open now stay open."}
  end

  defp ending_text(nil), do: "It has no open anomalies."
  defp ending_text(1), do: "Its open anomaly ends, and shows under Ended as switched off."
  defp ending_text(count), do: "Its #{delimited(count)} open anomalies end, and show under Ended as switched off."
end
