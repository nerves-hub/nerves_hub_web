defmodule NervesHubWeb.Components.HealthStatusSection do
  @moduledoc """
  The Health signals page's Health status settings: what each kind of
  detection counts as toward a device's status in the product
  (`NervesHub.HealthDetections.HealthStatusSettings`), with an example of how
  a status is worked out from them.

  Edited as a draft and saved whole (`HealthDetections.save_health_status/3`)
  by a member with `product:update`; anyone else who sees the page reads it.
  Saving queues the status of every device it could change to be worked out
  again. Beside each kind is how many are open now on the devices the viewer
  sees (`HealthDetections.open_counts/2`). Flapping connections, anomalies
  and outliers are listed only where the product has them. Alarms are
  listed last: what each counts as is its rule's to say, so the row sums up
  the rules and links to the Alarms settings, which edit them.
  """

  use NervesHubWeb, :live_component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]

  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.HealthStatusSettings, as: Settings

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    product = assigns.product

    socket =
      assign(
        socket,
        Map.take(assigns, [:id, :current_scope, :product, :flapping?, :anomalies?, :outliers?, :alarms_path])
      )

    cond do
      !socket.assigns[:loaded?] ->
        socket
        |> assign(:loaded?, true)
        |> assign(:counts, HealthDetections.open_counts(socket.assigns.current_scope, product))
        |> reset_draft(HealthDetections.health_status(product))
        |> ok()

      # Saved elsewhere while this was open, with nothing changed here: show
      # what was saved.
      HealthDetections.health_status(product) != socket.assigns.saved and changes(socket.assigns) == [] ->
        socket
        |> reset_draft(HealthDetections.health_status(product))
        |> ok()

      true ->
        ok(socket)
    end
  end

  defp reset_draft(socket, %Settings{} = saved) do
    socket
    |> assign(:saved, saved)
    |> assign(:draft, Map.new(Settings.kinds(), &{&1, Atom.to_string(Map.fetch!(saved, &1))}))
  end

  ## Events

  @impl Phoenix.LiveComponent
  @decorate requires_permission(:"product:update")
  def handle_event("change", %{"health_status" => params}, socket) do
    draft =
      Map.new(Settings.kinds(), fn kind ->
        value = Map.get(params, Atom.to_string(kind), socket.assigns.draft[kind])
        {kind, if(value in choices(kind), do: value, else: socket.assigns.draft[kind])}
      end)

    socket
    |> assign(:draft, draft)
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("change", _params, socket), do: noreply(socket)

  @decorate requires_membership()
  def handle_event("discard", _params, socket) do
    socket
    |> reset_draft(HealthDetections.health_status(socket.assigns.product))
    |> noreply()
  end

  @decorate requires_permission(:"product:update")
  def handle_event("save", _params, %{assigns: assigns} = socket) do
    if changes(assigns) == [] do
      noreply(socket)
    else
      case HealthDetections.save_health_status(assigns.product, assigns.draft, assigns.current_scope.user) do
        {:ok, product} ->
          send(self(), {__MODULE__, :saved, product})

          socket
          |> assign(:product, product)
          |> reset_draft(HealthDetections.health_status(product))
          |> noreply()

        {:error, _error} ->
          send(self(), {__MODULE__, :flash, :error, "What counts toward health couldn't be saved."})
          noreply(socket)
      end
    end
  end

  ## The draft

  # Each kind the draft changes, as `{kind, saved, draft}`.
  defp changes(%{saved: saved, draft: draft}) do
    for kind <- Settings.kinds(),
        Atom.to_string(Map.fetch!(saved, kind)) != draft[kind],
        do: {kind, Map.fetch!(saved, kind), draft[kind]}
  end

  defp choices(kind), do: Enum.map(Settings.choices(kind), &Atom.to_string/1)

  ## Drawing

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assigns
      |> assign(:editable?, authorized?(:"product:update", assigns.current_scope))
      |> assign(:changes, changes(assigns))
      |> assign(:rows, rows(assigns))

    ~H"""
    <div id={@id} class="flex flex-col gap-4 px-6 pt-5 pb-8 max-sm:px-4 max-sm:pt-3">
      <div class="flex flex-wrap items-start justify-between gap-x-6 gap-y-3">
        <div class="flex min-w-0 flex-col gap-1">
          <h2 class="text-section-title text-content-strong">Health status</h2>
          <p class="text-xs/4.5 text-content-body">
            How each device's Healthy, Warning or Unhealthy is worked out.
            <span :if={@editable? && @changes != []} id="health-status-unsaved" class="font-medium text-warning-content">
              {count_noun(length(@changes), "unsaved change", "unsaved changes")}
            </span>
          </p>
        </div>
        <div :if={@editable?} class="flex shrink-0 gap-2">
          <.button size="sm" phx-click="discard" phx-target={@myself} disabled={@changes == []}>Discard</.button>
          <.button id="health-status-save" style="primary" size="sm" type="submit" form="health-status-form" disabled={@changes == []}>
            Save
          </.button>
        </div>
      </div>

      <.example draft={@draft} />

      <form id="health-status-form" phx-change="change" phx-submit="save" phx-target={@myself}>
        <section class="overflow-hidden rounded-card border border-line-default bg-surface-raised">
          <div class="flex items-baseline justify-between gap-4 border-b border-line-default px-5 py-3">
            <h3 class="text-card-title text-content-strong">What counts toward health</h3>
            <span class="text-xs text-content-muted">Open now</span>
          </div>

          <.row :for={row <- @rows} row={row} saved={@saved} draft={@draft} count={@counts[row.kind]} editable?={@editable?} />
          <.alarms_row alarms={HealthDetections.alarm_settings(@product)} count={@counts[:alarm]} path={@alarms_path} />
        </section>
      </form>

      <div class="flex flex-col gap-2 text-xs/4.5 text-content-muted">
        <p>
          Any detection can be dismissed, a threshold too. It stops counting at once, and a dismissed threshold counts again only after the metric is back within its warning level and crosses it again.
        </p>
        <p>
          Each detector's own settings (its metrics, levels and how soon it confirms) are on its page to the left.
        </p>
      </div>
    </div>
    """
  end

  # The rows of what counts, of the detections the product has.
  defp rows(assigns) do
    Enum.concat([
      [
        %{
          kind: :threshold_warning,
          swatch: "bg-warning",
          lead: "A threshold at its ",
          name: "warning level",
          tail: " makes a device",
          ending: "as soon as it opens."
        },
        %{
          kind: :threshold_alert,
          swatch: "bg-alert",
          lead: "A threshold at its ",
          name: "alert level",
          tail: " makes a device",
          ending: "as soon as it rises."
        }
      ],
      if(assigns.flapping?,
        do: [
          %{kind: :flapping, swatch: "bg-flapping", lead: "A ", name: "flapping connection", tail: ", once confirmed,"}
        ],
        else: []
      ),
      [
        %{
          kind: :update_failure,
          swatch: "bg-update-failure",
          lead: "A run of ",
          name: "failing updates",
          tail: ", once confirmed,"
        }
      ],
      if(assigns.anomalies?,
        do: [
          %{
            kind: :anomaly,
            swatch: "bg-anomaly",
            lead: "An ",
            name: "anomaly",
            tail: ", once confirmed,",
            note:
              if(assigns.product.anomalies != :on,
                do: "Counts once anomalies are on for this product, not while they're in preview."
              )
          }
        ],
        else: []
      ),
      if(assigns.outliers?,
        do: [
          %{
            kind: :outlier,
            swatch: "bg-outlier",
            lead: "An ",
            name: "outlier",
            tail: ", once confirmed,",
            note:
              if(assigns.product.anomalies != :on,
                do: "Counts once anomalies are on for this product, not while they're in preview."
              )
          }
        ],
        else: []
      )
    ])
  end

  attr(:row, :map, required: true, doc: "from `rows/1`")
  attr(:saved, Settings, required: true)
  attr(:draft, :map, required: true)
  attr(:count, :integer, default: 0)
  attr(:editable?, :boolean, required: true)

  # A sentence with what the kind counts as in it, marked while it's changed.
  defp row(%{row: row} = assigns) do
    assigns =
      assigns
      |> assign(row)
      |> assign(:changed?, Atom.to_string(Map.fetch!(assigns.saved, row.kind)) != assigns.draft[row.kind])
      |> assign(:counts?, assigns.draft[row.kind] != "none")

    ~H"""
    <div id={"health-status-#{@kind}"} class={["flex flex-col gap-1 border-b border-line-subtle px-5 py-3.5 last:border-b-0", @changed? && "bg-warning-soft/40"]}>
      <div class="flex items-center justify-between gap-4">
        <div class="flex flex-wrap items-center gap-2 text-sm/5 text-content-body">
          <span class={["size-2.5 shrink-0 rounded-xs", @swatch]} aria-hidden="true"></span>
          <span>
            {@lead}<span class="font-semibold text-content-strong">{@name}</span>{@tail}<span :if={@counts? and @kind not in [:threshold_warning, :threshold_alert]}> makes a device</span>
          </span>
          <.level_select kind={@kind} value={@draft[@kind]} editable?={@editable?} />
          <span :if={@row[:ending] && @counts?}>{@row[:ending]}</span>
        </div>
        <div class="flex shrink-0 items-center gap-3">
          <span :if={@changed?} class="text-xs text-warning-content">was {level_word(Map.fetch!(@saved, @kind))}</span>
          <span class="font-mono text-xs text-content-body">{delimited(@count || 0)}</span>
        </div>
      </div>
      <p :if={@row[:note]} class="pl-4.5 text-xs text-content-muted">{@row[:note]}</p>
    </div>
    """
  end

  attr(:alarms, AlarmSettings, required: true)
  attr(:count, :integer, default: 0)
  attr(:path, :string, required: true, doc: "the Alarms settings, where the rules are edited")

  # Alarms count as their rules say, so the row sums the rules up rather
  # than picking a level.
  defp alarms_row(assigns) do
    assigns =
      assign(assigns,
        unhealthy: Enum.count(assigns.alarms.rules, &(&1.counts_as == :unhealthy)),
        warning: Enum.count(assigns.alarms.rules, &(&1.counts_as == :warning))
      )

    ~H"""
    <div id="health-status-alarm" class="flex items-center justify-between gap-4 border-b border-line-subtle px-5 py-3.5 last:border-b-0">
      <div class="flex flex-wrap items-center gap-2 text-sm/5 text-content-body">
        <span class="size-2.5 shrink-0 rounded-xs bg-alarm" aria-hidden="true"></span>
        <span>An <span class="font-semibold text-content-strong">alarm</span>, once confirmed, counts as its rule says:</span>
        <span :if={@unhealthy > 0} class="inline-flex h-5 items-center gap-1 rounded-sm bg-alert-soft px-1.5 text-xs text-alert-content">
          <span class="size-1.5 rounded-full bg-alert" aria-hidden="true"></span> {count_noun(@unhealthy, "rule", "rules")}
        </span>
        <span :if={@warning > 0} class="inline-flex h-5 items-center gap-1 rounded-sm bg-warning-soft px-1.5 text-xs text-warning-content">
          <span class="size-1.5 rounded-full bg-warning" aria-hidden="true"></span> {count_noun(@warning, "rule", "rules")}
        </span>
        <span class="text-xs text-content-muted">
          {if @unhealthy + @warning > 0, do: "any other", else: "any alarm"} {other_word(@alarms.default)}
        </span>
        <.link id="health-status-alarm-edit" patch={@path} class="text-xs font-medium text-primary hover:underline light:text-indigo-600">
          Edit in Alarms →
        </.link>
      </div>
      <span class="shrink-0 font-mono text-xs text-content-body">{delimited(@count || 0)}</span>
    </div>
    """
  end

  defp other_word(:none), do: "doesn't count"
  defp other_word(level), do: "counts as #{level_word(level)}"

  attr(:kind, :atom, required: true)
  attr(:value, :string, required: true)
  attr(:editable?, :boolean, required: true)

  defp level_select(assigns) do
    ~H"""
    <label class="grid h-7 grid-cols-1 rounded border border-line-control bg-surface-raised">
      <span class="sr-only">Counts as</span>
      <span class={["pointer-events-none col-start-1 row-start-1 ml-2 size-1.5 self-center rounded-full", dot(@value)]} aria-hidden="true"></span>
      <select
        id={"health-status-#{@kind}-level"}
        name={"health_status[#{@kind}]"}
        disabled={!@editable?}
        class="col-start-1 row-start-1 h-full cursor-pointer appearance-none border-0 bg-transparent bg-none py-0 pr-7 pl-5.5 text-ui font-medium text-content-strong focus:ring-0 disabled:cursor-default disabled:opacity-60"
      >
        {Phoenix.HTML.Form.options_for_select(Enum.map(Settings.choices(@kind), &{option_label(&1), Atom.to_string(&1)}), @value)}
      </select>
      <span class="pointer-events-none col-start-1 row-start-1 mr-2 lucide-chevron-down size-3 self-center justify-self-end text-content-muted" aria-hidden="true"></span>
    </label>
    """
  end

  attr(:draft, :map, required: true)

  # How a status comes from the draft, on three detections: a threshold at
  # its warning level, a confirmed anomaly and a suspected flapping
  # connection.
  defp example(assigns) do
    threshold = assigns.draft.threshold_warning
    anomaly = assigns.draft.anomaly

    counting =
      Enum.reject([{threshold, "Memory over 85%"}, {anomaly, "Memory anomaly"}], fn {level, _name} ->
        level == "none"
      end)

    status = if Enum.any?(counting, &(elem(&1, 0) == "unhealthy")), do: "unhealthy", else: "warning"
    {_level, lead} = Enum.find(counting, &(elem(&1, 0) == status))

    assigns = assign(assigns, threshold: threshold, anomaly: anomaly, status: status, lead: lead)

    ~H"""
    <section id="health-status-example" class="flex items-center gap-5 rounded-card border border-line-default bg-surface-raised px-5 py-4 @max-5xl:flex-col @max-5xl:items-stretch">
      <div class="flex w-50 shrink-0 flex-col gap-1.5 @max-5xl:w-auto">
        <p class="text-label text-content-muted uppercase">For example</p>
        <p class="text-xs/4.5 text-content-body">A device's status is the worst of the detections that count.</p>
      </div>
      <div class="flex grow flex-col gap-1.5">
        <.example_row swatch="bg-warning" name="Memory over 85%" level={@threshold} />
        <.example_row swatch="bg-anomaly" name="Memory anomaly, confirmed" level={@anomaly} />
        <div class="flex items-center justify-between gap-3 rounded-sm border border-dashed border-line-default px-2.5 py-1.5 text-xs/4">
          <span class="flex items-center gap-2 text-content-muted">
            <span class="size-2 shrink-0 rounded-xs inset-ring inset-ring-flapping flapping-hatch" aria-hidden="true"></span> Flapping, suspected
          </span>
          <span class="text-content-muted">{if @draft.flapping == "none", do: "doesn't count", else: "counts once confirmed"}</span>
        </div>
      </div>
      <span class="lucide-arrow-right size-5 text-content-faint @max-5xl:hidden" aria-hidden="true"></span>
      <div class="flex w-50 shrink-0 flex-col items-start gap-1.5 @max-5xl:w-auto">
        <.badge tone={if @status == "unhealthy", do: "alert", else: "warning"} dot>
          {level_word(@status)}<span class="font-normal"> · {@lead}</span>
        </.badge>
        <p class="text-xs/4 text-content-muted">Nothing counting: Healthy, or Unknown before its first readings.</p>
      </div>
    </section>
    """
  end

  attr(:swatch, :string, required: true)
  attr(:name, :string, required: true)
  attr(:level, :string, required: true)

  defp example_row(assigns) do
    ~H"""
    <div class="flex items-center justify-between gap-3 rounded-sm border border-line-subtle px-2.5 py-1.5 text-xs/4">
      <span class="flex items-center gap-2 text-content-strong">
        <span class={["size-2 shrink-0 rounded-xs", @swatch]} aria-hidden="true"></span> {@name}
      </span>
      <span class={if @level == "none", do: "text-content-muted", else: level_text(@level)}>
        {if @level == "none", do: "doesn't count", else: "counts as #{level_word(@level)}"}
      </span>
    </div>
    """
  end

  defp option_label(:none), do: "doesn't count"
  defp option_label(level), do: level_word(level)

  defp level_word(level) when level in [:unhealthy, "unhealthy"], do: "Unhealthy"
  defp level_word(level) when level in [:warning, "warning"], do: "Warning"
  defp level_word(_none), do: "doesn't count"

  defp level_text("unhealthy"), do: "text-alert-content"
  defp level_text(_warning), do: "text-warning-content"

  defp dot("unhealthy"), do: "bg-alert"
  defp dot("warning"), do: "bg-warning"
  defp dot(_none), do: "bg-content-faint"
end
