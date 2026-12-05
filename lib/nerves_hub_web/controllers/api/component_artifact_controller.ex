defmodule NervesHubWeb.API.ComponentArtifactController do
  @moduledoc """
  The component artifacts uploaded to a product, which a deployment release can carry by UUID.

  Read-only: uploading one is done on its model's page in the web UI.
  """
  use NervesHubWeb, :api_controller
  use OpenApiSpex.ControllerSpecs

  alias NervesHub.ComponentArtifacts
  alias NervesHubWeb.API.OpenAPI.SchemaHelpers
  alias NervesHubWeb.API.Schemas.ComponentArtifactSchemas

  # The same checks as the Components page.
  plug(:require_membership when action in [:index])
  plug(:require_every_device)

  tags(["Component Artifacts"])
  security([%{"bearer_auth" => []}])

  operation(:index,
    summary: "List the Component Artifacts uploaded to a Product",
    description: """
    Ordered by model and `versions` key, newest first within each. A release
    carries one by its `uuid`.
    """,
    parameters: [
      org_name: [in: :path, description: "Organization Name", type: :string, example: "example_org"],
      product_name: [in: :path, description: "Product Name", type: :string, example: "example_product"]
    ],
    responses:
      [
        ok:
          {"Component artifact list response", "application/json",
           ComponentArtifactSchemas.ComponentArtifactListResponse}
      ] ++ SchemaHelpers.auth_error_responses()
  )

  def index(%{assigns: %{product: product}} = conn, _params) do
    render(conn, :index, component_artifacts: ComponentArtifacts.list(product))
  end
end
