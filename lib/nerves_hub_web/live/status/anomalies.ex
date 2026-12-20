defmodule NervesHubWeb.Live.Status.Anomalies do
  @moduledoc """
  Where server admins try anomaly detection on a product before its members see it.

  It looks a product up, puts it in preview or takes it out, and lists what
  the detector raises in it (`NervesHub.Anomalies` has the modes). It reaches
  products in every organization, so it's closed to anyone without a
  `server_role` (`NervesHubWeb.Plugs.ServerAuth` for the request,
  `NervesHubWeb.Mounts.RequireServerRole` for the socket). Any server role
  can read it; changing a mode needs `server_role: :admin`. It lists
  anomalies only for a product in preview or on. Where the instance has
  anomalies off (`Anomalies.enabled?/0`), it says so and puts nothing in
  preview, though a product can still be taken out.
  """
  use NervesHubWeb, :live_view

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Products.Product
  alias NervesHubWeb.Components.DateTimes

  require Logger

  @decorate requires_no_permission()
  def mount(_params, _session, socket) do
    socket
    |> page_title("Anomalies")
    |> assign(:search, "")
    |> assign(:results, nil)
    |> assign(:product, nil)
    |> assign(:anomalies, nil)
    |> assign(:counts, [])
    |> ok()
  end

  @decorate requires_no_permission()
  def handle_params(params, _uri, socket) do
    search = params["q"] || ""

    product =
      with id when is_binary(id) <- params["product"],
           {id, ""} <- Integer.parse(id),
           {:ok, product} <- Anomalies.get_product(id) do
        product
      else
        _none -> nil
      end

    socket
    |> assign(:search, search)
    |> assign(:results, if(search != "" and is_nil(product), do: Anomalies.find_products(search)))
    |> assign_product(product)
    |> noreply()
  end

  @decorate requires_no_permission()
  def handle_event("find", %{"q" => search}, socket) do
    search = String.trim(search)

    case Anomalies.find_products(search) do
      [%Product{} = product] -> push_patch(socket, to: ~p"/status/anomalies?#{[q: search, product: product.id]}")
      _none_or_several -> push_patch(socket, to: ~p"/status/anomalies?#{[q: search]}")
    end
    |> noreply()
  end

  # Any server role reads this page, so the event checks for an admin.
  @decorate authorizes_in_body(:server_admin_only)
  def handle_event("set-mode", %{"mode" => mode}, socket) do
    if socket.assigns.current_scope.user.server_role != :admin do
      raise NervesHubWeb.UnauthorizedError
    end

    %{product: product} = socket.assigns

    result =
      case {product, mode} do
        {%Product{}, "preview"} -> Anomalies.set_preview(product, :preview)
        {%Product{}, "off"} -> Anomalies.set_preview(product, :off)
        _other -> {:error, :unknown}
      end

    case result do
      {:ok, product} ->
        # This reaches into any organization, and preview is kept from its
        # members, so the record of who did it is the server's log rather
        # than the organization's Activity.
        Logger.info("A server admin changed a product's anomalies mode",
          user_id: socket.assigns.current_scope.user.id,
          org_id: product.org_id,
          product_id: product.id,
          anomalies: product.anomalies
        )

        socket
        |> assign_product(product)
        |> put_flash(:info, mode_flash(product))
        |> noreply()

      {:error, :on} ->
        socket
        |> put_flash(:error, "Its members have turned anomalies on, so it's theirs to turn off.")
        |> noreply()

      {:error, :disabled} ->
        socket
        |> put_flash(:error, "Anomalies are off for this platform, so nothing can be put in preview.")
        |> noreply()

      {:error, _reason} ->
        socket
        |> put_flash(:error, "That mode couldn't be set.")
        |> noreply()
    end
  end

  defp assign_product(socket, nil) do
    socket
    |> assign(:product, nil)
    |> assign(:anomalies, nil)
    |> assign(:counts, [])
  end

  defp assign_product(socket, %Product{anomalies: :off} = product) do
    socket
    |> assign(:product, product)
    |> assign(:anomalies, nil)
    |> assign(:counts, [])
  end

  defp assign_product(socket, product) do
    socket
    |> assign(:product, product)
    |> assign(:anomalies, Anomalies.list_for_product(product))
    |> assign(:counts, Anomalies.counts_by_detector(product))
  end

  def render(assigns) do
    ~H"""
    <NervesHubWeb.Layouts.no_sidebar flash={@flash} current_scope={@current_scope}>
      <div class="w-full overflow-y-auto">
        <div class="mx-auto flex w-full max-w-6xl flex-col gap-4 p-6 max-sm:p-3">
          <div class="flex flex-col gap-1">
            <h1 class="text-page-title text-content-strong">Anomalies</h1>
            <p class="text-ui/5 text-content-muted">
              Put a product in preview to run the detector on it before its members see what it raises. Turning it on is the product's own call, from its settings.
            </p>
            <p :if={!Anomalies.enabled?()} id="anomalies-disabled" class="text-ui/5 text-content-strong">
              Anomalies are off for this platform (<code class="font-mono">ANOMALIES_ENABLED</code>), so no product is judged or shows any, and none can be put in preview.
            </p>
          </div>

          <form id="anomalies-find" phx-submit="find" class="flex max-w-md gap-2">
            <input
              type="text"
              name="q"
              value={@search}
              placeholder="Product ID or name"
              aria-label="Product ID or name"
              autocomplete="off"
              class="h-8 min-w-0 flex-1 rounded border border-line-control border-b-line-strong bg-surface-raised px-2.5 text-ui text-content-strong placeholder:text-content-faint focus:border-primary focus:ring-3 focus:ring-primary/20 focus:outline-none"
            />
            <.button type="submit">Find</.button>
          </form>

          <section :if={@results} id="anomalies-results" class={card_class()}>
            <p :if={@results == []} class="px-4 py-3.5 text-ui/4.5 text-content-muted">No product matches “{@search}”.</p>
            <.link
              :for={product <- @results}
              patch={~p"/status/anomalies?#{[q: @search, product: product.id]}"}
              class="flex items-center justify-between gap-4 border-b border-line-subtle px-4 py-3 last:border-b-0 hover:bg-surface-muted"
            >
              <span class="min-w-0 truncate text-ui/4.5 text-content-strong">
                <span class="text-content-muted">{product.org.name} /</span> {product.name}
                <span class="font-mono text-xs text-content-faint">#{product.id}</span>
              </span>
              <span class="shrink-0 text-xs text-content-muted">{mode_label(product.anomalies)}</span>
            </.link>
          </section>

          <section :if={@product} id="anomalies-product" class={card_class()}>
            <div class="flex items-center justify-between gap-4 px-4 py-3.5 max-sm:flex-col max-sm:items-stretch">
              <div class="flex min-w-0 flex-col gap-0.5">
                <h2 class="text-card-title text-content-strong">
                  <span class="text-content-muted">{@product.org.name} /</span> {@product.name}
                </h2>
                <p id="anomalies-mode" class="text-ui/4.5 text-content-muted">
                  {mode_label(@product.anomalies)} · {mode_detail(@product.anomalies)}
                </p>
              </div>
              <div :if={@current_scope.user.server_role == :admin && @product.anomalies != :on} class="flex shrink-0 gap-2">
                <.button
                  :if={@product.anomalies == :off and Anomalies.enabled?()}
                  id="anomalies-preview"
                  phx-click="set-mode"
                  phx-value-mode="preview"
                >
                  Put in preview
                </.button>
                <.button :if={@product.anomalies == :preview} id="anomalies-off" phx-click="set-mode" phx-value-mode="off">
                  Take out of preview
                </.button>
              </div>
            </div>
          </section>

          <section :if={@anomalies} id="anomalies-counts" class={card_class()}>
            <h2 class="px-4 py-3.5 text-group-title text-content-strong">By detector version</h2>
            <p :if={@counts == []} class="border-t border-line-subtle px-4 py-3.5 text-ui/4.5 text-content-muted">Nothing raised yet.</p>
            <.table :if={@counts != []} id="anomalies-counts-table" rows={@counts}>
              <:col :let={row} label="Detector">{row.detector} {row.detector_version}</:col>
              <:col :let={row} label="Raised" numeric>{row.total}</:col>
              <:col :let={row} label="Open" numeric>{row.open}</:col>
              <:col :let={row} label="Confirmed" numeric>{row.confirmed}</:col>
              <:col :let={row} label="Expected change" numeric>{row.expected}</:col>
              <:col :let={row} label="Not a problem" numeric>{row.not_a_problem}</:col>
              <:col :let={row} label="Useful" numeric>{row.useful}</:col>
              <:col :let={row} label="Not useful" numeric>{row.not_useful}</:col>
            </.table>
          </section>

          <section :if={@anomalies} id="anomalies-open" class={card_class()}>
            <h2 class="px-4 py-3.5 text-group-title text-content-strong">Open</h2>
            <p :if={@anomalies.open == []} class="border-t border-line-subtle px-4 py-3.5 text-ui/4.5 text-content-muted">None open.</p>
            <.table :if={@anomalies.open != []} id="anomalies-open-table" rows={@anomalies.open}>
              <:col :let={anomaly} label="Device"><span class="font-mono">{anomaly.device.identifier}</span></:col>
              <:col :let={anomaly} label="Metric">{Anomalies.metric_name(anomaly.key)}</:col>
              <:col :let={anomaly} label="Stage">{stage(anomaly)}</:col>
              <:col :let={anomaly} label="Started">{datetime(anomaly.started_at, @time_zone)}</:col>
              <:col :let={anomaly} label="Latest">
                {Anomalies.format_value(anomaly.key, anomaly.latest, anomaly.usual_low, anomaly.usual_high)}, usually {Anomalies.format_range(anomaly.key, anomaly.usual_low, anomaly.usual_high)}
              </:col>
              <:col :let={anomaly} label="Detector">{anomaly.detector} {anomaly.detector_version}</:col>
            </.table>
          </section>

          <section :if={@anomalies} id="anomalies-ended" class={card_class()}>
            <h2 class="px-4 py-3.5 text-group-title text-content-strong">Recently ended</h2>
            <p :if={@anomalies.ended == []} class="border-t border-line-subtle px-4 py-3.5 text-ui/4.5 text-content-muted">None ended yet.</p>
            <.table :if={@anomalies.ended != []} id="anomalies-ended-table" rows={@anomalies.ended}>
              <:col :let={anomaly} label="Device"><span class="font-mono">{anomaly.device.identifier}</span></:col>
              <:col :let={anomaly} label="Metric">{Anomalies.metric_name(anomaly.key)}</:col>
              <:col :let={anomaly} label="Started">{datetime(anomaly.started_at, @time_zone)}</:col>
              <:col :let={anomaly} label="Confirmed">{datetime(anomaly.confirmed_at, @time_zone)}</:col>
              <:col :let={anomaly} label="Ended">{datetime(anomaly.ended_at, @time_zone)} · {how(anomaly)}</:col>
              <:col :let={anomaly} label="Peak">{Anomalies.format_value(anomaly.key, anomaly.peak)}</:col>
              <:col :let={anomaly} label="Detector">{anomaly.detector} {anomaly.detector_version}</:col>
              <:col :let={anomaly} label="Note">{anomaly.note}</:col>
            </.table>
          </section>
        </div>
      </div>
    </NervesHubWeb.Layouts.no_sidebar>
    """
  end

  attr(:id, :string, required: true)
  attr(:rows, :list, required: true)

  slot :col, required: true do
    attr(:label, :string, required: true)
    attr(:numeric, :boolean)
  end

  # A plain table, scrolling sideways on a narrow screen.
  defp table(assigns) do
    ~H"""
    <div class="overflow-x-auto border-t border-line-subtle">
      <table id={@id} class="w-full text-left text-ui/4.5">
        <thead>
          <tr class="border-b border-line-subtle bg-surface-muted">
            <th
              :for={col <- @col}
              scope="col"
              class={["px-4 py-2 text-label font-medium whitespace-nowrap text-content-muted uppercase", col[:numeric] && "text-right"]}
            >
              {col.label}
            </th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows} class="border-b border-line-subtle last:border-b-0">
            <td :for={col <- @col} class={["px-4 py-2.5 text-content-body", col[:numeric] && "text-right font-mono"]}>
              {render_slot(col, row)}
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp card_class(),
    do: "flex flex-col overflow-clip rounded-card border border-line-default bg-surface-raised shadow-card"

  defp mode_flash(%{anomalies: :preview} = product), do: "#{product.name} is in preview."
  defp mode_flash(product), do: "#{product.name} is out of preview."

  defp mode_label(:off), do: "Off"
  defp mode_label(:preview), do: "In preview"
  defp mode_label(:on), do: "On"

  defp mode_detail(:off), do: "Its devices aren't judged."
  defp mode_detail(:preview), do: "Its devices are judged, and its members don't see what's raised."
  defp mode_detail(:on), do: "Its members turned it on, and see what's raised."

  defp stage(%Anomaly{stage: :confirmed}), do: "Confirmed"
  defp stage(%Anomaly{}), do: "Suspected"

  defp how(%Anomaly{end_reason: :recovered}), do: "recovered"
  defp how(%Anomaly{end_reason: :reset}), do: "moved to other firmware"
  defp how(%Anomaly{end_reason: :offline}), do: "stopped reporting"
  defp how(%Anomaly{end_reason: :switched_off}), do: "switched off"
  defp how(%Anomaly{end_reason: :moved}), do: "moved to another product"
  defp how(%Anomaly{end_reason: :dismissed, feedback: :expected}), do: "dismissed, expected change"
  defp how(%Anomaly{end_reason: :dismissed}), do: "dismissed, not a problem"

  defp datetime(nil, _time_zone), do: "—"
  defp datetime(at, time_zone), do: DateTimes.to_local_string(at, time_zone, :short_datetime, false)
end
