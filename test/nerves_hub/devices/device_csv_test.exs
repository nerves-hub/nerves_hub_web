defmodule NervesHub.Devices.DeviceCSVTest do
  use NervesHub.DataCase, async: true

  import Ecto.Query

  alias NervesHub.Devices
  alias NervesHub.Devices.BulkActions
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceCertificate
  alias NervesHub.Devices.DeviceCSV
  alias NervesHub.Fixtures
  alias NervesHub.Repo

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

    %{user: user, org: org, product: product, firmware: firmware}
  end

  describe "export" do
    test "writes a row per device, without certificates unless asked", %{
      user: user,
      org: org,
      product: product,
      firmware: firmware
    } do
      device =
        Fixtures.device_fixture(org, product, firmware, %{
          identifier: "a-1",
          description: "Kitchen, left",
          tags: ["prod"]
        })

      _ = Fixtures.device_certificate_fixture(device)
      Fixtures.device_fixture(org, product, firmware, %{identifier: "b-2", tags: nil})

      assert parse_export(product, user) == [
               ["identifier", "description", "tags", "product", "org"],
               ["a-1", "Kitchen, left", "prod", product.name, org.name],
               ["b-2", "", "", product.name, org.name]
             ]
    end

    test "writes each certificate as PEM, or as JSON when its DER was never saved", %{
      user: user,
      org: org,
      product: product,
      firmware: firmware
    } do
      device = Fixtures.device_fixture(org, product, firmware)
      %{db_cert: db_cert} = Fixtures.device_certificate_fixture(device, X509.PrivateKey.new_ec(:secp256r1))
      %{db_cert: second} = Fixtures.device_certificate_fixture(device, X509.PrivateKey.new_ec(:secp256r1))
      %{db_cert: no_der} = Fixtures.device_certificate_fixture_without_der(device, ca_signed_certificate(org, device))

      [header, [_, _, _, _, _, certificates]] = parse_export(product, user, include_certificates: true)

      assert List.last(header) == "certificates"

      # One blank line between each, so a reader can split them.
      blocks = String.split(certificates, "\n\n")
      assert length(blocks) == 3
      refute Enum.any?(blocks, &(&1 =~ ~r/^\s|\s$/))

      pems = for "-----BEGIN" <> _ = pem <- blocks, do: pem |> X509.Certificate.from_pem!() |> X509.Certificate.to_der()
      assert Enum.sort(pems) == Enum.sort([db_cert.der, second.der])

      assert [json] = for("{" <> _ = json <- blocks, do: Jason.decode!(json))
      assert json["serial"] == no_der.serial
      assert Base.decode16!(json["aki"]) == no_der.aki
      assert Base.decode16!(json["ski"]) == no_der.ski
      assert json["not_before"] == DateTime.to_iso8601(no_der.not_before)
      assert json["not_after"] == DateTime.to_iso8601(no_der.not_after)
    end

    test "leaves out soft-deleted devices unless a filter asks for them", %{
      user: user,
      org: org,
      product: product,
      firmware: firmware
    } do
      Fixtures.device_fixture(org, product, firmware, %{identifier: "kept"})
      {:ok, _} = org |> Fixtures.device_fixture(product, firmware, %{identifier: "gone"}) |> Devices.delete_device()

      assert [_header, ["kept" | _]] = parse_export(product, user)

      assert [_header, ["gone" | _], ["kept" | _]] =
               parse_export(product, user, [], %{filters: %{display_deleted: "include"}})
    end
  end

  describe "parse/2" do
    test "reads an export's rows" do
      csv = """
      identifier,description,tags,product,org,certificates
      a-1,"Kitchen, left","prod,eu",p,o,
      b-2,,,p,o,
      """

      assert {:ok,
              [
                {:ok,
                 %{device_identifier: "a-1", description: "Kitchen, left", tags: ["prod", "eu"], certificates: []}},
                {:ok, %{device_identifier: "b-2", description: nil, tags: [], certificates: []}}
              ]} = DeviceCSV.parse(csv)
    end

    test "goes by the header's names, in any order and case" do
      assert {:ok, [{:ok, %{device_identifier: "a-1", tags: ["prod"]}}]} =
               DeviceCSV.parse("Tags, IDENTIFIER\r\nprod,a-1\r\n")
    end

    test "skips a byte order mark and empty rows" do
      assert {:ok, [{:ok, %{device_identifier: "a-1"}}, {:ok, %{device_identifier: "b-2"}}]} =
               DeviceCSV.parse(<<0xEF, 0xBB, 0xBF>> <> "identifier\n\na-1\n,\nb-2\n\n")
    end

    test "reads missing trailing cells as empty, and refuses extra ones" do
      assert {:ok, [{:ok, %{device_identifier: "a-1", tags: []}}, {:error, {nil, message}}]} =
               DeviceCSV.parse("identifier,description,tags\na-1\nb-2,one,two,three\n")

      assert message == "has 4 cells, but the header has 3"
    end

    test "refuses a file it can't read as a devices CSV" do
      assert DeviceCSV.parse("") == {:error, [{"header", "is missing: the first row must name the columns"}]}
      assert DeviceCSV.parse("identifier\n") == {:error, [{"entries", "must have at least one entry"}]}
      assert DeviceCSV.parse("description\nfoo\n") == {:error, [{"header", "must have an identifier column"}]}
      assert DeviceCSV.parse(<<0xFF, 0xFE>>) == {:error, [{"entries", "must be UTF-8 text"}]}

      assert {:error, [{"header", "has columns an import doesn't read: serial, tag. The columns are " <> _}]} =
               DeviceCSV.parse("identifier,serial,tag\na,b,c\n")

      assert DeviceCSV.parse("identifier,tags,Tags\na,b,c\n") == {:error, [{"header", "names tags more than once"}]}
      assert {:error, [{"entries", "is not valid CSV: " <> _}]} = DeviceCSV.parse("identifier\n\"a-1\n")
    end

    test "refuses a file with more rows than :max_entries, counting only rows that aren't empty" do
      csv = "identifier\na-1\n\nb-2\n,\nc-3\n"

      assert {:ok, [_, _, _]} = DeviceCSV.parse(csv, max_entries: 3)

      assert DeviceCSV.parse(csv, max_entries: 2) == {:error, :too_many_entries}

      # Rows past the limit aren't read, so one that isn't CSV doesn't matter.
      assert DeviceCSV.parse(csv <> "\"d-4\n", max_entries: 2) == {:error, :too_many_entries}
    end

    test "refuses a row over 512 KB before parsing it, quoted or not" do
      long = String.duplicate("x", 512 * 1024)
      too_long = {:error, [{"entries", "has a row longer than 512 KB"}]}

      assert DeviceCSV.parse("identifier,description\na-1," <> long <> "\n") == too_long
      assert DeviceCSV.parse("identifier,description\na-1,\"" <> long <> "\"\n") == too_long
      assert DeviceCSV.parse("identifier\na-1" <> String.duplicate(",", 1_000_000)) == too_long

      # A line of nothing but commas is a row of empty cells, which is skipped.
      assert DeviceCSV.parse("identifier\n" <> String.duplicate(",", 1_000_000)) ==
               {:error, [{"entries", "must have at least one entry"}]}

      assert {:ok, [{:ok, %{description: description}}]} =
               DeviceCSV.parse("identifier,description\na-1,\"" <> String.slice(long, 0..-20//1) <> "\"\n")

      assert byte_size(description) == 512 * 1024 - 19
    end

    test "refuses a header with more columns than a devices CSV has, and a row with more cells than the header" do
      assert DeviceCSV.parse(String.duplicate("identifier,", 7) <> "identifier\na\n") ==
               {:error,
                [
                  {"header",
                   "has 8 columns, but a devices CSV has at most 6: identifier, description, tags, product, org, certificates"}
                ]}

      assert DeviceCSV.parse("identifier\na" <> String.duplicate(",", 10) <> "b\n") ==
               {:ok, [{:error, {nil, "has 11 cells, but the header has 1"}}]}
    end

    test "drops empty cells at the end of the header and of each row, as spreadsheets write them" do
      csv = "identifier,description,,, \na-1,one,,,\nb-2" <> String.duplicate(",", 10) <> "\n"

      assert {:ok, [{:ok, %{device_identifier: "a-1", description: "one"}}, {:ok, %{device_identifier: "b-2"}}]} =
               DeviceCSV.parse(csv)

      assert DeviceCSV.parse("identifier,description,,\na-1,one,,two\n") ==
               {:ok, [{:error, {nil, "has 4 cells, but the header has 2"}}]}
    end

    test "refuses a header that leaves a column unnamed" do
      assert DeviceCSV.parse("identifier,,tags\na-1,one,two\n") ==
               {:error, [{"header", "has a column with no name"}]}
    end

    test "skips lines of commas and spaces between rows, but not inside a quoted cell" do
      csv = "identifier,description\n,\n , \t\r\na-1,\"one\n,,\n\ntwo\"\n\n,,\nb-2\n"

      assert {:ok,
              [{:ok, %{device_identifier: "a-1", description: "one\n,,\n\ntwo"}}, {:ok, %{device_identifier: "b-2"}}]} =
               DeviceCSV.parse(csv)
    end

    test "refuses more than 1,000 rows of empty quoted cells" do
      empty_rows = &String.duplicate("\"\"\n", &1)

      assert {:ok, [{:ok, %{device_identifier: "a-1"}}]} =
               DeviceCSV.parse("identifier\n" <> empty_rows.(1_000) <> "a-1\n")

      assert DeviceCSV.parse("identifier\n" <> empty_rows.(1_001) <> "a-1\n") ==
               {:error, [{"entries", "has more than 1,000 empty rows"}]}
    end

    test "names the column of a problem with a row" do
      csv = "identifier,tags,certificates\n ,prod,\na-1,has space,\nb-2,,not a certificate\n"

      assert DeviceCSV.parse(csv) ==
               {:ok,
                [
                  {:error, {"identifier", "must not be empty"}},
                  {:error, {"tags", "tags cannot contain spaces"}},
                  {:error, {"certificates", "has text that is neither a PEM certificate nor a JSON certificate record"}}
                ]}
    end

    test "refuses an identifier an earlier row has" do
      assert {:ok, [{:ok, _}, {:ok, _}, {:error, {"identifier", "repeats the identifier of entries[0]"}}]} =
               DeviceCSV.parse("identifier\na-1\nb-2\na-1\n")
    end

    test "reads PEM certificates, with or without a blank line between them, and Windows line endings" do
      [first, second] = for _ <- 1..2, do: self_signed()
      [first_pem, second_pem] = for cert <- [first, second], do: cert |> X509.Certificate.to_pem() |> String.trim()

      for cell <- [first_pem <> "\n\n" <> second_pem, first_pem <> "\n" <> second_pem] do
        assert {:ok, [{:ok, %{certificates: [{:ok, ^first}, {:ok, ^second}]}}]} =
                 parse_certificates(String.replace(cell, "\n", "\r\n"))
      end
    end

    test "reads a JSON certificate record that shares a block with a PEM certificate, as older exports wrote it" do
      certificate = self_signed()
      pem = X509.Certificate.to_pem(certificate)

      record =
        ~s({"serial":"123","aki":"0A0B","ski":null,"not_before":"2024-01-01T00:00:00Z","not_after":"2054-01-01T00:00:00Z"})

      # PEM certificates were written with nothing after them, and records
      # with a blank line after them.
      assert {:ok, [{:ok, %{certificates: [{:ok, ^certificate}, {:ok, %{from_json: true}}, {:ok, ^certificate}]}}]} =
               parse_certificates(pem <> record <> "\n\n" <> pem)

      assert {:ok, [{:ok, %{certificates: [{:ok, %{from_json: true}}, {:ok, ^certificate}]}}]} =
               parse_certificates(record <> "\n" <> pem)

      # A run of blank lines, spaces and tabs on them, is one separator.
      assert {:ok, [{:ok, %{certificates: [{:ok, ^certificate}, {:ok, %{from_json: true}}]}}]} =
               parse_certificates(pem <> "\n \n\t\n\n" <> record)
    end

    test "refuses text in a block that is neither a PEM certificate nor a JSON record" do
      pem = self_signed() |> X509.Certificate.to_pem()
      key = X509.PrivateKey.new_ec(:secp256r1) |> X509.PrivateKey.to_pem()

      neither =
        {:ok, [{:error, {"certificates", "has text that is neither a PEM certificate nor a JSON certificate record"}}]}

      assert parse_certificates(pem <> "a note about this device") == neither
      assert parse_certificates(pem <> key) == neither

      invalid = {:ok, [{:error, {"certificates", "has a PEM certificate that isn't valid X.509"}}]}

      # Unterminated, base64 cut short, and armour headers that don't parse.
      assert parse_certificates(pem <> "-----BEGIN CERTIFICATE-----\nQUJD\n") == invalid
      assert parse_certificates("-----BEGIN CERTIFICATE-----\nMIIBa\n-----END CERTIFICATE-----") == invalid

      assert parse_certificates(
               "-----BEGIN CERTIFICATE-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: NOPE\n\nQUJD\n-----END CERTIFICATE-----"
             ) == invalid
    end

    test "refuses a row with more than 100 certificates, in blocks or in one block" do
      too_many = {:ok, [{:error, {"certificates", "must have at most 100 certificates"}}]}

      record = ~s({"serial":"1","aki":"0a","not_before":"2024-01-01T00:00:00Z","not_after":"2054-01-01T00:00:00Z"})
      records = List.duplicate(record, 100)

      assert {:ok, [{:ok, %{certificates: certificates}}]} = parse_certificates(Enum.join(records, "\n\n"))
      assert length(certificates) == 100
      assert parse_certificates(Enum.join([record | records], "\n\n")) == too_many

      pem = (self_signed() |> X509.Certificate.to_pem() |> String.trim()) <> "\n"
      assert parse_certificates(String.duplicate(pem, 101)) == too_many
      assert parse_certificates(String.duplicate(pem, 60) <> "\n" <> String.duplicate(pem, 41)) == too_many
    end

    test "refuses a PEM certificate without an authority key identifier" do
      key = X509.PrivateKey.new_ec(:secp256r1)

      certificate =
        key
        |> X509.PublicKey.derive()
        |> X509.Certificate.new("/CN=no-aki", X509.Certificate.self_signed(key, "/CN=ca"), key,
          extensions: [authority_key_identifier: false]
        )

      assert {:ok, [{:error, {"certificates", "has a PEM certificate without an authority key identifier" <> _}}]} =
               parse_certificates(X509.Certificate.to_pem(certificate))
    end

    test "reads a JSON certificate record, and refuses one that isn't complete" do
      record =
        ~s({"serial":"123","aki":"0a0B","ski":null,"not_before":"2024-01-01T00:00:00Z","not_after":"2054-01-01T00:00:00Z"})

      assert {:ok, [{:ok, %{certificates: [{:ok, certificate}]}}]} = parse_certificates(record)

      assert certificate == %{
               serial: "123",
               aki: <<10, 11>>,
               ski: nil,
               not_before: ~U[2024-01-01 00:00:00Z],
               not_after: ~U[2054-01-01 00:00:00Z],
               from_json: true
             }

      assert {:ok, [{:error, {"certificates", "has a certificate record without aki"}}]} =
               parse_certificates(~s({"serial":"123"}))

      assert {:ok, [{:error, {"certificates", "has a certificate record whose aki isn't hex"}}]} =
               parse_certificates(~s({"serial":"1","aki":"zz"}))

      assert {:ok, [{:error, {"certificates", "has a certificate record that isn't a JSON object"}}]} =
               parse_certificates("{nope")
    end
  end

  describe "round trip" do
    test "an export with certificates imports as it was", %{
      user: user,
      org: org,
      product: product,
      firmware: firmware
    } do
      one =
        Fixtures.device_fixture(org, product, firmware, %{
          identifier: "rt-1",
          description: ~s(Line one, "quoted"\nline two),
          tags: ["prod", "eu-west"]
        })

      _ = Fixtures.device_certificate_fixture(one, X509.PrivateKey.new_ec(:secp256r1))
      _ = Fixtures.device_certificate_fixture(one, X509.PrivateKey.new_ec(:secp256r1))
      _ = Fixtures.device_certificate_fixture_without_der(one, ca_signed_certificate(org, one))
      Fixtures.device_fixture(org, product, firmware, %{identifier: "rt-2", tags: nil})

      exported = export(product, user, include_certificates: true)

      # Free the identifiers and certificates for the import.
      delete_devices!(product)

      import!(org, product, exported)

      assert export(product, user, include_certificates: true) == exported
    end

    test "an export imports into a product in another organization, as on another instance", %{
      user: user,
      org: org,
      product: product,
      firmware: firmware
    } do
      Fixtures.device_fixture(org, product, firmware, %{identifier: "move-1", description: "Moved", tags: ["a", "b"]})
      Fixtures.device_fixture(org, product, firmware, %{identifier: "move-2"})

      other_org = Fixtures.org_fixture(user, %{name: "OtherOrg"})
      other_product = Fixtures.product_fixture(user, other_org, %{name: "OtherProduct"})

      exported = export(product, user)

      # Identifiers are unique across an instance, so the devices have to be
      # gone from it, as they would be when importing into another instance.
      delete_devices!(product)

      import!(other_org, other_product, exported)

      [header | rows] = other_product |> export(user) |> parse_csv()
      [^header | exported_rows] = parse_csv(exported)

      # The same devices, now in the other product.
      assert Enum.map(rows, &Enum.take(&1, 3)) == Enum.map(exported_rows, &Enum.take(&1, 3))
      assert Enum.map(rows, &Enum.drop(&1, 3)) == [["OtherProduct", "OtherOrg"], ["OtherProduct", "OtherOrg"]]
      assert hd(rows) == ["move-1", "Moved", "a,b", "OtherProduct", "OtherOrg"]
    end
  end

  defp export(product, user, opts \\ [], query_opts \\ %{}) do
    query = Devices.export_query(product, user, query_opts)

    {:ok, rows} = DeviceCSV.reduce_rows(query, product, [], fn rows, row -> {:ok, [row | rows]} end, opts)

    DeviceCSV.dump([DeviceCSV.header(opts) | Enum.reverse(rows)])
  end

  defp parse_export(product, user, opts \\ [], query_opts \\ %{}) do
    product |> export(user, opts, query_opts) |> parse_csv()
  end

  defp parse_csv(csv), do: NimbleCSV.RFC4180.parse_string(csv, skip_headers: false)

  defp parse_certificates(cell) do
    DeviceCSV.parse(DeviceCSV.dump([["identifier", "certificates"], ["a-1", cell]]))
  end

  # Deleted for good, not soft-deleted, which keeps a device's identifier.
  defp delete_devices!(product) do
    device_ids = from(d in Device, where: d.product_id == ^product.id, select: d.id)
    Repo.delete_all(from(c in DeviceCertificate, where: c.device_id in subquery(device_ids)))
    Repo.delete_all(from(d in Device, where: d.product_id == ^product.id))
  end

  # The import runs in a task of its own; wait for it to finish.
  defp import!(org, product, csv) do
    {:ok, pid} = BulkActions.async_bulk_create(org.id, product.id, csv, "csv")
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
  end

  defp self_signed() do
    key = X509.PrivateKey.new_ec(:secp256r1)
    X509.Certificate.self_signed(key, "/CN=device")
  end

  # A certificate signed by a CA registered to `org`, so it can be saved
  # without its DER, as certificates were before DERs were kept.
  defp ca_signed_certificate(org, device) do
    %{cert: ca, key: ca_key} = Fixtures.ca_certificate_fixture(org)

    X509.PrivateKey.new_ec(:secp256r1)
    |> X509.PublicKey.derive()
    |> X509.Certificate.new("CN=#{device.identifier}", ca, ca_key)
  end
end
