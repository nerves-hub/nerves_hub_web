defmodule NervesHubWeb.ProductController do
  use NervesHubWeb, :controller

  alias NervesHub.Devices
  alias NervesHub.Devices.DeviceFiltering
  alias NervesHubWeb.Helpers.DeviceCSVDownload

  plug(:require_membership when action in [:devices_export])

  @doc """
  The devices list's export: the devices its filters and sort list, as the
  devices CSV (`NervesHub.Devices.DeviceCSV`). `include_certificates=true`
  adds their certificates. The API's `GET .../devices/export` sends the same
  file.
  """
  def devices_export(%{assigns: %{current_scope: scope}} = conn, params) do
    sort = DeviceFiltering.parse_sort(params)

    opts = %{
      filters: params |> DeviceFiltering.parse_filters() |> DeviceFiltering.transform_deployment_filter(),
      sort: {String.to_existing_atom(sort.sort_direction), String.to_existing_atom(sort.sort)}
    }

    query = Devices.export_query(scope.product, scope.user, opts)

    DeviceCSVDownload.send_download(conn, query, scope.product,
      include_certificates: params["include_certificates"] == "true"
    )
  end
end
