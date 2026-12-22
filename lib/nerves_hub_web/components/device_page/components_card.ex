defmodule NervesHubWeb.Components.DevicePage.ComponentsCard do
  @moduledoc """
  The Details tab's Components card: every component the device has reported,
  with its version, what it last reported and how its update is going
  (`ComponentStatuses`). A row opens that component's side panel on the
  Components tab.

  There's room for eight. With more, the components that need attention get a
  row first, then those updating, then the rest, still in the Components tab's
  order, and the footer counts what's left.

  The card is laid out by its own width, not the screen's: it can be in either
  column, beside a sidebar that opens and closes. Under 33rem each row's version
  and report go on a line under its name.
  """

  use NervesHubWeb, :component

  alias NervesHub.Devices.DeviceComponent
  alias NervesHubWeb.Components.DevicePage.ComponentReadings
  alias NervesHubWeb.Components.DevicePage.ComponentStatuses
  alias NervesHubWeb.Components.Fleet

  @max_rows 8

  attr(:rows, :list, required: true, doc: "every component, from `ComponentStatuses.load/2`")
  attr(:reported_at, :any, required: true, doc: "when the device last said anything about them")
  attr(:away, :atom, required: true, doc: "from `ComponentStatuses.away/2`")
  attr(:path, :string, required: true, doc: "the Components tab's")
  attr(:time_zone, :string, required: true)

  @doc "The card's contents, for a card that is a `@container`."
  def render(assigns) do
    {shown, left} = pick(assigns.rows)

    assigns =
      assigns
      |> assign(shown: shown, footer: footer(assigns.rows, left, assigns.away))
      |> assign(:attention, Enum.count(assigns.rows, &ComponentStatuses.attention?/1))
      |> assign(:updating, Enum.count(assigns.rows, &ComponentStatuses.updating?/1))

    ~H"""
    <div class="flex min-h-12 shrink-0 flex-wrap content-center items-center justify-between gap-x-3 gap-y-0.5 px-4 py-2.5">
      <div class="flex min-w-0 flex-wrap items-center gap-x-2.5 gap-y-1">
        <h2 class="text-sm/4.5 font-semibold text-content-strong">Components</h2>
        <div id="components-card-summary" class="flex flex-wrap gap-1.5">
          <.badge :if={@attention > 0} tone="alert" dot>{@attention} {attention_label(@attention)}</.badge>
          <.badge :if={@updating > 0} tone={if @away, do: "neutral", else: "notice"} dot>{@updating} {updating_label(@away)}</.badge>
          <.badge :if={@attention == 0 and @updating == 0} tone={if @away, do: "neutral", else: "success"} dot>All working</.badge>
        </div>
      </div>
      <ComponentStatuses.reported id="components-card-reported" at={@reported_at} class="whitespace-nowrap">Reported</ComponentStatuses.reported>
    </div>

    <div class="flex flex-col px-4">
      <p :if={@away} id="components-card-away" class="border-t border-line-subtle py-2.5 text-xs text-content-body">{ComponentStatuses.away_note(@away)}</p>
      <.row :for={row <- @shown} row={row} away={@away} path={@path} time_zone={@time_zone} />
    </div>

    <div class="flex h-10 shrink-0 items-center justify-between gap-3 rounded-b-card border-t border-line-default bg-surface-muted px-4 text-xs">
      <p id="components-card-count" class="min-w-0 truncate text-content-muted">
        {elem(@footer, 0)}<span class="@max-[33rem]:hidden">: {elem(@footer, 1)}</span>
      </p>
      <.link patch={@path} class="shrink-0 font-medium text-content-strong underline decoration-line-strong underline-offset-4 hover:decoration-content-muted">
        View components
      </.link>
    </div>
    """
  end

  attr(:row, :map, required: true)
  attr(:away, :atom, required: true)
  attr(:path, :string, required: true)
  attr(:time_zone, :string, required: true)

  # Name, version, report and status in columns, with the note under them all.
  # Without the room for that, the status sits beside the name, and the version
  # and report share the line under it, where a dash for either would mark a
  # column that isn't there.
  defp row(assigns) do
    %{row: %{component: component, update: update} = row} = assigns

    assigns =
      assign(assigns,
        component: component,
        version?: DeviceComponent.version(component) != nil or ComponentStatuses.change(row) != nil,
        percent: ComponentStatuses.progress(update),
        reported?: ComponentReadings.any?(component)
      )

    ~H"""
    <.link
      id={"components-card-#{@component.id}"}
      patch={"#{@path}?component=#{@component.id}"}
      class={[
        "group grid grid-cols-[minmax(6.5rem,8.5rem)_6.75rem_minmax(8.5rem,1fr)_6.75rem] items-center gap-x-3 gap-y-px border-t border-line-subtle pt-2.25 pb-2.5",
        "@max-[33rem]:grid-cols-[minmax(0,1fr)_auto] @max-[33rem]:gap-y-0.5 @max-[33rem]:pt-2.5"
      ]}
    >
      <span class="truncate text-ui/4 font-medium text-content-strong decoration-line-strong underline-offset-4 group-hover:underline">
        {DeviceComponent.display_name(@component)}
      </span>
      <span class="contents @max-[33rem]:col-span-full @max-[33rem]:row-start-2 @max-[33rem]:flex @max-[33rem]:min-w-0 @max-[33rem]:flex-wrap @max-[33rem]:items-center @max-[33rem]:gap-x-3 @max-[33rem]:gap-y-0.5">
        <span class={[
          "min-w-0 font-mono text-xs",
          if(@row.status == :missing, do: "text-line-strong", else: "text-content-strong"),
          !@version? && "@max-[33rem]:hidden"
        ]}>
          <ComponentStatuses.versions row={@row} />
        </span>
        <%= cond do %>
          <% @percent -> %>
            <ComponentStatuses.progress_line update={@row.update} away={@away} class="w-25 bg-line-default" />
          <% @reported? -> %>
            <ComponentReadings.brief component={@component} stale={@away != nil} />
          <% true -> %>
            <span class="text-xs text-content-faint @max-[33rem]:hidden">—</span>
        <% end %>
      </span>
      <span class="flex justify-self-end @max-[33rem]:col-start-2 @max-[33rem]:row-start-1">
        <ComponentStatuses.pill status={@row.status} away={@away} />
      </span>
      <ComponentStatuses.note row={@row} away={@away} time_zone={@time_zone} quiet class="col-span-full" />
    </.link>
    """
  end

  # The components that get a row, and those there's no room for, each in the
  # order they came.
  defp pick(rows) do
    shown = rows |> Enum.sort_by(&rank/1) |> Enum.take(@max_rows) |> MapSet.new(& &1.component.id)
    Enum.split_with(rows, &(&1.component.id in shown))
  end

  defp rank(row) do
    cond do
      ComponentStatuses.attention?(row) -> 0
      ComponentStatuses.updating?(row) -> 1
      true -> 2
    end
  end

  # What the card holds, or what it had no room for, and the breakdown a narrow
  # card leaves out.
  defp footer(rows, [], _away) do
    namespaces =
      rows
      |> Enum.chunk_by(& &1.component.namespace)
      |> Enum.map(fn [first | _] = group -> namespace_count(first.component.namespace, length(group)) end)

    {Fleet.count_noun(length(rows), "component", "components"), join_and(namespaces)}
  end

  defp footer(_rows, left, away) do
    counts = Enum.frequencies_by(left, &rank/1)

    doing =
      for {rank, label} <- [{0, attention_label(counts[0])}, {1, updating_label(away)}, {2, "working"}],
          count = counts[rank],
          do: "#{count} #{label}"

    {"#{length(left)} more", join_and(doing)}
  end

  defp namespace_count("container", count), do: Fleet.count_noun(count, "container", "containers")
  defp namespace_count("custom", count), do: "#{count} custom"
  defp namespace_count(namespace, count), do: "#{count} #{DeviceComponent.namespace_label(namespace)}"

  defp attention_label(1), do: "needs attention"
  defp attention_label(_count), do: "need attention"

  # A device that's away isn't getting on with them.
  defp updating_label(nil), do: "updating"
  defp updating_label(_away), do: "unfinished"

  defp join_and([one]), do: one
  defp join_and(items), do: "#{items |> Enum.drop(-1) |> Enum.join(", ")} and #{List.last(items)}"
end
