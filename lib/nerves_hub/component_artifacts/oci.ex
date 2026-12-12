defmodule NervesHub.ComponentArtifacts.OCI do
  @moduledoc """
  What an image archive (`DockerArchive`) and a registry (`ImageRegistry`)
  both read the same way: digests and tags, the media types of an image's
  indexes and manifests, which entries of an index are attestations, and how
  a platform is written and read.

  Both take Docker's media types beside OCI's, since Docker still writes
  them.
  """

  @index_media_types [
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json"
  ]

  @manifest_media_types [
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json"
  ]

  # A platform is kept and sent to devices, and the longest real one is
  # around 20 bytes.
  @max_platform_size 64

  @digest_pattern ~r/\Asha256:[0-9a-f]{64}\z/
  @tag_pattern ~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z/

  @doc "Whether `digest` is a SHA-256 digest as an image's parts are named by, `sha256:` and 64 lowercase hex digits."
  @spec digest?(term()) :: boolean()
  def digest?(digest), do: is_binary(digest) and Regex.match?(@digest_pattern, digest)

  @doc "The digest of `data`, as `digest?/1` reads one."
  @spec digest(iodata()) :: String.t()
  def digest(data), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, data), case: :lower)

  @doc """
  Whether `tag` can be an image's tag: up to 128 letters, digits, `_`, `.`
  and `-`, not starting with `.` or `-`.
  """
  @spec tag?(term()) :: boolean()
  def tag?(tag), do: is_binary(tag) and Regex.match?(@tag_pattern, tag)

  @doc "The media types of an index, which lists a manifest for each platform."
  @spec index_media_types() :: [String.t(), ...]
  def index_media_types(), do: @index_media_types

  @doc "The media types of a manifest, one platform's image."
  @spec manifest_media_types() :: [String.t(), ...]
  def manifest_media_types(), do: @manifest_media_types

  @doc """
  Whether `entry`, one of an index's `manifests`, is an attestation, which
  Docker lists beside each platform's image.
  """
  @spec attestation?(map()) :: boolean()
  def attestation?(entry) do
    match?(%{"os" => "unknown"}, entry["platform"]) or
      match?(%{"vnd.docker.reference.type" => "attestation-manifest"}, entry["annotations"])
  end

  @doc """
  The platform `platform` describes, `linux/arm64` or `linux/arm/v7`, from an
  index entry's `platform` or an image's config, or `nil` without an OS and
  an architecture, or past 64 bytes, longer than any real platform.
  """
  @spec platform(term()) :: String.t() | nil
  def platform(%{"os" => os, "architecture" => architecture} = platform)
      when is_binary(os) and is_binary(architecture) do
    written =
      case platform["variant"] do
        variant when is_binary(variant) and variant != "" -> "#{os}/#{architecture}/#{variant}"
        _none -> "#{os}/#{architecture}"
      end

    if byte_size(written) <= @max_platform_size, do: written
  end

  def platform(_platform), do: nil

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
end
