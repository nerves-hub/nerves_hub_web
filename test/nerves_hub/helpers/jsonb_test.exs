defmodule NervesHub.Helpers.JSONBTest do
  use ExUnit.Case, async: true

  alias NervesHub.Helpers.JSONB

  doctest JSONB

  describe "storable?/1" do
    test "takes what JSON decodes to" do
      assert JSONB.storable?(%{"a" => [1, -2.5, true, false, nil, "text", %{"b" => []}]})
      assert JSONB.storable?("café")
      assert JSONB.storable?([])
      assert JSONB.storable?(%{})
    end

    test "refuses a NUL character anywhere, key or value, however deep" do
      refute JSONB.storable?("a\0b")
      refute JSONB.storable?(%{"a\0" => 1})
      refute JSONB.storable?(%{"a" => [%{"b" => "c\0"}]})
    end

    test "refuses invalid UTF-8, key or value" do
      refute JSONB.storable?(<<0xC3, 0x28>>)
      refute JSONB.storable?(%{<<0xFF>> => 1})
      refute JSONB.storable?(["ok", <<0xFF>>])
    end

    test "refuses a key that isn't a string" do
      refute JSONB.storable?(%{1 => "one"})
      refute JSONB.storable?(%{nil => "none"})
      refute JSONB.storable?(%{["a"] => "list"})
    end

    test "refuses a struct, which MsgPack decodes its extension types to" do
      refute JSONB.storable?(%Msgpax.Ext{type: 4, data: "x"})
      refute JSONB.storable?(~U[2026-12-07 00:00:00Z])
      refute JSONB.storable?(%{"at" => ~U[2026-12-07 00:00:00Z]})
    end

    test "refuses terms JSON has no form for" do
      refute JSONB.storable?(:an_atom)
      refute JSONB.storable?({"a", "tuple"})
      refute JSONB.storable?(self())
    end
  end

  describe "fits?/2" do
    test "counts the bytes of the JSON, not the characters" do
      # "é" is two bytes, plus two for the quotes.
      assert JSONB.fits?("é", 4)
      refute JSONB.fits?("é", 3)
    end

    test "is false for what isn't storable, whatever its size" do
      refute JSONB.fits?("\0", 1_000)
    end
  end
end
