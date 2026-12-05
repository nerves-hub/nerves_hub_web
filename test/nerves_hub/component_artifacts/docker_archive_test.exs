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

    annotations = %{"org.opencontainers.image.ref.name" => "2.6.1", "io.containerd.image.name" => 5}
    {{:ok, image}, _digests} = read(annotations: annotations)
    assert {image.tag, image.name} == {"2.6.1", nil}
  end

  test "leaves out a tag or name Docker couldn't have written" do
    tag = fn tag -> read(annotations: %{"org.opencontainers.image.ref.name" => tag}) end
    assert {{:ok, %{tag: "2.6.1"}}, _digests} = tag.("2.6.1")
    assert {{:ok, %{tag: nil}}, _digests} = tag.(String.duplicate("a", 129))

    name = fn length -> "ghcr.io/" <> String.duplicate("a", length - 8) end
    assert {{:ok, %{tag: "2.6.1", name: kept}}, _digests} = tag.(name.(255) <> ":2.6.1")
    assert kept == name.(255)
    assert {{:ok, %{tag: "2.6.1", name: nil}}, _digests} = tag.(name.(256) <> ":2.6.1")
  end

  test "refuses Docker's older layout, and an image layout that isn't gzipped" do
    assert {{:error, :not_oci_layout}, _digests} = read(layout: :legacy)
    assert {{:error, :not_gzipped}, _digests} = read(compressed: false)
  end

  test "refuses a blob that doesn't match its digest" do
    assert {{:error, :malformed}, _digests} = read(tamper: true)
  end

  test "refuses a platform longer than any real one" do
    assert {{:error, :malformed}, _digests} = read(platform: {"linux", String.duplicate("a", 59)})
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

  test "refuses a PAX name or size longer than any real one" do
    # oci-layout alone is a layout with no index, once its name is read.
    long = String.duplicate("./", 2_100) <> "oci-layout"
    assert read_tar([{long, "{}"}], [:compressed]) == {:error, :not_image_archive}

    assert read_pax_sized(String.duplicate("0", 19) <> "2") == {:error, :malformed}
    assert read_pax_sized(String.duplicate("0", 20) <> "2") == {:error, :not_image_archive}
  end

  test "says an archive cut short after a header isn't one" do
    {:ok, dir} = Briefly.create(type: :directory)
    tar = Path.join(dir, "cut.tar")
    :ok = :erl_tar.create(String.to_charlist(tar), [{~c"index.json", "{}"}], [])
    gzip = Files.write!("cut.tar.gz", :zlib.gzip(binary_part(File.read!(tar), 0, 512)))

    assert DockerArchive.read(gzip, File.read!(gzip)) == {:error, :not_image_archive}
  end

  test "counts every name toward what's kept" do
    blobs =
      for i <- 1..31 do
        {"blobs/sha256/" <> String.pad_leading(Integer.to_string(i), 64, "0"), "{" <> :binary.copy(<<0>>, 1_048_575)}
      end

    names = for i <- 1..1_000, do: {"#{i}/" <> String.duplicate("a", 4_000), ""}

    assert {{:ok, _image}, _digests} = read(extra: blobs)
    assert {{:error, :too_large}, _digests} = read(extra: blobs ++ names)
  end

  test "refuses an image archive that names a file twice, as with and without ./" do
    assert {{:error, :malformed}, _digests} = read(extra: [{"./oci-layout", "{}"}])
  end

  test "says an archive a limit stops before oci-layout, which comes after the blobs, is too large" do
    blobs = for i <- 1..10_000, do: {"blobs/sha256/" <> String.pad_leading(Integer.to_string(i), 64, "0"), ""}
    assert {{:error, :too_large}, _digests} = read(extra: blobs)
  end

  test "stops reading past 10,000 entries" do
    entries = for i <- 1..10_000, do: {"f#{i}", ""}

    assert {{:error, :too_large}, _digests} = read(extra: entries)
    assert read_tar(entries ++ [{"notes.txt", "hello"}], [:compressed]) == {:error, :not_image_archive}
  end

  # oci-layout, whose size is in a PAX header written `digits`, and 0 in its
  # own, so it's only read whole if the PAX size is taken.
  defp read_pax_sized(digits) do
    record = " size=#{digits}\n"
    length = byte_size(record) + 2
    record = "#{length}#{record}"
    ^length = byte_size(record)

    tar =
      IO.iodata_to_binary([
        tar_header("PaxHeaders/oci-layout", byte_size(record), ?x),
        block(record),
        tar_header("oci-layout", 0, ?0),
        block("{}"),
        :binary.copy(<<0>>, 1024)
      ])

    path = Files.write!("pax.tar.gz", :zlib.gzip(tar))
    DockerArchive.read(path, File.read!(path))
  end

  defp tar_header(name, size, flag) do
    octal = fn value, width -> String.pad_leading(Integer.to_string(value, 8), width - 1, "0") <> <<0>> end

    header =
      IO.iodata_to_binary([
        block(name, 100),
        octal.(0o644, 8),
        octal.(0, 8),
        octal.(0, 8),
        octal.(size, 12),
        octal.(0, 12),
        "        ",
        flag,
        block("", 100),
        "ustar\0",
        "00",
        block("", 247)
      ])

    checksum = for <<byte <- header>>, reduce: 0, do: (sum -> sum + byte)
    <<before::binary-size(148), _spaces::binary-size(8), rest::binary>> = header
    before <> octal.(checksum, 7) <> " " <> rest
  end

  defp block(data, size \\ 512), do: data <> :binary.copy(<<0>>, size - rem(byte_size(data), size))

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
