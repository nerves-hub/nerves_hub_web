defmodule NervesHubWeb.API.ErrorGroupController do
  @moduledoc """
  Read-only API for the errors a product's devices report: one entry per distinct error, and its occurrences.

  Reports arrive on the devices' own connections, and errors are resolved or
  muted in the web interface. The list comes from PostgreSQL, so it works
  without an analytics database. One error's detail and its occurrences come
  from ClickHouse, which keeps them for thirty days by default, so an older
  error is still listed but has no occurrences left. As in the web interface,
  a member whose role is limited to tagged devices is refused, because an error
  is gathered from every device of the product.
  """

  use NervesHubWeb, :api_controller
  use OpenApiSpex.ControllerSpecs

  alias NervesHub.ErrorReports
  alias NervesHubWeb.API.OpenAPI.SchemaHelpers
  alias NervesHubWeb.API.PaginationHelpers
  alias NervesHubWeb.API.Schemas.ErrorGroupSchemas
  alias NervesHubWeb.API.Schemas.ErrorSchemas

  @default_page_size 25
  @default_limit 20
  @max_limit 100
  # A PostgreSQL bigint: an id past it can name no row.
  @max_id 9_223_372_036_854_775_807

  plug(:require_membership)
  plug(:require_every_device)

  tags(["Errors"])
  security([%{"bearer_auth" => []}])

  @auth_error_responses SchemaHelpers.auth_error_responses()

  @path_parameters [
    org_name: [in: :path, description: "Organization Name", type: :string, example: "example_org"],
    product_name: [in: :path, description: "Product Name", type: :string, example: "example_product"]
  ]

  @id_parameter [id: [in: :path, description: "Error ID, as the list gives it", type: :integer, example: 12]]

  operation(:index,
    summary: "List the errors of a Product",
    description: "One entry per distinct error, most recently seen first unless `sort` says otherwise.",
    parameters:
      @path_parameters ++
        [
          status: [
            in: :query,
            description: "Only errors in this status",
            schema: %OpenApiSpex.Schema{type: :string, enum: ["unresolved", "resolved", "muted", "all"], default: "all"}
          ],
          search: [in: :query, description: "Text in the reason or in the top frame", type: :string],
          firmware: [in: :query, description: "Only errors last seen on this firmware version", type: :string],
          sort: [
            in: :query,
            description: "Order of the list, descending",
            schema: %OpenApiSpex.Schema{type: :string, enum: ["last_seen", "first_seen", "count"], default: "last_seen"}
          ]
        ] ++ [SchemaHelpers.pagination_param(@default_page_size)],
    responses:
      [
        ok: {"Error list response", "application/json", ErrorGroupSchemas.ErrorGroupListResponse},
        unprocessable_entity: {"Unusable query parameter", "application/json", ErrorSchemas.ErrorResponse}
      ] ++ @auth_error_responses
  )

  def index(%{assigns: %{product: product}} = conn, params) do
    with {:ok, status} <- status(params["status"]),
         {:ok, sort} <- sort(params["sort"]),
         {:ok, search} <- string_param("search", params["search"]),
         {:ok, firmware} <- string_param("firmware", params["firmware"]),
         {:ok, pagination} <- PaginationHelpers.cast_pagination_params(params["pagination"]) do
      opts =
        Map.merge(
          %{status: status, sort: sort, search: search, firmware: firmware, page_size: @default_page_size},
          pagination
        )

      {groups, meta} = ErrorReports.groups_for_product(product, Map.to_list(opts))

      uuids =
        Enum.flat_map(
          groups,
          &[&1.first_seen_firmware_uuid, &1.last_seen_firmware_uuid, &1.resolved_in_firmware_uuid]
        )

      render(conn, :index,
        groups: groups,
        firmware: ErrorReports.firmware_by_uuid(product, uuids),
        pagination: PaginationHelpers.format_pagination_meta(meta)
      )
    end
  end

  operation(:show,
    summary: "Show an error",
    description:
      "The error, the devices it was seen on and its most recent occurrence, as far back as occurrences are kept.",
    parameters: @path_parameters ++ @id_parameter,
    responses:
      [
        ok: {"Error response", "application/json", ErrorGroupSchemas.ErrorGroupResponse},
        not_found: {"Not Found", "application/json", ErrorSchemas.ErrorResponse},
        not_implemented: {"No analytics database", "application/json", ErrorSchemas.ErrorResponse}
      ] ++ @auth_error_responses
  )

  def show(%{assigns: %{product: product}} = conn, %{"id" => id}) do
    with {:ok, group} <- fetch_group(product, id),
         :ok <- analytics_enabled() do
      latest = ErrorReports.latest_occurrence(group)

      uuids = [
        group.first_seen_firmware_uuid,
        group.last_seen_firmware_uuid,
        group.resolved_in_firmware_uuid,
        latest && latest.firmware_uuid
      ]

      render(conn, :show,
        group: group,
        firmware: ErrorReports.firmware_by_uuid(product, uuids),
        affected_device_count: ErrorReports.affected_device_count(group),
        affected_devices: ErrorReports.affected_devices(group),
        latest: latest,
        identifiers: identifiers(group, List.wrap(latest))
      )
    end
  end

  operation(:occurrences,
    summary: "List the occurrences of an error",
    description: """
    Newest first, as far back as occurrences are kept. To page back, pass how
    many were received so far as `offset`. A device sets the timestamp of its
    report, and several can share one, so the timestamp is no cursor: `before`
    only narrows the window.
    """,
    parameters:
      @path_parameters ++
        @id_parameter ++
        [
          limit: [
            in: :query,
            description: "How many occurrences to return, from 1 to #{@max_limit}",
            schema: %OpenApiSpex.Schema{type: :integer, default: @default_limit}
          ],
          offset: [
            in: :query,
            description: "How many of the newest occurrences to skip, to read the next page",
            schema: %OpenApiSpex.Schema{type: :integer, minimum: 0, default: 0}
          ],
          before: [
            in: :query,
            description: "Only occurrences strictly before this ISO 8601 timestamp",
            schema: %OpenApiSpex.Schema{type: :string, format: :"date-time"}
          ]
        ],
    responses:
      [
        ok: {"Occurrence list response", "application/json", ErrorGroupSchemas.ErrorOccurrenceListResponse},
        not_found: {"Not Found", "application/json", ErrorSchemas.ErrorResponse},
        unprocessable_entity: {"Unusable query parameter", "application/json", ErrorSchemas.ErrorResponse},
        not_implemented: {"No analytics database", "application/json", ErrorSchemas.ErrorResponse}
      ] ++ @auth_error_responses
  )

  def occurrences(%{assigns: %{product: product}} = conn, %{"id" => id} = params) do
    with {:ok, group} <- fetch_group(product, id),
         :ok <- analytics_enabled(),
         {:ok, limit} <- limit(params["limit"]),
         {:ok, offset} <- offset(params["offset"]),
         {:ok, before} <- before(params["before"]) do
      occurrences = ErrorReports.occurrences(group, limit: limit, offset: offset, before: before)

      render(conn, :occurrences,
        occurrences: occurrences,
        firmware: ErrorReports.firmware_by_uuid(product, Enum.map(occurrences, & &1.firmware_uuid)),
        identifiers: identifiers(group, occurrences)
      )
    end
  end

  defp fetch_group(product, id) do
    case Integer.parse(id) do
      {number, ""} when number > 0 and number <= @max_id -> {:ok, ErrorReports.get_group!(product, number)}
      _other -> {:error, :not_found}
    end
  end

  defp identifiers(group, occurrences) do
    ErrorReports.device_identifiers(group, Enum.map(occurrences, & &1.device_id))
  end

  defp analytics_enabled() do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      :ok
    else
      {:error,
       {:analytics_not_enabled,
        "This platform has no analytics database configured, so error occurrences are not stored. " <>
          "Contact your Ops team for more information."}}
    end
  end

  defp status(value) when value in [nil, "", "all"], do: {:ok, :all}
  defp status("unresolved"), do: {:ok, :unresolved}
  defp status("resolved"), do: {:ok, :resolved}
  defp status("muted"), do: {:ok, :muted}
  defp status(value), do: invalid("status must be unresolved, resolved, muted or all", value)

  defp sort(value) when value in [nil, "", "last_seen"], do: {:ok, :last_seen}
  defp sort("first_seen"), do: {:ok, :first_seen}
  defp sort("count"), do: {:ok, :count}
  defp sort(value), do: invalid("sort must be last_seen, first_seen or count", value)

  defp string_param(_name, nil), do: {:ok, nil}
  defp string_param(_name, value) when is_binary(value), do: {:ok, String.trim(value)}
  defp string_param(name, value), do: invalid("#{name} must be a string", value)

  defp limit(value) when value in [nil, ""], do: {:ok, @default_limit}

  defp limit(value) do
    case is_binary(value) and Integer.parse(value) do
      {number, ""} when number >= 1 and number <= @max_limit -> {:ok, number}
      _other -> invalid("limit must be a whole number between 1 and #{@max_limit}", value)
    end
  end

  defp offset(value) when value in [nil, ""], do: {:ok, 0}

  defp offset(value) do
    case is_binary(value) and Integer.parse(value) do
      {number, ""} when number >= 0 and number <= @max_id -> {:ok, number}
      _other -> invalid("offset must be a whole number of 0 or more", value)
    end
  end

  defp before(value) when value in [nil, ""], do: {:ok, nil}

  defp before(value) do
    case is_binary(value) and DateTime.from_iso8601(value) do
      {:ok, timestamp, _offset} -> {:ok, timestamp}
      _other -> invalid("before must be an ISO 8601 timestamp, e.g. 2026-08-16T09:14:00Z", value)
    end
  end

  defp invalid(message, value), do: {:error, {:invalid_query_param, "#{message}, got #{inspect(value)}."}}
end
