defmodule NervesHubWeb.Components.StatusPage do
  @moduledoc """
  What the server's own pages under `/status` share: a card and a plain table.
  """
  use NervesHubWeb, :component

  @doc "The classes of a card on a status page."
  @spec card_class() :: String.t()
  def card_class(),
    do: "flex flex-col overflow-clip rounded-card border border-line-default bg-surface-raised shadow-card"

  attr(:id, :string, required: true)
  attr(:rows, :list, required: true)

  slot :col, required: true do
    attr(:label, :string, required: true)
    attr(:numeric, :boolean)
  end

  @doc "A plain table, scrolling sideways on a narrow screen."
  def table(assigns) do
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
end
