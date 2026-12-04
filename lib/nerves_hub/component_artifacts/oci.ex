defmodule NervesHub.ComponentArtifacts.OCI do
  @moduledoc """
  What an image archive (`DockerArchive`) and a registry (`Registry`) both
  read the same way: the media types of an image's indexes and manifests,
  which entries of an index are attestations, and how a platform is written.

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

  @doc "The media types of an index, which lists a manifest for each platform."
  @spec index_media_types() :: [String.t(), ...]
  def index_media_types(), do: @index_media_types

  @doc "The media types of a manifest, one platform's image."
  @spec manifest_media_types() :: [String.t(), ...]
  def manifest_media_types(), do: @manifest_media_types

  @doc """
  Whether `entry`, one of an index's `manifests`, is an attestation rather
  than a platform's image. Docker lists one beside each platform.
  """
  @spec attestation?(map()) :: boolean()
  def attestation?(entry) do
    match?(%{"os" => "unknown"}, entry["platform"]) or
      match?(%{"vnd.docker.reference.type" => "attestation-manifest"}, entry["annotations"])
  end

  @doc """
  The platform `platform` describes, `linux/arm64` or `linux/arm/v7`: an
  index entry's `platform`, or an image's config. `nil` without an OS and an
  architecture.
  """
  @spec platform(term()) :: String.t() | nil
  def platform(%{"os" => os, "architecture" => architecture} = platform)
      when is_binary(os) and is_binary(architecture) do
    case platform["variant"] do
      variant when is_binary(variant) and variant != "" -> "#{os}/#{architecture}/#{variant}"
      _none -> "#{os}/#{architecture}"
    end
  end

  def platform(_platform), do: nil
end
