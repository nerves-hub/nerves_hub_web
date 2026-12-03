defmodule NervesHub.ComponentArtifacts.UF2 do
  @moduledoc """
  Reads a UF2 file (https://github.com/microsoft/uf2): its 512-byte blocks,
  the family IDs they're tagged with, and the lowest address they write.

  A UF2 file carries no version, so the person uploading one types it. What
  it does say is the chip it's for, through its family ID, which can be
  checked against a component model's `model` for the families listed here.
  A family this doesn't know is shown by its ID and checked against nothing.
  """

  import Bitwise

  @block_size 512
  @magic_start0 0x0A324655
  @magic_start1 0x9E5D5157
  @magic_end 0x0AB16F30

  @flag_not_main_flash 0x00000001
  @flag_family_id 0x00002000

  # The families from the UF2 project's list that a component's `model` can
  # be checked against, by the part a client puts there (docs/components.md:
  # the part, lower case). A model matches when it starts with the part, so
  # `stm32f4` matches `stm32f407`.
  @families %{
    0xE48BFF56 => %{name: "RP2040", part: "rp2040"},
    0xE48BFF59 => %{name: "RP2350, Arm secure", part: "rp2350"},
    0xE48BFF5A => %{name: "RP2350, RISC-V", part: "rp2350"},
    0xE48BFF5B => %{name: "RP2350, Arm non-secure", part: "rp2350"},
    0xADA52840 => %{name: "nRF52840", part: "nrf52840"},
    0x68ED2B88 => %{name: "SAMD21", part: "samd21"},
    0x55114460 => %{name: "SAMD51", part: "samd51"},
    0xBFDD4EEE => %{name: "ESP32-S2", part: "esp32s2"},
    0x57755A57 => %{name: "STM32F4", part: "stm32f4"}
  }

  # Families an RP2040 or RP2350 file may hold beside its own: a partition
  # table written to an absolute address, and data. Neither says which chip.
  @neutral_families [0xE48BFF57, 0xE48BFF58]

  # A real file carries one to three families. Each block can name its own,
  # so without a limit a crafted file would store a list of thousands.
  @max_families 8

  @type info :: %{
          families: [String.t()],
          blocks: non_neg_integer(),
          start_address: non_neg_integer() | nil
        }

  @doc """
  Whether `prefix`, the first bytes of a file, start as a UF2 file does.
  """
  @spec magic?(binary()) :: boolean()
  def magic?(<<@magic_start0::little-32, @magic_start1::little-32, _rest::binary>>), do: true
  def magic?(_prefix), do: false

  @doc """
  Reads every block of the file at `path`.

  Fails with `:not_uf2` when the file isn't a whole number of UF2 blocks, or
  any block's magic numbers are wrong, as they are for a file cut short, and
  with `:too_many_families` when its blocks name more than #{@max_families}
  families.
  """
  @spec parse_file(Path.t()) :: {:ok, info()} | {:error, :not_uf2 | :too_many_families}
  def parse_file(path) do
    path
    |> File.stream!(@block_size)
    |> Enum.reduce_while(%{families: MapSet.new(), blocks: 0, start_address: nil}, fn
      <<@magic_start0::little-32, @magic_start1::little-32, flags::little-32, address::little-32,
        _payload_size::little-32, _block_number::little-32, _total_blocks::little-32, family::little-32,
        _data::binary-size(476), @magic_end::little-32>>,
      acc ->
        acc = add_block(acc, flags, address, family)

        if MapSet.size(acc.families) > @max_families,
          do: {:halt, :too_many_families},
          else: {:cont, acc}

      _block, _acc ->
        {:halt, :not_uf2}
    end)
    |> case do
      reason when is_atom(reason) -> {:error, reason}
      %{blocks: 0} -> {:error, :not_uf2}
      acc -> {:ok, %{acc | families: acc.families |> MapSet.to_list() |> Enum.sort() |> Enum.map(&format_address/1)}}
    end
  end

  defp add_block(acc, flags, address, family) do
    acc = %{acc | blocks: acc.blocks + 1}

    acc =
      if (flags &&& @flag_family_id) != 0 and family not in @neutral_families,
        do: %{acc | families: MapSet.put(acc.families, family)},
        else: acc

    if (flags &&& @flag_not_main_flash) == 0,
      do: %{acc | start_address: min(acc.start_address || address, address)},
      else: acc
  end

  @doc """
  The name of the family with the ID `hex` (`0xe48bff59`), or `nil` for one
  this doesn't list.
  """
  @spec family_name(String.t()) :: String.t() | nil
  def family_name(hex) do
    case family(hex) do
      %{name: name} -> name
      nil -> nil
    end
  end

  @doc """
  Whether a file tagged with `families` is for a component model `model`:
  `:match` when a family this lists is that part, `:mismatch` when the
  families this lists are all other parts, and `:unknown` when it lists none
  of them, or the file has no family at all.
  """
  @spec check_model([String.t()], String.t()) :: :match | :mismatch | :unknown
  def check_model(families, model) do
    model = String.downcase(model)

    families
    |> Enum.map(&family/1)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> :unknown
      known -> if Enum.any?(known, &String.starts_with?(model, &1.part)), do: :match, else: :mismatch
    end
  end

  defp family("0x" <> hex) do
    case Integer.parse(hex, 16) do
      {id, ""} -> Map.get(@families, id)
      _other -> nil
    end
  end

  defp family(_hex), do: nil

  @doc """
  A 32-bit value as a UF2 file's family IDs and addresses are written:
  `0x` and eight lower case hex digits, `0x10000000`.
  """
  @spec format_address(non_neg_integer()) :: String.t()
  def format_address(value),
    do: "0x" <> (value |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(8, "0"))
end
