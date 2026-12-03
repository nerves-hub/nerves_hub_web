defmodule NervesHub.ComponentArtifacts.Registry do
  @moduledoc """
  Looks a container image up in its registry, once, when a version is added
  from its registry (docs/containers.md): the digest a tag points to, the
  platforms under it, and how much a device downloads.

  Only what a registry gives anybody is read: a token is asked for without
  credentials, as `docker pull` does for a public image. A registry that
  wants credentials is refused, and the image can be uploaded as an archive
  instead.

  A lookup sends requests to an address somebody typed, from inside
  NervesHub's network, so every one of them goes where a webhook may
  (`NervesHub.Webhooks.Destination`): the registry, the token server it
  names, and every redirect, each checked before it's sent. Only HTTPS is
  used, and no credentials follow a redirect to another host. Each response
  is read up to `@max_body` bytes.
  """

  alias NervesHub.Webhooks.Delivery.Adapter
  alias NervesHub.Webhooks.Destination

  @user_agent "NervesHub-Registry/1.0"

  @index_media_types [
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json"
  ]

  @manifest_media_types [
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json"
  ]

  @accept Enum.join(@index_media_types ++ @manifest_media_types, ", ")

  # A registry may refuse a manifest over 4 MiB, so none is bigger.
  @max_body 4_194_304

  @max_redirects 5

  # How many platforms' manifests are read for their size.
  @max_sized_platforms 4

  @tag_pattern ~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z/
  @digest_pattern ~r/\Asha256:[0-9a-f]{64}\z/
  @component "[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*"
  @repository_pattern Regex.compile!("\\A#{@component}(?:/#{@component})*\\z")
  @host_pattern ~r/\A[A-Za-z0-9](?:[A-Za-z0-9.-]{0,252}[A-Za-z0-9])?(?::[0-9]{1,5})?\z/

  @typedoc """
  What a reference names: the registry host and repository, as a container
  component reports them (`vendor` and `model`), and a tag, a digest or both.
  """
  @type image_reference :: %{host: String.t(), repository: String.t(), tag: String.t() | nil, digest: String.t() | nil}

  @typedoc """
  What a lookup found:

    * `digest`: what the reference points to, an index or a manifest.
    * `reference`: the image pinned by that digest, which a device pulls.
    * `manifest_digests`: each platform's manifest under an index; empty for
      a single manifest, whose digest is `digest`.
    * `platforms`: every platform the image has, `linux/arm64`.
    * `size`: the most a device downloads, over the platforms read for it:
      its config and layers, compressed.
  """
  @type image :: %{
          digest: String.t(),
          reference: String.t(),
          tag: String.t() | nil,
          manifest_digests: [String.t()],
          platforms: [String.t()],
          size: non_neg_integer() | nil
        }

  @type error ::
          :bad_reference
          | {:other_image, String.t()}
          | :local_image
          | :not_found
          | :needs_credentials
          | :not_an_image
          | :digest_mismatch
          | {:unreachable, String.t()}

  @doc """
  Reads what a person typed as an image of the container model `model`: a
  whole reference (`ghcr.io/nerves-hub/nerves-hub:2.6.1`, `postgres:16`), or
  only a tag (`2.6.1`) or a digest (`sha256:...`) of the model's repository.

  A whole reference must name the model's registry and repository. Docker
  Hub is `docker.io`, and a Docker Hub repository with no slash is an
  official image under `library/`. A reference with neither tag nor digest is
  `latest`, as Docker takes it.
  """
  @spec parse(String.t(), %{:vendor => String.t(), :model => String.t(), optional(atom()) => any()}) ::
          {:ok, image_reference()} | {:error, error()}
  def parse(input, %{vendor: vendor, model: model}) when is_binary(input) do
    input = String.trim(input)

    cond do
      vendor == "local" ->
        {:error, :local_image}

      # A component reports its own vendor and model, so neither is trusted
      # to make a URL until it reads as a host and a repository.
      not (Regex.match?(@host_pattern, vendor) and Regex.match?(@repository_pattern, model)) ->
        {:error, :bad_reference}

      Regex.match?(@digest_pattern, String.trim_leading(input, "@")) ->
        {:ok, %{host: vendor, repository: model, tag: nil, digest: String.trim_leading(input, "@")}}

      Regex.match?(@tag_pattern, String.trim_leading(input, ":")) ->
        {:ok, %{host: vendor, repository: model, tag: String.trim_leading(input, ":"), digest: nil}}

      true ->
        with {:ok, reference} <- parse_reference(input) do
          if {reference.host, reference.repository} == {vendor, model},
            do: {:ok, reference},
            else: {:error, {:other_image, "#{reference.host}/#{reference.repository}"}}
        end
    end
  end

  defp parse_reference(input) do
    {name, digest} = split_digest(input)
    {before_tag, tag} = split_tag(name)
    {host, repository} = split_host(before_tag)

    if valid_reference?(host, repository, tag, digest),
      do: {:ok, %{host: host, repository: repository, tag: default_tag(tag, digest), digest: digest}},
      else: {:error, :bad_reference}
  end

  defp split_digest(input) do
    case String.split(input, "@", parts: 2) do
      [name, digest] -> {name, digest}
      [name] -> {name, nil}
    end
  end

  defp valid_reference?(host, repository, tag, digest) do
    Regex.match?(@host_pattern, host) and Regex.match?(@repository_pattern, repository) and
      (is_nil(tag) or Regex.match?(@tag_pattern, tag)) and (is_nil(digest) or Regex.match?(@digest_pattern, digest))
  end

  # A reference with neither tag nor digest is `latest`, as Docker takes it.
  defp default_tag(nil, nil), do: "latest"
  defp default_tag(tag, _digest), do: tag

  # A colon after the last slash starts the tag; one before it is a port.
  defp split_tag(name) do
    last_slash = name |> :binary.matches("/") |> List.last({-1, 0}) |> elem(0)

    :binary.matches(name, ":")
    |> Enum.filter(fn {at, _length} -> at > last_slash end)
    |> case do
      [{at, _length} | _rest] -> {binary_part(name, 0, at), binary_part(name, at + 1, byte_size(name) - at - 1)}
      [] -> {name, nil}
    end
  end

  # As Docker reads a name: the first part is a host if it has a dot or a
  # port, or is `localhost`. Otherwise the image is on Docker Hub.
  defp split_host(name) do
    case String.split(name, "/", parts: 2) do
      [first, rest] when first == "localhost" ->
        {first, rest}

      [first, rest] ->
        if String.contains?(first, [".", ":"]),
          do: {docker_hub(first), official(docker_hub(first), rest)},
          else: {"docker.io", name}

      [only] ->
        {"docker.io", "library/" <> only}
    end
  end

  defp docker_hub(host) when host in ["index.docker.io", "registry-1.docker.io"], do: "docker.io"
  defp docker_hub(host), do: host

  defp official("docker.io", repository) do
    if String.contains?(repository, "/"), do: repository, else: "library/" <> repository
  end

  defp official(_host, repository), do: repository

  @doc """
  Looks `reference` up: reads its manifest, and for an index each platform
  listed, or for a single manifest its config. `size_for` names the
  architectures worth reading the size of, such as those the product's
  devices run; with none of them there, the first platform's is read.

  A digest given in the reference must be the digest of what the registry
  sends for it.

  ## Options

    * `:size_for` — architectures to read sizes for, `["arm64"]`.
    * `:allow_private` — passed to `Destination`, for tests.
  """
  @spec lookup(image_reference(), keyword()) :: {:ok, image()} | {:error, error()}
  def lookup(%{host: host, repository: repository} = reference, opts \\ []) do
    session = %{host: host, repository: repository, token: nil, opts: opts}
    wanted = reference.digest || reference.tag

    with {:ok, session, body, media_type} <- get_manifest(session, wanted, @accept),
         digest = sha256(body),
         :ok <- check_digest(reference.digest, digest),
         {:ok, decoded} <- decode(body),
         {:ok, image} <- read_image(session, media_type(media_type, decoded), decoded, opts) do
      {:ok, Map.merge(image, %{digest: digest, reference: "#{host}/#{repository}@#{digest}", tag: reference.tag})}
    end
  end

  # A registry that labels a manifest plain JSON still names its type inside.
  defp media_type(media_type, _decoded) when media_type in @index_media_types or media_type in @manifest_media_types,
    do: media_type

  defp media_type(_media_type, decoded), do: decoded["mediaType"]

  defp check_digest(nil, _digest), do: :ok
  defp check_digest(digest, digest), do: :ok
  defp check_digest(_asked, _got), do: {:error, :digest_mismatch}

  defp read_image(session, media_type, %{"manifests" => manifests}, opts)
       when media_type in @index_media_types and is_list(manifests) do
    entries =
      manifests
      |> Enum.filter(&(is_map(&1) and &1["mediaType"] in @manifest_media_types and is_map(&1["platform"])))
      |> Enum.reject(&attestation?/1)
      |> Enum.filter(&(is_binary(&1["digest"]) and Regex.match?(@digest_pattern, &1["digest"])))
      |> Enum.map(&{platform(&1["platform"]), &1["digest"]})
      |> Enum.reject(&is_nil(elem(&1, 0)))

    if entries == [] do
      {:error, :not_an_image}
    else
      with {:ok, size} <- sizes(session, entries, Keyword.get(opts, :size_for, [])) do
        {:ok,
         %{manifest_digests: Enum.map(entries, &elem(&1, 1)), platforms: Enum.map(entries, &elem(&1, 0)), size: size}}
      end
    end
  end

  defp read_image(session, media_type, %{"config" => %{"digest" => config_digest}} = manifest, _opts)
       when media_type in @manifest_media_types and is_binary(config_digest) do
    with true <- Regex.match?(@digest_pattern, config_digest),
         {:ok, _session, body, _media_type} <- get_blob(session, config_digest),
         :ok <- check_digest(config_digest, sha256(body)),
         {:ok, config} <- decode(body),
         platform when is_binary(platform) <- platform(config) do
      {:ok, %{manifest_digests: [], platforms: [platform], size: manifest_size(manifest)}}
    else
      {:error, _reason} = error -> error
      _malformed -> {:error, :not_an_image}
    end
  end

  defp read_image(_session, _media_type, _decoded, _opts), do: {:error, :not_an_image}

  defp attestation?(entry) do
    match?(%{"os" => "unknown"}, entry["platform"]) or
      match?(%{"vnd.docker.reference.type" => "attestation-manifest"}, entry["annotations"])
  end

  defp platform(%{"os" => os, "architecture" => architecture} = platform)
       when is_binary(os) and is_binary(architecture) do
    case platform["variant"] do
      variant when is_binary(variant) and variant != "" -> "#{os}/#{architecture}/#{variant}"
      _none -> "#{os}/#{architecture}"
    end
  end

  defp platform(_platform), do: nil

  # The most a device downloads, over the platforms asked for (or the
  # first), each read from its own manifest.
  defp sizes(session, entries, size_for) do
    sized =
      case Enum.filter(entries, &(architecture(elem(&1, 0)) in size_for)) do
        [] -> Enum.take(entries, 1)
        wanted -> Enum.take(wanted, @max_sized_platforms)
      end

    Enum.reduce_while(sized, {:ok, nil}, fn {_platform, digest}, {:ok, largest} ->
      with {:ok, _session, body, _media_type} <- get_manifest(session, digest, Enum.join(@manifest_media_types, ", ")),
           :ok <- check_digest(digest, sha256(body)),
           {:ok, manifest} <- decode(body) do
        {:cont, {:ok, larger(largest, manifest_size(manifest))}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp larger(nil, size), do: size
  defp larger(largest, nil), do: largest
  defp larger(largest, size), do: max(largest, size)

  @doc """
  The architecture in a Linux platform, `arm64` in `linux/arm64/v8`, or
  `nil` for any other operating system.
  """
  @spec architecture(String.t()) :: String.t() | nil
  def architecture(platform) do
    case String.split(platform, "/") do
      ["linux", architecture | _variant] -> architecture
      _other -> nil
    end
  end

  defp manifest_size(%{"config" => %{"size" => config}, "layers" => layers})
       when is_integer(config) and is_list(layers) do
    layers
    |> Enum.map(&(is_map(&1) && &1["size"]))
    |> Enum.filter(&is_integer/1)
    |> Enum.sum()
    |> Kernel.+(config)
  end

  defp manifest_size(_manifest), do: nil

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _invalid -> {:error, :not_an_image}
    end
  end

  defp sha256(body), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, body), case: :lower)

  defp get_manifest(session, reference, accept) do
    get(session, "/v2/#{session.repository}/manifests/#{reference}", accept)
  end

  defp get_blob(session, digest), do: get(session, "/v2/#{session.repository}/blobs/#{digest}", "*/*")

  # A GET to the registry, asking for an anonymous token the first time it
  # answers 401.
  defp get(session, path, accept) do
    url = "https://#{api_host(session.host)}#{path}"

    case request(url, [{"accept", accept} | authorization(session)], session.opts) do
      {:ok, %Req.Response{status: 200} = response} ->
        {:ok, session, response.body, content_type(response)}

      {:ok, %Req.Response{status: 401} = response} when is_nil(session.token) ->
        with {:ok, token} <- anonymous_token(session, response) do
          get(%{session | token: token}, path, accept)
        end

      {:ok, %Req.Response{status: status}} when status in [401, 403] ->
        {:error, :needs_credentials}

      {:ok, %Req.Response{status: 404}} ->
        {:error, :not_found}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:unreachable, "#{session.host} answered HTTP #{status}"}}

      {:error, message} ->
        {:error, {:unreachable, message}}
    end
  end

  defp authorization(%{token: nil}), do: []
  defp authorization(%{token: token}), do: [{"authorization", "Bearer #{token}"}]

  # Docker Hub's registry is served from its own host.
  defp api_host("docker.io"), do: "registry-1.docker.io"
  defp api_host(host), do: host

  defp content_type(response) do
    case Req.Response.get_header(response, "content-type") do
      [value | _rest] -> value |> String.split(";") |> hd() |> String.trim()
      [] -> nil
    end
  end

  # The token a registry hands anybody, from the server its
  # `WWW-Authenticate` names.
  defp anonymous_token(session, response) do
    with [challenge | _rest] <- Req.Response.get_header(response, "www-authenticate"),
         %{"realm" => realm} = params <- bearer_params(challenge),
         query = %{
           "service" => params["service"],
           "scope" => params["scope"] || "repository:#{session.repository}:pull"
         },
         url = append_query(realm, query),
         {:ok, %Req.Response{status: 200, body: body}} <- request(url, [{"accept", "application/json"}], session.opts),
         {:ok, %{} = decoded} <- Jason.decode(body),
         token when is_binary(token) and token != "" <- decoded["token"] || decoded["access_token"] do
      {:ok, token}
    else
      {:error, message} when is_binary(message) -> {:error, {:unreachable, message}}
      _no_anonymous_token -> {:error, :needs_credentials}
    end
  end

  defp bearer_params(challenge) do
    case Regex.run(~r/\ABearer\s+(.*)\z/is, String.trim(challenge), capture: :all_but_first) do
      [params] ->
        ~r/([A-Za-z]+)="([^"]*)"/
        |> Regex.scan(params, capture: :all_but_first)
        |> Map.new(fn [key, value] -> {String.downcase(key), value} end)

      nil ->
        %{}
    end
  end

  defp append_query(url, query) do
    uri = URI.parse(url)
    query = Map.reject(query, fn {_key, value} -> is_nil(value) end)
    existing = if uri.query, do: URI.decode_query(uri.query), else: %{}

    URI.to_string(%{uri | query: URI.encode_query(Map.merge(existing, query))})
  end

  # One request, following redirects itself so each address is checked, and
  # dropping the token when a redirect leaves the host it was given for.
  defp request(url, headers, opts, redirects \\ 0)

  defp request(_url, _headers, _opts, redirects) when redirects > @max_redirects, do: {:error, "too many redirects"}

  defp request(url, headers, opts, redirects) do
    uri = URI.parse(url)

    with :ok <- check_url(uri),
         {:ok, address} <- Destination.resolve(url, Keyword.take(opts, [:allow_private])) do
      [
        method: :get,
        url: url,
        headers: [{"user-agent", @user_agent} | headers],
        adapter: Adapter,
        retry: false,
        redirect: false,
        raw: true,
        compressed: false
      ]
      |> Keyword.merge(req_options())
      |> Req.new()
      |> Req.Request.put_private(:webhook_address, address)
      |> Req.Request.put_private(:max_body, @max_body)
      |> Req.request()
      |> case do
        {:ok, %Req.Response{status: status} = response} when status in [301, 302, 303, 307, 308] ->
          follow(uri, response, headers, opts, redirects)

        {:ok, response} ->
          {:ok, response}

        {:error, exception} ->
          {:error, Exception.message(exception)}
      end
    end
  end

  defp follow(uri, response, headers, opts, redirects) do
    case Req.Response.get_header(response, "location") do
      [location | _rest] ->
        next = URI.merge(uri, location)
        headers = if next.host == uri.host, do: headers, else: List.keydelete(headers, "authorization", 0)
        request(URI.to_string(next), headers, opts, redirects + 1)

      [] ->
        {:error, "#{uri.host} redirected without saying where"}
    end
  end

  defp check_url(%URI{scheme: "https", host: host, userinfo: nil}) when is_binary(host) and host != "", do: :ok

  defp check_url(%URI{host: host}),
    do: {:error, "#{host || "a registry"} sent NervesHub to an address that isn't HTTPS"}

  # Tests stub the registry with `plug: {Req.Test, NervesHub.ComponentArtifacts.Registry}`,
  # which takes the place of the adapter.
  defp req_options() do
    :nerves_hub
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:req_options, [])
  end
end
