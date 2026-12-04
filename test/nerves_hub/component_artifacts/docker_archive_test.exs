defmodule NervesHub.ComponentArtifacts.DockerArchiveTest do
  use ExUnit.Case, async: true

  alias NervesHub.ComponentArtifacts.DockerArchive
  alias NervesHub.Support.ComponentArtifactFiles, as: Files

  defp read(opts) do
    {archive, digests} = Files.image_archive(opts)
    path = Files.write!("image.tar.gz", archive)
    {DockerArchive.read(path, binary_part(archive, 0, min(512, byte_size(archive)))), digests}
  end

  test "reads Docker's classic store: index.json points to the image's manifest" do
    {{:ok, image}, digests} = read([])

    assert image == %{
             config_digest: digests.config_digest,
             index_digest: digests.manifest_digest,
             platform: "linux/arm64",
             tag: "2.6.1",
             name: "ghcr.io/nerves-hub/nerves-hub"
           }
  end

  test "reads Docker's containerd store: an index, of which the archive holds one platform" do
    {{:ok, image}, digests} = read(store: :containerd, platform: {"linux", "arm", "v7"})

    assert image.config_digest == digests.config_digest
    assert image.index_digest == digests.index_digest
    refute image.index_digest == digests.manifest_digest
    assert image.platform == "linux/arm/v7"
  end

  test "refuses an archive holding more than one platform, or more than one image" do
    assert {{:error, :several_platforms}, _digests} = read(store: :containerd_both)
    assert {{:error, :several_images}, _digests} = read(images: 2)
  end

  test "takes the tag from a whole reference Podman writes, or from manifest.json" do
    {{:ok, image}, _digests} = read(annotations: %{"org.opencontainers.image.ref.name" => "localhost/shop/web:2.6.1"})
    assert {image.tag, image.name} == {"2.6.1", "localhost/shop/web"}

    {{:ok, image}, _digests} =
      read(annotations: %{"org.opencontainers.image.ref.name" => "registry.example.com:5000/web"})

    assert {image.tag, image.name} == {nil, "registry.example.com:5000/web"}

    {{:ok, image}, _digests} = read(annotations: %{})
    assert {image.tag, image.name} == {nil, nil}
  end

  test "refuses Docker's older layout, and an image layout that isn't gzipped" do
    assert {{:error, :not_oci_layout}, _digests} = read(layout: :legacy)
    assert {{:error, :not_gzipped}, _digests} = read(compressed: false)
  end

  test "refuses a blob that doesn't match its digest" do
    assert {{:error, :malformed}, _digests} = read(tamper: true)
  end

  test "says a tar file or gzip that isn't an image archive isn't one" do
    assert read_tar([{"notes.txt", "hello"}], [:compressed]) == {:error, :not_image_archive}

    gzip = Files.write!("firmware.bin.gz", :zlib.gzip(:crypto.strong_rand_bytes(100)))
    assert DockerArchive.read(gzip, File.read!(gzip)) == {:error, :not_image_archive}
  end

  test "says a tar file is somebody's files, whatever they're named, without oci-layout or Docker's manifest" do
    assert read_tar([{"index.json", "{}"}], [:compressed]) == {:error, :not_image_archive}
    assert read_tar([{"index.json", ~s({"manifests":[]})}], []) == {:error, :not_image_archive}

    assert read_tar([{"manifest.json", ~s({"name":"Shop","start_url":"/"})}], [:compressed]) ==
             {:error, :not_image_archive}
  end

  test "reads a long name from its PAX header, and a deep one with its ustar prefix" do
    {{:ok, image}, digests} = read(extra: [{String.duplicate("a", 300), "notes"}])
    assert image.config_digest == digests.config_digest

    # oci-layout alone, its name made long with `./`, is a layout with no index.
    long = String.duplicate("./", 130) <> "oci-layout"
    assert read_tar([{long, "{}"}], [:compressed]) == {:error, :malformed}

    # The prefix puts this one in a directory, so it isn't the layout's.
    deep = String.duplicate("d/", 60) <> "oci-layout"
    assert read_tar([{deep, "{}"}], [:compressed]) == {:error, :not_image_archive}
  end

  test "keeps only blobs that could be manifests and configs, so small layers don't count against it" do
    layers = for i <- 1..40, do: <<i::32, 0::size((1_048_576 - 4) * 8)>>
    {{:ok, image}, digests} = read(layers: layers)
    assert image.config_digest == digests.config_digest
  end

  test "says an archive cut short after a header isn't one" do
    {:ok, dir} = Briefly.create(type: :directory)
    tar = Path.join(dir, "cut.tar")
    :ok = :erl_tar.create(String.to_charlist(tar), [{~c"index.json", "{}"}], [])
    gzip = Files.write!("cut.tar.gz", :zlib.gzip(binary_part(File.read!(tar), 0, 512)))

    assert DockerArchive.read(gzip, File.read!(gzip)) == {:error, :not_image_archive}
  end

  test "refuses an image archive that names a file twice, as with and without ./" do
    assert {{:error, :malformed}, _digests} = read(extra: [{"./oci-layout", "{}"}])
  end

  test "stops reading past 10,000 entries" do
    entries = for i <- 1..10_000, do: {"f#{i}", ""}

    assert {{:error, :too_large}, _digests} = read(extra: entries)
    assert read_tar(entries ++ [{"notes.txt", "hello"}], [:compressed]) == {:error, :not_image_archive}
  end

  defp read_tar(files, opts) do
    {:ok, dir} = Briefly.create(type: :directory)
    path = Path.join(dir, "files.tar")

    :ok =
      :erl_tar.create(
        String.to_charlist(path),
        Enum.map(files, fn {name, data} -> {String.to_charlist(name), data} end),
        opts
      )

    DockerArchive.read(path, File.read!(path))
  end
end
