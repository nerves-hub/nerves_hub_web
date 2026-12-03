defmodule NervesHubWeb.Components.DeploymentGroupPage.ComponentRollout do
  @moduledoc """
  The Components part of a deployment group's rollout card: how each
  component artifact the current release carries is going, from
  `NervesHub.ComponentUpdates.Rollout`.

  One row per artifact, counted over components on the group's devices that
  run the release's firmware: a bar, and how many are done, updating,
  waiting to be reached, failed, or sent but can't be confirmed. Then a row
  for each model with a version uploaded that the release leaves alone.
  """
  use NervesHubWeb, :component

  import NervesHubWeb.Components.ComponentPages, only: [model_path: 2]
  import NervesHubWeb.Components.Fleet, only: [delimited: 1, count_noun: 3]

  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.Devices.DeviceComponent

  attr(:rollout, :map, required: true, doc: "what `NervesHub.ComponentUpdates.Rollout.for_group/1` returns")
  attr(:version, :string, required: true, doc: "the release's firmware version")
  attr(:devices, :integer, required: true, doc: "how many of the group's devices run it")
  attr(:current_scope, :map, required: true)

  def section(assigns) do
    ~H"""
    <div id="rollout-components" class="border-t border-line-subtle">
      <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1 px-5 pt-3.5 pb-2.5">
        <div class="flex min-w-0 flex-wrap items-baseline gap-x-2.5 gap-y-1">
          <h3 class="text-label text-content-muted uppercase">Components</h3>
          <p class="text-xs text-content-muted">
            Each device updates these once it’s on <span class="font-mono">{@version}</span>, {counted_on(@devices)}
          </p>
        </div>
        <.link navigate={~p"/org/#{@current_scope.org}/#{@current_scope.product}/components"} class="shrink-0 text-xs text-notice-content hover:underline">
          Open Components
        </.link>
      </div>

      <ul aria-label="Components">
        <li
          :for={row <- @rollout.rows}
          id={"rollout-component-#{row.artifact.uuid}"}
          class="flex items-center gap-6 border-t border-line-subtle px-5 py-2.5 @max-3xl/rollout:flex-col @max-3xl/rollout:items-stretch @max-3xl/rollout:gap-2"
        >
          <div class="flex w-60 min-w-0 shrink-0 flex-col gap-0.5 @max-3xl/rollout:w-auto">
            <.link navigate={model_path(@current_scope, row.artifact)} class="truncate text-ui/4.5 font-medium text-content-strong hover:underline">
              {DeviceComponent.model_label(Map.merge(row, Map.take(row.artifact, [:vendor, :model])))}
            </.link>
            <span class="truncate font-mono text-xs text-content-muted">
              <span class="text-content-faint">{row.artifact.key}</span> <.change row={row} previous_release={@rollout.previous_release} />
            </span>
          </div>
          <.bar row={row} />
          <p class="w-75 shrink-0 text-xs text-content-body @max-3xl/rollout:w-auto">
            <.counts row={row} failures_path={model_path(@current_scope, row.artifact) <> "#model-failures"} />
          </p>
        </li>

        <li
          :for={model <- @rollout.left_out}
          id={"rollout-left-out-#{model.namespace}-#{model.vendor}-#{model.model}"}
          class="flex items-center gap-6 border-t border-line-subtle px-5 py-2.5 @max-3xl/rollout:flex-col @max-3xl/rollout:items-stretch @max-3xl/rollout:gap-2"
        >
          <div class="flex w-60 min-w-0 shrink-0 flex-col gap-0.5 @max-3xl/rollout:w-auto">
            <.link navigate={model_path(@current_scope, model)} class="truncate text-ui/4.5 font-medium text-content-muted hover:underline">
              {DeviceComponent.model_label(model)}
            </.link>
            <span class="text-xs text-content-muted">Not in this release</span>
          </div>
          <span class="min-w-0 grow @max-3xl/rollout:hidden"></span>
          <p class="w-75 shrink-0 text-xs text-content-muted @max-3xl/rollout:w-auto">
            Left as it is on {count_noun(model.devices, "device", "devices")}
          </p>
        </li>
      </ul>
    </div>
    """
  end

  defp counted_on(0), do: "and none is yet"
  defp counted_on(1), do: "so they’re counted on that one"
  defp counted_on(devices), do: "so they’re counted on those #{delimited(devices)}"

  attr(:row, :map, required: true)
  attr(:previous_release, :any, required: true)

  # What the release does to the key: the same artifact as the release
  # before, a change from it, or just what it sends.
  defp change(%{row: %{previous: %{id: id}, artifact: %{id: id}}} = assigns) do
    ~H"""
    {ComponentArtifact.display_version(@row.artifact)}, as {@previous_release.firmware.version} sent it
    """
  end

  defp change(%{row: %{previous: %ComponentArtifact{}}} = assigns) do
    ~H"""
    {ComponentArtifact.display_version(@row.previous)} → {ComponentArtifact.display_version(@row.artifact)}
    """
  end

  defp change(assigns) do
    ~H"""
    {ComponentArtifact.display_version(@row.artifact)}
    """
  end

  # In the order the bar draws them. Pending is the track showing through.
  @segments [
    done: "bg-success",
    updating: "bg-primary",
    failed: "bg-alert",
    waiting: "bg-line-rule",
    unconfirmed: "success-hatch"
  ]

  attr(:row, :map, required: true)

  defp bar(assigns) do
    assigns =
      assign(
        assigns,
        :segments,
        for({state, class} <- @segments, assigns.row[state] > 0, do: {class, share(assigns.row, state)})
      )

    ~H"""
    <div class="flex h-1.5 min-w-0 grow overflow-hidden rounded-full bg-line-subtle" aria-hidden="true">
      <span :for={{class, share} <- @segments} class={["h-full min-w-0.75 shrink-0", class]} style={"width: #{share}%"}></span>
    </div>
    """
  end

  defp share(row, state), do: Float.round(row[state] * 100 / row.total, 2)

  attr(:row, :map, required: true)
  attr(:failures_path, :string, required: true)

  defp counts(%{row: %{total: 0}} = assigns) do
    ~H"""
    <span class="text-content-muted">None on these devices</span>
    """
  end

  defp counts(assigns) do
    %{row: row} = assigns
    unchanged? = match?(%{previous: %{id: id}, artifact: %{id: id}}, row)

    parts =
      Enum.filter(
        [
          row.updating > 0 && {:text, "#{delimited(row.updating)} updating"},
          row.waiting > 0 && {:text, "#{delimited(row.waiting)} waiting"},
          row.failed > 0 && {:failed, "#{delimited(row.failed)} failed"},
          row.unconfirmed > 0 && {:text, "#{delimited(row.unconfirmed)} sent, can’t confirm"},
          unchanged? && {:text, "this release doesn’t change it"}
        ],
        & &1
      )

    assigns = assign(assigns, :parts, parts)

    ~H"""
    <span class="font-mono text-content-strong">{delimited(@row.done)}</span>/{delimited(@row.total)}<span :for={{kind, text} <- @parts}><span class="text-content-faint"> · </span><.link
      :if={kind == :failed}
      navigate={@failures_path}
      class="text-alert-content hover:underline"
    >{text}</.link><span :if={kind == :text}>{text}</span></span>
    """
  end
end
