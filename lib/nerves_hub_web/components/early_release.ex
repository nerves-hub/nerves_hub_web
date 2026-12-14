defmodule NervesHubWeb.Components.EarlyRelease do
  @moduledoc """
  The "Early release" badge, for a feature people can use but that may still
  change. Hovering it says so and asks for feedback in a GitHub issue, and the
  badge itself links to the issues.

  It goes beside the feature's name wherever someone meets it first: its
  switch in product settings and its page's title.
  """
  use Phoenix.Component

  import NervesHubWeb.CoreComponents, only: [tooltip: 1]

  alias NervesHubWeb.Components.ErrorPage
  alias NervesHubWeb.CoreComponents

  attr(:id, :string, required: true)
  attr(:feature, :string, required: true, doc: "The feature's name, as the tooltip says it.")
  attr(:placement, :string, default: "bottom")

  def badge(assigns) do
    assigns = assign(assigns, :issues_url, ErrorPage.issues_url())

    ~H"""
    <.tooltip id={@id} placement={@placement} class="z-20 inline-flex" content_class="w-64 text-ui/4.5 text-content-body">
      <a href={@issues_url} target="_blank" rel="noopener noreferrer" aria-describedby={"#{@id}-description"}>
        <CoreComponents.badge tone="notice">Early release</CoreComponents.badge>
      </a>
      <:content>
        <span id={"#{@id}-description"}>
          {@feature} is an early release, so it may still change. Please leave all feedback in a GitHub issue.
        </span>
      </:content>
    </.tooltip>
    """
  end
end
