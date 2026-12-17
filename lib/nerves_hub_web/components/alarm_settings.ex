defmodule NervesHubWeb.Components.AlarmSettings do
  @moduledoc """
  The Health signals page's settings for alarms: what each alarm a device
  raises counts as toward its health, or that it's ignored, by rules for a
  name or the start of names, and how soon its detection confirms and ends
  (`NervesHub.HealthDetections.AlarmSettings`).

  Edited as a draft and saved whole (`HealthDetections.save_alarms/3`) by a
  member with `product:update`; anyone else who sees the page reads it. The
  built-in rules (`AlarmSettings.built_in_rules/0`) are listed after the
  product's own, marked Built in, and can be changed but not removed.

  For a member who sees every device, beside each rule is how many devices
  raised a name it covers in the last 30 days, or for a rule that ignores
  them, how many have one raised now, since ignored alarms open no
  detection. A rule the draft starts ignoring says how many open
  detections saving ends. Under the minutes is how many devices last week's
  alarms would have made Warning or Unhealthy under the draft's rules
  (`NervesHub.HealthDetections.AlarmStats`). The names raised, those raised
  now and the open detections by name are read once as the section opens,
  and the counts again in a task as the rules change.
  """

  use NervesHubWeb, :live_component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]

  alias NervesHub.Accounts.Scope
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.AlarmDetector
  alias NervesHub.HealthDetections.AlarmRule
  alias NervesHub.HealthDetections.AlarmSettings, as: Settings
  alias NervesHub.HealthDetections.AlarmStats
  alias Phoenix.LiveView.JS

  @minutes [:confirm_minutes, :clear_minutes]

  # What the default can count as, and what a rule can do.
  @levels ~w(unhealthy warning none)
  @choices @levels ++ ["ignore"]

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    product = assigns.product
    settings = HealthDetections.alarm_settings(product)
    socket = assign(socket, Map.take(assigns, [:id, :current_scope, :product, :time_zone, :health_status_path]))

    cond do
      !socket.assigns[:loaded?] ->
        socket
        |> assign(:loaded?, true)
        |> assign(:sees_every_device?, not Scope.devices_limited?(socket.assigns.current_scope))
        |> assign(:adding, nil)
        |> assign(:raised, nil)
        |> assign(:raised_now, [])
        |> assign(:open_by_name, %{})
        |> assign(:rule_devices, nil)
        |> assign(:raising, nil)
        |> assign(:last_week, nil)
        |> reset_draft(settings)
        |> start_raised()
        |> ok()

      # Saved elsewhere while this was open, with nothing changed here: show
      # what was saved.
      settings != socket.assigns.saved and changes(socket.assigns) == [] ->
        socket
        |> reset_draft(settings)
        |> start_counts()
        |> ok()

      true ->
        ok(socket)
    end
  end

  defp reset_draft(socket, %Settings{} = saved) do
    socket
    |> assign(:saved, saved)
    |> assign(:draft, draft(saved))
    |> assign(:errors, %{})
  end

  # The draft's rules are every one that applies, built-ins last, each with
  # its choice as the select gives it.
  defp draft(%Settings{} = settings) do
    %{
      default: Atom.to_string(settings.default),
      confirm_minutes: to_string(settings.confirm_minutes),
      clear_minutes: to_string(settings.clear_minutes),
      rules:
        settings
        |> Settings.rules()
        |> Enum.map(
          &%{
            pattern: &1.pattern,
            counts_as: Atom.to_string(AlarmRule.choice(&1)),
            built_in?: Settings.built_in(&1.pattern) != nil
          }
        )
        |> Enum.sort_by(& &1.built_in?)
    }
  end

  ## Events

  @impl Phoenix.LiveComponent
  @decorate requires_permission(:"product:update")
  def handle_event("change", %{"alarms" => params}, %{assigns: %{draft: draft}} = socket) do
    rules =
      case params do
        %{"rules" => rules} when is_map(rules) -> changed_rules(draft.rules, rules)
        _no_rules -> draft.rules
      end

    draft = %{
      draft
      | default: level(params["default"], draft.default),
        confirm_minutes: Map.get(params, "confirm_minutes", draft.confirm_minutes),
        clear_minutes: Map.get(params, "clear_minutes", draft.clear_minutes),
        rules: rules
    }

    socket
    |> put_draft(draft)
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("change", _params, socket), do: noreply(socket)

  @decorate requires_permission(:"product:update")
  def handle_event("remove-rule", %{"index" => index}, %{assigns: %{draft: draft}} = socket) do
    case Integer.parse(index) do
      {index, ""} when index >= 0 and index < length(draft.rules) ->
        rule = Enum.at(draft.rules, index)
        rules = if rule.built_in?, do: draft.rules, else: List.delete_at(draft.rules, index)

        socket
        |> put_draft(%{draft | rules: rules})
        |> noreply()

      _not_an_index ->
        noreply(socket)
    end
  end

  @decorate requires_permission(:"product:update")
  def handle_event("start-adding", _params, socket) do
    socket
    |> assign(:adding, %{pattern: "", counts_as: "warning", error: nil})
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("cancel-adding", _params, socket) do
    socket
    |> assign(:adding, nil)
    |> noreply()
  end

  @decorate requires_permission(:"product:update")
  def handle_event("change-adding", %{"rule" => params}, socket) do
    socket
    |> assign(:adding, %{
      pattern: params["pattern"] || "",
      counts_as: choice(params["counts_as"], "warning"),
      error: nil
    })
    |> noreply()
  end

  @decorate requires_permission(:"product:update")
  def handle_event("add-rule", %{"rule" => params}, %{assigns: %{draft: draft}} = socket) do
    pattern = String.trim(params["pattern"] || "")
    counts_as = choice(params["counts_as"], "warning")

    case adding_error(pattern, draft.rules) do
      nil ->
        # Before the built-ins, which stay last.
        {own, built_in} = Enum.split_with(draft.rules, &(!&1.built_in?))
        rules = own ++ [%{pattern: pattern, counts_as: counts_as, built_in?: false}] ++ built_in

        socket
        |> assign(:adding, nil)
        |> put_draft(%{draft | rules: rules})
        |> noreply()

      error ->
        socket
        |> assign(:adding, %{pattern: pattern, counts_as: counts_as, error: error})
        |> noreply()
    end
  end

  @decorate requires_membership()
  def handle_event("discard", _params, socket) do
    socket
    |> assign(:adding, nil)
    |> reset_draft(socket.assigns.saved)
    |> start_counts()
    |> noreply()
  end

  @decorate requires_permission(:"product:update")
  def handle_event("save", _params, %{assigns: assigns} = socket) do
    if assigns.errors != %{} or changes(assigns) == [] do
      noreply(socket)
    else
      save(socket)
    end
  end

  defp save(%{assigns: %{product: product, draft: draft}} = socket) do
    case HealthDetections.save_alarms(product, attrs(draft), socket.assigns.current_scope.user) do
      {:ok, product} ->
        send(self(), {__MODULE__, :saved, product})

        socket
        |> assign(:product, product)
        |> assign(:adding, nil)
        |> reset_draft(HealthDetections.alarm_settings(product))
        |> start_counts()
        |> noreply()

      {:error, _error} ->
        send(
          self(),
          {__MODULE__, :flash, :error, "These alarm settings couldn't be saved. Check each is in its range."}
        )

        noreply(socket)
    end
  end

  defp put_draft(socket, draft) do
    socket
    |> assign(:draft, draft)
    |> assign(:errors, errors(socket.assigns.saved, draft))
    |> start_counts()
  end

  # The rules as the form has them now: what each one counts as, by its
  # place in the list. A rule's name can't be edited, only removed.
  defp changed_rules(rules, params) do
    rules
    |> Enum.with_index()
    |> Enum.map(fn {rule, index} ->
      case params[Integer.to_string(index)] do
        %{"counts_as" => counts_as} -> %{rule | counts_as: choice(counts_as, rule.counts_as)}
        _unchanged -> rule
      end
    end)
  end

  defp level(value, _fallback) when value in @levels, do: value
  defp level(_value, fallback), do: fallback

  defp choice(value, _fallback) when value in @choices, do: value
  defp choice(_value, fallback), do: fallback

  defp adding_error("", _rules), do: "Name an alarm, or the start of one ending in *."
  defp adding_error("*", _rules), do: "Put the start of a name before the *."

  defp adding_error(pattern, rules) do
    cond do
      length(String.codepoints(pattern)) > AlarmRule.max_length() -> "That's longer than an alarm's name can be."
      Enum.any?(rules, &(&1.pattern == pattern)) -> "There's a rule for that already."
      own_count(rules) >= Settings.max_rules() -> "A product can have at most #{Settings.max_rules()} rules."
      true -> nil
    end
  end

  # The rules of the product's own, which `Settings.max_rules/0` limits.
  defp own_count(rules), do: Enum.count(rules, &(!&1.built_in?))

  ## The draft

  # A built-in left as it is goes as a rule too, which the changeset drops.
  defp attrs(draft) do
    %{
      default: draft.default,
      confirm_minutes: draft.confirm_minutes,
      clear_minutes: draft.clear_minutes,
      rules: Enum.map(draft.rules, &%{pattern: &1.pattern, counts_as: &1.counts_as})
    }
  end

  # What the draft changes, one entry for each field and each rule added,
  # removed or counting as something else.
  defp changes(%{saved: saved, draft: draft}) do
    was = draft(saved)
    saved_rules = Map.new(was.rules, &{&1.pattern, &1.counts_as})
    draft_rules = Map.new(draft.rules, &{&1.pattern, &1.counts_as})

    fields = for field <- [:default | @minutes], was[field] != draft[field], do: field
    removed = for {pattern, _level} <- saved_rules, !Map.has_key?(draft_rules, pattern), do: {:removed, pattern}

    changed =
      for {pattern, level} <- draft_rules, Map.get(saved_rules, pattern) != level, do: {:rule, pattern}

    fields ++ removed ++ changed
  end

  # What's wrong with each of the minutes, by field.
  defp errors(saved, draft) do
    case settings(saved, draft) do
      {:ok, _settings} ->
        %{}

      {:error, changeset} ->
        Map.new(changeset.errors, fn {field, {message, opts}} -> {field, error_text(message, opts)} end)
    end
  end

  defp settings(saved, draft) do
    saved
    |> Settings.changeset(attrs(draft))
    |> Ecto.Changeset.apply_action(:validate)
  end

  defp error_text(message, opts) do
    Enum.reduce(opts, message, fn {key, value}, text -> String.replace(text, "%{#{key}}", to_string(value)) end)
  end

  ## The counts

  # The names raised in the last 30 days, those raised now and the open
  # detections by name, once, then the counts for the draft.
  defp start_raised(%{assigns: %{sees_every_device?: false}} = socket), do: socket

  defp start_raised(%{assigns: %{product: product}} = socket) do
    since = DateTime.add(DateTime.utc_now(), -30, :day)

    start_async(socket, :raised, fn ->
      %{
        raised: AlarmStats.raised(product, since),
        raised_now: AlarmStats.raised_now(product),
        open_by_name: AlarmStats.open_by_name(product)
      }
    end)
  end

  @impl Phoenix.LiveComponent
  def handle_async(:raised, {:ok, read}, socket) do
    socket
    |> assign(read)
    |> start_counts()
    |> noreply()
  end

  def handle_async(:raised, _failed, socket) do
    socket
    |> assign(:raised, :failed)
    |> assign(:rule_devices, :failed)
    |> assign(:raising, :failed)
    |> assign(:last_week, :failed)
    |> noreply()
  end

  def handle_async(:counts, {:ok, {draft, counts}}, socket) do
    # A result for a draft that has changed since is dropped.
    if draft == socket.assigns.draft do
      socket
      |> assign(:rule_devices, counts.rule_devices)
      |> assign(:raising, counts.raising)
      |> assign(:last_week, counts.last_week)
      |> noreply()
    else
      noreply(socket)
    end
  end

  def handle_async(:counts, _failed, socket) do
    socket
    |> assign(:rule_devices, :failed)
    |> assign(:raising, :failed)
    |> assign(:last_week, :failed)
    |> noreply()
  end

  # How many devices raised the names each rule covers, and have them raised
  # now, and last week run through the draft's rules and the saved ones,
  # read again in a task as the rules change.
  defp start_counts(%{assigns: %{raised: raised}} = socket) when not is_list(raised), do: socket

  defp start_counts(%{assigns: assigns} = socket) do
    case settings(assigns.saved, assigns.draft) do
      {:ok, draft_settings} ->
        %{product: product, saved: saved, draft: draft, raised: raised, raised_now: raised_now} = assigns
        groups = rule_groups(draft_settings, Enum.map(raised, &elem(&1, 0)))
        now_groups = rule_groups(draft_settings, Enum.map(raised_now, &elem(&1, 0)))
        now = DateTime.truncate(DateTime.utc_now(), :second)

        socket
        |> assign(:rule_devices, if(is_map(assigns.rule_devices), do: assigns.rule_devices, else: :loading))
        |> assign(:raising, if(is_map(assigns.raising), do: assigns.raising, else: :loading))
        |> assign(:last_week, :loading)
        |> start_async(:counts, fn ->
          {draft,
           %{
             rule_devices: AlarmStats.devices(product, DateTime.add(now, -30, :day), groups),
             raising: AlarmStats.raising(product, now_groups),
             last_week: %{
               until: now,
               figures: AlarmStats.last_week(product, [saved, draft_settings], now)
             }
           }}
        end)

      {:error, _changeset} ->
        socket
    end
  end

  # The names each rule covers, by its pattern, built-ins included, and
  # `:default` for those no rule matches.
  defp rule_groups(%Settings{} = settings, names) do
    empty = Map.new([:default | Enum.map(Settings.rules(settings), & &1.pattern)], &{&1, []})

    Enum.reduce(names, empty, fn name, groups ->
      group =
        case Settings.rule_for(settings, name) do
          %AlarmRule{pattern: pattern} -> pattern
          nil -> :default
        end

      Map.update!(groups, group, &[name | &1])
    end)
  end

  ## Drawing

  @impl Phoenix.LiveComponent
  def render(assigns) do
    draft_settings =
      case settings(assigns.saved, assigns.draft) do
        {:ok, settings} -> settings
        {:error, _changeset} -> nil
      end

    names = if is_list(assigns.raised), do: Enum.map(assigns.raised, &elem(&1, 0)), else: []
    now_names = Enum.map(assigns.raised_now, &elem(&1, 0))

    assigns =
      assigns
      |> assign(:editable?, authorized?(:"product:update", assigns.current_scope))
      |> assign(:changes, changes(assigns))
      |> assign(:defaults, %Settings{})
      |> assign(:covered, if(draft_settings, do: rule_groups(draft_settings, names), else: %{}))
      |> assign(:covered_now, if(draft_settings, do: rule_groups(draft_settings, now_names), else: %{}))
      |> assign(:ending, ending(assigns.saved, draft_settings, assigns.open_by_name))
      |> assign(:saved_levels, Map.new(draft(assigns.saved).rules, &{&1.pattern, &1.counts_as}))
      |> assign(
        :suggestions,
        Enum.reject(Enum.uniq(names ++ now_names), fn name -> Enum.any?(assigns.draft.rules, &(&1.pattern == name)) end)
      )

    ~H"""
    <div id={@id} class="flex flex-col gap-4 px-6 pt-5 pb-8 max-sm:px-4 max-sm:pt-3">
      <div class="flex flex-wrap items-start justify-between gap-x-6 gap-y-3">
        <div class="flex min-w-0 flex-col gap-1">
          <h2 class="text-section-title text-content-strong">Alarms</h2>
          <p class="text-xs/4.5 text-content-body">
            Keeps each alarm a device raises as a detection, unless it’s ignored, and says what it counts as.
            <span :if={@editable? && @changes != []} id="alarms-unsaved" class="font-medium text-warning-content">
              {count_noun(length(@changes), "unsaved change", "unsaved changes")}
            </span>
          </p>
        </div>
        <div :if={@editable?} class="flex shrink-0 gap-2">
          <.button size="sm" phx-click="discard" phx-target={@myself} disabled={@changes == []}>Discard</.button>
          <.button id="alarms-save" style="primary" size="sm" phx-click="save" phx-target={@myself} disabled={@changes == [] or @errors != %{}}>
            Save
          </.button>
        </div>
      </div>

      <section id="alarm-rules" class="overflow-hidden rounded-card border border-line-default bg-surface-raised">
        <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1 border-b border-line-default px-5 py-3">
          <h3 class="text-group-title text-content-strong">What each alarm counts as</h3>
          <span class="text-xs text-content-muted">An exact name wins over a prefix, and a longer prefix over a shorter one</span>
        </div>

        <form id="alarm-rules-form" phx-change="change" phx-submit="save" phx-target={@myself}>
          <div class="grid h-8 grid-cols-[minmax(0,1fr)_14rem_11rem_1.5rem] items-center gap-4 border-b border-line-subtle bg-surface-muted px-5 text-label text-content-muted uppercase max-md:hidden">
            <span>Alarm</span>
            <span>Counts as, once confirmed</span>
            <span>{if @sees_every_device?, do: "Raised in the last 30 days"}</span>
            <span></span>
          </div>

          <div
            :for={{rule, index} <- Enum.with_index(@draft.rules)}
            id={"alarm-rule-#{index}"}
            class={[
              "grid grid-cols-[minmax(0,1fr)_14rem_11rem_1.5rem] items-center gap-4 border-b border-line-subtle px-5 py-2.5 max-md:grid-cols-[minmax(0,1fr)_auto] max-md:gap-y-2",
              Map.get(@saved_levels, rule.pattern) != rule.counts_as && "bg-warning-soft/40"
            ]}
          >
            <div class="flex min-w-0 flex-col gap-0.5">
              <span class="flex min-w-0 items-center gap-2">
                <span class="truncate font-mono text-ui/4.5 font-semibold text-content-strong" title={rule.pattern}>{rule.pattern}</span>
                <span
                  :if={rule.built_in?}
                  id={"alarm-rule-#{index}-built-in"}
                  class="shrink-0 rounded-xs border border-line-default bg-surface-muted px-1.25 py-px text-2xs/3.5 font-medium text-content-muted"
                >
                  Built in
                </span>
              </span>
              <span class={
                [
                  "text-2xs/4 text-content-muted",
                  # What saving ends wraps rather than being cut off.
                  if(@sees_every_device? && Map.get(@ending, rule.pattern, 0) > 0, do: "text-pretty", else: "truncate")
                ]
              }>
                <%= case {rule.built_in?, rule_prefix(rule)} do %>
                  <% {true, _prefix} -> %>
                    {built_in_note(rule.pattern)}
                  <% {false, nil} -> %>
                    this name
                  <% {false, prefix} -> %>
                    every other name starting <span class="font-mono">{prefix}</span>{if @sees_every_device?, do: covered_note(rule, @covered, @covered_now)}
                <% end %>
                <span :if={@sees_every_device? && Map.get(@ending, rule.pattern, 0) > 0} id={"alarm-rule-#{index}-ending"}> · <span class="font-medium text-warning-content">{ending_note(
                  Map.get(@ending, rule.pattern)
                )}</span></span>
              </span>
            </div>
            <div class="flex items-center gap-2 max-md:order-last max-md:col-span-2">
              <.level_select
                id={"alarm-rule-#{index}-level"}
                name={"alarms[rules][#{index}][counts_as]"}
                value={rule.counts_as}
                editable?={@editable?}
                ignore?={true}
              />
              <span :if={was_level(@saved_levels, rule)} class="text-xs whitespace-nowrap text-warning-content">{was_level(@saved_levels, rule)}</span>
            </div>
            <span class="text-xs text-content-body max-md:hidden">
              <%= if @sees_every_device? do %>
                <.rule_devices :if={rule.counts_as != "ignore"} devices={@rule_devices} group={rule.pattern} />
                <.rule_devices :if={rule.counts_as == "ignore"} devices={@raising} group={rule.pattern} raised_now?={true} />
              <% end %>
            </span>
            <span :if={rule.built_in? || !@editable?}></span>
            <button
              :if={@editable? && !rule.built_in?}
              type="button"
              id={"alarm-rule-#{index}-remove"}
              phx-click="remove-rule"
              phx-value-index={index}
              phx-target={@myself}
              aria-label={"Remove the rule for #{rule.pattern}"}
              class="flex size-6 cursor-pointer items-center justify-center rounded text-content-faint hover:bg-surface-muted hover:text-content-strong"
            >
              <span class="lucide-x size-3.5" aria-hidden="true"></span>
            </button>
          </div>

          <div
            id="alarm-rule-default"
            class={[
              "grid grid-cols-[minmax(0,1fr)_14rem_11rem_1.5rem] items-center gap-4 border-b border-line-subtle px-5 py-2.5 max-md:grid-cols-[minmax(0,1fr)_auto] max-md:gap-y-2",
              Atom.to_string(@saved.default) != @draft.default && "bg-warning-soft/40"
            ]}
          >
            <div class="flex min-w-0 flex-col gap-0.5">
              <span class="text-ui/4.5 font-semibold text-content-strong">Any other alarm</span>
              <span class="truncate text-2xs/4 text-content-muted">{default_note(@covered, @sees_every_device?)}</span>
            </div>
            <div class="flex items-center gap-2 max-md:order-last max-md:col-span-2">
              <.level_select id="alarm-rule-default-level" name="alarms[default]" value={@draft.default} editable?={@editable?} />
              <span :if={Atom.to_string(@saved.default) != @draft.default} class="text-xs whitespace-nowrap text-warning-content">
                was {level_word(Atom.to_string(@saved.default))}
              </span>
            </div>
            <span class="text-xs text-content-body max-md:hidden">
              <.rule_devices :if={@sees_every_device?} devices={@rule_devices} group={:default} />
            </span>
            <span></span>
          </div>
        </form>

        <div :if={@editable? && !@adding} class="flex flex-wrap items-center gap-x-3 gap-y-1.5 px-5 py-3">
          <.button
            id="alarm-rule-add"
            size="sm"
            phx-click="start-adding"
            phx-target={@myself}
            disabled={own_count(@draft.rules) >= Settings.max_rules()}
          >
            <span class="lucide-plus size-3.5" aria-hidden="true"></span> Add a rule
          </.button>
          <span class="text-xs text-content-muted">
            <%= if own_count(@draft.rules) >= Settings.max_rules() do %>
              A product can have at most {Settings.max_rules()} rules.
            <% else %>
              Pick a name raised in the last 30 days, or type the start of one and end it with <span class="font-mono">*</span>
            <% end %>
          </span>
        </div>

        <form
          :if={@editable? && @adding}
          id="alarm-rule-new"
          phx-change="change-adding"
          phx-submit="add-rule"
          phx-target={@myself}
          class="flex flex-col gap-1.5 bg-surface-muted px-5 py-3"
        >
          <div class="flex flex-wrap items-center gap-2">
            <input
              type="text"
              id="alarm-rule-new-pattern"
              name="rule[pattern]"
              value={@adding.pattern}
              list="alarm-rule-names"
              placeholder="SoilProbe.BatteryLow, or SoilProbe.*"
              autocomplete="off"
              phx-mounted={JS.focus()}
              aria-invalid={if @adding.error, do: "true"}
              class="h-7 min-w-0 flex-1 basis-64 rounded border border-line-control bg-surface-raised px-2 py-0 font-mono text-ui text-content-strong focus:border-primary focus:ring-3 focus:ring-primary/20 focus:outline-none aria-invalid:border-alert max-sm:text-base"
            />
            <datalist id="alarm-rule-names">
              <option :for={name <- @suggestions} value={name}></option>
            </datalist>
            <.level_select id="alarm-rule-new-level" name="rule[counts_as]" value={@adding.counts_as} editable?={true} ignore?={true} />
            <.button id="alarm-rule-new-add" size="sm" style="primary" type="submit">Add</.button>
            <.button size="sm" type="button" phx-click="cancel-adding" phx-target={@myself}>Cancel</.button>
          </div>
          <p :if={@adding.error} id="alarm-rule-new-error" class="text-xs text-alert">{@adding.error}</p>
        </form>
      </section>

      <form id="alarm-minutes-form" phx-change="change" phx-submit="save" phx-target={@myself}>
        <section class="overflow-hidden rounded-card border border-line-default bg-surface-raised">
          <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1 border-b border-line-default px-5 py-3">
            <h3 class="text-group-title text-content-strong">When a detection opens and ends</h3>
            <span class="text-xs text-content-muted">Defaults: {@defaults.confirm_minutes} minutes · {@defaults.clear_minutes} minutes</span>
          </div>

          <div class="flex items-start gap-2.5 border-b border-line-subtle px-5 py-3">
            <span class="mt-2.5 h-2 w-3.5 shrink-0 rounded-xs inset-ring inset-ring-alarm alarm-hatch" aria-hidden="true"></span>
            <p class="flex flex-1 flex-wrap items-center gap-x-1.5 gap-y-1 text-ui/7 text-content-body">
              <span class="font-medium text-content-strong">Suspect</span>
              an alarm as soon as a device raises it. <span class="text-xs text-content-muted">Every alarm that isn’t ignored is kept, whatever it counts as.</span>
            </p>
          </div>
          <.minutes_rule field={:confirm_minutes} swatch="bg-alarm" saved={@saved} draft={@draft} errors={@errors}>
            <span class="font-medium text-content-strong">Confirm</span>
            it if it’s still raised <.number field={:confirm_minutes} draft={@draft} errors={@errors} editable?={@editable?} min={0} /> minutes after it was raised, or once it’s raised a third time.
            <span class="text-xs text-content-muted">0 confirms it at once.</span>
          </.minutes_rule>
          <.minutes_rule field={:clear_minutes} swatch="bg-alarm-soft inset-ring inset-ring-alarm-ended-edge" saved={@saved} draft={@draft} errors={@errors}>
            <span class="font-medium text-content-strong">End</span>
            it once the alarm has been clear for <.number field={:clear_minutes} draft={@draft} errors={@errors} editable?={@editable?} min={1} /> minutes.
          </.minutes_rule>

          <p class="px-5 py-3 text-xs/4.5 text-content-muted">
            Raised again before then, it carries on and keeps counting through the gap. Times are the device’s own, from when it raised or cleared the alarm. A device that goes offline keeps its alarms open and counting until it’s back and says which are still raised.
          </p>
        </section>
      </form>

      <section :if={@sees_every_device?} id="alarms-last-week" class="flex flex-col gap-3 rounded-card border border-line-default bg-surface-raised px-5 py-4">
        <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
          <h3 class="text-group-title text-content-strong">Checked against last week</h3>
          <span :if={is_map(@last_week)} class="text-xs text-content-muted">
            {to_local_string(DateTime.add(@last_week.until, -7, :day), @time_zone, :short_date, false)} – {to_local_string(@last_week.until, @time_zone, :short_date, false)}
          </span>
        </div>
        <div class="flex flex-wrap gap-x-10 gap-y-3">
          <.figure label="Confirmed" last_week={@last_week} key={:confirmed} />
          <.figure label="Would be Warning" last_week={@last_week} key={:warning} />
          <.figure label="Would be Unhealthy" last_week={@last_week} key={:unhealthy} />
        </div>
        <p class="text-xs/4.5 text-content-muted">
          Devices with an alarm confirmed over the last 7 days, leaving out the names {if @changes == [], do: "these rules", else: "the edited rules"} ignore, and what they would have made them, from their alarms alone.
        </p>
      </section>

      <div id="alarms-ignoring" class="flex items-start gap-2.5 rounded-card border border-dashed border-line-default px-4 py-3">
        <span class="mt-0.5 lucide-info size-4 text-content-muted" aria-hidden="true"></span>
        <div class="flex flex-col gap-0.5 text-xs/4.5">
          <p class="font-medium text-content-strong">An ignored alarm opens no detection</p>
          <p class="text-content-muted">
            It never counts toward a device’s health or its {AlarmDetector.max_names_per_device()} alarm names. The device still reports it, so it’s on the device’s Details tab and in the devices list’s alarm filter. Saving ends the open detections of a name you ignore. Stop ignoring it, and each device with it raised now gets one, from when it was raised.
          </p>
        </div>
      </div>

      <div id="alarms-dismissing" class="flex items-start gap-2.5 rounded-card border border-dashed border-line-default px-4 py-3">
        <span class="mt-0.5 lucide-info size-4 text-content-muted" aria-hidden="true"></span>
        <div class="flex flex-col gap-0.5 text-xs/4.5">
          <p class="font-medium text-content-strong">Dismissing one doesn’t clear the alarm</p>
          <p class="text-content-muted">
            Only the device raises and clears its alarms. Dismissing an alarm’s detection stops it counting, and keeps that alarm on that device quiet until it has been clear for the time above. Raised again after that, it opens a new detection. How a confirmed alarm weighs against the device’s other detections is in <.link
              patch={@health_status_path}
              class="font-medium text-primary hover:underline light:text-indigo-600"
            >Health status</.link>.
          </p>
        </div>
      </div>
    </div>
    """
  end

  # What a prefix rule's names start with, or nil for a rule for one name.
  defp rule_prefix(%{pattern: pattern}), do: AlarmRule.pattern_prefix(pattern)

  # Why a built-in rule is there.
  defp built_in_note("NervesHubLink.UpdateInProgress"), do: "raised when a device is updating its firmware"
  defp built_in_note(_pattern), do: "every product has this rule until it changes it"

  # ", 3 raised", or ", 2 raised now" for a rule that ignores them, which
  # opens no detections to count from.
  defp covered_note(%{counts_as: "ignore", pattern: pattern}, _covered, covered_now),
    do: ", #{delimited(length(Map.get(covered_now, pattern, [])))} raised now"

  defp covered_note(%{pattern: pattern}, covered, _covered_now),
    do: ", #{delimited(length(Map.get(covered, pattern, [])))} raised"

  # How many open detections saving the draft ends, by the pattern of the
  # rule that ignores their names: those the saved rules keep and the
  # draft's ignore.
  defp ending(_saved, nil, _open_by_name), do: %{}

  defp ending(saved, %Settings{} = draft, open_by_name) do
    for {name, count} <- open_by_name,
        Settings.ignored?(draft, name),
        not Settings.ignored?(saved, name),
        %AlarmRule{pattern: pattern} <- [Settings.rule_for(draft, name)],
        reduce: %{} do
      ending -> Map.update(ending, pattern, count, &(&1 + count))
    end
  end

  defp ending_note(1), do: "its open detection ends when you save"
  defp ending_note(count), do: "its #{delimited(count)} open detections end when you save"

  # Every product has a built-in rule, so the default never covers every
  # name.
  defp default_note(covered, true),
    do: "#{count_noun(length(Map.get(covered, :default, [])), "name", "names")} raised that no rule matches"

  defp default_note(_covered, false), do: "every name no rule matches"

  defp was_level(saved_levels, %{pattern: pattern, counts_as: counts_as}) do
    case Map.fetch(saved_levels, pattern) do
      {:ok, ^counts_as} -> nil
      {:ok, "ignore"} -> "was ignored"
      {:ok, was} -> "was #{level_word(was)}"
      :error -> "new"
    end
  end

  attr(:devices, :any, required: true)
  attr(:group, :any, required: true)
  attr(:raised_now?, :boolean, default: false)

  defp rule_devices(assigns) do
    ~H"""
    <%= case @devices do %>
      <% %{} = devices -> %>
        {count_noun(Map.get(devices, @group, 0), "device", "devices")}{if @raised_now?, do: " raised now"}
      <% :failed -> %>
        <span class="text-content-faint" title="Couldn’t load this right now">—</span>
      <% _loading -> %>
        <span class="block h-3.5 w-16 animate-pulse rounded bg-line-subtle" aria-label="Loading"></span>
    <% end %>
    """
  end

  attr(:id, :string, required: true)
  attr(:name, :string, required: true)
  attr(:value, :string, required: true)
  attr(:editable?, :boolean, required: true)
  attr(:ignore?, :boolean, default: false, doc: "whether Ignore is a choice, which it isn't for any other alarm")

  defp level_select(assigns) do
    ~H"""
    <label class="grid h-7 grid-cols-1 rounded border border-line-control bg-surface-raised">
      <span class="sr-only">Counts as</span>
      <span
        :if={@value == "ignore"}
        class="pointer-events-none col-start-1 row-start-1 ml-2 lucide-eye-off--bold size-3 self-center text-content-muted"
        aria-hidden="true"
      ></span>
      <span
        :if={@value != "ignore"}
        class={["pointer-events-none col-start-1 row-start-1 ml-2 size-1.5 self-center rounded-full", dot(@value)]}
        aria-hidden="true"
      ></span>
      <select
        id={@id}
        name={@name}
        disabled={!@editable?}
        class={[
          "col-start-1 row-start-1 h-full cursor-pointer appearance-none border-0 bg-transparent bg-none py-0 pr-7 text-ui font-medium text-content-strong focus:ring-0 disabled:cursor-default disabled:opacity-60",
          if(@value == "ignore", do: "pl-6.5", else: "pl-5.5")
        ]}
      >
        {Phoenix.HTML.Form.options_for_select(level_options(@ignore?), @value)}
      </select>
      <span class="pointer-events-none col-start-1 row-start-1 mr-2 lucide-chevron-down size-3 self-center justify-self-end text-content-muted" aria-hidden="true"></span>
    </label>
    """
  end

  attr(:field, :atom, required: true)
  attr(:swatch, :string, required: true, doc: "classes for the swatch of the stage it moves a detection to")
  attr(:saved, Settings, required: true)
  attr(:draft, :map, required: true)
  attr(:errors, :map, required: true)
  slot(:inner_block, required: true)

  # A sentence with a number in it, marked while it's changed.
  defp minutes_rule(assigns) do
    assigns =
      assign(assigns,
        changed?: to_string(Map.fetch!(assigns.saved, assigns.field)) != assigns.draft[assigns.field],
        error: assigns.errors[assigns.field]
      )

    ~H"""
    <div id={"alarm-#{@field}"} class={["flex flex-col gap-1 border-b border-line-subtle px-5 py-3", @changed? && "bg-warning-soft/40"]}>
      <div class="flex items-start gap-2.5">
        <span class={["mt-2.5 h-2 w-3.5 shrink-0 rounded-xs", @swatch]} aria-hidden="true"></span>
        <p class="flex flex-1 flex-wrap items-center gap-x-1.5 gap-y-1 text-ui/7 text-content-body">
          {render_slot(@inner_block)}
        </p>
        <span :if={@changed?} class="shrink-0 text-xs/7 text-warning-content">was {Map.fetch!(@saved, @field)}</span>
      </div>
      <p :if={@error} class="pl-6 text-xs text-alert">{@error}</p>
    </div>
    """
  end

  attr(:field, :atom, required: true)
  attr(:draft, :map, required: true)
  attr(:errors, :map, required: true)
  attr(:editable?, :boolean, required: true)
  attr(:min, :integer, required: true)

  defp number(assigns) do
    ~H"""
    <input
      type="number"
      id={"alarm-#{@field}-input"}
      name={"alarms[#{@field}]"}
      value={@draft[@field]}
      min={@min}
      max="1440"
      step="1"
      disabled={!@editable?}
      phx-debounce="400"
      aria-invalid={if @errors[@field], do: "true"}
      class="h-7 w-14 rounded border border-line-control bg-surface-raised px-2 py-0 text-center font-mono text-ui text-content-strong focus:border-primary focus:ring-3 focus:ring-primary/20 focus:outline-none disabled:opacity-60 aria-invalid:border-alert max-sm:text-base"
    />
    """
  end

  attr(:label, :string, required: true)
  attr(:last_week, :any, required: true)
  attr(:key, :atom, required: true)

  defp figure(assigns) do
    ~H"""
    <div id={"alarms-last-week-#{@key}"} class="flex flex-col gap-1">
      <span class="text-label text-content-muted uppercase">{@label}</span>
      <%= case @last_week do %>
        <% %{figures: [saved, draft]} -> %>
          <span class="flex items-baseline gap-2">
            <span class="text-figure text-content-strong">{delimited(Map.fetch!(draft, @key))}</span>
            <span :if={Map.fetch!(draft, @key) != Map.fetch!(saved, @key)} class="text-xs text-warning-content">
              was {delimited(Map.fetch!(saved, @key))}
            </span>
          </span>
        <% :failed -> %>
          <span class="text-figure text-content-faint" title="Couldn’t load this right now">—</span>
        <% _loading -> %>
          <span class="block h-7 w-12 animate-pulse rounded bg-line-subtle" aria-label="Loading"></span>
      <% end %>
    </div>
    """
  end

  defp level_options(false), do: Enum.map(@levels, &{level_word(&1), &1})
  defp level_options(true), do: Enum.map(@choices, &{level_word(&1), &1})

  defp level_word("unhealthy"), do: "Unhealthy"
  defp level_word("warning"), do: "Warning"
  defp level_word("ignore"), do: "Ignore"
  defp level_word(_none), do: "Doesn't count"

  defp dot("unhealthy"), do: "bg-alert"
  defp dot("warning"), do: "bg-warning"
  defp dot(_none), do: "bg-content-faint"
end
