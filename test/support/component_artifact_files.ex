defmodule NervesHub.Support.ComponentArtifactFiles do
  @moduledoc """
  Builds the files component artifacts are uploaded as, for tests: Zigbee
  OTA files with a given header, UF2 files with given families, and
  container image archives laid out as `docker save` writes them.
  """

  import Bitwise

  @doc """
  A Zigbee OTA file: a 56-byte header, then `payload`. `opts` set the
  `:manufacturer_code`, `:image_type`, `:file_version` and `:header_string`,
  and `:total_size` to give the header a size other than the file's.
  """
  @spec zigbee_ota(keyword()) :: <<_::64, _::_*8>>
  def zigbee_ota(opts \\ []) do
    payload = Keyword.get(opts, :payload, :binary.copy(<<0xAB>>, 200))
    header_string = opts |> Keyword.get(:header_string, "SNZB-02D OTA 1006") |> String.pad_trailing(32, <<0>>)
    total_size = Keyword.get(opts, :total_size, 56 + byte_size(payload))

    <<0x0BEEF11E::little-32, 0x0100::little-16, 56::little-16, 0::little-16,
      Keyword.get(opts, :manufacturer_code, 0x1286)::little-16, Keyword.get(opts, :image_type, 0x0203)::little-16,
      Keyword.get(opts, :file_version, 0x00001006)::little-32, 2::little-16, header_string::binary-size(32),
      total_size::little-32, payload::binary>>
  end

  @doc """
  A UF2 file of `blocks` blocks tagged with `family` (an integer, or `nil` for
  none), writing from `address`.
  """
  @spec uf2(keyword()) :: binary()
  def uf2(opts \\ []) do
    blocks = Keyword.get(opts, :blocks, 3)
    family = Keyword.get(opts, :family, 0xE48BFF59)
    address = Keyword.get(opts, :address, 0x10000000)
    flags = if family, do: 0x00002000, else: 0

    for number <- 0..(blocks - 1), into: <<>> do
      <<0x0A324655::little-32, 0x9E5D5157::little-32, flags::little-32, address + (number <<< 8)::little-32,
        256::little-32, number::little-32, blocks::little-32, family || 0::little-32, :binary.copy(<<0>>, 476)::binary,
        0x0AB16F30::little-32>>
    end
  end

  @oci_index "application/vnd.oci.image.index.v1+json"
  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_config "application/vnd.oci.image.config.v1+json"
  @oci_layer "application/vnd.oci.image.layer.v1.tar+gzip"

  @doc """
  A container image archive, gzipped, and the digests in it:
  `config_digest`, `manifest_digest` and `index_digest` (what `index.json`
  points to).

  ## Options

    * `:platform` - `{os, architecture}` or `{os, architecture, variant}`,
      `{"linux", "arm64"}` unless given.
    * `:store` - `:classic` (the default), where `index.json` points to the
      image's manifest, or `:containerd`, where it points to an index of two
      platforms and an attestation, of which the archive holds `:platform`
      and the attestation. `:containerd_both` holds both platforms.
    * `:annotations` - on `index.json`'s entry, Docker's name and tag unless
      given.
    * `:layout` - `:oci` (the default), or `:legacy` for `manifest.json`
      alone, as Docker wrote before 25.
    * `:images` - how many entries `index.json` has, 1 unless given.
    * `:compressed` - false for a plain tar.
    * `:tamper` - true to store the manifest under a digest it doesn't have.
    * `:layers` - the layers' contents, one random 512-byte layer unless
      given.
    * `:extra` - `{name, contents}` files to add. Every entry is written in
      name order, as `docker save` and `podman save` write them, so
      `oci-layout` comes after the blobs.
  """
  @spec image_archive(keyword()) ::
          {binary(), %{config_digest: String.t(), manifest_digest: String.t(), index_digest: String.t()}}
  def image_archive(opts \\ []) do
    {os, architecture, variant} =
      case Keyword.get(opts, :platform, {"linux", "arm64"}) do
        {os, architecture} -> {os, architecture, nil}
        platform -> platform
      end

    layers = Keyword.get_lazy(opts, :layers, fn -> [:crypto.strong_rand_bytes(512)] end)

    config =
      Jason.encode!(%{
        "architecture" => architecture,
        "os" => os,
        "variant" => variant,
        "rootfs" => %{"type" => "layers"}
      })

    manifest =
      Jason.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_manifest,
        "config" => descriptor(@oci_config, config),
        "layers" => Enum.map(layers, &descriptor(@oci_layer, &1))
      })

    platform = Map.reject(%{"os" => os, "architecture" => architecture, "variant" => variant}, &is_nil(elem(&1, 1)))
    manifest_descriptor = Map.put(descriptor(@oci_manifest, manifest), "platform", platform)
    blobs = [config | layers] ++ [manifest]

    {top, blobs} = top_entry(Keyword.get(opts, :store, :classic), manifest_descriptor, platform, blobs)

    annotations =
      Keyword.get(opts, :annotations, %{
        "io.containerd.image.name" => "ghcr.io/nerves-hub/nerves-hub:2.6.1",
        "org.opencontainers.image.ref.name" => "2.6.1"
      })

    top = Map.put(top, "annotations", annotations)

    index_json =
      Jason.encode!(%{"schemaVersion" => 2, "manifests" => List.duplicate(top, Keyword.get(opts, :images, 1))})

    files =
      Enum.map(blobs, fn blob ->
        name = "blobs/sha256/" <> hex(blob)
        if opts[:tamper] && blob == manifest, do: {name, manifest <> " "}, else: {name, blob}
      end)

    files =
      Enum.sort_by(
        layout_files(Keyword.get(opts, :layout, :oci), index_json) ++ Keyword.get(opts, :extra, []) ++ files,
        &elem(&1, 0)
      )

    {tar(files, Keyword.get(opts, :compressed, true)),
     %{config_digest: "sha256:" <> hex(config), manifest_digest: top_digest(manifest), index_digest: top["digest"]}}
  end

  # What `index.json` points to: the image's manifest, or for Docker's
  # containerd store an index of it, another platform and an attestation,
  # and the blobs the archive holds.
  defp top_entry(:classic, manifest_descriptor, _platform, blobs), do: {manifest_descriptor, blobs}

  defp top_entry(store, manifest_descriptor, platform, blobs) do
    {other_manifest, other_platform} = other_platform(platform)
    attestation = Jason.encode!(%{"schemaVersion" => 2, "mediaType" => @oci_manifest, "layers" => []})

    index =
      Jason.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_index,
        "manifests" => [
          manifest_descriptor,
          Map.put(descriptor(@oci_manifest, other_manifest), "platform", other_platform),
          Map.merge(descriptor(@oci_manifest, attestation), %{
            "platform" => %{"os" => "unknown", "architecture" => "unknown"},
            "annotations" => %{"vnd.docker.reference.type" => "attestation-manifest"}
          })
        ]
      })

    held = if store == :containerd_both, do: [other_manifest], else: []
    {descriptor(@oci_index, index), blobs ++ held ++ [attestation, index]}
  end

  defp layout_files(:oci, index_json),
    do: [{"oci-layout", ~s({"imageLayoutVersion":"1.0.0"})}, {"index.json", index_json}]

  defp layout_files(:legacy, _index_json),
    do: [
      {"manifest.json",
       Jason.encode!([%{"Config" => "config.json", "RepoTags" => ["shop/web:2.5.0"], "Layers" => ["layer.tar"]}])}
    ]

  defp other_platform(platform) do
    other = if platform["architecture"] == "amd64", do: "arm64", else: "amd64"
    config = Jason.encode!(%{"architecture" => other, "os" => "linux"})

    manifest =
      Jason.encode!(%{"mediaType" => @oci_manifest, "config" => descriptor(@oci_config, config), "layers" => []})

    {manifest, %{"os" => "linux", "architecture" => other}}
  end

  defp descriptor(media_type, blob),
    do: %{"mediaType" => media_type, "digest" => "sha256:" <> hex(blob), "size" => byte_size(blob)}

  defp top_digest(manifest), do: "sha256:" <> hex(manifest)

  defp hex(blob), do: :sha256 |> :crypto.hash(blob) |> Base.encode16(case: :lower)

  defp tar(files, compressed?) do
    {:ok, dir} = Briefly.create(type: :directory)
    path = Path.join(dir, "image.tar")
    opts = if compressed?, do: [:compressed], else: []
    entries = Enum.map(files, fn {name, data} -> {String.to_charlist(name), data} end)
    :ok = :erl_tar.create(String.to_charlist(path), entries, opts)
    File.read!(path)
  end

  @doc "Writes `contents` to a new temporary file named `name`, returning its path."
  @spec write!(String.t(), binary()) :: Path.t()
  def write!(name, contents) do
    {:ok, dir} = Briefly.create(type: :directory)
    path = Path.join(dir, name)
    File.write!(path, contents)
    path
  end
end
