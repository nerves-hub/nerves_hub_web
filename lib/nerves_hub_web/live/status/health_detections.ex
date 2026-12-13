defmodule NervesHubWeb.Live.Status.HealthDetections do
  @moduledoc """
  Where server admins check threshold detections against the health status devices have now.

  Health evaluation keeps a threshold detection for each metric over a
  threshold, beside the status it stores in `device_health`. Before status
  is worked out from detections instead, this page compares the two across
  every organization (`NervesHub.HealthDetections.ThresholdDetector.compare/0`):
  how many devices would keep their status, how many wouldn't, and some of
  those that wouldn't. Disconnects is left out of the stored status, since
  it's to be removed, and the devices whose status it raises are counted
  apart.

  It reaches every organization, so it's closed to anyone without a
  `server_role` (`NervesHubWeb.Plugs.ServerAuth` for the request,
  `NervesHubWeb.Mounts.RequireServerRole` for the socket). It only reads.
  """
  use NervesHubWeb, :live_view

  import NervesHubWeb.Components.StatusPage

  alias NervesHub.HealthDetections.ThresholdDetector
  alias Phoenix.LiveView.AsyncResult

  # The most products the table lists.
  @products_shown 50

  @impl Phoenix.LiveView
  @decorate requires_no_permission()
  def mount(_params, _session, socket) do
    socket
    |> page_title("Health detections")
    |> assign(:comparison, AsyncResult.loading())
    |> assign(:products_shown, @products_shown)
    |> compare()
    |> ok()
  end

  @impl Phoenix.LiveView
  @decorate requires_no_permission()
  def handle_event("compare", _params, socket) do
    socket
    |> assign(:comparison, AsyncResult.loading(socket.assigns.comparison))
    |> compare()
    |> noreply()
  end

  @impl Phoenix.LiveView
  def handle_async(:compare, {:ok, comparison}, socket) do
    socket
    |> assign(:comparison, AsyncResult.ok(socket.assigns.comparison, comparison))
    |> noreply()
  end

  def handle_async(:compare, {:exit, reason}, socket) do
    socket
    |> assign(:comparison, AsyncResult.failed(socket.assigns.comparison, {:exit, reason}))
    |> noreply()
  end

  # Every device in every product, so it's read once the page is up rather
  # than in the request that serves it.
  defp compare(socket) do
    if connected?(socket),
      do: start_async(socket, :compare, &ThresholdDetector.compare/0),
      else: socket
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <NervesHubWeb.Layouts.no_sidebar flash={@flash} current_scope={@current_scope}>
      <div class="w-full overflow-y-auto">
        <div class="mx-auto flex w-full max-w-6xl flex-col gap-4 p-6 max-sm:p-3">
          <div class="flex items-start justify-between gap-4 max-sm:flex-col">
            <div class="flex flex-col gap-1">
              <h1 class="text-page-title text-content-strong">Health detections</h1>
              <p class="max-w-3xl text-ui/5 text-content-muted">
                Each metric over a threshold is kept as a detection beside the device’s health status. Before status comes from detections, this compares the two. Disconnects is left out of the status, since it’s being removed.
              </p>
            </div>
            <.button id="health-detections-compare" phx-click="compare" disabled={@comparison.loading}>
              Compare again
            </.button>
          </div>

          <p :if={@comparison.loading} id="health-detections-loading" class="text-ui/5 text-content-muted">Comparing every device…</p>
          <p :if={@comparison.failed} id="health-detections-failed" class="text-ui/5 text-content-strong">
            The comparison didn’t finish. Try again.
          </p>

          <.async_result :let={comparison} assign={@comparison}>
            <div class="flex flex-col gap-4">
              <section id="health-detections-totals" class={[card_class(), "grid grid-cols-4 max-sm:grid-cols-2"]}>
                <.figure label="Not healthy" value={comparison.total.not_healthy} detail="Warning or unhealthy now" />
                <.figure label="Same" value={comparison.total.same} detail="Detections give the same status" />
                <.figure label="Different" value={comparison.total.different} detail="Detections give another status" />
                <.figure label="Raised by Disconnects" value={comparison.total.disconnects} detail="Healthier once it’s removed" />
              </section>

              <section id="health-detections-products" class={card_class()}>
                <h2 class="px-4 py-3.5 text-group-title text-content-strong">By product</h2>
                <p :if={comparison.products == []} class="border-t border-line-subtle px-4 py-3.5 text-ui/4.5 text-content-muted">
                  No device is warning, unhealthy or has a threshold detection open.
                </p>
                <.table :if={comparison.products != []} id="health-detections-products-table" rows={Enum.take(comparison.products, @products_shown)}>
                  <:col :let={row} label="Product">
                    <span class="text-content-muted">{row.org_name} /</span> {row.product_name}
                  </:col>
                  <:col :let={row} label="Not healthy" numeric>{row.counts.not_healthy}</:col>
                  <:col :let={row} label="Same" numeric>{row.counts.same}</:col>
                  <:col :let={row} label="Different" numeric>{row.counts.different}</:col>
                  <:col :let={row} label="Raised by Disconnects" numeric>{row.counts.disconnects}</:col>
                </.table>
                <p
                  :if={length(comparison.products) > @products_shown}
                  class="border-t border-line-subtle px-4 py-3 text-ui/4.5 text-content-muted"
                >
                  And {length(comparison.products) - @products_shown} more, with fewer differences.
                </p>
              </section>

              <section id="health-detections-examples" class={card_class()}>
                <h2 class="px-4 py-3.5 text-group-title text-content-strong">Devices that differ</h2>
                <p :if={comparison.examples == []} class="border-t border-line-subtle px-4 py-3.5 text-ui/4.5 text-content-muted">
                  None. Every device’s detections give it the status it has.
                </p>
                <.table :if={comparison.examples != []} id="health-detections-examples-table" rows={comparison.examples}>
                  <:col :let={row} label="Device"><span class="font-mono">{row.identifier}</span></:col>
                  <:col :let={row} label="Product">
                    <span class="text-content-muted">{row.org_name} /</span> {row.product_name}
                  </:col>
                  <:col :let={row} label="Status">{status_label(row.status)}</:col>
                  <:col :let={row} label="Without Disconnects">{status_label(row.stored)}</:col>
                  <:col :let={row} label="From detections">{status_label(row.detected)}</:col>
                  <:col :let={row} label="Open detections">
                    <span class="font-mono">{if row.keys == [], do: "None", else: Enum.join(row.keys, ", ")}</span>
                  </:col>
                </.table>
              </section>
            </div>
          </.async_result>
        </div>
      </div>
    </NervesHubWeb.Layouts.no_sidebar>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :integer, required: true)
  attr(:detail, :string, required: true)

  defp figure(assigns) do
    ~H"""
    <div class="flex flex-col gap-1 border-r border-line-subtle px-4 py-3.5 last:border-r-0 max-sm:border-b">
      <span class="text-label font-medium text-content-muted uppercase">{@label}</span>
      <span class="text-figure text-content-strong">{@value}</span>
      <span class="text-ui/4.5 text-content-muted">{@detail}</span>
    </div>
    """
  end

  defp status_label(:unhealthy), do: "Unhealthy"
  defp status_label(:warning), do: "Warning"
  defp status_label(nil), do: "—"
end
