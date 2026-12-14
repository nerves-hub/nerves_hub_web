defmodule NervesHub.ComponentArtifacts.OCITest do
  use ExUnit.Case, async: true

  alias NervesHub.ComponentArtifacts.OCI

  test "platform/1 writes a platform, with its variant when it has one" do
    assert OCI.platform(%{"os" => "linux", "architecture" => "arm", "variant" => "v7"}) == "linux/arm/v7"
    assert OCI.platform(%{"os" => "linux", "architecture" => "arm64", "variant" => ""}) == "linux/arm64"
    assert OCI.platform(%{"os" => "linux"}) == nil
  end

  test "platform/1 refuses a platform past 64 bytes, longer than any real one" do
    assert OCI.platform(%{"os" => "linux", "architecture" => String.duplicate("a", 58)}) ==
             "linux/" <> String.duplicate("a", 58)

    assert OCI.platform(%{"os" => "linux", "architecture" => String.duplicate("a", 59)}) == nil
  end

  test "digest/1 names data by its SHA-256, as digest?/1 reads a digest" do
    digest = OCI.digest("hello")
    assert digest == "sha256:2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    assert OCI.digest?(digest)
    refute OCI.digest?(String.upcase(digest))
    refute OCI.digest?(digest <> "0")
    refute OCI.digest?(nil)
  end

  test "tag?/1 takes what a registry takes as a tag" do
    assert OCI.tag?("2.6.1")
    assert OCI.tag?(String.duplicate("a", 128))
    refute OCI.tag?(String.duplicate("a", 129))
    refute OCI.tag?(".hidden")
    refute OCI.tag?("2.6.1/web")
    refute OCI.tag?(nil)
  end

  test "architecture/1 reads a Linux platform's architecture" do
    assert OCI.architecture("linux/arm64/v8") == "arm64"
    assert OCI.architecture("linux/amd64") == "amd64"
    assert OCI.architecture("windows/amd64") == nil
  end
end
