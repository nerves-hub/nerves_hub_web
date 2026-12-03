defmodule NervesHub.ComponentArtifacts.ReadersTest do
  use ExUnit.Case, async: true

  alias NervesHub.ComponentArtifacts.UF2
  alias NervesHub.ComponentArtifacts.ZigbeeOTA
  alias NervesHub.Support.ComponentArtifactFiles, as: Files

  describe "ZigbeeOTA.parse/2" do
    test "reads the header, written as Zigbee components write theirs" do
      file = Files.zigbee_ota(manufacturer_code: 0x115F, image_type: 0x0006, file_version: 0x0000_1A2B)

      assert {:ok, header} = ZigbeeOTA.parse(file, byte_size(file))
      assert header.manufacturer_code == "115f"
      assert header.image_type == "0006"
      assert header.file_version == "0x00001a2b"
      assert header.header_string == "SNZB-02D OTA 1006"
      assert ZigbeeOTA.image_id(header) == "115f:0006"
    end

    test "refuses a file whose header gives another size" do
      file = Files.zigbee_ota(total_size: 9_999)
      assert ZigbeeOTA.parse(file, byte_size(file)) == {:error, :size_mismatch}
    end

    test "refuses a header cut short, and anything else" do
      file = Files.zigbee_ota()
      assert ZigbeeOTA.parse(binary_part(file, 0, 20), 20) == {:error, :truncated}
      assert ZigbeeOTA.parse("not an ota file", 15) == {:error, :not_zigbee_ota}
      refute ZigbeeOTA.magic?("UF2\n")
    end
  end

  describe "UF2.parse_file/1" do
    test "reads the families, blocks and start address" do
      path = Files.write!("power.uf2", Files.uf2(blocks: 4, family: 0xE48BFF59, address: 0x10000000))

      assert UF2.parse_file(path) == {:ok, %{families: ["0xe48bff59"], blocks: 4, start_address: 0x10000000}}
      assert UF2.family_name("0xe48bff59") == "RP2350, Arm secure"
    end

    test "leaves out a file with no family" do
      path = Files.write!("plain.uf2", Files.uf2(family: nil))
      assert {:ok, %{families: []}} = UF2.parse_file(path)
    end

    test "refuses a file cut short" do
      contents = Files.uf2()
      path = Files.write!("cut.uf2", binary_part(contents, 0, byte_size(contents) - 100))

      assert UF2.parse_file(path) == {:error, :not_uf2}
    end

    test "refuses a file whose blocks name more than 8 families" do
      path = Files.write!("many.uf2", Enum.map_join(0..8, &Files.uf2(blocks: 1, family: 0x10000000 + &1)))
      assert UF2.parse_file(path) == {:error, :too_many_families}

      path = Files.write!("eight.uf2", Enum.map_join(0..7, &Files.uf2(blocks: 1, family: 0x10000000 + &1)))
      assert {:ok, %{families: families}} = UF2.parse_file(path)
      assert length(families) == 8
    end
  end

  describe "UF2.check_model/2" do
    test "matches a model that is the family's part" do
      assert UF2.check_model(["0xe48bff59"], "rp2350") == :match
      assert UF2.check_model(["0x57755a57"], "stm32f407") == :match
    end

    test "says when a known family is another part" do
      assert UF2.check_model(["0xe48bff56"], "rp2350") == :mismatch
    end

    test "can't tell for a family it doesn't list, or none" do
      assert UF2.check_model(["0x12345678"], "rp2350") == :unknown
      assert UF2.check_model([], "rp2350") == :unknown
    end
  end
end
