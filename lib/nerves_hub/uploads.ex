defmodule NervesHub.Uploads do
  @moduledoc """
  Where archives, component artifacts and device files are stored: a bucket, or
  a folder on local disk.

  A device's files never pass through NervesHub on a bucket. `sign_put/2` gives
  the device a URL it can send one file to, `fetch_size/1` says what arrived, and
  `sign_download/2` gives a browser a URL to read it from. Storage enforces the
  size, the checksum and that the file is written once, from the headers that
  were signed, so a bucket has to do that before device files are turned on with
  it. `check_signed_uploads/0` tests the one that's configured.
  """

  alias NervesHub.Uploads.SignedUploadChecks

  @typedoc """
  Where to send a file, and the headers to send with it exactly as given. The
  `content-length` is signed too and isn't among them: it's the size the URL was
  signed for.
  """
  @type signed_put() :: %{url: String.t(), headers: %{String.t() => String.t()}}

  @typedoc """
  What a file must be for storage to take it: its exact `:size`, its `:sha256` as
  lower case hex, and its `:content_type`. `:expires_in` is how many seconds the
  upload has to start in.
  """
  @type signed_put_opts() :: [
          size: pos_integer(),
          sha256: String.t(),
          content_type: String.t(),
          expires_in: pos_integer()
        ]

  @typedoc """
  The `:filename` a browser saves the file under, and how many seconds the
  download has to start in, `:expires_in`. `:content_type` is what local disk
  serves it as; a bucket serves what it was sent as.
  """
  @type signed_download_opts() :: [filename: String.t(), content_type: String.t(), expires_in: pos_integer()]

  @doc "Deletes what's stored under `key`. Fine when nothing is."
  @callback delete(key :: String.t()) :: :ok | {:error, any()}

  @callback upload(file_path :: String.t(), key :: String.t(), opts :: Keyword.t()) ::
              :ok | {:error, any()}

  @callback url(key :: String.t(), opts :: Keyword.t()) :: String.t()

  @callback sign_put(key :: String.t(), signed_put_opts()) :: signed_put()
  @callback fetch_size(key :: String.t()) :: {:ok, non_neg_integer()} | {:error, :not_found | any()}
  @callback sign_download(key :: String.t(), signed_download_opts()) :: String.t()

  def backend() do
    Application.get_env(:nerves_hub, __MODULE__)[:backend]
  end

  def delete(key) do
    backend().delete(key)
  end

  def upload(file, key, opts \\ []) do
    backend().upload(file, key, opts)
  end

  def url(key, opts \\ []) do
    backend().url(key, opts)
  end

  @doc """
  A URL that takes one `PUT` of the file `opts` describes, once.

  Needs no network. On a bucket, the URL is on the bucket's own hostname even
  with `S3_DOWNLOAD_HOST` set, since the signature covers the host and a CDN
  takes no uploads.
  """
  @spec sign_put(String.t(), signed_put_opts()) :: signed_put()
  def sign_put(key, opts), do: backend().sign_put(key, opts)

  @doc "The size in bytes of what's stored under `key`."
  @spec fetch_size(String.t()) :: {:ok, non_neg_integer()} | {:error, :not_found | any()}
  def fetch_size(key), do: backend().fetch_size(key)

  @doc """
  A URL that downloads what's under `key`, always as an attachment.

  On the bucket's own hostname, like `sign_put/2`: a CDN in front of it could
  keep a copy after the file is deleted.
  """
  @spec sign_download(String.t(), signed_download_opts()) :: String.t()
  def sign_download(key, opts), do: backend().sign_download(key, opts)

  @doc "What a file is served as when nothing says what it is."
  @spec default_content_type() :: String.t()
  def default_content_type(), do: "application/octet-stream"

  @doc """
  The `content-disposition` of a download saved as `filename`. A name with
  anything beyond plain ASCII goes in `filename*` as well, which browsers prefer.
  """
  @spec attachment(String.t()) :: String.t()
  def attachment(filename) do
    plain = String.replace(filename, ~r/[^\x20-\x7e]|["\\%]/u, "_")
    disposition = ~s(attachment; filename="#{plain}")

    if plain == filename,
      do: disposition,
      else: disposition <> "; filename*=UTF-8''" <> URI.encode(filename, &URI.char_unreserved?/1)
  end

  @doc """
  Tests that the configured storage enforces what a signed upload says, as
  docs/device_files.md lists, and deletes what it wrote. Meant for a remote
  console, before setting `DEVICE_FILES_ENABLED`. Takes about 15 seconds.

  Returns each check with `:ok`, or what storage did instead.
  """
  @spec check_signed_uploads() :: [{String.t(), :ok | {:error, String.t()}}]
  def check_signed_uploads(), do: SignedUploadChecks.run()
end

defmodule NervesHub.Uploads.DownloadHost do
  @moduledoc """
  Serves presigned download URLs from a hostname other than the bucket's.

  A CDN or proxy in front of the bucket gives downloads a hostname you control
  and a certificate you manage, but it cannot re-sign the request. It forwards
  the presigned query string and addresses the bucket itself, so the signature
  has to match what the *bucket* receives rather than what the client dialled.

  So a URL is signed for the bucket's virtual-hosted endpoint, which is the form
  those proxies send upstream, and only then has its host replaced. Signing for
  the public hostname instead fails with `SignatureDoesNotMatch`.

  With `S3_DOWNLOAD_HOST` unset, nothing here changes a URL.
  """

  @doc """
  The configured public hostname, or `nil` when downloads come straight from the
  bucket.
  """
  @spec host() :: String.t() | nil
  def host(), do: Application.get_env(:nerves_hub, :s3_download_host)

  @doc """
  Presign options that put the bucket in the host rather than the path.

  Left alone when no download host is configured, so a deployment without one
  keeps whichever addressing style it already uses.
  """
  @spec presign_opts(keyword()) :: keyword()
  def presign_opts(opts) do
    case host() do
      nil -> opts
      _host -> Keyword.put(opts, :virtual_host, true)
    end
  end

  @doc """
  Swaps the bucket's hostname for the public one, leaving the path and the query
  (and therefore the signature) untouched.
  """
  @spec rewrite(String.t()) :: String.t()
  def rewrite(url) do
    case host() do
      nil ->
        url

      host ->
        url
        |> URI.parse()
        |> Map.merge(%{scheme: "https", host: host, port: 443, authority: nil, userinfo: nil})
        |> URI.to_string()
    end
  end
end

defmodule NervesHub.Uploads.File do
  @moduledoc """
  Keeps files in a folder on local disk.

  `NervesHubWeb.Plugs.StaticUploads` serves that folder to anyone, which is how
  archives are downloaded. Device files must not be reachable that way, so the
  folders in `signed_only?/1` are refused there, and read and written only
  through `NervesHubWeb.Plugs.SignedUploads`. The URLs it takes carry what was
  signed in a token, which is checked the way a bucket checks its signature.
  """
  @behaviour NervesHub.Uploads

  alias NervesHub.Uploads

  @signed_only ["device_files"]
  @signed_path "signed_uploads"
  @token_salt "signed upload"

  @typedoc "What a signed URL allows."
  @type claims() ::
          %{method: :put, key: String.t(), size: pos_integer(), sha256: String.t(), content_type: String.t()}
          | %{method: :get, key: String.t(), filename: String.t(), content_type: String.t()}

  def local_path() do
    Application.get_env(:nerves_hub, __MODULE__)[:local_path]
  end

  @doc "Where the file under `key` is on disk."
  @spec path(String.t()) :: Path.t()
  def path(key), do: Path.join(local_path(), key)

  @doc "The first part of the path signed URLs are served under."
  @spec signed_path() :: String.t()
  def signed_path(), do: @signed_path

  @doc """
  Whether `folder`, the first part of a key, holds files that only a signed URL
  may reach, by any name the disk knows it by.

  Disks differ on which names are the same. One that ignores case may also take
  `device_file\u017F`, with a long s, for `device_files`. So besides comparing the
  names, this asks the disk whether it's the same folder.
  """
  @spec signed_only?(String.t()) :: boolean()
  def signed_only?(folder) do
    String.downcase(folder) in @signed_only or Enum.any?(@signed_only, &same_folder?(folder, &1))
  end

  defp same_folder?(folder, other) do
    with {:ok, %File.Stat{inode: inode, major_device: disk}} <- File.stat(path(folder)),
         {:ok, %File.Stat{inode: ^inode, major_device: ^disk}} <- File.stat(path(other)) do
      true
    else
      _not_the_same -> false
    end
  end

  @doc "Somewhere new to write an upload for `key` until all of it has arrived."
  @spec partial_path(String.t()) :: Path.t()
  def partial_path(key), do: "#{path(key)}.#{Base.url_encode64(:crypto.strong_rand_bytes(9))}.part"

  @doc """
  Deletes what's left of uploads for `key` that never finished, as when the node
  stopped during one.
  """
  @spec delete_partial(String.t()) :: :ok
  def delete_partial(key) do
    folder = key |> path() |> Path.dirname()
    prefix = Path.basename(key) <> "."

    case File.ls(folder) do
      {:ok, names} ->
        names
        |> Enum.filter(&(String.starts_with?(&1, prefix) and String.ends_with?(&1, ".part")))
        |> Enum.each(&File.rm(Path.join(folder, &1)))

      {:error, _no_folder} ->
        :ok
    end
  end

  @impl NervesHub.Uploads
  def delete(key) do
    :ok = delete_partial(key)

    case File.rm(path(key)) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  @impl NervesHub.Uploads
  def upload(file_path, key, _opts) do
    path = Path.join(local_path(), key)

    dirname = Path.dirname(path)
    _ = File.mkdir_p(dirname)

    case File.copy(file_path, path) do
      {:ok, _} ->
        :ok

      _ ->
        {:error, :uploading}
    end
  end

  @impl NervesHub.Uploads
  def url("/" <> key, opts), do: url(key, opts)

  def url(key, _opts), do: endpoint_url("/uploads/#{key}")

  @impl NervesHub.Uploads
  def sign_put(key, opts) do
    claims = %{
      method: :put,
      key: key,
      size: opts[:size],
      sha256: opts[:sha256],
      content_type: opts[:content_type]
    }

    %{url: signed_url(claims, opts[:expires_in]), headers: put_headers(claims)}
  end

  @doc "The headers a signed `PUT` has to carry besides its `content-length`."
  @spec put_headers(claims()) :: %{String.t() => String.t()}
  def put_headers(%{method: :put, sha256: sha256, content_type: content_type}) do
    %{
      "content-type" => content_type,
      "if-none-match" => "*",
      "x-amz-checksum-sha256" => sha256 |> Base.decode16!(case: :lower) |> Base.encode64()
    }
  end

  @impl NervesHub.Uploads
  def fetch_size(key) do
    case File.stat(path(key)) do
      {:ok, %File.Stat{type: :regular, size: size}} -> {:ok, size}
      {:ok, _not_a_file} -> {:error, :not_found}
      {:error, :enoent} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl NervesHub.Uploads
  def sign_download(key, opts) do
    claims = %{
      method: :get,
      key: key,
      filename: opts[:filename],
      content_type: Keyword.get(opts, :content_type, Uploads.default_content_type())
    }

    signed_url(claims, opts[:expires_in])
  end

  @doc """
  What the signed URL for `key` with this `token` allows, or `:error` when the
  token is missing, has expired, or was signed for something else.
  """
  @spec verify(String.t(), String.t() | nil) :: {:ok, claims()} | :error
  def verify(key, token) do
    case Phoenix.Token.verify(NervesHubWeb.Endpoint, @token_salt, token) do
      {:ok, %{key: ^key} = claims} -> {:ok, claims}
      _refused -> :error
    end
  end

  defp signed_url(%{key: key} = claims, expires_in) do
    token = Phoenix.Token.sign(NervesHubWeb.Endpoint, @token_salt, claims, max_age: expires_in)
    endpoint_url("/#{@signed_path}/#{key}?token=#{token}")
  end

  defp endpoint_url(path) do
    config = Application.get_env(:nerves_hub, NervesHubWeb.Endpoint)[:url]
    uri = URI.parse(path)

    uri = %{
      uri
      | host: config[:host],
        port: config[:port],
        scheme: config[:scheme]
    }

    URI.to_string(uri)
  end
end

defmodule NervesHub.Uploads.S3 do
  @behaviour NervesHub.Uploads

  alias ExAws.S3
  alias NervesHub.Uploads
  alias NervesHub.Uploads.DownloadHost

  @upload_timeout to_timeout(minute: 1)

  def bucket() do
    Application.get_env(:nerves_hub, __MODULE__)[:bucket]
  end

  @impl NervesHub.Uploads
  def delete(key) do
    {:ok, _} =
      bucket()
      |> S3.delete_object(key)
      |> ExAws.request()

    :ok
  end

  @impl NervesHub.Uploads
  def upload(file_path, key, opts) do
    # Stream the file up in parts rather than reading it whole. Archives and
    # firmware images run to tens of megabytes, and `File.read!/1` put the
    # entire thing in the calling process as one binary -- a spike the size of
    # the file per upload, several times that when a few land together.
    # `NervesHub.Firmwares.Upload.S3` already uploads this way.
    file_path
    |> S3.Upload.stream_file()
    |> S3.upload(bucket(), key, [timeout: @upload_timeout] ++ Keyword.take(opts, [:meta]))
    |> ExAws.request!()

    :ok
  end

  @impl NervesHub.Uploads
  def url(key, opts) do
    case Keyword.has_key?(opts, :signed) do
      true ->
        config = ExAws.Config.new(:s3)
        signed_opts = DownloadHost.presign_opts(opts[:signed])
        {:ok, url} = S3.presigned_url(config, :get, bucket(), key, signed_opts)
        DownloadHost.rewrite(url)

      false ->
        "https://s3.amazonaws.com/#{bucket()}#{key}"
    end
  end

  # The bucket takes exactly this upload: every header here is part of the
  # signature, `content-length` included, which is what limits the size.
  # `if-none-match` is what makes the URL good for one file.
  @impl NervesHub.Uploads
  def sign_put(key, opts) do
    headers = %{
      "content-type" => opts[:content_type],
      "if-none-match" => "*",
      "x-amz-checksum-sha256" => opts[:sha256] |> Base.decode16!(case: :lower) |> Base.encode64()
    }

    signed = [{"content-length", to_string(opts[:size])} | Map.to_list(headers)]

    %{url: presign(:put, key, headers: signed, expires_in: opts[:expires_in]), headers: headers}
  end

  @impl NervesHub.Uploads
  def fetch_size(key) do
    bucket()
    |> S3.head_object(key)
    |> ExAws.request()
    |> case do
      {:ok, %{headers: headers}} -> content_length(headers)
      {:error, {:http_error, 404, _response}} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp content_length(headers) do
    Enum.find_value(headers, {:error, :no_content_length}, fn {name, value} ->
      if String.downcase(name) == "content-length", do: {:ok, value |> List.wrap() |> hd() |> String.to_integer()}
    end)
  end

  @impl NervesHub.Uploads
  def sign_download(key, opts) do
    presign(:get, key,
      query_params: [{"response-content-disposition", Uploads.attachment(opts[:filename])}],
      expires_in: opts[:expires_in]
    )
  end

  defp presign(method, key, opts) do
    {:ok, url} = S3.presigned_url(ExAws.Config.new(:s3), method, bucket(), key, opts)
    url
  end
end
