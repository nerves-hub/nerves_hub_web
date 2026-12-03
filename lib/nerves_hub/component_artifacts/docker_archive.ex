defmodule NervesHub.ComponentArtifacts.DockerArchive do
  @moduledoc """
  Reads a container image archive: a gzipped OCI image layout, as
  `docker save` (Docker 25 on) and `podman save --format oci-archive` write
  it, which a device loads with `docker load`.

  What's read, and what each is for (docs/containers.md):

    * `config_digest`: the digest of the image's config, which Podman and
      Docker's classic image store report as the image's ID. It is the
      artifact's version.
    * `index_digest`: the digest `index.json` points to, which Docker's
      containerd image store reports as the image's ID instead.
    * `platform`: the one platform the archive holds, `linux/arm64`.
    * `tag` and `name`: what the image was saved as, when the archive says.

  Every manifest, index and config read is checked against its digest.

  The archive is read twice: once for its table of contents, then for
  `index.json` and the blobs small enough to be manifests and configs, all
  at once. A layer isn't read, so a large image costs two passes over the
  file whatever it holds.
  """

  @index_media_types [
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json"
  ]

  @manifest_media_types [
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json"
  ]

  # The JSON files are small. Anything bigger is a layer, or isn't an image.
  @max_json_size 1_048_576

  # Everything read in the second pass, at most.
  @max_read_size 33_554_432

  @gzip_magic <<0x1F, 0x8B>>

  @typedoc "What `read/1` finds in an archive."
  @type image :: %{
          config_digest: String.t(),
          index_digest: String.t(),
          platform: String.t(),
          tag: String.t() | nil,
          name: String.t() | nil
        }

  @typedoc """
  Why an archive can't be read as an image:

    * `:not_image_archive`: it isn't an image archive at all.
    * `:not_oci_layout`: an image archive without `index.json`, from Docker
      before 25.
    * `:not_gzipped`: an OCI image layout that wasn't gzipped.
    * `:several_images`: more than one image was saved into it.
    * `:several_platforms`: it holds more than one platform's image.
    * `:malformed`: something in it isn't what an image layout says, or
      doesn't match its digest.
  """
  @type error :: :not_image_archive | :not_oci_layout | :not_gzipped | :several_images | :several_platforms | :malformed

  @doc """
  Whether `prefix`, the first bytes of a file, could start an image archive:
  gzip, or a tar file, which is caught so it can be refused as not gzipped.
  """
  @spec magic?(binary()) :: boolean()
  def magic?(<<@gzip_magic, _rest::binary>>), do: true
  def magic?(<<_header::binary-size(257), "ustar", _rest::binary>>), do: true
  def magic?(_prefix), do: false

  @doc """
  Reads the image archive at `path`, which starts with `prefix`.
  """
  @spec read(Path.t(), binary()) :: {:ok, image()} | {:error, error()}
  def read(path, prefix) do
    compressed? = match?(<<@gzip_magic, _rest::binary>>, prefix)
    opts = if compressed?, do: [:compressed], else: []

    with {:ok, entries} <- table(path, opts),
         :ok <- check_layout(entries, compressed?),
         {:ok, files} <- extract(path, opts, entries),
         {:ok, index} <- json(files, "index.json") do
      read_image(index, files)
    end
  end

  # name => size, for regular files, without a leading `./`.
  defp table(path, opts) do
    case :erl_tar.table(String.to_charlist(path), [:verbose | opts]) do
      {:ok, entries} ->
        {:ok,
         for {name, :regular, size, _mtime, _mode, _uid, _gid} <- entries, into: %{} do
           {name |> List.to_string() |> String.trim_leading("./"), {name, size}}
         end}

      {:error, _reason} ->
        {:error, :not_image_archive}
    end
  end

  defp check_layout(entries, compressed?) do
    cond do
      Map.has_key?(entries, "index.json") and compressed? -> :ok
      Map.has_key?(entries, "index.json") -> {:error, :not_gzipped}
      Map.has_key?(entries, "manifest.json") -> {:error, :not_oci_layout}
      true -> {:error, :not_image_archive}
    end
  end

  # index.json, manifest.json, and every blob small enough to be a manifest,
  # an index or a config, read in one pass.
  defp extract(path, opts, entries) do
    wanted =
      for {name, {original, size}} <- entries,
          name in ["index.json", "manifest.json"] or
            (String.starts_with?(name, "blobs/sha256/") and size <= @max_json_size),
          do: {original, size}

    if Enum.sum_by(wanted, &elem(&1, 1)) > @max_read_size do
      {:error, :malformed}
    else
      files = Enum.map(wanted, &elem(&1, 0))

      case :erl_tar.extract(String.to_charlist(path), [:memory, {:files, files} | opts]) do
        {:ok, extracted} ->
          {:ok,
           Map.new(extracted, fn {name, data} -> {name |> List.to_string() |> String.trim_leading("./"), data} end)}

        {:error, _reason} ->
          {:error, :malformed}
      end
    end
  end

  defp read_image(%{"manifests" => [top]} = index, files) when is_map(top) do
    with {:ok, digest} <- digest(top),
         {:ok, manifest, manifest_descriptor} <- platform_manifest(top, files),
         {:ok, config_digest} <- digest(manifest["config"]),
         {:ok, config} <- blob(files, config_digest),
         {:ok, platform} <- platform(config) do
      annotations = Map.merge(annotations(manifest_descriptor), annotations(top))
      {tag, name} = saved_as(annotations, index, files)

      {:ok, %{config_digest: config_digest, index_digest: digest, platform: platform, tag: tag, name: name}}
    end
  end

  defp read_image(%{"manifests" => [_top | _rest]}, _files), do: {:error, :several_images}
  defp read_image(_index, _files), do: {:error, :malformed}

  # What `index.json` points to is the image's manifest, or, from Docker's
  # containerd store, an index of manifests of which the archive holds one
  # platform's (and maybe its attestation).
  defp platform_manifest(%{"mediaType" => media_type} = descriptor, files) when media_type in @manifest_media_types do
    with {:ok, digest} <- digest(descriptor),
         {:ok, manifest} <- blob(files, digest) do
      {:ok, manifest, descriptor}
    end
  end

  defp platform_manifest(%{"mediaType" => media_type} = descriptor, files) when media_type in @index_media_types do
    with {:ok, digest} <- digest(descriptor),
         {:ok, %{"manifests" => manifests}} when is_list(manifests) <- blob(files, digest) do
      held =
        Enum.filter(manifests, fn entry ->
          is_map(entry) and entry["mediaType"] in @manifest_media_types and not attestation?(entry) and
            match?({:ok, _digest}, digest(entry)) and Map.has_key?(files, blob_path(entry["digest"]))
        end)

      case held do
        [entry] -> platform_manifest(entry, files)
        [] -> {:error, :malformed}
        _several -> {:error, :several_platforms}
      end
    else
      {:ok, _not_an_index} -> {:error, :malformed}
      error -> error
    end
  end

  defp platform_manifest(_descriptor, _files), do: {:error, :malformed}

  defp attestation?(entry) do
    match?(%{"os" => "unknown"}, entry["platform"]) or
      match?(%{"vnd.docker.reference.type" => "attestation-manifest"}, entry["annotations"])
  end

  defp platform(%{"os" => os, "architecture" => architecture} = config)
       when is_binary(os) and is_binary(architecture) do
    case config["variant"] do
      variant when is_binary(variant) and variant != "" -> {:ok, "#{os}/#{architecture}/#{variant}"}
      _none -> {:ok, "#{os}/#{architecture}"}
    end
  end

  defp platform(_config), do: {:error, :malformed}

  # The tag and name the image was saved as: Docker writes the name in
  # `io.containerd.image.name` and the tag in
  # `org.opencontainers.image.ref.name`, Podman may write a whole reference
  # in the latter, and an older layout only has `manifest.json`'s RepoTags.
  defp saved_as(annotations, _index, files) do
    name = annotations["io.containerd.image.name"]
    ref_name = annotations["org.opencontainers.image.ref.name"]

    cond do
      is_binary(ref_name) and String.contains?(ref_name, [":", "/"]) -> split_reference(ref_name)
      is_binary(ref_name) and ref_name != "" -> {ref_name, name && elem(split_reference(name), 1)}
      is_binary(name) -> split_reference(name)
      true -> repo_tag(files)
    end
  end

  defp repo_tag(files) do
    case json(files, "manifest.json") do
      {:ok, [%{"RepoTags" => [repo_tag | _rest]} | _images]} when is_binary(repo_tag) -> split_reference(repo_tag)
      _none -> {nil, nil}
    end
  end

  # `ghcr.io/nerves-hub/nerves-hub:2.6.1` is tag `2.6.1` of
  # `ghcr.io/nerves-hub/nerves-hub`. A colon before the last slash is a port.
  defp split_reference(reference) do
    reference = reference |> String.split("@") |> hd()
    {before_slash, last} = split_last(reference, "/")

    case String.split(last, ":", parts: 2) do
      [repository, tag] when tag != "" -> {tag, join(before_slash, repository)}
      _no_tag -> {nil, reference}
    end
  end

  defp split_last(string, separator) do
    case String.split(string, separator) do
      [only] -> {nil, only}
      parts -> {parts |> Enum.drop(-1) |> Enum.join(separator), List.last(parts)}
    end
  end

  defp join(nil, last), do: last
  defp join(before, last), do: before <> "/" <> last

  defp annotations(%{"annotations" => annotations}) when is_map(annotations), do: annotations
  defp annotations(_descriptor), do: %{}

  defp digest(%{"digest" => "sha256:" <> hex = digest}) when byte_size(hex) == 64 do
    if hex =~ ~r/\A[0-9a-f]{64}\z/, do: {:ok, digest}, else: {:error, :malformed}
  end

  defp digest(_descriptor), do: {:error, :malformed}

  defp blob_path("sha256:" <> hex), do: "blobs/sha256/" <> hex

  # A blob, checked against its digest and decoded.
  defp blob(files, "sha256:" <> hex = digest) do
    with {:ok, data} <- Map.fetch(files, blob_path(digest)),
         true <- :crypto.hash(:sha256, data) |> Base.encode16(case: :lower) == hex,
         {:ok, decoded} <- Jason.decode(data) do
      {:ok, decoded}
    else
      _missing_or_mismatched -> {:error, :malformed}
    end
  end

  defp json(files, name) do
    with {:ok, data} <- Map.fetch(files, name),
         {:ok, decoded} <- Jason.decode(data) do
      {:ok, decoded}
    else
      _missing_or_invalid -> {:error, :malformed}
    end
  end
end
