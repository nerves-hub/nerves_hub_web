defmodule NervesHub.Uploads.SignedUploadChecks do
  @moduledoc """
  Tests that storage enforces what a signed upload says, for
  `NervesHub.Uploads.check_signed_uploads/0`.

  NervesHub never sees the files devices send, so the size limit, the checksum
  and a file being written once all rest on storage refusing anything else. Not
  every S3-compatible service does.

  Each upload is made over a connection of its own with `Mint`, since an HTTP
  client would put right most of what these get wrong on purpose.
  """

  alias NervesHub.Uploads

  # Under the prefix device files have, where anybody looking at the bucket
  # expects to find them.
  @folder "device_files/checks"
  @content String.duplicate("NervesHub signed upload check\n", 100)
  @timeout to_timeout(second: 30)

  @type result() :: {String.t(), :ok | {:error, String.t()}}

  @spec run() :: [result()]
  def run() do
    [
      {"takes the file, once", &takes_once/1},
      {"refuses more bytes than it was signed for", &refuses(&1, @content <> "x")},
      {"refuses fewer bytes than it was signed for", &refuses(&1, binary_part(@content, 0, byte_size(@content) - 1))},
      {"refuses an upload with no content-length", &refuses(&1, @content, length: nil)},
      {"refuses the right size with the wrong content", &refuses(&1, String.reverse(@content))},
      {"refuses an upload without the write-once header", &refuses(&1, @content, without: "if-none-match")},
      {"refuses an upload without the checksum", &refuses(&1, @content, without: "x-amz-checksum-sha256")},
      {"refuses an upload started after the URL expired", &refuses_expired/1},
      {"takes an upload that was running when the URL expired", &takes_slow/1},
      {"stores nothing from an upload cut off partway", &stores_nothing_cut_off/1}
    ]
    |> Task.async_stream(fn {name, check} -> {name, run_check(check)} end,
      timeout: to_timeout(minute: 2),
      max_concurrency: 5
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp run_check(check) do
    key = "#{@folder}/#{Ecto.UUID.generate()}"

    try do
      check.(key)
    rescue
      exception -> {:error, Exception.message(exception)}
    after
      _ = Uploads.delete(key)
    end
  end

  defp takes_once(key) do
    signed = sign(key)

    with :ok <- expect(put(signed, @content), 200..299, "the upload"),
         :ok <- expect_size(key, {:ok, byte_size(@content)}),
         :ok <- expect(put(signed, @content), [412], "the same upload again") do
      expect_download(key)
    end
  end

  defp refuses(key, content, opts \\ []) do
    with :ok <- expect(put(sign(key), content, opts), 400..499, "the upload"),
         do: expect_size(key, {:error, :not_found})
  end

  defp refuses_expired(key) do
    signed = sign(key, 1)
    Process.sleep(to_timeout(second: 3))

    with :ok <- expect(put(signed, @content), 400..499, "the upload"), do: expect_size(key, {:error, :not_found})
  end

  defp takes_slow(key) do
    with :ok <- expect(put(sign(key, 3), @content, pause: to_timeout(second: 6)), 200..299, "the upload"),
         do: expect_size(key, {:ok, byte_size(@content)})
  end

  defp stores_nothing_cut_off(key) do
    _ = put(sign(key), @content, cut_off: true)
    Process.sleep(to_timeout(second: 2))
    expect_size(key, {:error, :not_found})
  end

  defp sign(key, expires_in \\ 300) do
    sha256 = :sha256 |> :crypto.hash(@content) |> Base.encode16(case: :lower)
    Uploads.sign_put(key, size: byte_size(@content), sha256: sha256, content_type: "text/plain", expires_in: expires_in)
  end

  defp expect(status, expected, what) do
    if is_integer(status) and status in expected, do: :ok, else: {:error, "#{what} was answered #{inspect(status)}"}
  end

  defp expect_size(key, expected) do
    case Uploads.fetch_size(key) do
      ^expected -> :ok
      other -> {:error, "asked what's stored, it said #{inspect(other)}"}
    end
  end

  defp expect_download(key) do
    url = Uploads.sign_download(key, filename: "check.txt", content_type: "text/plain", expires_in: 300)

    case Req.get!(url, retry: false, decode_body: false) do
      %{status: 200, body: @content} = response ->
        if match?(["attachment" <> _], Req.Response.get_header(response, "content-disposition")),
          do: :ok,
          else: {:error, "the download isn't an attachment"}

      response ->
        {:error, "the download was answered #{response.status}"}
    end
  end

  # Sends `content` in two halves, and returns the status storage answered with,
  # or `:no_answer`.
  defp put(%{url: url, headers: headers}, content, opts \\ []) do
    uri = URI.parse(url)
    half = div(byte_size(content), 2)
    <<first::binary-size(^half), second::binary>> = content

    headers = headers |> Map.delete(opts[:without]) |> Map.to_list()
    length = Keyword.get(opts, :length, byte_size(content))
    headers = if length, do: [{"content-length", to_string(length)} | headers], else: headers

    {:ok, conn} = Mint.HTTP.connect(scheme(uri), uri.host, uri.port, mode: :passive, protocols: [:http1])

    try do
      {:ok, conn, ref} = Mint.HTTP.request(conn, "PUT", "#{uri.path}?#{uri.query}", headers, :stream)
      conn = send_body(conn, ref, first)

      if opts[:cut_off] do
        :no_answer
      else
        Process.sleep(Keyword.get(opts, :pause, 0))
        conn |> send_body(ref, second) |> send_body(ref, :eof) |> read_status()
      end
    after
      _ = Mint.HTTP.close(conn)
    end
  end

  # Storage may answer and close before it has the whole body, and the answer
  # can still be read.
  defp send_body(conn, ref, body) do
    case Mint.HTTP.stream_request_body(conn, ref, body) do
      {:ok, conn} -> conn
      {:error, conn, _reason} -> conn
    end
  end

  defp read_status(conn) do
    case Mint.HTTP.recv(conn, 0, @timeout) do
      {:ok, conn, responses} -> status(responses) || read_status(conn)
      {:error, _conn, _reason, responses} -> status(responses) || :no_answer
    end
  end

  defp status(responses) do
    Enum.find_value(responses, fn
      {:status, _ref, status} -> status
      _other -> nil
    end)
  end

  defp scheme(%{scheme: "https"}), do: :https
  defp scheme(%{scheme: "http"}), do: :http
end
