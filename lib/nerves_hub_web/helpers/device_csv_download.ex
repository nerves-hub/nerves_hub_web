defmodule NervesHubWeb.Helpers.DeviceCSVDownload do
  @moduledoc """
  Sends a product's devices CSV (`NervesHub.Devices.DeviceCSV`) as a
  download, a row at a time as the devices are read.

  The web UI's export and the API's `GET .../devices/export` both answer with
  it, so the two give the same file for the same devices.
  """

  import Plug.Conn

  alias NervesHub.Devices.DeviceCSV
  alias NervesHub.Products.Product

  @doc """
  Answer `conn` with the CSV of the devices `query` selects, named after
  `product`.

  The response is chunked, so its status is sent before the first row is
  read. A client that goes away stops the export.

  ## Options

    * `:include_certificates` - add the `certificates` column
  """
  @spec send_download(Plug.Conn.t(), Ecto.Query.t(), Product.t(), [DeviceCSV.option()]) :: Plug.Conn.t()
  def send_download(conn, %Ecto.Query{} = query, %Product{} = product, opts \\ []) do
    conn =
      conn
      |> put_resp_content_type("text/csv")
      |> put_resp_header("content-disposition", ~s[attachment; filename="#{product.name}-devices.csv"])
      |> send_chunked(:ok)

    case chunk(conn, DeviceCSV.dump([DeviceCSV.header(opts)])) do
      {:ok, conn} ->
        {:ok, conn} =
          DeviceCSV.reduce_rows(query, product, conn, fn conn, row -> chunk(conn, DeviceCSV.dump([row])) end, opts)

        conn

      {:error, _reason} ->
        conn
    end
  end
end
