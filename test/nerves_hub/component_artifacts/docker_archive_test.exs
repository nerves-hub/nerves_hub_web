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
    {:ok, dir} = Briefly.create(type: :directory)
    tar = Path.join(dir, "notes.tar.gz")
    :ok = :erl_tar.create(String.to_charlist(tar), [{~c"notes.txt", "hello"}], [:compressed])
    assert DockerArchive.read(tar, File.read!(tar)) == {:error, :not_image_archive}

    gzip = Files.write!("firmware.bin.gz", :zlib.gzip(:crypto.strong_rand_bytes(100)))
    assert DockerArchive.read(gzip, File.read!(gzip)) == {:error, :not_image_archive}
  end
end
