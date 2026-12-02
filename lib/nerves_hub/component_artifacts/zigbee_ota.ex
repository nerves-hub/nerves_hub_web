defmodule NervesHub.ComponentArtifacts.ZigbeeOTA do
  @moduledoc """
  Reads a Zigbee OTA upgrade file's header (Zigbee Cluster Library, section
  11.4.2): the manufacturer code and image type it's for, its file version,
  and its header string.

  The manufacturer code is written as a Zigbee component's `vendor` is, four
  lower case hex digits with no `0x`, so it can be matched against one. The
  file version is written as a Zigbee node's `firmware` is: `0x` and eight
  lower case hex digits, as its OTA cluster reports it.
  """

  @magic 0x0BEEF11E
  @header_size 56

  @type header :: %{
          manufacturer_code: String.t(),
          image_type: String.t(),
          file_version: String.t(),
          header_string: String.t(),
          stack_version: non_neg_integer(),
          total_size: non_neg_integer()
        }

  @doc """
  Whether `prefix`, the first bytes of a file, start as a Zigbee OTA file does.
  """
  @spec magic?(binary()) :: boolean()
  def magic?(<<@magic::little-32, _rest::binary>>), do: true
  def magic?(_prefix), do: false

  @doc """
  Reads the header from the start of a file of `size` bytes.

  Fails with `:not_zigbee_ota` when it doesn't start as one, `:truncated`
  when the header is cut short, and `:size_mismatch` when the header's total
  image size isn't the file's size, as it is for a file cut short or padded
  in transit.
  """
  @spec parse(binary(), non_neg_integer()) :: {:ok, header()} | {:error, :not_zigbee_ota | :truncated | :size_mismatch}
  def parse(
        <<@magic::little-32, _header_version::little-16, header_length::little-16, _field_control::little-16,
          manufacturer_code::little-16, image_type::little-16, file_version::little-32, stack_version::little-16,
          header_string::binary-size(32), total_size::little-32, _rest::binary>>,
        size
      ) do
    cond do
      header_length < @header_size -> {:error, :truncated}
      total_size != size -> {:error, :size_mismatch}
      true -> {:ok, header(manufacturer_code, image_type, file_version, stack_version, header_string, total_size)}
    end
  end

  def parse(<<@magic::little-32, _rest::binary>>, _size), do: {:error, :truncated}
  def parse(_prefix, _size), do: {:error, :not_zigbee_ota}

  @doc "How many bytes from the start of a file `parse/2` needs."
  @spec header_size() :: 56
  def header_size(), do: @header_size

  defp header(manufacturer_code, image_type, file_version, stack_version, header_string, total_size) do
    %{
      manufacturer_code: hex(manufacturer_code, 4),
      image_type: hex(image_type, 4),
      file_version: "0x" <> hex(file_version, 8),
      stack_version: stack_version,
      header_string: printable(header_string),
      total_size: total_size
    }
  end

  defp hex(value, digits), do: value |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(digits, "0")

  # The header string is 32 bytes, padded with NULs, and meant for people. A
  # vendor may fill it with anything, so keep only the printable ASCII.
  defp printable(bytes) do
    for <<byte <- bytes>>, byte >= 0x20 and byte < 0x7F, into: "", do: <<byte>>
  end

  @doc "The manufacturer code and image type as one string, `1286:0203`."
  @spec image_id(header()) :: String.t()
  def image_id(%{manufacturer_code: manufacturer_code, image_type: image_type}),
    do: "#{manufacturer_code}:#{image_type}"
end
