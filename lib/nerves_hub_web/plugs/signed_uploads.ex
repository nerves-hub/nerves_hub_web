defmodule NervesHubWeb.Plugs.SignedUploads do
  @moduledoc """
  Takes and serves files at the URLs `NervesHub.Uploads.File` signs, so an
  instance that keeps its files on local disk answers a device as a bucket would
  (see docs/device_files.md).

  It has to run before `Plug.Parsers`, which would read a body meant for disk
  into memory. A `PUT` is written to a file beside where it will live and moved
  into place once its checksum matches, so a file is never there in part.
  """
  @behaviour Plug

  import Plug.Conn

  alias NervesHub.Uploads
  alias NervesHub.Uploads.File, as: LocalUploads

  # Small enough that a device on a slow connection sends one well within the
  # timeout, at under 2 kB a second.
  @chunk_bytes 64 * 1024
  @chunk_timeout to_timeout(minute: 1)

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: [mount | key]} = conn, _opts) do
    if mount == LocalUploads.signed_path() and Uploads.backend() == LocalUploads,
      do: conn |> serve(Enum.join(key, "/")) |> halt(),
      else: conn
  end

  def call(conn, _opts), do: conn

  defp serve(conn, key) do
    conn = conn |> fetch_query_params() |> put_resp_content_type("text/plain")

    with {:ok, claims} <- LocalUploads.verify(key, conn.query_params["token"]),
         :ok <- check_request(conn, claims) do
      answer(conn, claims)
    else
      :error -> send_resp(conn, 403, "Forbidden")
    end
  end

  # The headers and the length are part of what was signed. A chunked body has
  # no length, so it's refused here.
  defp check_request(%{method: "PUT"} = conn, %{method: :put, size: size} = claims) do
    signed = Map.put(LocalUploads.put_headers(claims), "content-length", to_string(size))

    if Enum.all?(signed, fn {name, value} -> get_req_header(conn, name) == [value] end), do: :ok, else: :error
  end

  defp check_request(%{method: method}, %{method: :get}) when method in ["GET", "HEAD"], do: :ok
  defp check_request(_conn, _claims), do: :error

  defp answer(conn, %{method: :put, key: key, sha256: sha256}) do
    path = LocalUploads.path(key)
    part = "#{path}.#{Base.url_encode64(:crypto.strong_rand_bytes(9))}.part"
    File.mkdir_p!(Path.dirname(path))

    try do
      case receive_body(conn, part) do
        {:ok, conn, ^sha256} -> put_in_place(conn, part, path)
        {:ok, conn, _other} -> send_resp(conn, 400, "The content doesn't match the checksum")
        {:error, conn} -> send_resp(conn, 408, "The upload stopped")
      end
    after
      _ = File.rm(part)
    end
  end

  defp answer(conn, %{method: :get, key: key, filename: filename, content_type: content_type}) do
    path = LocalUploads.path(key)

    if File.regular?(path) do
      conn
      |> put_resp_header("content-type", content_type)
      |> put_resp_header("content-disposition", Uploads.attachment(filename))
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("cache-control", "private, no-store")
      |> send_file(200, path)
    else
      send_resp(conn, 404, "Not found")
    end
  end

  # A link fails when there's already a file there, where a rename would
  # replace it, so of two uploads that finish at once only one is kept.
  defp put_in_place(conn, part, path) do
    case File.ln(part, path) do
      :ok -> send_resp(conn, 200, "")
      {:error, :eexist} -> send_resp(conn, 412, "Already uploaded")
    end
  end

  defp receive_body(conn, part) do
    File.open!(part, [:write, :raw, :binary, :exclusive], fn device ->
      write_chunks(conn, device, :crypto.hash_init(:sha256))
    end)
  end

  defp write_chunks(conn, device, hash) do
    case read_body(conn, length: @chunk_bytes, read_length: @chunk_bytes, read_timeout: @chunk_timeout) do
      {:more, chunk, conn} ->
        :ok = :file.write(device, chunk)
        write_chunks(conn, device, :crypto.hash_update(hash, chunk))

      {:ok, chunk, conn} ->
        :ok = :file.write(device, chunk)
        hash = hash |> :crypto.hash_update(chunk) |> :crypto.hash_final() |> Base.encode16(case: :lower)
        {:ok, conn, hash}

      {:error, _reason} ->
        {:error, conn}
    end
  end
end
