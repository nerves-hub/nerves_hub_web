defmodule NervesHub.Devices.DeviceCSV do
  @moduledoc """
  The devices CSV: what a product's devices export as, from the devices list's
  export button and from `GET .../devices/export`, and what
  `POST .../devices/import` reads back as its `csv` format.

  Writing and reading both live here so that every file an export writes
  imports again, within an import's limits: `NervesHub.Devices.BulkImport`
  takes at most `BulkImport.max_entries/0` devices a file, and a row has at
  most 100 certificates. A device exported and then imported into another
  product comes back with the same identifier, description and tags, and with
  the same certificates when they were exported.

  ## Columns

  The first row names the columns, and a reader goes by those names, not by
  position:

    * `identifier`
    * `description`: empty when the device has none
    * `tags`: comma-separated, all in one cell
    * `product` and `org`: where the device was exported from. An import
      ignores them, because devices go into the product the file is imported
      into.
    * `certificates`: there only when certificates are exported. Each
      certificate is a PEM block, with a blank line between blocks. A
      certificate saved before NervesHub kept whole certificates has no PEM to
      give. Its details (serial, aki, ski, not_before and not_after) are
      written as a JSON object instead, and an import saves them as they are,
      as the original record was saved.
  """

  import Ecto.Query

  alias NervesHub.Certificate
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceCertificate
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Types.Tag
  alias NimbleCSV.RFC4180, as: CSV

  @columns ["identifier", "description", "tags", "product", "org"]
  @certificates_column "certificates"
  @all_columns @columns ++ [@certificates_column]

  # What a spreadsheet may put before the header row, in UTF-8.
  @byte_order_mark <<0xEF, 0xBB, 0xBF>>

  # Far longer than a row of a device with 100 certificates, so a row of
  # millions of cells is refused before it's parsed.
  @max_row_bytes 512 * 1024

  # Rows of empty cells that have to be parsed to be skipped. See
  # `skip_empty_row/2`.
  @max_empty_rows 1_000

  # The order they were saved in, which is the order an import saves a row's
  # certificates in, so an export of an import is the file imported.
  @certificates_order from(c in DeviceCertificate, order_by: c.id)

  # Far more than a device has. A device's certificates are saved in one
  # transaction, and one cell could otherwise hold hundreds of thousands.
  @max_certificates 100

  # A PEM certificate's armour and body. The body is base64 and line breaks,
  # with no `-` in it, so a BEGIN without an END stops at the next `-` rather
  # than searching the rest of the cell.
  @pem_certificate ~r/-----BEGIN CERTIFICATE-----[^-]*-----END CERTIFICATE-----/

  # What separates a cell's blocks: one or more blank lines, a blank line
  # being one with nothing but spaces or tabs on it.
  @blank_lines ~r/\r?\n(?:[ \t]*\r?\n)+/

  @type option :: {:include_certificates, boolean()}

  @typedoc """
  A certificate an import saves on its device: a decoded certificate, or the
  details of one exported without its DER.
  """
  @type certificate :: X509.Certificate.t() | map()

  @type entry :: %{
          device_identifier: String.t(),
          description: String.t() | nil,
          tags: [String.t()],
          certificates: [{:ok, certificate()}]
        }

  @doc """
  The header row an export starts with.
  """
  @spec header([option()]) :: [String.t()]
  def header(opts \\ []) do
    if opts[:include_certificates], do: @all_columns, else: @columns
  end

  @doc """
  Encode rows (the header included) as CSV.
  """
  @spec dump([[String.t()]]) :: binary()
  def dump(rows), do: rows |> CSV.dump_to_iodata() |> IO.iodata_to_binary()

  @doc """
  Read the devices `query` selects, a row at a time, and pass each row (a list
  of cells, in `header/1`'s order) to `fun` with the accumulator.

  `fun` returns `{:ok, acc}` to go on or `{:error, reason}` to stop, such as
  when the client has gone. The rows are read from a cursor inside a
  transaction, so the whole product is never held in memory at once.

  Returns `{:ok, acc}` with the last accumulator.

  ## Options

    * `:include_certificates` - add the `certificates` column
  """
  @spec reduce_rows(Ecto.Query.t(), Product.t(), acc, (acc, [String.t()] -> {:ok, acc} | {:error, term()}), [
          option()
        ]) ::
          {:ok, acc}
        when acc: term()
  def reduce_rows(%Ecto.Query{} = query, %Product{} = product, acc, fun, opts \\ []) do
    product = Repo.preload(product, [:org])
    certificates? = Keyword.get(opts, :include_certificates, false)

    Repo.transact(
      fn ->
        query
        |> select([d], [:id, :identifier, :description, :tags, :deleted_at, :product_id])
        |> Repo.stream(max_rows: 500)
        |> Stream.chunk_every(100)
        |> Stream.flat_map(&if(certificates?, do: Repo.preload(&1, device_certificates: @certificates_order), else: &1))
        |> Stream.map(&row(&1, product, certificates?))
        |> Enum.reduce_while(acc, fn row, acc ->
          case fun.(acc, row) do
            {:ok, acc} -> {:cont, acc}
            {:error, _} -> {:halt, acc}
          end
        end)
        |> then(&{:ok, &1})
      end,
      timeout: 90_000
    )
  end

  defp row(%Device{} = device, product, certificates?) do
    row = [
      device.identifier,
      device.description || "",
      Enum.join(device.tags || [], ","),
      product.name,
      product.org.name
    ]

    if certificates?, do: row ++ [certificates_cell(device)], else: row
  end

  defp certificates_cell(device) do
    Enum.map_join(device.device_certificates, "\n\n", &(&1 |> certificate_text() |> String.trim_trailing()))
  end

  defp certificate_text(%{der: der}) when is_binary(der) do
    der
    |> X509.Certificate.from_der!()
    |> X509.Certificate.to_pem()
  end

  defp certificate_text(db_cert) do
    %{
      serial: db_cert.serial,
      aki: Base.encode16(db_cert.aki),
      ski: if(db_cert.ski, do: Base.encode16(db_cert.ski)),
      not_before: db_cert.not_before,
      not_after: db_cert.not_after
    }
    |> Jason.encode!()
  end

  @doc """
  Read a devices CSV into one result per data row, in order.

  A problem with the whole file (it isn't UTF-8 or CSV, it has no header
  naming an `identifier` column, it names a column this doesn't know or one
  twice or leaves one unnamed, it has no rows, a row is over 512 KB, or it has
  more than 1,000 rows of empty quoted cells) is `{:error, problems}`, and a
  file with more rows than `:max_entries` is `{:error, :too_many_entries}`.
  A problem with one row, such as an identifier an earlier row already has,
  is that row's `{:error, {column, message}}`, where `column` is `nil` when
  the problem is the whole row. See `NervesHub.Devices.BulkImport` for how
  those become the problems an import answers with.

  Empty rows are skipped, as are the `product` and `org` columns. Spreadsheets
  often leave off a row's trailing empty cells, or write more of them than the
  header has columns, so empty cells at the end of a row, the header's
  included, are dropped, and a row with fewer cells than the header has
  columns reads the missing ones as empty. A row with more is refused, as it
  usually means a cell with a comma in it wasn't quoted.

  Every limit is checked as the file is read, so a file that breaks one is
  refused without reading the rest of it into rows.

  ## Options

    * `:max_entries` - the most data rows a file may have, no limit by
      default. `NervesHub.Devices.BulkImport` passes its limit.
  """
  @spec parse(binary(), max_entries: pos_integer() | :infinity) ::
          {:ok, [{:ok, entry()} | {:error, {String.t() | nil, String.t()}}]}
          | {:error, [{String.t(), String.t()}]}
          | {:error, :too_many_entries}
  def parse(csv, opts \\ []) when is_binary(csv) do
    max_entries = Keyword.get(opts, :max_entries, :infinity)

    with :ok <- utf8(csv),
         {:ok, rows} <- parse_rows(csv, max_entries),
         {:ok, header, rows} <- split_header(rows),
         {:ok, columns} <- read_header(header),
         :ok <- has_entries(rows, max_entries) do
      {:ok, rows |> Enum.map(&parse_row(&1, columns)) |> refuse_repeated_identifiers()}
    end
  end

  defp utf8(csv) do
    if String.valid?(csv), do: :ok, else: {:error, [{"entries", "must be UTF-8 text"}]}
  end

  # The header and up to one more row than `max_entries` allows, which is
  # enough to tell that a file has too many.
  defp parse_rows(csv, max_entries) do
    rows =
      csv
      |> String.replace_prefix(@byte_order_mark, "")
      |> rows()
      |> Stream.flat_map(&CSV.parse_string(&1, skip_headers: false))
      |> Stream.map(&narrow_row/1)
      |> Stream.transform(0, &skip_empty_row/2)
      |> take_rows(max_entries)

    {:ok, rows}
  rescue
    error in NimbleCSV.ParseError ->
      {:error, [{"entries", "is not valid CSV: #{Exception.message(error)}"}]}
  catch
    {:refuse, problem} -> {:error, [problem]}
  end

  defp take_rows(rows, :infinity), do: Enum.to_list(rows)
  defp take_rows(rows, max_entries), do: Enum.take(rows, max_entries + 2)

  # The file's rows, the text of each, one at a time.
  #
  # A row runs to the first line break outside quotes: a quoted cell can hold
  # line breaks, and an escaped quote is two quotes. A row longer than
  # `@max_row_bytes` is refused before it is parsed, so one line of commas
  # never becomes millions of cells. Lines between rows with nothing on them
  # but commas, spaces and tabs are rows of empty cells, which a spreadsheet
  # can write thousands of, so they're skipped here rather than each parsed
  # into a row to be skipped.
  #
  # Each row is parsed by itself, rather than the file by
  # `CSV.parse_stream/2`, so that a refusal thrown here isn't replaced by the
  # parser's complaint, as it finishes, about the quote the row left open.
  defp rows(csv) do
    size = byte_size(csv)
    stops = :binary.compile_pattern(["\"", "\n"])

    Stream.unfold(0, fn offset ->
      start = skip_blank_lines(csv, offset)

      if start != size do
        finish = row_end(csv, start, start, stops)
        {binary_part(csv, start, finish - start), finish}
      end
    end)
  end

  # Where the row that starts at `start` ends, reading on from `offset`: after
  # a line break outside quotes, or at the end of the file. A quote that is
  # never closed is left to the parser to refuse.
  defp row_end(csv, start, offset, stops) do
    size = byte_size(csv)

    finish =
      case :binary.match(csv, stops, scope: {offset, size - offset}) do
        {at, 1} when binary_part(csv, at, 1) == "\n" -> {:row, at + 1}
        {at, 1} -> {:quoted, quote_end(csv, at + 1)}
        :nomatch -> {:row, size}
      end

    case finish do
      {_, at} when at - start > @max_row_bytes ->
        throw({:refuse, {"entries", "has a row longer than #{div(@max_row_bytes, 1024)} KB"}})

      {:row, at} ->
        at

      {:quoted, at} ->
        if at == size, do: at, else: row_end(csv, start, at, stops)
    end
  end

  # Just past the quote that closes a quoted cell, or the end of the file.
  defp quote_end(csv, offset) do
    case :binary.match(csv, "\"", scope: {offset, byte_size(csv) - offset}) do
      {at, 1} -> at + 1
      :nomatch -> byte_size(csv)
    end
  end

  # The offset of the first line at or after `offset` with something other
  # than commas, spaces and tabs on it, or the end of the file.
  defp skip_blank_lines(csv, offset),
    do: offset + blank_lines_size(binary_part(csv, offset, byte_size(csv) - offset), 0, 0)

  # How many bytes of blank lines `rest` starts with, `total` being those
  # counted so far and `line` the current line's.
  defp blank_lines_size(<<char, rest::binary>>, total, line) when char in [?,, ?\s, ?\t, ?\r],
    do: blank_lines_size(rest, total, line + 1)

  defp blank_lines_size(<<?\n, rest::binary>>, total, line), do: blank_lines_size(rest, total + line + 1, 0)
  defp blank_lines_size(<<>>, total, line), do: total + line
  defp blank_lines_size(_rest, total, _line), do: total

  # A row without its trailing empty cells, which leaves an empty row as `[]`.
  # One with more cells than a devices CSV has columns is then refused, so
  # it's kept as its count rather than its cells.
  defp narrow_row(row) do
    row = row |> Enum.reverse() |> Enum.drop_while(&(String.trim(&1) == "")) |> Enum.reverse()

    if length(row) > length(@all_columns), do: {:cells, length(row)}, else: row
  end

  # A row of empty cells that `rows/1` couldn't skip, such as one of empty
  # quoted cells, has to be parsed to be skipped, so a file has at most
  # `@max_empty_rows` of them.
  defp skip_empty_row([], empty_rows) when empty_rows < @max_empty_rows, do: {[], empty_rows + 1}

  defp skip_empty_row([], _empty_rows) do
    throw(
      {:refuse,
       {"entries", "has more than #{Number.Delimit.number_to_delimited(@max_empty_rows, precision: 0)} empty rows"}}
    )
  end

  defp skip_empty_row(row, empty_rows), do: {[row], empty_rows}

  defp has_entries([], _max_entries), do: {:error, [{"entries", "must have at least one entry"}]}

  defp has_entries(rows, max_entries) when max_entries != :infinity and length(rows) > max_entries,
    do: {:error, :too_many_entries}

  defp has_entries(_rows, _max_entries), do: :ok

  defp split_header([]), do: {:error, [{"header", "is missing: the first row must name the columns"}]}
  defp split_header([header | rows]), do: {:ok, header, rows}

  defp read_header({:cells, count}) do
    {:error,
     [
       {"header",
        "has #{count} columns, but a devices CSV has at most #{length(@all_columns)}: #{Enum.join(@all_columns, ", ")}"}
     ]}
  end

  defp read_header(header) do
    columns = Enum.map(header, &(&1 |> String.trim() |> String.downcase()))
    unknown = columns |> Enum.reject(&(&1 in @all_columns)) |> Enum.uniq()
    repeated = Enum.uniq(columns -- Enum.uniq(columns))

    cond do
      "" in columns ->
        {:error, [{"header", "has a column with no name"}]}

      unknown != [] ->
        {:error,
         [
           {"header",
            "has columns an import doesn't read: #{Enum.join(unknown, ", ")}. " <>
              "The columns are #{Enum.join(@all_columns, ", ")}"}
         ]}

      repeated != [] ->
        {:error, [{"header", "names #{Enum.join(repeated, ", ")} more than once"}]}

      "identifier" not in columns ->
        {:error, [{"header", "must have an identifier column"}]}

      true ->
        {:ok, columns}
    end
  end

  defp parse_row({:cells, count}, columns) do
    {:error, {nil, "has #{count} cells, but the header has #{length(columns)}"}}
  end

  defp parse_row(row, columns) when length(row) > length(columns) do
    {:error, {nil, "has #{length(row)} cells, but the header has #{length(columns)}"}}
  end

  defp parse_row(row, columns) do
    cells = columns |> Enum.zip(row ++ List.duplicate("", length(columns) - length(row))) |> Map.new()

    with {:ok, identifier} <- identifier(cells["identifier"]),
         {:ok, tags} <- tags(cells["tags"]),
         {:ok, certificates} <- certificates(cells[@certificates_column]) do
      {:ok,
       %{
         device_identifier: identifier,
         description: description(cells["description"]),
         tags: tags,
         certificates: Enum.map(certificates, &{:ok, &1})
       }}
    end
  end

  # Only the first device with an identifier could be created, so a file that
  # repeats one is refused rather than imported with the repeats failing.
  defp refuse_repeated_identifiers(results) do
    results
    |> Enum.with_index()
    |> Enum.map_reduce(%{}, fn
      {{:ok, %{device_identifier: identifier}} = result, index}, seen ->
        case seen do
          %{^identifier => first} ->
            {{:error, {"identifier", "repeats the identifier of entries[#{first}]"}}, seen}

          _ ->
            {result, Map.put(seen, identifier, index)}
        end

      {result, _index}, seen ->
        {result, seen}
    end)
    |> elem(0)
  end

  defp identifier(cell) do
    case String.trim(cell) do
      "" -> {:error, {"identifier", "must not be empty"}}
      identifier -> {:ok, identifier}
    end
  end

  defp description(nil), do: nil
  defp description(""), do: nil
  defp description(description), do: description

  defp tags(nil), do: {:ok, []}

  defp tags(cell) do
    with {:error, message} <- cast_tags(cell) do
      {:error, {"tags", message}}
    end
  end

  @doc """
  Read tags as an import does, from a `tags` cell or the import's `tags` header.

  Takes a comma-separated string or a list. The error's message says what's
  wrong with them, for a problem under `"tags"`.
  """
  @spec cast_tags(String.t() | [String.t()]) :: {:ok, [String.t()]} | {:error, String.t()}
  def cast_tags(tags) do
    case Tag.cast(tags) do
      {:ok, tags} -> {:ok, tags}
      {:error, message: message} -> {:error, message}
      :error -> {:error, "must be comma-separated tags"}
    end
  end

  defp certificates(nil), do: {:ok, []}

  # Every block holds at least one certificate, so a cell with too many
  # blocks is refused before any is decoded, and one with too many in a block
  # before that block's are. Blocks past the first too many aren't read.
  defp certificates(cell) do
    blocks =
      cell
      |> blocks()
      |> Stream.map(&String.trim/1)
      |> Stream.reject(&(&1 == ""))
      |> Enum.take(@max_certificates + 1)

    if length(blocks) > @max_certificates do
      {:error, {@certificates_column, too_many_certificates()}}
    else
      blocks
      |> Enum.reduce_while({:ok, []}, &read_block/2)
      |> case do
        {:ok, certificates} -> {:ok, Enum.reverse(certificates)}
        {:error, message} -> {:error, {@certificates_column, message}}
      end
    end
  end

  # The text between a cell's blank lines, one block at a time. A run of
  # blank lines is one separator, so blank lines alone make no blocks to skip.
  defp blocks(cell) do
    size = byte_size(cell)

    Stream.unfold(0, fn
      offset when offset > size ->
        nil

      offset ->
        case Regex.run(@blank_lines, cell, offset: offset, return: :index) do
          [{at, length}] -> {binary_part(cell, offset, at - offset), at + length}
          nil -> {binary_part(cell, offset, size - offset), size + 1}
        end
    end)
  end

  # Gathers the row's certificates last read first.
  defp read_block(block, {:ok, acc}) do
    case certificate_block(block) do
      {:ok, certificates} ->
        acc = Enum.reverse(certificates, acc)

        if length(acc) > @max_certificates,
          do: {:halt, {:error, too_many_certificates()}},
          else: {:cont, {:ok, acc}}

      {:error, message} ->
        {:halt, {:error, message}}
    end
  end

  defp too_many_certificates(), do: "must have at most #{@max_certificates} certificates"

  # A block may hold more than one certificate: one edited by hand may have
  # several PEM certificates with no blank line between them, and an export
  # from before this module put a JSON record straight after a PEM
  # certificate. So a block is read as its PEM certificates and the text
  # between them, each of which must be a JSON record, so that nothing in it
  # is skipped without a problem. Too many pieces are refused before any is
  # decoded.
  defp certificate_block(block) do
    pieces =
      @pem_certificate
      |> Regex.split(block, include_captures: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    if length(pieces) > @max_certificates do
      {:error, too_many_certificates()}
    else
      pieces
      |> Enum.reduce_while({:ok, []}, fn piece, {:ok, acc} ->
        case certificate_piece(piece) do
          {:ok, certificate} -> {:cont, {:ok, [certificate | acc]}}
          {:error, message} -> {:halt, {:error, message}}
        end
      end)
      |> case do
        {:ok, certificates} -> {:ok, Enum.reverse(certificates)}
        error -> error
      end
    end
  end

  defp certificate_piece("-----BEGIN CERTIFICATE-----" <> _ = pem) do
    with [der] <- pem_certificates(pem),
         {:ok, certificate} <- X509.Certificate.from_der(der) do
      pem_certificate(certificate)
    else
      _ -> {:error, "has a PEM certificate that isn't valid X.509"}
    end
  end

  defp certificate_piece("{" <> _ = json) do
    with {:ok, %{} = attrs} <- Jason.decode(json),
         {:ok, serial} <- record_string(attrs, "serial"),
         {:ok, aki} <- record_hex(attrs, "aki"),
         {:ok, ski} <- record_optional_hex(attrs, "ski"),
         {:ok, not_before} <- record_datetime(attrs, "not_before"),
         {:ok, not_after} <- record_datetime(attrs, "not_after") do
      # `from_json` lets the record be saved without a DER, as the one it was
      # exported from was. See `NervesHub.Devices.DeviceCertificate`.
      {:ok, %{serial: serial, aki: aki, ski: ski, not_before: not_before, not_after: not_after, from_json: true}}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, "has a certificate record that isn't a JSON object"}
    end
  end

  defp certificate_piece(_text),
    do: {:error, "has text that is neither a PEM certificate nor a JSON certificate record"}

  # A device certificate is saved under the CA that signed it, found by its
  # authority key identifier, so one without can't be saved.
  defp pem_certificate(certificate) do
    if Certificate.get_aki(certificate) do
      {:ok, certificate}
    else
      {:error, "has a PEM certificate without an authority key identifier, which a device certificate needs"}
    end
  end

  # `:public_key.pem_decode/1` raises on armour or base64 it can't read, an
  # unterminated block raising `FunctionClauseError`.
  defp pem_certificates(pem) do
    for {:Certificate, der, :not_encrypted} <- :public_key.pem_decode(pem), do: der
  rescue
    _ in [ArgumentError, ErlangError, FunctionClauseError, MatchError] -> []
  end

  defp record_string(attrs, key) do
    case attrs[key] do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, "has a certificate record without #{key}"}
    end
  end

  defp record_hex(attrs, key) do
    with {:ok, value} <- record_string(attrs, key) do
      case Base.decode16(value, case: :mixed) do
        {:ok, decoded} -> {:ok, decoded}
        :error -> {:error, "has a certificate record whose #{key} isn't hex"}
      end
    end
  end

  defp record_optional_hex(attrs, key) do
    if attrs[key] in [nil, ""], do: {:ok, nil}, else: record_hex(attrs, key)
  end

  defp record_datetime(attrs, key) do
    with {:ok, value} <- record_string(attrs, key) do
      case DateTime.from_iso8601(value) do
        {:ok, datetime, _offset} -> {:ok, datetime}
        {:error, _} -> {:error, "has a certificate record whose #{key} isn't an ISO 8601 time"}
      end
    end
  end
end
