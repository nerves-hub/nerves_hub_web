defmodule NervesHub.Devices.BulkImport do
  @moduledoc """
  Reads the device manifests `POST .../devices/import` accepts, without raising.

  There are two formats:

    * `microchip_trust_and_go` - a Microchip Trust&Go manifest, as JSON
    * `csv` - the devices CSV a product's devices export as. See
      `NervesHub.Devices.DeviceCSV`.

  A problem with the whole manifest (an unknown format, a body that isn't a
  non-empty list, more than `max_entries/0` entries, a CSV header naming a
  column the import doesn't read) fails the manifest. A problem with one
  entry fails only that entry, so the caller can refuse the manifest, or
  count the entry as failed and carry on. Each problem is a `{path, message}`
  pair naming where it is, such as `"format"`, `"entries"`, `"header"` or
  `"entries[3].payload"`, counting entries from 0 (a CSV's first entry is the
  row after its header). A Trust&Go certificate that decodes but isn't valid
  X.509 is not a parse problem: its entry comes back with an `{:error, _}`
  certificate and fails when the device is created.
  """

  alias NervesHub.Devices.DeviceCSV

  @default_format "microchip_trust_and_go"
  @csv_format "csv"
  @formats [@default_format, @csv_format]

  # The most a devices CSV may be, from the API or the web UI.
  @max_csv_bytes 32_000_000

  # A devices CSV of short rows fits millions in `@max_csv_bytes`, and every
  # entry is held in memory until its device is created, so a manifest with
  # more is refused. A product with more devices imports its export in
  # several files.
  @max_entries 10_000

  @type problem :: {path :: String.t(), message :: String.t()}

  @typedoc """
  A device to create: its identifier, description and tags, and the
  certificates to save on it, each of which fails the device when it is an
  error.
  """
  @type entry :: %{
          device_identifier: String.t(),
          description: String.t() | nil,
          tags: [String.t()],
          certificates: [{:ok, DeviceCSV.certificate()} | {:error, term()}]
        }
  @type entry_result :: {:ok, entry()} | {:error, problem()}

  @doc "The format a manifest is read as when the request doesn't name one."
  @spec default_format() :: String.t()
  def default_format(), do: @default_format

  @doc "The manifest formats NervesHub can read."
  @spec formats() :: [String.t()]
  def formats(), do: @formats

  @doc "The format of the devices CSV, which a product's devices export as."
  @spec csv_format() :: String.t()
  def csv_format(), do: @csv_format

  @doc "The most entries a manifest may have."
  @spec max_entries() :: 10_000
  def max_entries(), do: @max_entries

  @doc "The most bytes a devices CSV may have."
  @spec max_csv_bytes() :: 32_000_000
  def max_csv_bytes(), do: @max_csv_bytes

  @doc """
  Parse a manifest given as the file's contents: CSV for the `csv` format,
  JSON for the others. See `parse/2`.
  """
  @spec parse_file(String.t() | nil, binary()) :: {:ok, [entry_result()]} | {:error, [problem()]}
  def parse_file(format, _payload) when format not in @formats, do: parse(format, nil)

  def parse_file(@csv_format, csv) when is_binary(csv), do: parse(@csv_format, csv)

  def parse_file(format, json_payload) when is_binary(json_payload) do
    case JSON.decode(json_payload) do
      {:ok, entries} -> parse(format, entries)
      {:error, _} -> {:error, [{"entries", "must be a JSON array of manifest entries"}]}
    end
  end

  @doc """
  Parse a manifest: the CSV's text for the `csv` format, or a manifest already
  decoded from JSON for the others.

  Returns `{:ok, results}` with one result per entry, in order, or
  `{:error, problems}` when the manifest can't be read at all.
  """
  @spec parse(String.t() | nil, term()) :: {:ok, [entry_result()]} | {:error, [problem()]}
  def parse(format, _entries) when format not in @formats do
    {:error, [{"format", "must be one of: #{Enum.join(@formats, ", ")}"}]}
  end

  def parse(@csv_format, csv) when is_binary(csv) do
    case DeviceCSV.parse(csv, max_entries: @max_entries) do
      {:ok, results} -> {:ok, number_entries(results)}
      {:error, :too_many_entries} -> {:error, [too_many_entries()]}
      {:error, problems} -> {:error, problems}
    end
  end

  def parse(@csv_format, _entries) do
    {:error, [{"entries", "must be the devices CSV, sent as Content-Type: text/csv"}]}
  end

  def parse(_format, []) do
    {:error, [{"entries", "must have at least one entry"}]}
  end

  def parse(format, entries) when is_list(entries) do
    if length(entries) > @max_entries do
      {:error, [too_many_entries()]}
    else
      {:ok, entries |> Enum.map(&parse_entry(format, &1)) |> number_entries()}
    end
  end

  def parse(_format, _entries) do
    {:error, [{"entries", "must be a JSON array of manifest entries"}]}
  end

  defp number_entries(results) do
    results
    |> Enum.with_index()
    |> Enum.map(fn
      {{:ok, entry}, _index} -> {:ok, entry}
      {{:error, {path, message}}, index} -> {:error, {entry_path(index, path), message}}
    end)
  end

  @doc """
  Parse a manifest, refusing it if any entry can't be read.

  Returns the entries when every one of them can be read, or every problem
  found, so a client can fix them all at once.
  """
  @spec validate(String.t() | nil, term()) :: {:ok, [entry()]} | {:error, [problem()]}
  def validate(format, entries) do
    parsed = if is_binary(entries), do: parse_file(format, entries), else: parse(format, entries)

    with {:ok, results} <- parsed do
      case Enum.split_with(results, &match?({:ok, _}, &1)) do
        {ok, []} -> {:ok, Enum.map(ok, fn {:ok, entry} -> entry end)}
        {_ok, errors} -> {:error, Enum.map(errors, fn {:error, problem} -> problem end)}
      end
    end
  end

  defp too_many_entries() do
    {"entries",
     "must have at most #{Number.Delimit.number_to_delimited(@max_entries, precision: 0)} entries. " <>
       "Split it into smaller ones and import each"}
  end

  defp entry_path(index, nil), do: "entries[#{index}]"
  defp entry_path(index, path), do: "entries[#{index}].#{path}"

  defp parse_entry("microchip_trust_and_go", entry) do
    with {:ok, identifier} <- tng_identifier(entry),
         {:ok, payload} <- tng_payload(entry),
         {:ok, der} <- tng_certificate(payload) do
      {:ok,
       %{device_identifier: identifier, description: nil, tags: [], certificates: [X509.Certificate.from_der(der)]}}
    end
  end

  defp tng_identifier(%{"header" => %{"uniqueId" => id}}) when is_binary(id) and id != "", do: {:ok, id}
  defp tng_identifier(%{"header" => %{}}), do: {:error, {"header.uniqueId", "must be a non-empty string"}}
  defp tng_identifier(%{"header" => _}), do: {:error, {"header", "must be an object"}}
  defp tng_identifier(%{}), do: {:error, {"header", "is required"}}
  defp tng_identifier(_), do: {:error, {nil, "must be an object"}}

  defp tng_payload(%{"payload" => payload}) when is_binary(payload) do
    with {:decode, {:ok, json}} <- {:decode, Base.decode64(payload, padding: false)},
         {:ok, %{} = decoded} <- JSON.decode(json) do
      {:ok, decoded}
    else
      {:decode, :error} -> {:error, {"payload", "is not valid base64"}}
      _ -> {:error, {"payload", "does not decode to a JSON object"}}
    end
  end

  defp tng_payload(%{"payload" => _}), do: {:error, {"payload", "must be a string"}}
  defp tng_payload(_), do: {:error, {"payload", "is required"}}

  defp tng_certificate(%{"publicKeySet" => %{"keys" => keys}}) when is_list(keys) do
    case Enum.find(keys, &(is_map(&1) and Map.has_key?(&1, "x5c"))) do
      %{"x5c" => [cert | _]} when is_binary(cert) ->
        case Base.decode64(cert, padding: false) do
          {:ok, der} -> {:ok, der}
          :error -> {:error, {"payload.publicKeySet.keys.x5c[0]", "is not valid base64"}}
        end

      %{"x5c" => _} ->
        {:error, {"payload.publicKeySet.keys.x5c", "must be a non-empty list of base64-encoded certificates"}}

      nil ->
        {:error, {"payload.publicKeySet.keys", "has no key with an x5c certificate chain"}}
    end
  end

  defp tng_certificate(_), do: {:error, {"payload.publicKeySet.keys", "must be a list"}}
end
