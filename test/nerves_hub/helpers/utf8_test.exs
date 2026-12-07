defmodule NervesHub.Helpers.UTF8Test do
  use ExUnit.Case, async: true

  alias NervesHub.Helpers.UTF8

  doctest UTF8

  test "a grapheme of combining marks is cut by bytes" do
    value = "a" <> String.duplicate("́", 1000)

    cut = UTF8.truncate(value, 64)

    assert byte_size(cut) <= 64
    assert String.valid?(cut)
    assert String.starts_with?(value, cut)
  end

  test "a cut through a multi-byte codepoint drops the partial codepoint" do
    assert UTF8.truncate("ab€", 4) == "ab"
  end
end
