defmodule NervesHubWeb.Components.FlappingSettings do
  @moduledoc """
  The Health signals page's settings for flapping connections: whether a
  product's devices are looked at for them, and the numbers they're judged
  with (`NervesHub.HealthDetections.FlappingSettings`).

  Edited as a draft and saved whole (`HealthDetections.save_flapping/2`) by a
  member with `product:update`; anyone else who sees the page reads it.
  Turning it off asks first, since saving that ends every open one.

  Beside the numbers is how many devices they'd have suspected and confirmed
  over the last week, worked out from connection history in a task
  (`HealthDetections.replay_flapping/3`) as the page opens and as the draft
  changes. It's drawn from every device, so a member who sees only some
  doesn't get it, and it shows a dash if ClickHouse doesn't answer.
  """

  use NervesHubWeb, :live_component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]

  alias NervesHub.Accounts.Scope
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.FlappingSettings, as: Settings
  alias NervesHubWeb.Components.Dialog
  alias NervesHubWeb.Components.FlappingConnections
  alias NervesHubWeb.Components.Switch
  alias Phoenix.LiveView.JS

  @fields [:enabled, :drops, :window_minutes, :confirm_minutes, :hold_hours]

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    product = assigns.product
    socket = assign(socket, Map.take(assigns, [:id, :current_scope, :product, :open_count, :time_zone]))

    cond do
      !socket.assigns[:loaded?] ->
        socket
        |> assign(:loaded?, true)
        |> assign(:sees_every_device?, not Scope.devices_limited?(socket.assigns.current_scope))
        |> assign(:confirm, nil)
        |> assign(:replay, nil)
        |> assign(:replayed, nil)
        |> reset_draft(product.flapping)
        |> start_replay()
        |> ok()

      # Saved elsewhere while this was open, with nothing changed here: show
      # what was saved.
      product.flapping != socket.assigns.saved and changes(socket.assigns) == [] ->
        socket
        |> reset_draft(product.flapping)
        |> start_replay()
        |> ok()

      true ->
        ok(socket)
    end
  end

  defp reset_draft(socket, %Settings{} = saved) do
    socket
    |> assign(:saved, saved)
    |> assign(:draft, Map.new(@fields, &{&1, to_string(Map.fetch!(saved, &1))}))
    |> assign(:errors, %{})
  end

  ## Events

  @impl Phoenix.LiveComponent
  @decorate requires_permission(:"product:update")
  def handle_event("change", %{"flapping" => params}, socket) do
    draft =
      Map.new(@fields, fn field -> {field, Map.get(params, Atom.to_string(field), socket.assigns.draft[field])} end)

    socket
    |> assign(:draft, draft)
    |> assign(:errors, errors(socket.assigns.saved, draft))
    |> start_replay()
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("change", _params, socket), do: noreply(socket)

  @decorate requires_membership()
  def handle_event("discard", _params, socket) do
    socket
    |> reset_draft(socket.assigns.product.flapping)
    |> start_replay()
    |> noreply()
  end

  # Turning it off ends every open one, so that asks first; anything else saves.
  @decorate requires_permission(:"product:update")
  def handle_event("review-save", _params, %{assigns: assigns} = socket) do
    cond do
      assigns.errors != %{} or changes(assigns) == [] -> noreply(socket)
      assigns.saved.enabled and assigns.draft.enabled == "false" -> socket |> assign(:confirm, :off) |> noreply()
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

  defp save(%{assigns: %{product: product, draft: draft}} = socket) do
    case HealthDetections.save_flapping(product, draft, socket.assigns.current_scope.user) do
      {:ok, product} ->
        send(self(), {__MODULE__, :saved, product})

        socket
        |> assign(:confirm, nil)
        |> assign(:product, product)
        |> reset_draft(product.flapping)
        |> noreply()

      {:error, _error} ->
        send(self(), {__MODULE__, :flash, :error, "These numbers couldn't be saved. Check each is in its range."})

        socket
        |> assign(:confirm, nil)
        |> noreply()
    end
  end

  ## The draft

  # Each field the draft changes, as `{field, saved, draft}`.
  defp changes(%{saved: saved, draft: draft}) do
    for field <- @fields,
        to_string(Map.fetch!(saved, field)) != draft[field],
        do: {field, Map.fetch!(saved, field), draft[field]}
  end

  # What's wrong with each field, by field.
  defp errors(saved, draft) do
    saved
    |> Settings.changeset(draft)
    |> Ecto.Changeset.apply_action(:validate)
    |> case do
      {:ok, _settings} ->
        %{}

      {:error, changeset} ->
        Map.new(changeset.errors, fn {field, {message, opts}} -> {field, error_text(message, opts)} end)
    end
  end

  defp error_text(message, opts) do
    Enum.reduce(opts, message, fn {key, value}, text -> String.replace(text, "%{#{key}}", to_string(value)) end)
  end

  defp draft_settings(%{saved: saved, draft: draft} = assigns) do
    if assigns.errors == %{}, do: saved |> Settings.changeset(draft) |> Ecto.Changeset.apply_changes()
  end

  ## Last week

  defp start_replay(%{assigns: %{sees_every_device?: false}} = socket), do: socket

  defp start_replay(%{assigns: assigns} = socket) do
    case draft_settings(assigns) do
      nil ->
        socket

      draft ->
        %{product: product, saved: saved} = assigns
        now = DateTime.truncate(DateTime.utc_now(), :second)

        socket
        |> assign(:replay, :loading)
        |> start_async(:replay, fn -> {draft, now, HealthDetections.replay_flapping(product, [saved, draft], now)} end)
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(:replay, {:ok, {draft, now, {:ok, [saved, drafted]}}}, socket) do
    # A result for a draft that has changed since is dropped.
    if draft == draft_settings(socket.assigns) do
      socket
      |> assign(:replay, %{saved: saved, draft: drafted, until: now})
      |> noreply()
    else
      noreply(socket)
    end
  end

  def handle_async(:replay, _failed, socket) do
    socket
    |> assign(:replay, :failed)
    |> noreply()
  end

  ## Drawing

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assigns
      |> assign(:editable?, authorized?(:"product:update", assigns.current_scope))
      |> assign(:changes, changes(assigns))
      |> assign(:defaults, %Settings{})

    ~H"""
    <div id={@id} class="flex flex-col gap-4 px-6 pt-5 pb-8 max-sm:px-4 max-sm:pt-3">
      <div class="flex flex-wrap items-start justify-between gap-x-6 gap-y-3">
        <div class="flex min-w-0 flex-col gap-1">
          <h2 class="text-section-title text-content-strong">Flapping connections</h2>
          <p class="text-xs/4.5 text-content-body">
            Finds devices that keep dropping their connection and coming back.
            <span :if={@editable? && @changes != []} id="flapping-unsaved" class="font-medium text-warning-content">
              {count_noun(length(@changes), "unsaved change", "unsaved changes")}
            </span>
          </p>
        </div>
        <div :if={@editable?} class="flex shrink-0 gap-2">
          <.button size="sm" phx-click="discard" phx-target={@myself} disabled={@changes == []}>Discard</.button>
          <.button id="flapping-save" style="primary" size="sm" type="submit" form="flapping-settings-form" disabled={@changes == [] or @errors != %{}}>
            Save
          </.button>
        </div>
      </div>

      <form id="flapping-settings-form" phx-change="change" phx-submit="review-save" phx-target={@myself} class="flex flex-col gap-4">
        <section class="flex items-center justify-between gap-6 rounded-card border border-line-default bg-surface-raised px-5 py-4">
          <label for="flapping-enabled" class="flex min-w-0 flex-col gap-0.5">
            <span class="text-sm font-medium text-content-strong">Look for flapping connections</span>
            <span class="text-xs/4.5 text-content-muted">
              {ends_line(@open_count, @sees_every_device?)} It’s on for every product unless turned off here.
            </span>
          </label>
          <input type="hidden" name="flapping[enabled]" value="false" />
          <Switch.switch id="flapping-enabled" name="flapping[enabled]" value="true" checked={@draft.enabled == "true"} disabled={!@editable?} />
        </section>

        <section class={["overflow-hidden rounded-card border border-line-default bg-surface-raised", @draft.enabled != "true" && "opacity-60"]}>
          <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1 border-b border-line-default px-5 py-3">
            <h3 class="text-group-title text-content-strong">When a detection opens and ends</h3>
            <span class="text-xs text-content-muted">
              Defaults: {@defaults.drops} in {FlappingConnections.window_label(@defaults.window_minutes)} · {@defaults.confirm_minutes} minutes · {count_noun(@defaults.hold_hours, "hour", "hours")}
            </span>
          </div>

          <.rule field={:drops} swatch="flapping-hatch inset-ring inset-ring-flapping" saved={@saved} draft={@draft} errors={@errors}>
            <span class="font-medium text-content-strong">Suspect</span>
            a device after <.number field={:drops} draft={@draft} errors={@errors} editable?={@editable?} min={2} max={100} /> drops within
            <.window_select draft={@draft} editable?={@editable?} saved={@saved} />
          </.rule>
          <.rule field={:confirm_minutes} swatch="bg-flapping" saved={@saved} draft={@draft} errors={@errors}>
            <span class="font-medium text-content-strong">Confirm</span>
            it if it’s still dropping <.number field={:confirm_minutes} draft={@draft} errors={@errors} editable?={@editable?} min={5} max={1440} /> minutes later.
          </.rule>
          <.rule field={:hold_hours} swatch="bg-flapping-soft inset-ring inset-ring-flapping-ended-edge" saved={@saved} draft={@draft} errors={@errors}>
            <span class="font-medium text-content-strong">End</span>
            it once the device holds one connection for <.number field={:hold_hours} draft={@draft} errors={@errors} editable?={@editable?} min={1} max={48} /> hours.
          </.rule>

          <p class="border-t border-line-subtle px-5 py-3 text-xs/4.5 text-content-muted">
            A drop is a connection that ended without being planned. Going to sleep or rebooting doesn’t count, and neither does the server closing it, as it does during a deploy or when someone asks the device to reconnect.
          </p>
        </section>
      </form>

      <section :if={@sees_every_device?} id="flapping-last-week" class="flex flex-col gap-3 rounded-card border border-line-default bg-surface-raised px-5 py-4">
        <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
          <h3 class="text-group-title text-content-strong">Checked against last week</h3>
          <span :if={is_map(@replay)} class="text-xs text-content-muted">
            {to_local_string(DateTime.add(@replay.until, -7, :day), @time_zone, :short_date, false)} – {to_local_string(@replay.until, @time_zone, :short_date, false)}
          </span>
        </div>
        <div class="flex gap-10">
          <.figure label="Suspected" replay={@replay} key={:suspected} />
          <.figure label="Confirmed" replay={@replay} key={:confirmed} />
        </div>
        <p class="text-xs/4.5 text-content-muted">
          How many devices {if @changes == [], do: "these numbers", else: "the numbers above"} would have suspected and confirmed over the last 7 days, from their connection history.
        </p>
      </section>

      <Dialog.confirm :if={@confirm == :off} id="flapping-off-confirm" title="Turn off flapping connections?" on_cancel={JS.push("cancel-save", target: @myself)}>
        <p class="text-ui/5 text-content-body">
          No device in {@product.name} will be looked at for dropping its connection{ends_clause(@open_count, @sees_every_device?)}. Turning it back on starts every device afresh.
        </p>
        <:actions>
          <.button id="flapping-off-confirm-save" style="contrast" phx-click="save" phx-target={@myself}>Turn off</.button>
        </:actions>
      </Dialog.confirm>
    </div>
    """
  end

  attr(:field, :atom, required: true)
  attr(:swatch, :string, required: true, doc: "classes for the swatch of the stage it moves a detection to")
  attr(:saved, Settings, required: true)
  attr(:draft, :map, required: true)
  attr(:errors, :map, required: true)
  slot(:inner_block, required: true)

  # A sentence with a number in it, marked while it's changed.
  defp rule(assigns) do
    fields = if assigns.field == :drops, do: [:drops, :window_minutes], else: [assigns.field]
    changed = Enum.filter(fields, &(to_string(Map.fetch!(assigns.saved, &1)) != assigns.draft[&1]))
    assigns = assign(assigns, changed: changed, error: Enum.find_value(fields, &assigns.errors[&1]))

    ~H"""
    <div id={"flapping-rule-#{@field}"} class={["flex flex-col gap-1 border-b border-line-subtle px-5 py-3 last:border-b-0", @changed != [] && "bg-warning-soft/40"]}>
      <div class="flex items-start gap-2.5">
        <span class={["mt-2.5 h-2 w-3.5 shrink-0 rounded-xs", @swatch]} aria-hidden="true"></span>
        <p class="flex flex-1 flex-wrap items-center gap-x-1.5 gap-y-1 text-ui/7 text-content-body">
          {render_slot(@inner_block)}
        </p>
        <span :if={@changed != []} class="shrink-0 text-xs/7 text-warning-content">was {was(@saved, @changed)}</span>
      </div>
      <p :if={@error} class="pl-6 text-xs text-alert">{@error}</p>
    </div>
    """
  end

  # What turning flapping off ends. A member who sees only some devices
  # counts only theirs, and turning it off ends every one in the product, so
  # they get no count.
  defp ends_line(_open_count, false), do: "Turning it off ends every open detection."
  defp ends_line(0, true), do: nil
  defp ends_line(1, true), do: "Turning it off ends the open detection."
  defp ends_line(open_count, true), do: "Turning it off ends the #{delimited(open_count)} open detections."

  defp ends_clause(_open_count, false), do: ", and every open detection ends"
  defp ends_clause(0, true), do: ""
  defp ends_clause(1, true), do: ", and the open detection ends"
  defp ends_clause(open_count, true), do: ", and the #{delimited(open_count)} open detections end"

  defp was(saved, changed) do
    Enum.map_join(changed, ", ", fn
      :window_minutes -> FlappingConnections.window_label(saved.window_minutes)
      field -> to_string(Map.fetch!(saved, field))
    end)
  end

  attr(:field, :atom, required: true)
  attr(:draft, :map, required: true)
  attr(:errors, :map, required: true)
  attr(:editable?, :boolean, required: true)
  attr(:min, :integer, required: true)
  attr(:max, :integer, required: true)

  defp number(assigns) do
    ~H"""
    <input
      type="number"
      id={"flapping-#{@field}"}
      name={"flapping[#{@field}]"}
      value={@draft[@field]}
      min={@min}
      max={@max}
      step="1"
      disabled={!@editable?}
      phx-debounce="400"
      aria-invalid={if @errors[@field], do: "true"}
      class="h-7 w-14 rounded border border-line-control bg-surface-raised px-2 py-0 text-center font-mono text-ui text-content-strong focus:border-primary focus:ring-3 focus:ring-primary/20 focus:outline-none disabled:opacity-60 aria-invalid:border-alert max-sm:text-base"
    />
    """
  end

  attr(:draft, :map, required: true)
  attr(:saved, Settings, required: true)
  attr(:editable?, :boolean, required: true)

  defp window_select(assigns) do
    ~H"""
    <label class="grid h-7 grid-cols-1 rounded border border-line-control bg-surface-raised">
      <span class="sr-only">Window</span>
      <select
        id="flapping-window_minutes"
        name="flapping[window_minutes]"
        disabled={!@editable?}
        class="col-start-1 row-start-1 h-full cursor-pointer appearance-none border-0 bg-transparent bg-none py-0 pr-7 pl-2.5 text-ui text-content-strong focus:ring-0 disabled:cursor-default disabled:opacity-60"
      >
        {Phoenix.HTML.Form.options_for_select(
          Enum.map(Settings.windows(), &{FlappingConnections.window_label(&1), to_string(&1)}),
          @draft.window_minutes
        )}
      </select>
      <span class="pointer-events-none col-start-1 row-start-1 mr-2.5 lucide-chevron-down size-3 self-center justify-self-end text-content-muted" aria-hidden="true"></span>
    </label>
    """
  end

  attr(:label, :string, required: true)
  attr(:replay, :any, required: true)
  attr(:key, :atom, required: true)

  defp figure(assigns) do
    ~H"""
    <div id={"flapping-last-week-#{@key}"} class="flex flex-col gap-1">
      <span class="text-label text-content-muted uppercase">{@label}</span>
      <%= case @replay do %>
        <% %{draft: draft, saved: saved} -> %>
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
end
