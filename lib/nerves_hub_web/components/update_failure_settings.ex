defmodule NervesHubWeb.Components.UpdateFailureSettings do
  @moduledoc """
  The Health signals page's settings for failing updates: whether a
  product's devices are looked at for them, and how many failures in a row
  confirm one (`NervesHub.HealthDetections.UpdateFailureSettings`).

  Edited as a draft and saved whole (`HealthDetections.save_update_failures/3`)
  by a member with `product:update`; anyone else who sees the page reads it.
  Turning it off asks first, since saving that ends every open one.

  Below the numbers is how many devices they'd have suspected and confirmed
  over the last 30 days, from each device's update attempts
  (`UpdateFailures.runs/3`, read once in a task, then `UpdateFailures.replay/2`
  as the draft changes). It's drawn from every device, so a member who sees
  only some doesn't get it.
  """

  use NervesHubWeb, :live_component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]

  alias NervesHub.Accounts.Scope
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.UpdateFailures
  alias NervesHub.HealthDetections.UpdateFailureSettings, as: Settings
  alias NervesHubWeb.Components.CountsTowardHealth
  alias NervesHubWeb.Components.Dialog
  alias NervesHubWeb.Components.Switch
  alias Phoenix.LiveView.JS

  @fields [:enabled, :confirm_after]

  # How far back the replay reads.
  @replay_days 30

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    product = assigns.product

    socket =
      assign(socket, Map.take(assigns, [:id, :current_scope, :product, :open_count, :time_zone, :health_status_path]))

    cond do
      !socket.assigns[:loaded?] ->
        socket
        |> assign(:loaded?, true)
        |> assign(:sees_every_device?, not Scope.devices_limited?(socket.assigns.current_scope))
        |> assign(:confirm, nil)
        |> assign(:runs, nil)
        |> reset_draft(HealthDetections.update_failures(product))
        |> start_runs()
        |> ok()

      # Saved elsewhere while this was open, with nothing changed here: show
      # what was saved.
      HealthDetections.update_failures(product) != socket.assigns.saved and changes(socket.assigns) == [] ->
        socket
        |> reset_draft(HealthDetections.update_failures(product))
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
  def handle_event("change", %{"update_failures" => params}, socket) do
    draft =
      Map.new(@fields, fn field -> {field, Map.get(params, Atom.to_string(field), socket.assigns.draft[field])} end)

    socket
    |> assign(:draft, draft)
    |> assign(:errors, errors(socket.assigns.saved, draft))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("change", _params, socket), do: noreply(socket)

  @decorate requires_membership()
  def handle_event("discard", _params, socket) do
    socket
    |> reset_draft(HealthDetections.update_failures(socket.assigns.product))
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
    case HealthDetections.save_update_failures(product, draft, socket.assigns.current_scope.user) do
      {:ok, product} ->
        send(self(), {__MODULE__, :saved, product})

        socket
        |> assign(:confirm, nil)
        |> assign(:product, product)
        |> reset_draft(HealthDetections.update_failures(product))
        |> noreply()

      {:error, _error} ->
        send(self(), {__MODULE__, :flash, :error, "This couldn't be saved. Check the number is in its range."})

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

  defp draft_confirm_after(%{saved: saved, draft: draft, errors: errors}) do
    if errors == %{},
      do: saved |> Settings.changeset(draft) |> Ecto.Changeset.apply_changes() |> Map.fetch!(:confirm_after)
  end

  ## The last 30 days

  defp start_runs(%{assigns: %{sees_every_device?: false}} = socket), do: socket

  defp start_runs(%{assigns: %{product: product}} = socket) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    socket
    |> assign(:runs, :loading)
    |> start_async(:runs, fn -> {now, UpdateFailures.runs(product, now, @replay_days)} end)
  end

  @impl Phoenix.LiveComponent
  def handle_async(:runs, {:ok, {now, runs}}, socket) do
    socket
    |> assign(:runs, %{runs: runs, until: now})
    |> noreply()
  end

  def handle_async(:runs, _failed, socket) do
    socket
    |> assign(:runs, :failed)
    |> noreply()
  end

  # What the saved number and the draft's would have made of the last 30
  # days, once they've loaded.
  defp replay(%{runs: %{runs: runs}, saved: saved} = assigns) do
    draft = draft_confirm_after(assigns) || saved.confirm_after
    %{saved: UpdateFailures.replay(runs, saved.confirm_after), draft: UpdateFailures.replay(runs, draft)}
  end

  defp replay(%{runs: runs}), do: runs

  ## Drawing

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assigns
      |> assign(:editable?, authorized?(:"product:update", assigns.current_scope))
      |> assign(:changes, changes(assigns))
      |> assign(:defaults, %Settings{})
      |> assign(:replay, replay(assigns))
      |> assign(:level, HealthDetections.health_status(assigns.product).update_failure)
      |> assign(:replay_days, @replay_days)

    ~H"""
    <div id={@id} class="flex flex-col gap-4 px-6 pt-5 pb-8 max-sm:px-4 max-sm:pt-3">
      <div class="flex flex-wrap items-start justify-between gap-x-6 gap-y-3">
        <div class="flex min-w-0 flex-col gap-1">
          <h2 class="text-section-title text-content-strong">Failing updates</h2>
          <p class="text-xs/4.5 text-content-body">
            Finds devices that keep failing to take the firmware their deployment group sends.
            <span :if={@editable? && @changes != []} id="update-failures-unsaved" class="font-medium text-warning-content">
              {count_noun(length(@changes), "unsaved change", "unsaved changes")}
            </span>
          </p>
        </div>
        <div :if={@editable?} class="flex shrink-0 gap-2">
          <.button size="sm" phx-click="discard" phx-target={@myself} disabled={@changes == []}>Discard</.button>
          <.button
            id="update-failures-save"
            style="primary"
            size="sm"
            type="submit"
            form="update-failures-settings-form"
            disabled={@changes == [] or @errors != %{}}
          >
            Save
          </.button>
        </div>
      </div>

      <form id="update-failures-settings-form" phx-change="change" phx-submit="review-save" phx-target={@myself} class="flex flex-col gap-4">
        <section class="flex items-center justify-between gap-6 rounded-card border border-line-default bg-surface-raised px-5 py-4">
          <label for="update-failures-enabled" class="flex min-w-0 flex-col gap-0.5">
            <span class="text-sm font-medium text-content-strong">Look for failing updates</span>
            <span class="text-xs/4.5 text-content-muted">
              {ends_line(@open_count, @sees_every_device?)} It’s on for every product unless turned off here.
            </span>
          </label>
          <input type="hidden" name="update_failures[enabled]" value="false" />
          <Switch.switch
            id="update-failures-enabled"
            name="update_failures[enabled]"
            value="true"
            checked={@draft.enabled == "true"}
            disabled={!@editable?}
          />
        </section>

        <section class={["overflow-hidden rounded-card border border-line-default bg-surface-raised", @draft.enabled != "true" && "opacity-60"]}>
          <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1 border-b border-line-default px-5 py-3">
            <h3 class="text-group-title text-content-strong">When a detection opens and ends</h3>
            <span class="text-xs text-content-muted">Default: confirm at {@defaults.confirm_after} in a row</span>
          </div>

          <.rule id="suspect" swatch="update-failure-hatch inset-ring inset-ring-update-failure">
            <span class="font-medium text-content-strong">Suspect</span> a device the first time an update to it fails.
          </.rule>
          <.rule
            id="confirm_after"
            swatch="bg-update-failure"
            changed={to_string(@saved.confirm_after) != @draft.confirm_after}
            was={to_string(@saved.confirm_after)}
            error={@errors[:confirm_after]}
          >
            <span class="font-medium text-content-strong">Confirm</span>
            it once
            <input
              type="number"
              id="update-failures-confirm_after"
              name="update_failures[confirm_after]"
              value={@draft.confirm_after}
              min={Enum.min(Settings.confirm_range())}
              max={Enum.max(Settings.confirm_range())}
              step="1"
              disabled={!@editable?}
              phx-debounce="400"
              aria-invalid={if @errors[:confirm_after], do: "true"}
              class="h-7 w-14 rounded border border-line-control bg-surface-raised px-2 py-0 text-center font-mono text-ui text-content-strong focus:border-primary focus:ring-3 focus:ring-primary/20 focus:outline-none disabled:opacity-60 aria-invalid:border-alert max-sm:text-base"
            /> updates in a row have failed. <span class="text-xs text-content-muted">Only a confirmed one counts toward health.</span>
          </.rule>
          <.rule id="end" swatch="bg-update-failure-soft inset-ring inset-ring-update-failure-ended-edge">
            <span class="font-medium text-content-strong">End</span> it when the device takes firmware, or when its group no longer has firmware for it to take.
          </.rule>

          <p class="border-t border-line-subtle px-5 py-3 text-xs/4.5 text-content-muted">
            A failure is an update the device reported as failed, one that timed out, or one it came back from still on other firmware, including firmware that booted and then reverted. An update the device declined or put off for later doesn’t count, and a new release keeps counting the same run.
          </p>
        </section>
      </form>

      <div class="grid grid-cols-[minmax(0,1fr)_18rem] gap-4 max-lg:grid-cols-1">
        <section
          :if={@sees_every_device?}
          id="update-failures-last-month"
          class="flex flex-col gap-3 rounded-card border border-line-default bg-surface-raised px-5 py-4"
        >
          <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
            <h3 class="text-group-title text-content-strong">Checked against the last {@replay_days} days</h3>
            <span :if={is_map(@runs)} class="text-xs text-content-muted">
              {to_local_string(DateTime.add(@runs.until, -@replay_days, :day), @time_zone, :short_date, false)} – {to_local_string(
                @runs.until,
                @time_zone,
                :short_date,
                false
              )}
            </span>
          </div>
          <div class="flex flex-wrap gap-x-10 gap-y-3">
            <.figure label="Suspected" replay={@replay} key={:suspected} />
            <.figure label="Confirmed" replay={@replay} key={:confirmed} />
            <.figure :if={@level != :none} label={"Would be #{level_name(@level)}"} replay={@replay} key={:open} />
          </div>
          <p class="text-xs/4.5 text-content-muted">
            The last {@replay_days} days of updates, run through {if @changes == [], do: "this number", else: "the edited number"}. Suspected counts the devices it wouldn’t have confirmed.
          </p>
        </section>

        <CountsTowardHealth.card id="update-failures-counts-toward-health" health_status_path={@health_status_path}>
          <CountsTowardHealth.level_chip level={@level} /> {if @level == :none, do: "even once confirmed", else: "once confirmed"}
        </CountsTowardHealth.card>
      </div>

      <section id="update-failures-replaces" class="flex gap-2.5 rounded-card border border-dashed border-line-strong px-4 py-3.5">
        <span class="mt-0.5 lucide-info size-3.5 text-content-muted" aria-hidden="true"></span>
        <div class="flex flex-col gap-1">
          <h3 class="text-ui/4.5 font-medium text-content-strong">This replaces Needs attention’s Failing reason</h3>
          <p class="text-xs/4.5 text-content-body">
            The devices list counted a device as failing while a deployment group held it in the penalty box. It now lists the devices with a confirmed failing updates detection, which can be dismissed. The penalty box still decides when a group stops sending a device updates, and the Updates filter still finds the devices in it. Dismissing one keeps it quiet until the device takes firmware or its group sends different firmware.
          </p>
        </div>
      </section>

      <Dialog.confirm
        :if={@confirm == :off}
        id="update-failures-off-confirm"
        title="Turn off failing updates?"
        on_cancel={JS.push("cancel-save", target: @myself)}
      >
        <p class="text-ui/5 text-content-body">
          No device in {@product.name} will be looked at for failing to take firmware{ends_clause(@open_count, @sees_every_device?)}. Turning it back on starts every device afresh, from its next update.
        </p>
        <:actions>
          <.button id="update-failures-off-confirm-save" style="contrast" phx-click="save" phx-target={@myself}>Turn off</.button>
        </:actions>
      </Dialog.confirm>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:swatch, :string, required: true, doc: "classes for the swatch of the stage it moves a detection to")
  attr(:changed, :boolean, default: false)
  attr(:was, :string, default: nil)
  attr(:error, :string, default: nil)
  slot(:inner_block, required: true)

  # A sentence, marked while its number is changed.
  defp rule(assigns) do
    ~H"""
    <div
      id={"update-failures-rule-#{@id}"}
      class={["flex flex-col gap-1 border-b border-line-subtle px-5 py-3 last:border-b-0", @changed && "bg-warning-soft/40"]}
    >
      <div class="flex items-start gap-2.5">
        <span class={["mt-2.5 h-2 w-3.5 shrink-0 rounded-xs", @swatch]} aria-hidden="true"></span>
        <p class="flex flex-1 flex-wrap items-center gap-x-1.5 gap-y-1 text-ui/7 text-content-body">
          {render_slot(@inner_block)}
        </p>
        <span :if={@changed} class="shrink-0 text-xs/7 text-warning-content">was {@was}</span>
      </div>
      <p :if={@error} class="pl-6 text-xs text-alert">{@error}</p>
    </div>
    """
  end

  # What turning it off ends. A member who sees only some devices counts
  # only theirs, and turning it off ends every one in the product, so they
  # get no count.
  defp ends_line(_open_count, false), do: "Turning it off ends every open detection."
  defp ends_line(0, true), do: nil
  defp ends_line(1, true), do: "Turning it off ends the open detection."
  defp ends_line(open_count, true), do: "Turning it off ends the #{delimited(open_count)} open detections."

  defp ends_clause(_open_count, false), do: ", and every open detection ends"
  defp ends_clause(0, true), do: ""
  defp ends_clause(1, true), do: ", and the open detection ends"
  defp ends_clause(open_count, true), do: ", and the #{delimited(open_count)} open detections end"

  defp level_name(:unhealthy), do: "Unhealthy"
  defp level_name(_warning), do: "Warning"

  attr(:label, :string, required: true)
  attr(:replay, :any, required: true)
  attr(:key, :atom, required: true)

  defp figure(assigns) do
    ~H"""
    <div id={"update-failures-last-month-#{@key}"} class="flex flex-col gap-1">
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
