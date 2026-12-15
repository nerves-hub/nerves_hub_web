defmodule NervesHubWeb.Components.ThresholdSettings do
  @moduledoc """
  The Health signals page's Thresholds settings: one health profile, edited
  as a whole and saved with one button.

  The page lists the profiles under Thresholds and picks which one this
  shows (`:profile`); adding a platform profile is the page's too. Every
  change here (thresholds, periods, the operator, featuring, adding and
  removing metrics) stays a draft until saved, and the page is told how
  many unsaved changes there are, so its links to other profiles ask first.
  While there are some, the impact card shows what saving would do to the
  profile's devices: today's health from `device_health`, moved by the
  difference between previews of the saved and edited metrics
  (`HealthProfiles.preview_counts/5`), so stale health rows don't show up
  as changes.

  Any member who sees every device reads it; saving, deleting a platform
  profile and the preview need `product:update`. Messages to the page:
  `{__MODULE__, :unsaved, count}`, `{__MODULE__, :saved, message}`,
  `{__MODULE__, :deleted, kind, message}` when the profile is gone, and
  `{__MODULE__, :flash, kind, message}`.
  """

  use NervesHubWeb, :live_component

  import Number.Delimit, only: [number_to_delimited: 2]

  alias NervesHub.Devices.Metrics
  alias NervesHub.HealthDetections.Status
  alias NervesHub.Products
  alias NervesHub.Products.HealthProfile
  alias NervesHub.Products.HealthProfileMetric
  alias NervesHub.Products.HealthProfiles
  alias NervesHubWeb.Components.Utils

  @default_period_seconds 3600

  @period_options [
    {"1 min", 60},
    {"5 min", 300},
    {"15 min", 900},
    {"30 min", 1800},
    {"1 h", 3600},
    {"2 h", 7200},
    {"6 h", 21_600},
    {"12 h", 43_200},
    {"24 h", 86_400}
  ]

  # A kind of preview with none running or waiting. See `request_preview/3`.
  @idle_preview %{running: nil, next: nil, current?: false}

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    socket =
      socket
      |> assign(Map.take(assigns, [:id, :current_scope, :product, :profiles, :device_count, :health_status_path]))
      |> init()

    # The page passes the profile it picked on every render. Only a
    # different one replaces the draft.
    if socket.assigns[:profile] && socket.assigns.profile.id == assigns.profile.id do
      ok(socket)
    else
      socket
      |> load_profile(assigns.profile)
      |> ok()
    end
  end

  defp init(%{assigns: %{loaded?: true}} = socket), do: socket

  defp init(socket) do
    product = socket.assigns.product

    socket
    |> assign(:loaded?, true)
    |> assign(:custom_labels, Products.custom_health_metrics_labels(product))
    |> assign(:analytics?, Application.get_env(:nerves_hub, :analytics_enabled, false))
    |> assign(:previews, %{saved_preview: @idle_preview, edited_preview: @idle_preview})
    |> assign(:reported_unsaved, nil)
    |> assign_observed(product)
  end

  # Every input on the form: thresholds and periods, and the metric picker,
  # which adds a row.
  @impl Phoenix.LiveComponent
  @decorate requires_membership()
  def handle_event("edit", params, socket) do
    socket
    |> update(:draft, &merge_inputs(&1, params["metrics"] || %{}))
    |> add_picked(params["add_key"])
    |> draft_changed()
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("flip-operator", %{"index" => index}, socket) do
    socket
    |> update_row(index, fn row -> %{row | operator: if(row.operator == :lte, do: :gte, else: :lte)} end)
    |> draft_changed()
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("toggle-featured", %{"index" => index}, socket) do
    socket
    |> update_row(index, fn row -> %{row | featured: !row.featured} end)
    |> draft_changed()
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("use-suggested", %{"index" => index}, socket) do
    observed_stats = socket.assigns.observed_stats

    socket
    |> update_row(index, fn row ->
      case suggestion(observed_stats, row) do
        %{warning: warning, alert: alert} ->
          %{row | warning_threshold: Utils.format_number(warning), alert_threshold: Utils.format_number(alert)}

        nil ->
          row
      end
    end)
    |> draft_changed()
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("remove-metric", %{"index" => index}, socket) do
    index = String.to_integer(index)

    socket
    |> update(:draft, &List.delete_at(&1, index))
    |> update(:errors, &shift_errors(&1, index))
    |> draft_changed()
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("discard", _params, socket) do
    socket
    |> load_profile(socket.assigns.profile)
    |> noreply()
  end

  @decorate requires_permission(:"product:update")
  def handle_event("save", params, socket) do
    draft = merge_inputs(socket.assigns.draft, params["metrics"] || %{})
    profile = socket.assigns.profile

    case HealthProfiles.save_metrics(profile, Enum.map(draft, &row_attrs/1)) do
      {:ok, saved} ->
        send(self(), {__MODULE__, :saved, "The #{profile_name(saved)} profile was saved."})

        socket
        |> load_profile(saved)
        |> noreply()

      {:error, index, changeset} ->
        flash(:error, "The profile wasn't saved. Check #{Enum.at(draft, index).key}.")

        socket
        |> assign(:draft, draft)
        |> assign(:errors, %{index => error_messages(changeset)})
        |> noreply()

      {:error, :profile_not_found} ->
        send(
          self(),
          {__MODULE__, :deleted, :error,
           "The #{profile_name(profile)} profile was deleted by someone else, so your changes weren't saved."}
        )

        noreply(socket)
    end
  end

  @decorate requires_permission(:"product:update")
  def handle_event("delete-profile", _params, socket) do
    profile = socket.assigns.profile

    case HealthProfiles.delete_profile(profile) do
      {:ok, _} ->
        send(
          self(),
          {__MODULE__, :deleted, :info, "The #{profile.platform} profile was deleted. Its devices use Default again."}
        )

        noreply(socket)

      {:error, :cannot_delete_default} ->
        flash(:error, "The Default profile can't be deleted.")
        noreply(socket)
    end
  end

  # The running preview of `kind` has ended. Its result is shown unless a
  # newer preview was asked for since, and the one waiting, if any, starts.
  @impl Phoenix.LiveComponent
  def handle_async({kind, ref}, result, socket) do
    %{running: ^ref, current?: current?, next: next} = socket.assigns.previews[kind]
    socket = if current?, do: show_preview(socket, kind, result), else: socket
    socket = put_preview(socket, kind, @idle_preview)

    if next do
      socket |> start_preview(kind, next) |> noreply()
    else
      noreply(socket)
    end
  end

  defp flash(kind, message), do: send(self(), {__MODULE__, :flash, kind, message})

  defp show_preview(socket, :saved_preview, result) do
    socket
    |> assign(saved_preview: counts_from(result), saved_previewing?: false)
    |> assign_impact()
  end

  defp show_preview(socket, :edited_preview, result) do
    socket
    |> assign(edited_preview: counts_from(result), previewing?: false)
    |> assign_impact()
  end

  defp counts_from({:ok, counts}), do: counts
  defp counts_from({:exit, _reason}), do: nil

  # One preview of each kind runs at a time, since each runs across the
  # product's whole fleet. One asked for while another runs waits in place
  # of any already waiting, and the running one's result is dropped when it
  # ends. The running one isn't stopped: stopping it mid-query would drop its
  # database connection, and ClickHouse finishes a read-only query whose
  # client has gone anyway.
  defp request_preview(socket, kind, fun) do
    case socket.assigns.previews[kind] do
      %{running: nil} -> start_preview(socket, kind, fun)
      preview -> put_preview(socket, kind, %{preview | next: fun, current?: false})
    end
  end

  # With nothing to preview, drops the one waiting and the running one's result.
  defp drop_preview(socket, kind) do
    put_preview(socket, kind, %{socket.assigns.previews[kind] | next: nil, current?: false})
  end

  defp start_preview(socket, kind, fun) do
    ref = make_ref()

    socket
    |> put_preview(kind, %{running: ref, next: nil, current?: true})
    |> start_async({kind, ref}, fun)
  end

  defp put_preview(socket, kind, preview), do: update(socket, :previews, &Map.put(&1, kind, preview))

  # Shows `profile` as saved, with no draft changes, and starts working out
  # what its saved metrics make of its devices, to compare edits against.
  defp load_profile(socket, profile) do
    %{product: product, current_scope: scope, profiles: profiles} = socket.assigns
    # A built-in metric (Disconnects, which only a node on an earlier release
    # can still add) isn't judged, so it isn't shown.
    saved = for metric <- profile.metrics, !metric.built_in, do: row(metric)

    socket =
      socket
      |> assign(:profile, profile)
      |> assign(:saved, saved)
      |> assign(:draft, saved)
      |> assign(:errors, %{})
      |> assign(:unsaved, 0)
      |> assign(:health_counts, HealthProfiles.health_counts(product, scope.user, profile, profiles))
      |> assign(:open_counts, HealthProfiles.open_threshold_counts(product, scope.user, profile, profiles))
      |> assign(:saved_preview, nil)
      |> assign(:edited_preview, nil)
      |> assign(:previewing?, false)
      |> assign(:saved_previewing?, false)
      |> drop_preview(:edited_preview)
      |> assign_impact()
      |> assign_add_options()
      |> report_unsaved()

    # Only for someone who could save: there's nothing to compare it with
    # otherwise, and it runs across the product's whole fleet.
    if socket.assigns.analytics? and authorized?(:"product:update", scope) do
      socket
      |> assign(:saved_previewing?, true)
      |> request_preview(:saved_preview, fn ->
        HealthProfiles.preview_counts(product, scope.user, profile, profiles, profile.metrics)
      end)
    else
      drop_preview(socket, :saved_preview)
    end
  end

  # After any change to the draft: recount the unsaved changes, and preview
  # the edited metrics when they all read as numbers.
  defp draft_changed(socket) do
    %{draft: draft, saved: saved} = socket.assigns

    socket
    |> assign(:unsaved, unsaved_changes(saved, draft))
    |> assign_add_options()
    |> preview_draft()
    |> assign_impact()
    |> report_unsaved()
  end

  # The page's links to other profiles ask first while there are unsaved
  # changes, so it hears whenever their number changes. Not in the
  # disconnected render, where `self()` is the HTTP request's process; the
  # connected mount reports it.
  defp report_unsaved(%{assigns: %{unsaved: unsaved, reported_unsaved: unsaved}} = socket), do: socket

  defp report_unsaved(socket) do
    if connected?(socket), do: send(self(), {__MODULE__, :unsaved, socket.assigns.unsaved})
    assign(socket, :reported_unsaved, socket.assigns.unsaved)
  end

  # Only for someone who could save it: the preview runs across the
  # product's whole fleet.
  defp preview_draft(socket) do
    %{draft: draft, unsaved: unsaved} = socket.assigns

    with true <- socket.assigns.analytics? and unsaved > 0,
         true <- authorized?(:"product:update", socket.assigns.current_scope),
         {:ok, metrics} <- draft_metrics(draft) do
      %{product: product, current_scope: scope, profile: profile, profiles: profiles} = socket.assigns

      socket
      |> assign(edited_preview: nil, previewing?: true)
      |> request_preview(:edited_preview, fn ->
        HealthProfiles.preview_counts(product, scope.user, profile, profiles, metrics)
      end)
    else
      _nothing_to_preview ->
        socket
        |> assign(edited_preview: nil, previewing?: false)
        |> drop_preview(:edited_preview)
    end
  end

  # One draft row per metric. Thresholds are kept as typed, so a half-typed
  # number doesn't get rewritten under the cursor.
  defp row(%HealthProfileMetric{} = metric) do
    %{
      id: metric.id,
      key: metric.key,
      featured: metric.featured,
      operator: metric.operator || :gte,
      warning_threshold: threshold_input(metric.warning_threshold),
      warning_period_seconds: metric.warning_period_seconds,
      alert_threshold: threshold_input(metric.alert_threshold),
      alert_period_seconds: metric.alert_period_seconds
    }
  end

  # A stored threshold as its input shows it, without losing precision: a
  # save sends every row back, so a rounded 0.00005 would be saved as 0.0001.
  defp threshold_input(value) when is_float(value) and value == trunc(value),
    do: value |> trunc() |> Integer.to_string()

  defp threshold_input(value) when is_float(value), do: Float.to_string(value)
  defp threshold_input(value), do: Utils.format_number(value)

  defp new_row(key, observed_stats) do
    row = %{
      id: nil,
      key: key,
      featured: false,
      operator: :gte,
      warning_threshold: "",
      warning_period_seconds: @default_period_seconds,
      alert_threshold: "",
      alert_period_seconds: @default_period_seconds
    }

    case suggestion(observed_stats, row) do
      %{warning: warning, alert: alert} ->
        %{row | warning_threshold: Utils.format_number(warning), alert_threshold: Utils.format_number(alert)}

      nil ->
        row
    end
  end

  defp merge_inputs(draft, inputs) do
    draft
    |> Enum.with_index()
    |> Enum.map(fn {row, index} ->
      case inputs[Integer.to_string(index)] do
        %{} = input ->
          %{
            row
            | warning_threshold: Map.get(input, "warning_threshold", row.warning_threshold),
              alert_threshold: Map.get(input, "alert_threshold", row.alert_threshold),
              warning_period_seconds: period(input["warning_period_seconds"], row.warning_period_seconds),
              alert_period_seconds: period(input["alert_period_seconds"], row.alert_period_seconds)
          }

        _untouched ->
          row
      end
    end)
  end

  # A forged period that isn't a number keeps the row's; one out of range
  # goes through, for the changeset to refuse.
  defp period(nil, current), do: current

  defp period(value, current) do
    case Integer.parse(value) do
      {seconds, ""} -> seconds
      _not_a_number -> current
    end
  end

  # Only a key the picker offers: one the fleet reports.
  defp add_picked(socket, key) when is_binary(key) and key != "" do
    key = String.trim(key)

    if key in socket.assigns.reported_keys and not Enum.any?(socket.assigns.draft, &(&1.key == key)) do
      update(socket, :draft, &(&1 ++ [new_row(key, socket.assigns.observed_stats)]))
    else
      socket
    end
  end

  defp add_picked(socket, _no_key), do: socket

  defp update_row(socket, index, fun) do
    update(socket, :draft, &List.update_at(&1, String.to_integer(index), fun))
  end

  # Errors are kept by row position, so removing a row moves the ones below
  # it up.
  defp shift_errors(errors, removed) do
    for {index, messages} <- errors, index != removed, into: %{} do
      {if(index > removed, do: index - 1, else: index), messages}
    end
  end

  # Each metric added, removed or changed is one change.
  defp unsaved_changes(saved, draft) do
    draft_ids = draft |> Enum.map(& &1.id) |> Enum.reject(&is_nil/1) |> MapSet.new()
    changed = Enum.count(draft, &row_changed?(saved, &1))
    removed = Enum.count(saved, &(not MapSet.member?(draft_ids, &1.id)))

    changed + removed
  end

  # A row added, or one whose saved metric it no longer matches.
  defp row_changed?(saved, row) do
    case Enum.find(saved, &(&1.id == row.id)) do
      nil -> true
      saved_row -> comparable(saved_row) != comparable(row)
    end
  end

  # "80" and "80.0" are the same threshold.
  defp comparable(row) do
    %{row | warning_threshold: parse_number(row.warning_threshold), alert_threshold: parse_number(row.alert_threshold)}
  end

  defp parse_number(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {number, ""} -> number
      _not_a_number -> value
    end
  end

  # The draft as metrics the preview can judge, or :error while a threshold
  # doesn't read as a number or a period is one a save would refuse.
  defp draft_metrics(draft) do
    Enum.reduce_while(draft, {:ok, []}, fn row, {:ok, acc} ->
      with warning when is_float(warning) <- parse_number(row.warning_threshold),
           alert when is_float(alert) <- parse_number(row.alert_threshold),
           true <- valid_period?(row.warning_period_seconds) and valid_period?(row.alert_period_seconds) do
        metric = %HealthProfileMetric{
          key: row.key,
          operator: row.operator,
          warning_threshold: warning,
          warning_period_seconds: row.warning_period_seconds,
          alert_threshold: alert,
          alert_period_seconds: row.alert_period_seconds
        }

        {:cont, {:ok, [metric | acc]}}
      else
        _not_a_number -> {:halt, :error}
      end
    end)
  end

  defp valid_period?(seconds), do: seconds in 60..HealthProfileMetric.max_period_seconds()

  defp row_attrs(row) do
    %{
      "id" => row.id,
      "key" => row.key,
      "featured" => row.featured,
      "operator" => to_string(row.operator),
      "warning_threshold" => row.warning_threshold,
      "warning_period_seconds" => row.warning_period_seconds,
      "alert_threshold" => row.alert_threshold,
      "alert_period_seconds" => row.alert_period_seconds
    }
  end

  # The fleet's history for each metric key, for the median and p95 beside
  # each metric and the suggested thresholds. The picker offers every key
  # reported, padded with the well-known nerves_hub_health defaults so a
  # fresh product isn't looking at an empty list.
  defp assign_observed(socket, product) do
    observed_stats = if socket.assigns.analytics?, do: Metrics.observed_stats(product.id), else: %{}

    reported_keys =
      (Metrics.default_metrics() ++ Map.keys(observed_stats))
      |> Enum.uniq()
      |> Enum.sort()

    socket
    |> assign(:observed_stats, observed_stats)
    |> assign(:reported_keys, reported_keys)
  end

  # Suggested thresholds for the direction the row points, or nil when the
  # history can't support one (see HealthProfiles.suggested_thresholds/1).
  defp suggestion(observed_stats, %{key: key, operator: operator}) do
    case HealthProfiles.suggested_thresholds(observed_stats[key]) do
      %{^operator => levels} -> levels
      nil -> nil
    end
  end

  # Offered only while the row's thresholds aren't already the suggestion.
  defp suggestion_to_offer(observed_stats, row) do
    case suggestion(observed_stats, row) do
      %{warning: warning, alert: alert} = suggestion ->
        if {parse_number(row.warning_threshold), parse_number(row.alert_threshold)} != {warning, alert},
          do: suggestion

      nil ->
        nil
    end
  end

  defp fleet_summary(observed_stats, key) do
    case observed_stats[key] do
      %{median: median, p95: p95} -> "fleet median #{Utils.nice_round(median)} · p95 #{Utils.nice_round(p95)}"
      _not_reported -> nil
    end
  end

  # The metrics the picker offers: those not in the draft yet.
  defp assign_add_options(socket) do
    %{draft: draft, reported_keys: reported_keys} = socket.assigns
    taken = MapSet.new(draft, & &1.key)

    reported = for key <- reported_keys, not MapSet.member?(taken, key), do: {key, key}
    options = if reported == [], do: [], else: [{"Reported by devices", reported}]

    assign(socket, :add_options, options)
  end

  defp period_options(seconds) do
    if List.keymember?(@period_options, seconds, 1),
      do: @period_options,
      else: @period_options ++ [{Utils.format_period(seconds), seconds}]
  end

  @doc "A profile's name: its platform, or Default."
  @spec profile_name(HealthProfile.t()) :: String.t()
  def profile_name(%{platform: nil}), do: "Default"
  def profile_name(%{platform: platform}), do: platform

  defp devices(1), do: "1 device"
  defp devices(count), do: "#{delimit(count)} devices"

  defp delimit(count), do: number_to_delimited(count, precision: 0)

  @doc ~s("1 unsaved change", "2 unsaved changes".)
  @spec changes(pos_integer()) :: String.t()
  def changes(1), do: "1 unsaved change"
  def changes(count), do: "#{count} unsaved changes"

  # The counts the impact card shows: today's, moved by what the edits would
  # change, once the preview has worked it out. Kept in assigns rather than
  # worked out in the template, so LiveView only re-sends the card when one
  # of them changes.
  defp assign_impact(socket) do
    %{health_counts: health_counts} = socket.assigns
    deltas = deltas(socket.assigns)

    shown =
      case deltas do
        nil -> health_counts
        deltas -> Map.new(health_counts, fn {status, count} -> {status, max(count + deltas[status], 0)} end)
      end

    assign(socket,
      shown_counts: shown,
      deltas: deltas,
      shown_total: shown.healthy + shown.warning + shown.unhealthy + shown.unknown
    )
  end

  defp deltas(%{unsaved: unsaved, saved_preview: %{} = saved, edited_preview: %{} = edited}) when unsaved > 0 do
    Map.new(saved, fn {status, count} -> {status, edited[status] - count} end)
  end

  defp deltas(_assigns), do: nil

  defp delta_label(nil, _status), do: nil

  defp delta_label(deltas, status) do
    case deltas[status] do
      delta when delta > 0 -> "+#{delimit(delta)}"
      delta when delta < 0 -> "−#{delimit(-delta)}"
      _none -> nil
    end
  end

  defp share(count, total) when total > 0, do: "width: #{count / total * 100}%"
  defp share(_count, _total), do: "width: 0%"

  @doc "A health profile or metric changeset's errors, as sentences naming each field."
  @spec error_messages(Ecto.Changeset.t()) :: [String.t()]
  def error_messages(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {key, value}, acc -> String.replace(acc, "%{#{key}}", to_string(value)) end)
    end)
    |> Enum.flat_map(fn {field, messages} -> Enum.map(messages, &"#{field_name(field)} #{&1}.") end)
  end

  defp field_name(:warning_threshold), do: "The warning level"
  defp field_name(:alert_threshold), do: "The alert level"
  defp field_name(:warning_period_seconds), do: "The warning period"
  defp field_name(:alert_period_seconds), do: "The alert period"
  defp field_name(:key), do: "This metric"
  defp field_name(field), do: field |> to_string() |> String.replace("_", " ") |> String.capitalize()

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assigns
      |> assign(:editable?, authorized?(:"product:update", assigns.current_scope))
      |> assign(:counting, Status.counting(assigns.product))

    ~H"""
    <div id={@id} class="@container flex flex-col gap-5 px-6 pt-5 pb-8 max-sm:gap-4 max-sm:px-4 max-sm:pt-3">
      <p
        :if={!@editable?}
        id="read-only-notice"
        class="flex items-center gap-2 rounded-card border border-line-default bg-surface-muted px-4 py-3 text-ui/4.5 text-content-body"
      >
        <span class="lucide-eye size-4 text-content-muted" aria-hidden="true"></span>
        <span>You can see these profiles, but your role in {@current_scope.org.name} can't change them.</span>
      </p>

      <div class="flex items-end justify-between gap-6">
        <div class="flex max-w-160 min-w-0 flex-col gap-1">
          <h2 id="profile-name" class={["text-section-title text-content-strong", @profile.platform && "font-mono"]}>
            {profile_name(@profile)}
          </h2>
          <p class="text-xs/4.5 text-content-body">
            <%= if @profile.platform do %>
              For the {devices(@device_count)} whose firmware reports the <span class="font-mono">{@profile.platform}</span> platform.
            <% else %>
              For the {devices(@device_count)} whose platform has no profile of its own.
            <% end %>
            A level is reached when a metric's median over its period gets to it.
            <span :if={@editable? && @unsaved > 0} id="unsaved-changes" class="font-medium text-warning-content">{changes(@unsaved)}</span>
          </p>
        </div>
        <div :if={@editable?} class="flex shrink-0 items-center gap-2 max-sm:hidden">
          <.button
            :if={@unsaved == 0 && @profile.platform}
            id="delete-profile"
            size="sm"
            phx-click="delete-profile"
            phx-target={@myself}
            data-confirm={"Delete the #{@profile.platform} profile? Its devices will use Default."}
          >
            <span class="lucide-trash size-3.5" aria-hidden="true"></span> Delete profile
          </.button>
          <.button :if={@unsaved > 0} id="discard" size="sm" phx-click="discard" phx-target={@myself}>Discard</.button>
          <.button id="save-profile" style="primary" size="sm" type="submit" form="profile-metrics">Save</.button>
        </div>
      </div>

      <section id="profile-impact" class="flex flex-col gap-2.5 rounded-card border border-line-default bg-surface-raised px-4 py-3.5">
        <div class="flex flex-wrap items-center justify-between gap-x-6 gap-y-2">
          <h3 class="flex items-center gap-2 text-ui/4.5 font-semibold text-content-strong">
            {if @unsaved > 0, do: "If you save", else: "Right now"}
            <span
              :if={@unsaved > 0 && is_nil(@deltas) && (@previewing? || @saved_previewing?)}
              class="lucide-loader-circle size-3.5 animate-spin text-content-faint"
              title="Working out what the changes would do"
              aria-hidden="true"
            ></span>
          </h3>
          <div class="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-content-body">
            <.impact_legend id_prefix="impact" shown={@shown_counts} deltas={@deltas} />
          </div>
        </div>
        <div :if={@shown_total > 0} class="flex h-1.5 gap-0.5 overflow-hidden rounded-full">
          <div :if={@shown_counts.healthy > 0} class="bg-success" style={share(@shown_counts.healthy, @shown_total)}></div>
          <div :if={@shown_counts.warning > 0} class="bg-warning" style={share(@shown_counts.warning, @shown_total)}></div>
          <div :if={@shown_counts.unhealthy > 0} class="bg-alert" style={share(@shown_counts.unhealthy, @shown_total)}></div>
          <div :if={@shown_counts.unknown > 0} class="bg-line-strong" style={share(@shown_counts.unknown, @shown_total)}></div>
        </div>
        <p :if={@shown_total == 0} class="text-ui text-content-muted">No devices use this profile yet.</p>
      </section>

      <form
        id="profile-metrics"
        phx-change="edit"
        phx-submit="save"
        phx-target={@myself}
        class="@container flex flex-col overflow-clip rounded-card border border-line-default bg-surface-raised"
      >
        <div class="flex items-center justify-between border-b border-line-default px-4 py-3 @3xl:hidden">
          <h3 class="text-ui/4.5 font-semibold text-content-strong">Metrics</h3>
          <span class="text-xs text-content-muted">{length(@draft)} · {Enum.count(@draft, & &1.featured)} featured</span>
        </div>

        <div class="grid h-9 grid-cols-[minmax(0,1fr)_11.25rem_11.25rem_4rem_1.5rem] items-center gap-x-4 border-b border-line-default bg-surface-muted/40 px-4 text-label text-content-muted uppercase @max-3xl:hidden">
          <span>Metric</span>
          <span class="flex items-center gap-1.5"><span class="size-1.5 rounded-full bg-warning"></span>Warning level</span>
          <span class="flex items-center gap-1.5"><span class="size-1.5 rounded-full bg-alert"></span>Alert level</span>
          <span class="text-center">Featured</span>
          <span class="sr-only">Remove</span>
        </div>

        <p :if={@draft == []} class="border-b border-line-subtle px-4 py-6 text-ui text-content-muted">
          This profile has no metrics, so its devices' health is always unknown.
        </p>

        <div
          :for={{row, index} <- Enum.with_index(@draft)}
          id={"metric-#{row.key}"}
          class={[
            "grid grid-cols-[minmax(0,1fr)_11.25rem_11.25rem_4rem_1.5rem] items-center gap-x-4 gap-y-2.5 border-b border-line-subtle px-4 py-2.5",
            "@max-3xl:grid-cols-[minmax(0,1fr)_2rem_2rem] @max-3xl:gap-x-2 @max-3xl:py-3.5",
            cond do
              @errors[index] -> "bg-alert-soft"
              row_changed?(@saved, row) -> "bg-warning-soft/40"
              true -> nil
            end
          ]}
        >
          <div class="flex min-w-0 flex-col gap-0.5">
            <div class="flex items-center gap-2">
              <%= cond do %>
                <% label = @custom_labels[row.key] -> %>
                  <span class="truncate text-ui/4.5 font-medium text-content-strong">{label}</span>
                  <span class="truncate font-mono text-xs/4 text-content-muted">{row.key}</span>
                <% true -> %>
                  <span class="truncate font-mono text-ui/4.5 text-content-strong">{row.key}</span>
              <% end %>
              <span :if={is_nil(row.id)} class="rounded bg-primary/10 px-1.5 py-0.5 text-xs/4 text-primary">new</span>
            </div>
            <div class="flex flex-wrap items-center gap-x-1 text-xs/4 text-content-muted">
              <%= cond do %>
                <% summary = fleet_summary(@observed_stats, row.key) -> %>
                  <span>{summary}</span>
                <% @analytics? -> %>
                  <span>No readings yet</span>
                <% true -> %>
              <% end %>
              <%= if open = row.id && @open_counts[row.key] do %>
                <span :if={fleet_summary(@observed_stats, row.key) || @analytics?} aria-hidden="true">·</span>
                <span id={"metric-#{row.key}-open"} class="text-content-body">{delimit(open)} open</span>
              <% end %>
              <%= if suggestion = @editable? && suggestion_to_offer(@observed_stats, row) do %>
                <span :if={fleet_summary(@observed_stats, row.key)} aria-hidden="true">·</span>
                <button
                  type="button"
                  phx-click="use-suggested"
                  phx-value-index={index}
                  phx-target={@myself}
                  title="Unusual for this fleet: Tukey's fences over at least a week of its readings"
                  class="cursor-pointer font-medium text-primary hover:text-primary-hover @max-3xl:basis-full @max-3xl:text-left"
                >
                  Use suggested {Utils.format_number(suggestion.warning)} / {Utils.format_number(suggestion.alert)}
                </button>
              <% end %>
            </div>
            <p :for={message <- @errors[index] || []} class="text-xs/4.5 text-alert-content">{message}</p>
          </div>

          <div class="@max-3xl:col-span-3 @max-3xl:row-start-2">
            <.level_fields index={index} level="warning" row={row} disabled={!@editable?} target={@myself} />
          </div>
          <div class="@max-3xl:col-span-3 @max-3xl:row-start-3">
            <.level_fields index={index} level="alert" row={row} disabled={!@editable?} target={@myself} />
          </div>

          <div class="flex justify-center @max-3xl:col-start-2 @max-3xl:row-start-1 @max-3xl:self-start">
            <button
              type="button"
              phx-click="toggle-featured"
              phx-value-index={index}
              phx-target={@myself}
              disabled={!@editable?}
              aria-pressed={to_string(row.featured)}
              aria-label={"Feature #{row.key}"}
              title={
                if row.featured,
                  do: "Featured: it has a tile at the top of the device page",
                  else: "Feature it: give it a tile at the top of the device page"
              }
              class="flex size-8 cursor-pointer items-center justify-center rounded hover:bg-surface-muted disabled:cursor-default disabled:hover:bg-transparent"
            >
              <span
                class={[
                  "size-4",
                  if(row.featured, do: "lucide-star--fill text-primary", else: "lucide-star text-content-faint")
                ]}
                aria-hidden="true"
              ></span>
            </button>
          </div>

          <div class="flex justify-center @max-3xl:col-start-3 @max-3xl:row-start-1 @max-3xl:self-start">
            <button
              :if={@editable?}
              type="button"
              phx-click="remove-metric"
              phx-value-index={index}
              phx-target={@myself}
              aria-label={"Remove #{row.key}"}
              title="Remove it from this profile"
              class="flex size-6 cursor-pointer items-center justify-center rounded text-content-faint hover:bg-surface-muted hover:text-content-strong @max-3xl:size-8"
            >
              <span class="lucide-x size-3.5" aria-hidden="true"></span>
            </button>
          </div>
        </div>

        <div :if={@editable? && @add_options != []} class="flex items-center gap-2 px-4 py-2.5 @max-3xl:flex-col @max-3xl:items-stretch">
          <label class="relative flex h-7.5 w-70 items-center gap-1.5 rounded border border-dashed border-line-dashed px-2.5 text-ui text-content-muted hover:border-line-strong hover:text-content-strong @max-3xl:h-9 @max-3xl:w-full @max-3xl:justify-center">
            <span class="lucide-plus size-3.5" aria-hidden="true"></span>
            <span>Add a metric…</span>
            <select name="add_key" aria-label="Add a metric" class="absolute inset-0 cursor-pointer opacity-0">
              <option value="">Add a metric…</option>
              {Phoenix.HTML.Form.options_for_select(@add_options, nil)}
            </select>
          </label>
          <span class="text-xs text-content-faint @max-3xl:hidden">Any metric your devices report</span>
        </div>
      </form>

      <div class="grid grid-cols-2 gap-4 @max-3xl:grid-cols-1">
        <section id="counts-toward-health" class="flex flex-col gap-2 rounded-card border border-line-default bg-surface-raised px-4 py-3.5">
          <h3 class="text-ui/4.5 font-semibold text-content-strong">Counts toward health</h3>
          <p class="flex flex-wrap items-center gap-x-2 gap-y-1 text-ui/4.5 text-content-body">
            <.level_chip level={@counting.threshold_warning} /> at its warning level, <.level_chip level={@counting.threshold_alert} /> at its alert level
          </p>
          <.link patch={@health_status_path} class="self-start text-xs font-medium text-primary hover:text-primary-hover">
            Change in Health status →
          </.link>
        </section>
        <section class="flex flex-col gap-2 rounded-card border border-line-default bg-surface-raised px-4 py-3.5">
          <h3 class="flex items-center gap-1.5 text-ui/4.5 font-semibold text-content-strong">
            <span class="lucide-star--fill size-3.5 text-primary" aria-hidden="true"></span> Featured metrics
          </h3>
          <p class="text-ui/4.5 text-content-body">
            Get a tile at the top of the device page. A device uses its platform's profile if there is one, and Default otherwise.
          </p>
        </section>
      </div>

      <div :if={@profile.platform && @editable?} class="sm:hidden">
        <.button
          id="delete-profile-phone"
          class="w-full"
          phx-click="delete-profile"
          phx-target={@myself}
          data-confirm={"Delete the #{@profile.platform} profile? Its devices will use Default."}
        >
          <span class="lucide-trash size-4" aria-hidden="true"></span> Delete the {@profile.platform} profile
        </.button>
      </div>

      <%!-- On a phone the save buttons stay in reach at the bottom while there's something to save. --%>
      <div
        :if={@unsaved > 0 && @editable?}
        id="save-bar"
        class="sticky bottom-0 -mx-4 -mb-8 flex items-center justify-between gap-3 border-t border-line-default bg-surface-raised px-4 py-3 sm:hidden"
      >
        <span class="text-ui text-warning-content">{changes(@unsaved)}</span>
        <div class="flex gap-2">
          <.button phx-click="discard" phx-target={@myself}>Discard</.button>
          <.button style="primary" type="submit" form="profile-metrics">Save</.button>
        </div>
      </div>
    </div>
    """
  end

  attr(:id_prefix, :string, required: true)
  attr(:shown, :map, required: true)
  attr(:deltas, :map, default: nil)

  defp impact_legend(assigns) do
    ~H"""
    <span :for={{status, label, dot} <- legend_entries(@shown)} id={"#{@id_prefix}-#{status}"} class="flex items-center gap-1.5">
      <span class={["size-1.5 rounded-full", dot]}></span>
      <span>{delimit(@shown[status])} {label}</span>
      <span :if={delta_label(@deltas, status)} class="font-medium text-warning-content">{delta_label(@deltas, status)}</span>
    </span>
    """
  end

  # Devices with no health yet are listed only when there are some.
  defp legend_entries(shown) do
    [
      {:healthy, "healthy", "bg-success"},
      {:warning, "warning", "bg-warning"},
      {:unhealthy, "unhealthy", "bg-alert"},
      {:unknown, "no data", "bg-line-strong"}
    ]
    |> Enum.reject(fn {status, _label, _dot} -> status == :unknown and shown.unknown == 0 end)
  end

  attr(:level, :atom, required: true, values: [:warning, :unhealthy])

  # What a level counts as toward health, as the status badges name it.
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

  attr(:index, :integer, required: true)
  attr(:level, :string, required: true, values: ["warning", "alert"])
  attr(:row, :map, required: true)
  attr(:disabled, :boolean, required: true)
  attr(:target, :any, required: true)

  # One level's threshold and period. The operator sits inside the threshold
  # field and flips on click: `≥` when a high reading is the problem, `≤`
  # when a low one is (a frame rate goes bad low).
  defp level_fields(assigns) do
    ~H"""
    <div class="flex min-w-0 items-center gap-1.5">
      <span class="flex w-24 shrink-0 items-center gap-2 text-ui text-content-body @3xl:hidden">
        <span class={["size-1.5 rounded-full", if(@level == "warning", do: "bg-warning", else: "bg-alert")]}></span>
        {if @level == "warning", do: "Warning", else: "Alert"}
      </span>
      <div class="flex h-7 w-18 shrink-0 items-center gap-1 rounded border border-line-control bg-surface-raised px-2 focus-within:border-primary focus-within:ring-2 focus-within:ring-notice-soft @max-3xl:h-9 @max-3xl:w-24">
        <button
          type="button"
          phx-click="flip-operator"
          phx-value-index={@index}
          phx-target={@target}
          disabled={@disabled}
          title={
            if @row.operator == :lte,
              do: "Reached at or below these levels. Click to flip.",
              else: "Reached at or above these levels. Click to flip."
          }
          class="flex h-full shrink-0 cursor-pointer items-center font-mono text-xs text-content-faint hover:text-content-strong disabled:cursor-default disabled:hover:text-content-faint"
        >
          {if @row.operator == :lte, do: "≤", else: "≥"}
        </button>
        <input
          type="text"
          inputmode="decimal"
          name={"metrics[#{@index}][#{@level}_threshold]"}
          value={Map.fetch!(@row, :"#{@level}_threshold")}
          disabled={@disabled}
          phx-debounce="300"
          aria-label={"#{@row.key} #{@level} level"}
          class="size-full min-w-0 border-0 bg-transparent p-0 font-mono text-xs text-content-strong focus:ring-0 disabled:text-content-muted"
        />
      </div>
      <span class="shrink-0 text-xs text-content-faint">for</span>
      <select
        name={"metrics[#{@index}][#{@level}_period_seconds]"}
        disabled={@disabled}
        aria-label={"#{@row.key} #{@level} period"}
        class="h-7 w-18 shrink-0 rounded border border-line-control bg-surface-raised py-0 pr-6 pl-2 font-mono text-xs text-content-strong focus:border-primary focus:ring-0 disabled:text-content-muted @max-3xl:h-9 @max-3xl:w-auto @max-3xl:flex-1"
      >
        {Phoenix.HTML.Form.options_for_select(period_options(Map.fetch!(@row, :"#{@level}_period_seconds")), Map.fetch!(@row, :"#{@level}_period_seconds"))}
      </select>
    </div>
    """
  end
end
