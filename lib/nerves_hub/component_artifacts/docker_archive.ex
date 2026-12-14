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
    * `tag` and `name`: what the image was saved as, when the archive says
      and Docker could have written it: a tag of up to 128 characters, and
      a name of up to 255.

  Every manifest, index and config read is checked against its digest.

  Only a tar file that says it's an OCI image layout (it has `oci-layout`),
  or that holds Docker's older `manifest.json`, is read as an image archive.
  Any other tar file is somebody's files, whatever they're named.

  The archive is read once, a tar header at a time. Only `index.json`,
  `manifest.json` and the blobs that could be manifests and configs (small,
  and starting like JSON) are kept; anything else is skipped as it's read.
  Reading stops past 10,000 entries, 4 GiB unpacked or 32 MiB kept, so a
  small upload that unpacks to a great deal can't run the node out of
  memory. `docker save` and `podman save` write `oci-layout` after the
  blobs, so an archive stopped once it has shown an image's blobs is too
  large rather than not an image archive.
  """

  alias NervesHub.ComponentArtifacts.OCI

  @index_media_types OCI.index_media_types()
  @manifest_media_types OCI.manifest_media_types()

  # The JSON files are small. Anything bigger is a layer, or isn't an image.
  @max_json_size 1_048_576

  # The most kept, entries read and bytes unpacked. An image has tens of
  # entries, and its archive unpacks to a few times what was uploaded.
  @max_kept_size 33_554_432
  @max_entries 10_000
  @max_unpacked_size 4_294_967_296

  # A name, and a PAX or GNU long name header, are never near these. Every
  # name read is kept, so names count toward what's kept too.
  @max_name_size 4_096
  @max_meta_size 65_536

  # Docker refuses a reference longer than this, so no image it saved has a
  # longer name.
  @max_reference_size 255

  @block_size 512
  @skip_chunk_size 65_536

  @gzip_magic <<0x1F, 0x8B>>

  @typedoc "What `read/2` finds in an archive."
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
    * `:too_large`: an image layout past what's read: more than 10,000
      entries, 4 GiB unpacked, or 32 MiB of manifests and configs.
  """
  @type error ::
          :not_image_archive
          | :not_oci_layout
          | :not_gzipped
          | :several_images
          | :several_platforms
          | :malformed
          | :too_large

  @doc """
  Whether `prefix`, the first bytes of a file, could start an image archive:
  gzip, or a tar file, caught so an image layout in it can be refused as not
  gzipped.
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
    with {:ok, contents} <- scan(path),
         :ok <- check_layout(contents, match?(<<@gzip_magic, _rest::binary>>, prefix)),
         {:ok, index} <- json(contents.files, "index.json") do
      read_image(index, contents.files)
    end
  end

  defp check_layout(contents, compressed?) do
    cond do
      MapSet.member?(contents.names, "oci-layout") ->
        check_oci_layout(contents, compressed?)

      docker_manifest?(contents.files) ->
        {:error, :not_oci_layout}

      not contents.complete? and Enum.any?(contents.names, &String.starts_with?(&1, "blobs/sha256/")) ->
        {:error, :too_large}

      true ->
        {:error, :not_image_archive}
    end
  end

  defp check_oci_layout(contents, compressed?) do
    cond do
      not compressed? -> {:error, :not_gzipped}
      not contents.complete? -> {:error, :too_large}
      contents.repeated? -> {:error, :malformed}
      true -> :ok
    end
  end

  # Docker's `manifest.json`: a list of the images saved, each naming its
  # config and layers.
  defp docker_manifest?(files), do: match?({:ok, [%{"Config" => _, "Layers" => _} | _]}, json(files, "manifest.json"))

  # Reads the archive in one pass: the names of its regular files, whether
  # one repeats, and the files an image is read from, by name without a
  # leading `./`. A limit reached stops the reading, and `complete?` says so.
  defp scan(path) do
    acc = %{names: MapSet.new(), files: %{}, repeated?: false, complete?: true, entries: 0, unpacked: 0, kept: 0}

    case File.open(path, [:read, :binary, :compressed], &scan_entries(&1, acc, %{})) do
      {:ok, {:ok, contents}} -> {:ok, contents}
      _not_a_tar_file -> {:error, :not_image_archive}
    end
  end

  # `pending` is what a PAX or GNU header said about the entry after it.
  defp scan_entries(io, acc, pending) do
    case read_exactly(io, @block_size) do
      {:ok, <<0::size(@block_size * 8)>>} ->
        {:ok, acc}

      {:ok, block} ->
        case scan_entry(io, acc, pending, block) do
          {:next, acc, pending} -> scan_entries(io, acc, pending)
          {:stop, acc} -> {:ok, %{acc | complete?: false}}
          :error -> :error
        end

      :eof ->
        {:ok, acc}

      :error ->
        :error
    end
  end

  defp scan_entry(io, acc, pending, block) do
    with {:ok, %{type: type} = header} <- header(block) do
      size = if type == :file, do: Map.get(pending, :size, header.size), else: header.size
      acc = %{acc | entries: acc.entries + 1, unpacked: acc.unpacked + @block_size + padded(size)}

      cond do
        acc.entries > @max_entries or acc.unpacked > @max_unpacked_size ->
          {:stop, acc}

        type == :file ->
          scan_file(io, acc, Map.get(pending, :path, header.name), size)

        type == :pax ->
          with {:ok, data} <- read_meta(io, size), {:ok, pax} <- pax(data, pending), do: {:next, acc, pax}

        type == :long_name ->
          with {:ok, data} <- read_meta(io, size),
               {:ok, path} <- long_name(cstring(data)),
               do: {:next, acc, Map.put(pending, :path, path)}

        type == :global ->
          with :ok <- skip(io, padded(size)), do: {:next, acc, pending}

        true ->
          with :ok <- skip(io, padded(size)), do: {:next, acc, %{}}
      end
    end
  end

  # A regular file. The ones an image is read from are kept; a blob is only
  # kept if it starts like JSON, so a small layer isn't.
  defp scan_file(io, acc, name, size) do
    name = name |> String.trim_leading("./") |> :binary.copy()

    acc = %{
      acc
      | names: MapSet.put(acc.names, name),
        repeated?: acc.repeated? or MapSet.member?(acc.names, name),
        kept: acc.kept + byte_size(name)
    }

    blob? = String.starts_with?(name, "blobs/sha256/")

    cond do
      acc.kept > @max_kept_size ->
        {:stop, acc}

      size <= @max_json_size and (blob? or name in ["index.json", "manifest.json"]) ->
        keep_file(io, acc, name, blob?, size)

      true ->
        with :ok <- skip(io, padded(size)), do: {:next, acc, %{}}
    end
  end

  defp keep_file(io, acc, name, blob?, size) do
    with {:ok, data} <- read_data(io, size) do
      cond do
        blob? and not json_like?(data) -> {:next, acc, %{}}
        acc.kept + size > @max_kept_size -> {:stop, acc}
        true -> {:next, %{acc | files: Map.put(acc.files, name, data), kept: acc.kept + size}, %{}}
      end
    end
  end

  defp json_like?(<<space, rest::binary>>) when space in [?\s, ?\t, ?\n, ?\r], do: json_like?(rest)
  defp json_like?(data), do: match?(<<?{, _rest::binary>>, data)

  # A ustar header, checked against its checksum. GNU tar writes the same
  # fields, but uses the prefix for something else.
  defp header(
         <<name::binary-size(100), _mode_and_owner::binary-size(24), size::binary-size(12), _mtime::binary-size(12),
           checksum::binary-size(8), flag, _link::binary-size(100), magic::binary-size(6), _owner::binary-size(82),
           prefix::binary-size(155), _padding::binary-size(12)>> = block
       ) do
    with {:ok, size} <- number(size),
         {:ok, checksum} <- number(checksum),
         true <- checksum == checksum(block) do
      name =
        case {magic, cstring(prefix)} do
          {"ustar\0", prefix} when prefix != "" -> prefix <> "/" <> cstring(name)
          _no_prefix -> cstring(name)
        end

      {:ok, %{name: name, size: size, type: type(flag)}}
    else
      _invalid -> :error
    end
  end

  defp type(flag) when flag in [?0, 0, ?7], do: :file
  defp type(?x), do: :pax
  defp type(?g), do: :global
  defp type(?L), do: :long_name
  defp type(_flag), do: :other

  # The sum of the header's bytes, its checksum field counted as spaces.
  defp checksum(<<before::binary-size(148), _checksum::binary-size(8), rest::binary>>),
    do: byte_sum(before) + 8 * ?\s + byte_sum(rest)

  defp byte_sum(bytes), do: for(<<byte <- bytes>>, reduce: 0, do: (sum -> sum + byte))

  # Octal digits ended by a NUL or a space, or GNU's base-256 for a size too
  # large for octal.
  defp number(<<0x80, value::binary>>), do: {:ok, :binary.decode_unsigned(value)}

  defp number(field) do
    field
    |> cstring()
    |> String.trim()
    |> case do
      "" ->
        {:ok, 0}

      digits ->
        case Integer.parse(digits, 8) do
          {value, ""} -> {:ok, value}
          _invalid -> :error
        end
    end
  end

  defp cstring(bytes), do: bytes |> :binary.split(<<0>>) |> hd()

  # A PAX header's records, `<length> <key>=<value>\n` each. Only the path
  # and size matter here.
  defp pax(<<>>, pending), do: {:ok, pending}

  defp pax(data, pending) do
    with [digits, after_length] <- :binary.split(data, " "),
         {length, ""} <- Integer.parse(digits),
         field_size = length - byte_size(digits) - 2,
         true <- field_size > 0 and field_size < byte_size(after_length),
         <<field::binary-size(^field_size), "\n", rest::binary>> <- after_length,
         [key, value] <- :binary.split(field, "="),
         {:ok, pending} <- put_pax(pending, key, value) do
      pax(rest, pending)
    else
      _malformed -> :error
    end
  end

  defp put_pax(pending, "path", path) do
    with {:ok, path} <- long_name(path), do: {:ok, Map.put(pending, :path, path)}
  end

  # A real size never needs more digits than this.
  defp put_pax(pending, "size", size) when byte_size(size) <= 20 do
    case Integer.parse(size) do
      {size, ""} when size >= 0 -> {:ok, Map.put(pending, :size, size)}
      _invalid -> :error
    end
  end

  defp put_pax(_pending, "size", _size), do: :error

  defp put_pax(pending, _key, _value), do: {:ok, pending}

  # A name from a PAX or GNU long name header, copied off the header's data so
  # the rest of it can go.
  defp long_name(name) when byte_size(name) <= @max_name_size, do: {:ok, :binary.copy(name)}
  defp long_name(_name), do: :error

  defp padded(size), do: div(size + @block_size - 1, @block_size) * @block_size

  # A PAX or GNU long name header's data, which no tool writes larger than a
  # file name or two.
  defp read_meta(_io, size) when size > @max_meta_size, do: :error
  defp read_meta(io, size), do: read_data(io, size)

  defp read_data(io, size) do
    case read_exactly(io, padded(size)) do
      {:ok, data} -> {:ok, binary_part(data, 0, size)}
      _cut_short -> :error
    end
  end

  defp read_exactly(_io, 0), do: {:ok, <<>>}
  defp read_exactly(io, size), do: read_exactly(io, size, <<>>)

  defp read_exactly(io, size, read) do
    case IO.binread(io, size - byte_size(read)) do
      data when is_binary(data) and byte_size(data) > 0 ->
        read = read <> data
        if byte_size(read) == size, do: {:ok, read}, else: read_exactly(io, size, read)

      :eof when read == <<>> ->
        :eof

      _short_or_error ->
        :error
    end
  end

  defp skip(_io, 0), do: :ok

  defp skip(io, size) do
    case IO.binread(io, min(size, @skip_chunk_size)) do
      data when is_binary(data) and byte_size(data) > 0 -> skip(io, size - byte_size(data))
      _eof_or_error -> :error
    end
  end

  defp read_image(%{"manifests" => [top]}, files) when is_map(top) do
    with {:ok, digest} <- digest(top),
         {:ok, manifest, manifest_descriptor} <- platform_manifest(top, files),
         {:ok, config_digest} <- digest(manifest["config"]),
         {:ok, config} <- blob(files, config_digest),
         {:ok, platform} <- platform(config) do
      annotations = Map.merge(annotations(manifest_descriptor), annotations(top))
      {tag, name} = saved_as(annotations, files)
      tag = if OCI.tag?(tag), do: tag
      name = if is_binary(name) and byte_size(name) <= @max_reference_size, do: name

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
          is_map(entry) and entry["mediaType"] in @manifest_media_types and not OCI.attestation?(entry) and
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

  defp platform(config) do
    case OCI.platform(config) do
      nil -> {:error, :malformed}
      platform -> {:ok, platform}
    end
  end

  # The tag and name the image was saved as: Docker writes the name in
  # `io.containerd.image.name` and the tag in
  # `org.opencontainers.image.ref.name`, Podman may write a whole reference
  # in the latter, and an older layout only has `manifest.json`'s RepoTags.
  defp saved_as(annotations, files) do
    name = annotations["io.containerd.image.name"]
    ref_name = annotations["org.opencontainers.image.ref.name"]

    cond do
      is_binary(ref_name) and String.contains?(ref_name, [":", "/"]) -> split_reference(ref_name)
      is_binary(ref_name) and ref_name != "" -> {ref_name, if(is_binary(name), do: elem(split_reference(name), 1))}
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

  defp digest(%{"digest" => digest}) do
    if OCI.digest?(digest), do: {:ok, digest}, else: {:error, :malformed}
  end

  defp digest(_descriptor), do: {:error, :malformed}

  defp blob_path("sha256:" <> hex), do: "blobs/sha256/" <> hex

  # A blob, checked against its digest and decoded.
  defp blob(files, digest) do
    with {:ok, data} <- Map.fetch(files, blob_path(digest)),
         true <- OCI.digest(data) == digest,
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
