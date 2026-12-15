defmodule NervesHubWeb.Components.CountsTowardHealth do
  @moduledoc """
  What a kind of detection counts as toward a device's health status.

  The Health signals page's Settings sections show it beside their own
  settings: a `level_chip/1` for each level, inside a `card/1` that links to
  the Health status section, where it's changed.
  """
  use NervesHubWeb, :component

  attr(:id, :string, required: true)
  attr(:health_status_path, :string, default: nil, doc: "the Health status section, or nil for no link")
  slot(:inner_block, required: true, doc: "what it counts as, with a `level_chip/1` for each level")
  slot(:note, doc: "a line under it, such as when it counts")

  @doc "The Counts toward health card."
  def card(assigns) do
    ~H"""
    <section id={@id} class="flex flex-col gap-2 rounded-card border border-line-default bg-surface-raised px-4 py-3.5">
      <h3 class="text-ui/4.5 font-semibold text-content-strong">Counts toward health</h3>
      <p class="flex flex-wrap items-center gap-x-2 gap-y-1 text-ui/4.5 text-content-body">
        {render_slot(@inner_block)}
      </p>
      <p :for={note <- @note} class="text-xs/4 text-content-muted">{render_slot(note)}</p>
      <.link :if={@health_status_path} patch={@health_status_path} class="self-start text-xs font-medium text-primary hover:text-primary-hover">
        Change in Health status →
      </.link>
    </section>
    """
  end

  attr(:level, :atom, required: true, values: [:none, :warning, :unhealthy])

  @doc "A level a detection can count as, as the status badges name it."
  def level_chip(%{level: :none} = assigns) do
    ~H"""
    <span class="inline-flex items-center gap-1.25 rounded-full bg-surface-muted px-1.75 py-px text-xs/4 font-medium text-content-body">
      <span class="size-1.5 rounded-full bg-content-faint"></span> Doesn’t count
    </span>
    """
  end

  def level_chip(assigns) do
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
end
