defmodule NervesHubWeb.API.ComponentArtifactController do
  @moduledoc """
  The component artifacts uploaded to a product, which a deployment release can carry by UUID.

  A file is uploaded here (`create`) as it is on its model's page in the web
  UI. A container image can be added from its index (`create_image`), which is
  how CI adds a private image NervesHub can't read from its registry.
  """
  use NervesHubWeb, :api_controller
  use OpenApiSpex.ControllerSpecs

  alias NervesHub.Accounts.Scope
  alias NervesHub.Branding
  alias NervesHub.ComponentArtifacts
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentArtifacts.UF2
  alias NervesHubWeb.API.ErrorJSON
  alias NervesHubWeb.API.OpenAPI.SchemaHelpers
  alias NervesHubWeb.API.Schemas.ComponentArtifactSchemas

  require Logger

  # The same checks as the Components page.
  plug(:require_membership when action in [:index])
  plug(:require_permission, :"component_artifact:upload" when action in [:create, :create_image])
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

  operation(:create,
    summary: "Upload a Component Artifact to a Product",
    description: """
    Send the file as the `file` field of a `multipart/form-data` body, with the
    component model it's for. The model must be reported by a device in the
    product.

    The file's format is read from the file. A Zigbee OTA file is only for a
    Zigbee model from the manufacturer its header names, and always fills
    `firmware`. A gzipped image archive (`docker save` or
    `podman save --format oci-archive`) is only for a container model, and
    always fills `image_id` with its own digest, whatever `key` and `version`
    say. A UF2 file is refused for a model that's another chip. Any other file
    is a `binary`, for any model that isn't a Zigbee node or a container.

    `version` has to be exactly what a component reports once it runs the file,
    or its update never counts as done. It can be left out for a Zigbee OTA file
    or an image archive, which carry their own.
    """,
    parameters: [
      org_name: [in: :path, description: "Organization Name", type: :string, example: "example_org"],
      product_name: [in: :path, description: "Product Name", type: :string, example: "example_product"]
    ],
    request_body:
      {"Component artifact file upload", "multipart/form-data", ComponentArtifactSchemas.ComponentArtifactUploadRequest,
       required: true},
    responses:
      [
        created:
          {"Component artifact response", "application/json", ComponentArtifactSchemas.ComponentArtifactResponse},
        unprocessable_entity:
          {"Upload rejected", "application/json", ComponentArtifactSchemas.ComponentArtifactUploadErrorResponse}
      ] ++ SchemaHelpers.auth_error_responses()
  )

  def create(%{assigns: %{current_scope: %{product: product} = scope}} = conn, params) do
    with {:ok, model, upload} <- read_upload_params(params),
         {:ok, file} <- ComponentArtifacts.inspect_file(upload.path, upload.filename),
         {:ok, artifact} <-
           ComponentArtifacts.create(product, Scope.actor(scope), model, file, upload.path, file_params(params, file)) do
      conn
      |> put_status(:created)
      |> render(:show, component_artifact: artifact)
    else
      {:error, %Ecto.Changeset{}} = error -> error
      {:error, reason} -> upload_refused(conn, reason)
    end
  end

  operation(:create_image,
    summary: "Add a container image version from its index",
    description: """
    Adds a version of a container model's `image_digest` from the image's
    index, without NervesHub reading the registry, so it works for a private
    image. Send the index exactly as the registry serves it, as a string:
    `docker buildx imagetools inspect <image>:<tag> --raw`. Its digest is
    worked out from those bytes, so a file reformatted or with a newline added
    has a digest no registry serves; give the digest in `reference` (in CI,
    the `containerimage.digest` that `docker buildx build --metadata-file`
    writes) to have that refused. The label defaults to the tag in
    `reference`.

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
      {:error, reason} -> unprocessable(conn, message(reason))
    end
  end

  defp read_upload_params(%{"file" => %Plug.Upload{} = upload, "namespace" => namespace, "vendor" => vendor} = params)
       when is_binary(namespace) and is_binary(vendor) do
    case params do
      %{"model" => model} when is_binary(model) ->
        # Postgres can't be asked for a NUL character, and no component reports one.
        if String.contains?(namespace <> vendor <> model, <<0>>),
          do: {:error, :unknown_model},
          else: {:ok, %{namespace: namespace, vendor: vendor, model: model}, upload}

      _other ->
        {:error, :bad_upload_params}
    end
  end

  defp read_upload_params(_params), do: {:error, :bad_upload_params}

  # What the file says about itself fills in what isn't given. A version only
  # guessed from the file's name isn't used: the web UI shows that guess to a
  # person first, and a wrong one is an update that never counts as done.
  defp file_params(params, file) do
    defaults = %{"key" => file.suggested_key || "firmware", "label" => file.suggested_label}

    defaults =
      if file.format in [:zigbee_ota, :docker_archive],
        do: Map.put(defaults, "version", file.suggested_version),
        else: defaults

    Map.merge(defaults, Map.take(params, ["key", "version", "label", "notes"]))
  end

  # A reason with no message is the server failing to read or store the file,
  # which isn't the caller's to fix or to read about.
  defp upload_refused(conn, reason) do
    case upload_message(reason) do
      nil ->
        Logger.error("could not store an uploaded component artifact: #{inspect(reason)}")

        conn
        |> put_status(:internal_server_error)
        |> put_view(ErrorJSON)
        |> render(:"500")

      message ->
        unprocessable(conn, message)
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

  defp unprocessable(conn, message) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{reason: message})
  end

  defp upload_message(:bad_upload_params),
    do: "Send the file as the `file` field of a multipart form, with the namespace, vendor and model it's for."

  defp upload_message(:empty), do: "The file is empty."

  defp upload_message(:not_uf2),
    do: "The file starts as a UF2 file, but its blocks don't add up. It may have been cut short."

  defp upload_message(:too_many_families),
    do: "The file is a UF2 file whose blocks name more chip families than any real one does."

  defp upload_message(:truncated), do: "The file starts as a Zigbee OTA file, but its header is cut short."

  defp upload_message(:size_mismatch),
    do: "The file's Zigbee OTA header gives a different size from the file's. It may have been cut short."

  defp upload_message(:not_oci_layout),
    do:
      "The file is an image archive without an index.json, as Docker wrote them before 25. Save it again with Docker 25 or later, or with podman save --format oci-archive."

  defp upload_message(:not_gzipped),
    do: "The file is an image archive that isn't gzipped. Gzip the output of docker save."

  defp upload_message(:several_images), do: "The archive holds more than one image. Save one image to an archive."

  defp upload_message(:several_platforms),
    do: "The archive holds more than one platform's image. Save one, such as with docker save --platform linux/arm64."

  defp upload_message(:too_large),
    do:
      "The image archive is too big to read: more than 10,000 files, 4 GB unpacked, or 32 MB of manifests and configs."

  defp upload_message(:malformed),
    do:
      "The file reads as an image archive, but something in it doesn't match what it says. It may have been cut short."

  defp upload_message(:zigbee_ota_not_zigbee), do: "A Zigbee OTA file is for a Zigbee model, and that isn't one."

  defp upload_message({:other_manufacturer, code}),
    do: "The file is for Zigbee manufacturer #{code}, which isn't the model's vendor."

  defp upload_message(:zigbee_needs_ota), do: "Zigbee nodes are updated with Zigbee OTA files, and this isn't one."

  defp upload_message({:other_family, families}) do
    names = families |> Enum.map(&(UF2.family_name(&1) || &1)) |> Enum.uniq() |> Enum.join(" or ")
    "The file is for #{names}, which the model isn't."
  end

  defp upload_message(:image_not_container), do: "An image archive is for a container model, and that isn't one."

  defp upload_message(:container_needs_image),
    do: "A container is updated with an image, and this isn't an image archive. Gzip the output of docker save."

  defp upload_message(:unknown_model), do: message(:unknown_model)
  defp upload_message(_reason), do: nil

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
