defmodule NervesHubWeb.Plugs.SignedUploads do
  @moduledoc """
  Takes and serves files at the URLs `NervesHub.Uploads.File` signs, so an
  instance that keeps its files on local disk answers a device as a bucket would
  (see docs/device_files.md).

  It has to run before `Plug.Parsers`, which would read a body meant for disk
  into memory. A `PUT` is written to a file beside where it will live and moved
  into place once its checksum matches, so a file is never there in part.

  What a device has room for was counted when its URL was signed, so a URL can't
  be used to write more than that. It takes one upload at a time, none once the
  file is there, and no more bytes than were signed for.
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

  # Locked on every node, since they can share a disk. The lock goes with the
  # process that holds it, so an upload that dies never blocks the next one.
  defp answer(conn, %{method: :put, key: key} = claims) do
    upload = fn ->
      if File.exists?(LocalUploads.path(key)),
        do: send_resp(conn, 412, "Already uploaded"),
        else: receive_upload(conn, claims)
    end

    case :global.trans({{__MODULE__, key}, self()}, upload, [node() | Node.list()], 0) do
      :aborted -> send_resp(conn, 409, "Already being uploaded")
      conn -> conn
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

  defp receive_upload(conn, %{key: key, sha256: sha256, size: size}) do
    path = LocalUploads.path(key)
    part = LocalUploads.partial_path(key)
    File.mkdir_p!(Path.dirname(path))
    :ok = LocalUploads.delete_partial(key)

    try do
      case receive_body(conn, part, size) do
        {:ok, conn, ^sha256} -> put_in_place(conn, part, path)
        {:ok, conn, _other} -> send_resp(conn, 400, "The content doesn't match the checksum")
        {:too_long, conn} -> send_resp(conn, 403, "Longer than it was signed for")
        {:error, conn} -> send_resp(conn, 408, "The upload stopped")
      end
    after
      _ = File.rm(part)
    end
  end

  # A link fails when there's already a file there, where a rename would
  # replace it. The partial file is gone when the upload was deleted meanwhile.
  defp put_in_place(conn, part, path) do
    case File.ln(part, path) do
      :ok -> send_resp(conn, 200, "")
      {:error, :eexist} -> send_resp(conn, 412, "Already uploaded")
      {:error, :enoent} -> send_resp(conn, 404, "No longer wanted")
    end
  end

  defp receive_body(conn, part, size) do
    File.open!(part, [:write, :raw, :binary, :exclusive], fn device ->
      write_chunks(conn, device, :crypto.hash_init(:sha256), size)
    end)
  end

  # Over HTTP/2 the server only compares a body with its content-length once the
  # body has ended, so what's `left` is counted here.
  defp write_chunks(conn, device, hash, left) do
    case read_body(conn, length: @chunk_bytes, read_length: @chunk_bytes, read_timeout: @chunk_timeout) do
      {status, chunk, conn} when status in [:more, :ok] and byte_size(chunk) > left ->
        {:too_long, conn}

      {:more, chunk, conn} ->
        :ok = :file.write(device, chunk)
        write_chunks(conn, device, :crypto.hash_update(hash, chunk), left - byte_size(chunk))

      {:ok, chunk, conn} ->
        :ok = :file.write(device, chunk)
        hash = hash |> :crypto.hash_update(chunk) |> :crypto.hash_final() |> Base.encode16(case: :lower)
        {:ok, conn, hash}

      {:error, _reason} ->
        {:error, conn}
    end
  end
end
