defmodule NervesHubWeb.API.DeploymentGroupController do
  use NervesHubWeb, :api_controller
  use OpenApiSpex.ControllerSpecs

  alias NervesHub.Accounts.Scope
  alias NervesHub.Archives
  alias NervesHub.AuditLogs.DeploymentGroupTemplates
  alias NervesHub.Firmwares
  alias NervesHub.ManagedDeployments
  alias NervesHubWeb.API.OpenAPI.SchemaHelpers
  alias NervesHubWeb.API.Schemas.DeploymentGroupSchemas
  alias NervesHubWeb.API.Schemas.ErrorSchemas

  security([%{"bearer_auth" => []}])
  tags(["Deployment Groups"])

  @auth_error_responses SchemaHelpers.auth_error_responses()

  plug(:require_membership when action in [:index, :show, :update])
  plug(:require_every_device)
  plug(:require_permission, :"deployment_group:create" when action in [:create])
  # A group starts with a release of the firmware it's given.
  plug(:require_permission, :"deployment_group:release:manage" when action in [:create])
  plug(:require_update_permission when action in [:update])
  plug(:require_toggle_permissions when action in [:update])
  plug(:require_permission, :"deployment_group:delete" when action in [:delete])

  # An update naming firmware or an archive makes a release instead of changing
  # the group. Both the permission it needs and the `update/2` clause it takes
  # are picked by this, so the two can't disagree.
  defguardp is_release_update(params)
            when is_map_key(params, "firmware_id") or is_map_key(params, "archive_id") or
                   is_map_key(params, "firmware") or is_map_key(params, "archive")

  operation(:index,
    summary: "List all Deployment Groups for a Product",
    parameters: [
      org_name: [in: :path, description: "Organization Name", type: :string, example: "example_org"],
      product_name: [in: :path, description: "Product Name", type: :string, example: "example_product"]
    ],
    responses:
      [
        ok: {"Deployment Group list response", "application/json", DeploymentGroupSchemas.DeploymentGroupListResponse}
      ] ++ @auth_error_responses
  )

  def index(%{assigns: %{current_scope: %{product: product}}} = conn, _params) do
    deployment_groups = ManagedDeployments.get_deployment_groups_by_product(product)
    render(conn, :index, deployment_groups: deployment_groups)
  end

  operation(:create,
    summary: "Create a new Deployment Group for a Product",
    parameters: [
      org_name: [in: :path, description: "Organization Name", type: :string, example: "example_org"],
      product_name: [in: :path, description: "Product Name", type: :string, example: "example_product"]
    ],
    request_body: {
      "Deployment Group creation request body",
      "application/json",
      DeploymentGroupSchemas.DeploymentGroupCreationRequest,
      required: true
    },
    responses:
      [
        created: {"Deployment Group response", "application/json", DeploymentGroupSchemas.DeploymentGroupResponse},
        unprocessable_entity: {"Unprocessable Entity", "application/json", ErrorSchemas.ChangesetErrorResponse}
      ] ++ @auth_error_responses
  )

  def create(%{assigns: %{current_scope: %{org: org, product: product} = scope}} = conn, params) do
    firmware = Firmwares.get_by_uuid(product, Map.get(params, "firmware"))

    with {:ok, deployment_group} <-
           ManagedDeployments.create_deployment_group(params, product, firmware, Scope.actor(scope)) do
      conn
      |> put_status(:created)
      |> put_resp_header(
        "location",
        Routes.api_deployment_group_path(
          conn,
          :show,
          org.name,
          product.name,
          deployment_group.name
        )
      )
      |> render(:show, deployment_group: deployment_group)
    end
  end

  operation(:show,
    summary: "Show a Deployment Group",
    parameters: [
      org_name: [in: :path, description: "Organization Name", type: :string, example: "example_org"],
      product_name: [in: :path, description: "Product Name", type: :string, example: "example_product"],
      name: [in: :path, description: "Deployment Group Name", type: :string, example: "production"]
    ],
    responses:
      [
        ok: {"Deployment Group response", "application/json", DeploymentGroupSchemas.DeploymentGroupResponse},
        not_found: {"Not Found", "application/json", ErrorSchemas.ErrorResponse}
      ] ++ @auth_error_responses
  )

  def show(%{assigns: %{current_scope: %{product: product}}} = conn, %{"name" => name}) do
    with {:ok, deployment_group} <- ManagedDeployments.get_deployment_group_by_name(product, name) do
      render(conn, :show, deployment_group: deployment_group)
    end
  end

  operation(:update,
    summary: "Update a Deployment Group",
    description: """
    A body with `firmware` (or `archive`) creates a new release and ignores every other
    group setting. It needs `deployment_group:release:manage` rather than
    `deployment_group:update`. The release carries the same component artifacts as the
    current release, since this body can't name any. Use `/deployments/{name}/releases`
    to create, list or change releases.
    """,
    parameters: [
      org_name: [in: :path, description: "Organization Name", type: :string, example: "example_org"],
      product_name: [in: :path, description: "Product Name", type: :string, example: "example_product"],
      name: [in: :path, description: "Deployment Group Name", type: :string, example: "production"]
    ],
    request_body: {
      "Deployment Group update request body",
      "application/json",
      DeploymentGroupSchemas.DeploymentGroupUpdateRequest,
      required: true
    },
    responses:
      [
        ok: {"Deployment Group response", "application/json", DeploymentGroupSchemas.DeploymentGroupResponse},
        not_found: {"Not Found", "application/json", ErrorSchemas.ErrorResponse},
        unprocessable_entity: {"Unprocessable Entity", "application/json", ErrorSchemas.ChangesetErrorResponse}
      ] ++ @auth_error_responses
  )

  def update(%{assigns: %{current_scope: %{product: product} = scope}} = conn, %{
        "name" => name,
        "deployment" => deployment_group_params
      })
      when is_release_update(deployment_group_params) do
    firmware = resolve_firmware(product, deployment_group_params)
    archive = resolve_archive(product, deployment_group_params)

    # `connecting_code` in this body is the deployment group's. A release has
    # connecting code of its own, so it isn't passed on to the release this
    # creates, where it would be taken for the release's.
    release_params = Map.drop(deployment_group_params, ["connecting_code", "connecting_code_mode"])

    with {:ok, deployment_group} <-
           ManagedDeployments.get_deployment_group_by_name(product, name),
         {:ok, {_deployment_release, updated_deployment_group}} <-
           ManagedDeployments.create_deployment_release(
             deployment_group,
             firmware,
             archive,
             Scope.actor(scope),
             release_params,
             component_artifacts: :current
           ) do
      render(conn, :show, deployment_group: updated_deployment_group)
    end
  end

  def update(%{assigns: %{current_scope: %{product: product} = scope}} = conn, %{
        "name" => name,
        "deployment" => deployment_group_params
      }) do
    with {:ok, deployment_group} <-
           ManagedDeployments.get_deployment_group_by_name(product, name),
         params = maybe_active_from_state(deployment_group_params),
         {:ok, updated_deployment_group} <-
           ManagedDeployments.update_deployment_group(deployment_group, params, Scope.actor(scope)) do
      DeploymentGroupTemplates.audit_deployment_updated(Scope.actor(scope), deployment_group)

      render(conn, :show, deployment_group: updated_deployment_group)
    end
  end

  operation(:delete,
    summary: "Delete a Product's Deployment Group",
    parameters: [
      org_name: [in: :path, description: "Organization Name", type: :string, example: "example_org"],
      product_name: [in: :path, description: "Product Name", type: :string, example: "example_product"],
      name: [in: :path, description: "Deployment Group Name", type: :string, example: "production"]
    ],
    responses:
      [
        no_content: "Empty response",
        not_found: {"Not Found", "application/json", ErrorSchemas.ErrorResponse}
      ] ++ @auth_error_responses
  )

  def delete(%{assigns: %{current_scope: %{product: product}}} = conn, %{"name" => name}) do
    with {:ok, deployment_group} <-
           ManagedDeployments.get_deployment_group_by_name(product, name),
         {:ok, _deployment_group} <- ManagedDeployments.delete_deployment_group(deployment_group) do
      send_resp(conn, :no_content, "")
    end
  end

  # An update that names firmware or an archive makes a release and leaves the
  # group's settings alone, so it takes the permission the web UI's New release
  # does. Any other changes the group's settings.
  defp require_update_permission(%{params: %{"deployment" => params}} = conn, _opts) when is_map(params) do
    if is_release_update(params) do
      require_permission(conn, :"deployment_group:release:manage")
    else
      require_permission(conn, :"deployment_group:update")
    end
  end

  defp require_update_permission(conn, _opts), do: require_permission(conn, :"deployment_group:update")

  # The dashboard turns a group, and its delta updates, on and off under their
  # own permissions, and an update through here can do either.
  defp require_toggle_permissions(%{params: %{"deployment" => params}} = conn, _opts) when is_map(params) do
    conn
    |> require_permission_if(
      Map.has_key?(params, "is_active") or Map.has_key?(params, "state"),
      :"deployment_group:toggle"
    )
    |> require_permission_if(Map.has_key?(params, "delta_updatable"), :"deployment_group:toggle_delta_updates")
  end

  defp require_toggle_permissions(conn, _opts), do: conn

  defp require_permission_if(conn, true, permission), do: require_permission(conn, permission)
  defp require_permission_if(conn, false, _permission), do: conn

  defp maybe_active_from_state(%{"state" => state} = params) do
    active? = if String.downcase(state) == "on", do: true, else: false
    Map.put(params, "is_active", active?)
  end

  defp maybe_active_from_state(params), do: params

  defp resolve_firmware(product, %{"firmware_id" => id}) when not is_nil(id) and id != "" do
    Firmwares.get_by_id(product, id)
  end

  defp resolve_firmware(product, %{"firmware" => uuid}) when is_binary(uuid) do
    case Firmwares.get_firmware_by_product_and_uuid(product, uuid) do
      {:ok, firmware} -> firmware
      _ -> nil
    end
  end

  defp resolve_firmware(_product, _params), do: nil

  defp resolve_archive(product, %{"archive_id" => id}) when not is_nil(id) and id != "" do
    Archives.get_by_id(product, id)
  end

  defp resolve_archive(product, %{"archive" => uuid}) when is_binary(uuid) do
    case Archives.get(product, uuid) do
      {:ok, archive} -> archive
      _ -> nil
    end
  end

  defp resolve_archive(_product, _params), do: nil
end
