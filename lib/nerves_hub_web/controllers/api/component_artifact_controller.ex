defmodule NervesHubWeb.API.ComponentArtifactController do
  @moduledoc """
  The component artifacts uploaded to a product, which a deployment release can carry by UUID.

  A file is uploaded on its model's page in the web UI. A container image can
  be added here from its index (`create`), which is how CI adds a private
  image NervesHub can't read from its registry (`create_image`).
  """
  use NervesHubWeb, :api_controller
  use OpenApiSpex.ControllerSpecs

  alias NervesHub.Accounts.Scope
  alias NervesHub.Branding
  alias NervesHub.ComponentArtifacts
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHubWeb.API.ErrorJSON
  alias NervesHubWeb.API.OpenAPI.SchemaHelpers
  alias NervesHubWeb.API.Schemas.ComponentArtifactSchemas

  # The same checks as the Components page.
  plug(:require_membership when action in [:index])
  plug(:require_permission, :"component_artifact:upload" when action in [:create_image])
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

  operation(:create_image,
    summary: "Add a container image version from its index",
    description: """
    Adds a version of a container model's `image_digest` from the image's
    index, without NervesHub reading the registry, so it works for a private
    image. Send the index exactly as the registry serves it, as a string:
    `docker buildx imagetools inspect <image>:<tag> --raw`. Its digest is
    worked out from those bytes, so a file reformatted or with a newline added
    has a digest no registry serves; give the digest in `reference` to have
    that refused: in CI, the `containerimage.digest` that
    `docker buildx build --metadata-file` writes. The label defaults to the
    tag in `reference`.

    Only an index is taken. An image pushed for one platform only (plain
    `docker push`, or buildx with `--provenance=false`) has a single manifest,
    which is refused: push it as an index. The model must be reported by a
    device in the product.
    """,
    parameters: [
      org_name: [in: :path, description: "Organization Name", type: :string, example: "example_org"],
      product_name: [in: :path, description: "Product Name", type: :string, example: "example_product"]
    ],
    request_body:
      {"Container image from its index", "application/json", ComponentArtifactSchemas.ImageFromIndexRequest,
       required: true},
    responses:
      [
        created:
          {"Component artifact response", "application/json", ComponentArtifactSchemas.ComponentArtifactResponse},
        unprocessable_entity:
          {"Unprocessable Entity", "application/json", ComponentArtifactSchemas.ImageFromIndexErrorResponse}
      ] ++ SchemaHelpers.auth_error_responses()
  )

  def create_image(%{assigns: %{current_scope: %{product: product} = scope}} = conn, params) do
    with {:ok, model, index, reference} <- read_params(params),
         {:ok, image} <- ComponentArtifacts.image_from_index(product, model, reference, index),
         {:ok, artifact} <-
           ComponentArtifacts.add_image(product, Scope.actor(scope), model, image, artifact_params(params, image)) do
      conn
      |> put_status(:created)
      |> render(:show, component_artifact: artifact)
    else
      {:error, %Ecto.Changeset{}} = error -> error
      {:error, reason} -> unprocessable(conn, reason)
    end
  end

  defp read_params(%{"vendor" => vendor, "model" => model, "index" => index} = params)
       when is_binary(vendor) and is_binary(model) and is_binary(index) do
    case Map.get(params, "reference", "") do
      reference when is_binary(reference) ->
        {:ok, %{namespace: "container", vendor: vendor, model: model}, index, reference}

      _other ->
        {:error, :bad_params}
    end
  end

  defp read_params(_params), do: {:error, :bad_params}

  # The label is the tag, as in the web UI, unless one is given.
  defp artifact_params(params, image) do
    params
    |> Map.take(["label", "notes"])
    |> Map.put_new_lazy("label", fn -> ComponentArtifact.label_from_tag(image.tag) end)
  end

  defp unprocessable(conn, reason) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{reason: message(reason)})
  end

  defp message(:bad_params),
    do:
      "Give the vendor and model as strings, the index as the exact text the registry serves, and the reference, if any, as a string."

  defp message(:bad_reference), do: "The reference isn't a tag, a digest or an image reference."
  defp message({:other_image, name}), do: "The reference is #{name}, which isn't this model's image."

  defp message(:local_image),
    do: "This model's images are built on the device, so there's no registry to pull them from."

  defp message(:digest_mismatch),
    do: "The index doesn't match the digest in the reference. Send it exactly as the registry serves it."

  defp message(:not_an_index),
    do:
      "That's one platform's manifest, not an index. An image pushed for one platform has no index, so push it as an index and send that."

  defp message(:not_an_image),
    do: "The index isn't one #{Branding.friendly_platform_name()} can read, or it lists no platform."

  defp message(:other_image), do: "The image isn't in this model's repository."
  defp message(:unknown_model), do: "No device in this product reports a component of that model."
end
