defmodule NervesHubWeb.API.DeviceController do
  use NervesHubWeb, :api_controller

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.ComponentArtifacts
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentUpdates
  alias NervesHub.Consoles
  alias NervesHub.DeviceEvents
  alias NervesHub.Devices
  alias NervesHub.Devices.AdvancedQuery
  alias NervesHub.Devices.BulkActions
  alias NervesHub.Devices.BulkImport
  alias NervesHub.Devices.Certificates
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceCertificate
  alias NervesHub.Devices.DeviceFiltering
  alias NervesHub.Devices.Updates
  alias NervesHub.Firmwares
  alias NervesHub.Products
  alias NervesHub.Products.ApiKey
  alias NervesHubWeb.API.PaginationHelpers
  alias NervesHubWeb.API.Plugs.RefuseDeletedDevice
  alias NervesHubWeb.Helpers.Authorization
  alias NervesHubWeb.Helpers.DeviceCSVDownload
  alias Plug.Conn.Utils

  require Logger

  plug(:require_membership when action in [:index, :show, :components, :auth, :export])
  plug(:require_permission, :"device:create" when action in [:create, :bulk_import])
  plug(:require_permission, :"device:update" when action in [:update, :move])
  plug(:require_tags_permission when action in [:update])
  plug(:require_permission, :"device:delete" when action in [:delete])
  plug(:require_permission, :"device:reboot" when action in [:reboot])
  plug(:require_permission, :"device:reconnect" when action in [:reconnect])
  plug(:require_permission, :"device:push-update" when action in [:upgrade, :send_component_version])
  plug(:require_permission, :"device:clear-penalty-box" when action in [:penalty])
  # Sends keystrokes to the device's console, as someone at the console would.
  plug(:require_permission, :"device:console" when action in [:code])

  plug(RefuseDeletedDevice when action in [:reboot, :reconnect, :upgrade, :send_component_version, :penalty, :code])

  def index(%{assigns: %{current_scope: %{org: org}, product: product}} = conn, params) do
    with {:ok, filters} <- cast_filters(params["filters"]),
         :ok <- validate_advanced_query(filters, product.id),
         {:ok, sort} <- cast_sort(params["sort"], params["sort_direction"]),
         {:ok, pagination} <- PaginationHelpers.cast_pagination_params(params["pagination"]) do
      list_devices(conn, org, product, filters, sort, pagination)
    end
  end

  defp list_devices(conn, org, product, filters, sort, pagination) do
    opts = %{
      pagination: pagination,
      filters: filters,
      sort: sort,
      visible_to: Scope.actor(conn.assigns.current_scope)
    }

    {devices, page} =
      Devices.get_devices_by_org_id_and_product_id_with_pager(org.id, product.id, opts)

    conn
    |> assign(:devices, devices)
    |> assign(:pagination, PaginationHelpers.format_pagination_meta(page))
    |> render(:index)
  end

  # The devices CSV the web UI's export button downloads, from the same query,
  # filtered and sorted as `index/2` is but not paged. See
  # `NervesHub.Devices.DeviceCSV` for the columns, and `bulk_import/2` for
  # reading it back.
  def export(%{assigns: %{current_scope: scope, product: product}} = conn, params) do
    with {:ok, filters} <- cast_filters(params["filters"]),
         :ok <- validate_advanced_query(filters, product.id),
         {:ok, sort} <- cast_sort(params["sort"], params["sort_direction"]),
         {:ok, include_certificates?} <- cast_include_certificates(params["include_certificates"]) do
      query = Devices.export_query(product, Scope.actor(scope), %{filters: filters, sort: sort})

      DeviceCSVDownload.send_download(conn, query, product, include_certificates: include_certificates?)
    end
  end

  defp cast_include_certificates(value) do
    case Ecto.Type.cast(:boolean, value) do
      {:ok, include?} ->
        {:ok, include? == true}

      :error ->
        {:error, {:invalid_query_param, "include_certificates must be true or false, got #{inspect(value)}."}}
    end
  end

  # Filters are cast as the web UI casts them, so a filter means the same on
  # both, but a key that isn't a filter, or a value its filter can't take, is a
  # 422 rather than dropped. A dropped filter lists devices it was meant to
  # leave out.
  defp cast_filters(nil), do: cast_filters(%{})

  defp cast_filters(filters) when is_map(filters) do
    case DeviceFiltering.cast_filters(filters) do
      {:ok, filters} ->
        {:ok, DeviceFiltering.transform_deployment_filter(filters)}

      {:error, {:unknown_filter, key}} ->
        keys = DeviceFiltering.default_filters() |> Map.keys() |> Enum.sort() |> Enum.join(", ")
        {:error, {:invalid_query_param, "filters[#{key}] is not a device filter. The filters are #{keys}."}}

      {:error, {:invalid_filter, key, message}} ->
        {:error, {:invalid_query_param, "filters[#{key}] #{message}, got #{inspect(filters[to_string(key)])}."}}
    end
  end

  defp cast_filters(filters) do
    {:error, {:invalid_query_param, "filters must be an object, such as filters[tags]=prod, got #{inspect(filters)}."}}
  end

  # The sort is cast as the web UI casts it, but a field or direction it
  # doesn't take is a 422 rather than the default.
  defp cast_sort(field, direction) do
    case DeviceFiltering.cast_sort(field, direction) do
      {:ok, sort} ->
        {:ok, sort}

      {:error, {:invalid_sort, :sort, value}} ->
        fields = Enum.join(DeviceFiltering.sort_fields(), ", ")
        {:error, {:invalid_query_param, "sort must be one of #{fields}, got #{inspect(value)}."}}

      {:error, {:invalid_sort, :sort_direction, value}} ->
        directions = Enum.join(DeviceFiltering.sort_directions(), " or ")
        {:error, {:invalid_query_param, "sort_direction must be #{directions}, got #{inspect(value)}."}}
    end
  end

  # An invalid advanced query is a 422 with the parse error, rather than the
  # UI's silent "apply nothing" behavior - API callers should hear about typos.
  # Free-text input (anything that doesn't look like a query expression) is
  # still accepted and searched as text, the same as the UI search box.
  defp validate_advanced_query(%{advanced_query: query}, product_id) when is_binary(query) do
    case String.trim(query) == "" || AdvancedQuery.interpret(query, product_id) do
      true ->
        :ok

      {:ok, _canonical_query, _ast} ->
        :ok

      {:error, message, position} ->
        {:error, {:advanced_query, "invalid advanced query: #{message} (at character #{position})"}}
    end
  end

  defp validate_advanced_query(_filters, _product_id), do: :ok

  def create(%{assigns: %{current_scope: %{org: org} = scope, product: product}} = conn, params) do
    with {:ok, device, shared_secret} <- create_device(product, params, Scope.actor(scope)) do
      device = Devices.get_by_identifier_with_deployment_and_release!(device.identifier)

      conn
      |> put_status(:created)
      |> put_resp_header(
        "location",
        Routes.api_device_path(conn, :show, org.name, product.name, device.identifier)
      )
      |> render(:show, device: device, shared_secret: shared_secret)
    end
  end

  defp create_device(product, params, actor) do
    device_params = device_params(params)

    with {:ok, shared_secret?} <- cast_shared_secret(params),
         {:ok, allowed} <- cast_managed_updates_allowed(device_params) do
      opts = [managed_updates_allowed: allowed]

      if shared_secret? do
        with {:ok, {device, auth}} <-
               Devices.create_device_with_shared_secret_auth(product, device_params, actor, opts) do
          {:ok, device, auth}
        end
      else
        with {:ok, device} <- Devices.create_device(product, device_params, actor, opts) do
          {:ok, device, nil}
        end
      end
    end
  end

  # `"shared_secret": true` creates the device's own shared secret in the same
  # transaction, so a provisioner never leaves a device without credentials. It
  # is cast the way the device's own boolean fields are, and any other value is
  # refused rather than quietly creating a device without one.
  defp cast_shared_secret(params) do
    case Ecto.Type.cast(:boolean, params["shared_secret"]) do
      {:ok, requested} ->
        {:ok, requested == true}

      :error ->
        {:error, {:shared_secret, "shared_secret must be true or false, got #{inspect(params["shared_secret"])}."}}
    end
  end

  def bulk_import(%{assigns: %{current_scope: %{org: org}, product: product}} = conn, params) do
    format = get_req_header(conn, "format") |> List.first()
    tags = get_req_header(conn, "tags") |> List.first()

    with {:ok, format, manifest, conn} <- read_manifest(conn, format, params),
         {:ok, _task_pid} <- BulkActions.async_bulk_create(org.id, product.id, manifest, format, tags) do
      send_resp(conn, 201, "")
    else
      {:error, {:invalid_manifest, problems}} -> {:error, {:invalid_manifest, listed_problems(problems)}}
      error -> error
    end
  end

  # A manifest can have a problem in every one of its entries, so the answer
  # lists the first of them and counts the rest.
  @listed_problems 100

  defp listed_problems(problems) do
    case Enum.split(problems, @listed_problems) do
      {listed, []} ->
        listed

      {listed, rest} ->
        listed ++ [{"entries", "has #{more_problems(length(rest))}, not listed here"}]
    end
  end

  defp more_problems(1), do: "1 more problem"
  defp more_problems(count), do: "#{Number.Delimit.number_to_delimited(count, precision: 0)} more problems"

  # The devices CSV an export downloads is sent as it is, as `text/csv`, which
  # means the `csv` format unless the `format` header names another.
  # `Plug.Parsers` passes a body it has no parser for, so it is read here.
  # Anything else is JSON, already decoded into `_json`.
  defp read_manifest(conn, format, params) do
    if csv_body?(conn) do
      with {:ok, csv, conn} <- read_csv_body(conn) do
        {:ok, format || BulkImport.csv_format(), csv, conn}
      end
    else
      {:ok, format || BulkImport.default_format(), params["_json"], conn}
    end
  end

  defp csv_body?(conn) do
    conn
    |> get_req_header("content-type")
    |> List.first()
    |> case do
      nil -> false
      content_type -> match?({:ok, "text", "csv", _params}, Utils.content_type(content_type))
    end
  end

  defp read_csv_body(conn) do
    case read_body(conn, length: BulkImport.max_csv_bytes()) do
      {:ok, csv, conn} ->
        {:ok, csv, conn}

      {:more, _partial, _conn} ->
        {:error,
         {:payload_too_large,
          "A devices CSV can be at most #{div(BulkImport.max_csv_bytes(), 1_000_000)} MB. Split it into smaller files and import each."}}

      {:error, reason} ->
        {:error, {:invalid_manifest, [{"entries", "could not be read: #{inspect(reason)}"}]}}
    end
  end

  def show(conn, _) do
    render(conn, :show)
  end

  def delete(%{assigns: %{device: device}} = conn, _params) do
    {:ok, _device} = Devices.delete_device(device)

    send_resp(conn, :no_content, "")
  end

  def update(%{assigns: %{current_scope: scope, device: device}} = conn, params) do
    device_params = device_params(params)

    with {:ok, allowed} <- cast_managed_updates_allowed(device_params),
         {:ok, mode} <- Device.cast_update_mode(device, device_params),
         {:ok, updated_device} <-
           Devices.update_device_settings(device, device_params, Scope.actor(scope),
             managed_updates_allowed: allowed,
             update_mode: mode
           ) do
      updated_device = Devices.get_by_identifier_with_deployment_and_release!(updated_device.identifier)

      conn
      |> put_status(201)
      |> render(:show, device: updated_device)
    end
  end

  # The documented body puts the device's fields under "device", but the API has
  # always read them from the top level as well, and clients send both. When the
  # body has a "device" object, only its fields are read.
  defp device_params(%{"device" => %{} = device_params}), do: device_params
  defp device_params(params), do: params

  # Not one of the fields the device changesets cast: on create and update it
  # goes through `Updates.set_managed_updates_allowed/3`, as the web UI's toggle
  # does, for its own audit entry. Like `shared_secret`, a value that isn't a
  # boolean is refused rather than ignored.
  defp cast_managed_updates_allowed(device_params) do
    value = device_params["managed_updates_allowed"]

    case Ecto.Type.cast(:boolean, value) do
      {:ok, allowed} ->
        {:ok, allowed}

      :error ->
        {:error, {:managed_updates_allowed, "managed_updates_allowed must be true or false, got #{inspect(value)}."}}
    end
  end

  # Only a device in the path's product matches. Anything else, an unknown
  # certificate, a device in another of the org's products, or one the
  # caller's role can't see, gets the same 403, so the response doesn't say
  # whether a certificate is registered elsewhere.
  def auth(%{assigns: %{current_scope: scope, product: product}} = conn, %{"certificate" => cert64})
      when is_binary(cert64) do
    with {:ok, cert_pem} <- Base.decode64(cert64),
         {:ok, cert} <- X509.Certificate.from_pem(cert_pem),
         {:ok, %DeviceCertificate{device_id: device_id}} <-
           Certificates.get_device_certificate_by_x509(cert),
         {:ok, device} <- Devices.get_device_by_product(product, device_id),
         # A role limited to tagged devices gets the same 403 for a device it
         # can't see as for an unknown certificate.
         [_visible] <- Devices.get_devices_by_id(scope, [device.id]) do
      device = Devices.get_by_identifier_with_deployment_and_release!(device.identifier)

      conn
      |> put_status(200)
      |> render(:show, device: device)
    else
      _e ->
        conn
        |> send_resp(403, Jason.encode!(%{status: "Unauthorized"}))
    end
  end

  def auth(_conn, _params) do
    {:error, {:invalid_params, [{"certificate", "must be a base64-encoded PEM certificate"}]}}
  end

  def reboot(%{assigns: %{current_scope: scope, device: device}} = conn, _params) do
    DeviceEvents.reboot(device, Scope.actor(scope))

    send_resp(conn, :no_content, "")
  end

  def reconnect(%{assigns: %{device: device}} = conn, _params) do
    :ok = DeviceEvents.reconnect(device)

    send_resp(conn, :no_content, "")
  end

  def code(%{assigns: %{device: device}} = conn, params)
      when is_map_key(params, "code")
      when is_map_key(params, "body") do
    code = params["code"] || params["body"]

    code
    |> String.graphemes()
    |> Enum.each(fn character ->
      Consoles.PubSub.broadcast_to_console(device.id, "dn", %{"data" => character})
    end)

    Consoles.PubSub.broadcast_to_console(device.id, "dn", %{"data" => "\r"})

    send_resp(conn, :no_content, "")
  end

  def code(_conn, _params) do
    raise NervesHubWeb.InvalidRequestError, info: "code or body parameter required"
  end

  def upgrade(%{assigns: %{device: device, current_scope: scope}} = conn, %{"uuid" => uuid}) do
    # Firmware that has been deleted no longer resolves here, which is the point
    # — its file is gone, and a device told to fetch it would fail the update.
    with {:ok, firmware} <- Firmwares.get_firmware_by_product_and_uuid(device.product, uuid) do
      Logger.info("Manually sending full firmware",
        firmware_uuid: firmware.uuid,
        device_identifier: device.identifier
      )

      opts =
        if proxy_url = get_in(scope.org.settings.firmware_proxy_url) do
          [firmware_proxy_url: proxy_url]
        else
          []
        end

      with {:ok, _device} <- DeviceEvents.manual_update(device, firmware, Scope.actor(scope), opts) do
        send_resp(conn, :no_content, "")
      end
    end
  end

  def components(%{assigns: %{device: device}} = conn, _params) do
    render(conn, :components, ComponentUpdates.progress(device))
  end

  def send_component_version(%{assigns: %{device: device, current_scope: scope}} = conn, %{"uuid" => uuid}) do
    with %ComponentArtifact{} = artifact <- ComponentArtifacts.get(device.product, uuid),
         {:ok, _device} <- ComponentUpdates.send_version(device, artifact, Scope.actor(scope)) do
      send_resp(conn, :no_content, "")
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  def penalty(%{assigns: %{device: device, current_scope: scope}} = conn, _params) do
    case Updates.clear_penalty_box(device, Scope.actor(scope)) do
      {:ok, _device} ->
        send_resp(conn, :no_content, "")

      {:error, _, _, _} ->
        {:error, "Failed to clear penalty box. Please contact support if this persists."}
    end
  end

  # Moving a device hands it to another product, and a key only has the one.
  def move(%{assigns: %{current_scope: %Scope{api_key: %ApiKey{}}}}, _params) do
    raise NervesHubWeb.UnauthorizedError
  end

  def move(%{assigns: %{device: device, current_scope: %{user: user}}} = conn, %{
        "new_org_name" => org_name,
        "new_product_name" => product_name
      }) do
    with {:ok, move_to_org} <- org_to_move_to(org_name, user),
         {:ok, product} <- Products.get_product_by_org_id_and_name(move_to_org.id, product_name) do
      case Devices.move(device, product, user) do
        {:ok, device} ->
          device = Devices.get_by_identifier_with_deployment_and_release!(device.identifier)

          conn
          |> assign(:device, device)
          |> render(:show)

        # `Devices.move/3` runs a Multi, so a failed step, such as updating a
        # deleted device, comes back as a 4-tuple. The fallback controller
        # renders the changeset.
        {:error, _step, changeset, _changes} ->
          {:error, changeset}
      end
    end
  end

  # Tags decide which deployment groups a device can join, and which members
  # see it, so changing them needs its own permission. Read them through
  # `device_params/1`, as `update/2` does, or a client can send tags where
  # they are saved but not checked.
  #
  # Adding a device doesn't need it: its first tags are part of adding it, as
  # they are in the web UI's Add device dialog.
  defp require_tags_permission(%{params: params} = conn, _opts) do
    if Map.has_key?(device_params(params), "tags"), do: require_permission(conn, :"device:tags"), else: conn
  end

  # Moving a device into another org adds a device there, so the user has to be
  # able to add devices in that org too. An org that doesn't exist, or that was
  # deleted, gets the same 401 as one the user can't add devices to, so the
  # answer doesn't tell anyone which org names are taken.
  defp org_to_move_to(org_name, user) do
    with {:ok, org} <- Accounts.get_org_by_name(org_name),
         {:ok, org_user} <- Accounts.get_org_user(org, user) do
      Authorization.authorized!(:"device:create", org_user)
      {:ok, org}
    else
      {:error, _reason} -> raise NervesHubWeb.UnauthorizedError
    end
  end
end
