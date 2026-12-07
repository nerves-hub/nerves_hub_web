defmodule NervesHub.Support.ComponentArtifactFiles do
  @moduledoc """
  Builds the files component artifacts are uploaded as, for tests: Zigbee
  OTA files with a given header, and UF2 files with given families.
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

  @doc "Writes `contents` to a new temporary file named `name`, returning its path."
  @spec write!(String.t(), binary()) :: Path.t()
  def write!(name, contents) do
    {:ok, dir} = Briefly.create(type: :directory)
    path = Path.join(dir, name)
    File.write!(path, contents)
    path
  end
end
