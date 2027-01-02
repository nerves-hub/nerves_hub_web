defmodule NervesHub.DeviceFiles.Request do
  @moduledoc """
  Reads what a device says about a file in `file_uploads:request`.

  A required field that's missing or malformed refuses the request. An optional
  one is left out instead, since the file is still worth having without it.
  """

  alias NervesHub.Helpers.JSONB

  # Characters, and the bytes they take at most: `ref` is in a unique index,
  # which can't hold a long one.
  @max_ref_length 64
  @max_ref_bytes 4 * @max_ref_length
  @max_name_bytes 255
  @max_metadata_bytes 4096
  # What a `bigint` holds.
  @max_size 9_223_372_036_854_775_807

  # The time a file was made is believed from 30 days back to an hour ahead. A
  # clock further out than that is wrong.
  @made_at_max_age 30 * 24 * 60 * 60
  @made_at_max_ahead 60 * 60

  # A type, with any parameters. It goes in a signed header, whose value storage
  # tidies before it checks the signature, so only what comes out the same is
  # taken.
  @content_type ~r{\A[\w!#$&^.+-]+/[\w!#$&^.+-]+(; ?[\w-]+=[\w!#$&^.+"-]+)*\z}
  @max_content_type_bytes 255

  @type t() :: %{
          ref: String.t(),
          name: String.t(),
          size: pos_integer(),
          sha256: String.t(),
          content_type: String.t() | nil,
          made_at: DateTime.t() | nil,
          metadata: map()
        }

  @spec parse(term(), DateTime.t()) :: {:ok, t()} | {:error, :invalid}
  def parse(payload, now) when is_map(payload) do
    with {:ok, ref} <- ref(payload),
         {:ok, name} <- name(payload["name"]),
         {:ok, size} <- size(payload["size"]),
         {:ok, sha256} <- sha256(payload["sha256"]) do
      {:ok,
       %{
         ref: ref,
         name: name,
         size: size,
         sha256: sha256,
         content_type: content_type(payload["content_type"]),
         made_at: made_at(payload["created_at"], now),
         metadata: metadata(payload["metadata"])
       }}
    end
  end

  def parse(_payload, _now), do: {:error, :invalid}

  @doc "The `ref` in a message, for an answer to name when nothing else in it can be read."
  @spec ref(term()) :: {:ok, String.t()} | {:error, :invalid}
  def ref(%{"ref" => ref}) when is_binary(ref) and byte_size(ref) in 1..@max_ref_bytes do
    if JSONB.storable?(ref) and length(String.codepoints(ref)) <= @max_ref_length,
      do: {:ok, ref},
      else: {:error, :invalid}
  end

  def ref(_payload), do: {:error, :invalid}

  defp name(name) when name in [".", ".."], do: {:error, :invalid}

  defp name(name) when is_binary(name) and byte_size(name) in 1..@max_name_bytes do
    if String.valid?(name) and not String.match?(name, ~r<[/\\\p{Cc}]>u), do: {:ok, name}, else: {:error, :invalid}
  end

  defp name(_name), do: {:error, :invalid}

  defp size(size) when is_integer(size) and size in 1..@max_size, do: {:ok, size}
  defp size(_size), do: {:error, :invalid}

  defp sha256(sha256) when is_binary(sha256) do
    if Regex.match?(~r/\A[0-9a-f]{64}\z/, sha256), do: {:ok, sha256}, else: {:error, :invalid}
  end

  defp sha256(_sha256), do: {:error, :invalid}

  defp content_type(type) when is_binary(type) and byte_size(type) <= @max_content_type_bytes do
    if Regex.match?(@content_type, type), do: type
  end

  defp content_type(_type), do: nil

  defp made_at(timestamp, now) when is_binary(timestamp) do
    with {:ok, made_at, _offset} <- DateTime.from_iso8601(timestamp),
         ahead = DateTime.diff(made_at, now),
         true <- ahead <= @made_at_max_ahead and ahead >= -@made_at_max_age do
      # The column takes microseconds, and a device may send none.
      DateTime.add(made_at, 0, :microsecond)
    else
      _unusable -> nil
    end
  end

  defp made_at(_timestamp, _now), do: nil

  defp metadata(metadata) when is_map(metadata) do
    if JSONB.fits?(metadata, @max_metadata_bytes), do: metadata, else: %{}
  end

  defp metadata(_metadata), do: %{}
end
