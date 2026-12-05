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

  test "architecture/1 reads a Linux platform's architecture" do
    assert OCI.architecture("linux/arm64/v8") == "arm64"
    assert OCI.architecture("linux/amd64") == "amd64"
    assert OCI.architecture("windows/amd64") == nil
  end
end
