defmodule NervesHub.Helpers.UTF8 do
  @moduledoc """
  Cutting strings by bytes without breaking UTF-8.
  """

  @doc """
  The longest prefix of `value` that fits in `max_bytes` bytes and is valid
  UTF-8.

  Cut by bytes, not graphemes: one grapheme can be a letter followed by any
  number of combining marks, so `String.slice/3` bounds nothing a device
  sends. The cut ends on a whole codepoint, so what's kept is still valid
  UTF-8. A value that doesn't start with valid UTF-8 gives `""`.

      iex> NervesHub.Helpers.UTF8.truncate("café", 4)
      "caf"

      iex> NervesHub.Helpers.UTF8.truncate("café", 5)
      "café"

      iex> NervesHub.Helpers.UTF8.truncate("short", 64)
      "short"

      iex> NervesHub.Helpers.UTF8.truncate(<<0xFF, "abc">>, 64)
      ""
  """
  @spec truncate(String.t(), non_neg_integer()) :: String.t()
  def truncate(value, max_bytes) when is_binary(value) and is_integer(max_bytes) and max_bytes >= 0 do
    value
    |> binary_part(0, min(byte_size(value), max_bytes))
    |> String.chunk(:valid)
    |> case do
      [first | _rest] -> if String.valid?(first), do: first, else: ""
      [] -> ""
    end
  end
end
