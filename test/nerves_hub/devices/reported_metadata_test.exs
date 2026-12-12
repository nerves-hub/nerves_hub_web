defmodule NervesHub.Devices.ReportedMetadataTest do
  use ExUnit.Case, async: true

  alias NervesHub.Devices.ReportedMetadata

  describe "trim/1" do
    test "keeps metadata within the limits as it is" do
      metadata = %{"placement" => "the shed", "board_revision" => "c", "slot" => 3, "spare" => true}

      assert {^metadata, %{reasons: [], count: 0, example_key: nil}} = ReportedMetadata.trim(metadata)
    end

    test "drops the keys the platform writes itself" do
      assert {%{"placement" => "the shed"}, %{reasons: [:reserved], count: 3}} =
               ReportedMetadata.trim(%{
                 "placement" => "the shed",
                 "location" => %{},
                 "connection_types" => ["wifi"],
                 "device_api_version" => "9.9.9"
               })
    end

    test "drops a key or a value too long to store" do
      long_key = String.duplicate("k", ReportedMetadata.max_key_bytes() + 1)
      long_value = String.duplicate("v", ReportedMetadata.max_value_bytes())

      assert {%{"placement" => "the shed"}, %{reasons: [:too_long], count: 3}} =
               ReportedMetadata.trim(%{
                 "placement" => "the shed",
                 long_key => "x",
                 "notes" => long_value,
                 "nested" => %{"notes" => long_value}
               })
    end

    test "drops a key or value jsonb can't hold" do
      assert {%{"placement" => "the shed"}, %{reasons: [:not_text], count: 7}} =
               ReportedMetadata.trim(%{
                 "placement" => "the shed",
                 "notes" => "a\0b",
                 "nested" => %{"a\0" => "b"},
                 "listed" => ["ok", <<0xFF>>],
                 "ext" => %Msgpax.Ext{type: 7, data: "x"},
                 <<0xFF, "k">> => "x",
                 1 => "x",
                 ["a", "b"] => "x"
               })
    end

    test "takes NUL out of the example key" do
      assert {%{}, %{reasons: [:not_text], example_key: "ab"}} = ReportedMetadata.trim(%{"a\0b" => "x"})
    end

    test "cuts an example key that isn't a string by bytes too" do
      key = List.duplicate(String.duplicate("k", 4096), 50)

      {_kept, %{reasons: [:not_text], example_key: example}} = ReportedMetadata.trim(%{key => "x"})

      assert byte_size(example) <= ReportedMetadata.max_key_bytes()
      assert String.starts_with?(example, "[\"kkk")
    end

    test "drops an empty key, and names another key as the example" do
      long_key = String.duplicate("k", ReportedMetadata.max_key_bytes() + 1)
      shown = String.slice(long_key, 0, ReportedMetadata.max_key_bytes())

      assert {%{"placement" => "the shed"}, %{reasons: [:unnamed, :too_long], count: 2, example_key: ^shown}} =
               ReportedMetadata.trim(%{"placement" => "the shed", "" => "x", long_key => "x"})

      assert {%{}, %{reasons: [:unnamed], count: 1, example_key: nil}} = ReportedMetadata.trim(%{"" => "x"})
    end

    test "cuts the example key by bytes, however few graphemes it is" do
      # One grapheme: a letter and 100 combining accents, two bytes each.
      key = "a" <> String.duplicate("\u0301", 100)

      {_kept, %{example_key: example}} = ReportedMetadata.trim(%{key => "x"})

      assert byte_size(example) <= ReportedMetadata.max_key_bytes()
      assert String.valid?(example)
      assert String.starts_with?(key, example)
    end

    test "measures a value as JSON, so a short nested value is kept" do
      metadata = %{"sensors" => %{"left" => "ok", "right" => "ok"}}

      assert {^metadata, %{count: 0}} = ReportedMetadata.trim(metadata)
    end

    test "keeps the first keys in sorted order, so the same ones are dropped every time" do
      metadata = Map.new(1..40, &{"key_#{String.pad_leading("#{&1}", 2, "0")}", &1})

      {kept, dropped} = ReportedMetadata.trim(metadata)

      assert map_size(kept) == ReportedMetadata.max_keys()
      assert Map.has_key?(kept, "key_01")
      assert Map.has_key?(kept, "key_32")
      refute Map.has_key?(kept, "key_33")
      assert dropped == %{reasons: [:too_many], count: 8, example_key: "key_33"}
    end

    test "names every reason, and counts every key, when more than one applies" do
      metadata =
        Map.merge(
          Map.new(1..33, &{"key_#{String.pad_leading("#{&1}", 2, "0")}", &1}),
          %{"location" => %{}, "notes" => String.duplicate("v", 300)}
        )

      assert {_kept, %{reasons: [:reserved, :too_long, :too_many], count: 3, example_key: "location"}} =
               ReportedMetadata.trim(metadata)
    end
  end
end
