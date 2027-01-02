defmodule NervesHubWeb.Components.DeviceFiles do
  @moduledoc """
  How a device's files are written wherever they show: the device page's Files
  tab and the product settings.

  Sizes are in decimal units, as the limits on them are: a 100 MB limit is
  100,000,000 bytes.
  """

  alias NervesHub.DeviceFiles.DeviceFile

  # The images a browser can only ever draw. SVG isn't one: it can hold a script.
  @image_types ["image/png", "image/jpeg", "image/gif", "image/webp"]

  @doc ~s(A size in bytes, as "96 KB", "18.4 MB" or "3.1 GB".)
  @spec size(non_neg_integer()) :: String.t()
  def size(bytes) when bytes < 1000, do: "#{bytes} B"
  # The next unit from where this one would round up to a thousand.
  def size(bytes) when bytes < 999_500, do: "#{round(bytes / 1000)} KB"
  def size(bytes) when bytes < 999_950_000, do: "#{decimal(bytes / 1_000_000)} MB"
  def size(bytes) when bytes < 999_950_000_000, do: "#{decimal(bytes / 1_000_000_000)} GB"
  def size(bytes), do: "#{decimal(bytes / 1_000_000_000_000)} TB"

  @doc ~s(A limit in bytes, which people set in whole units: "100 MB" rather than "100.0 MB".)
  @spec limit(non_neg_integer()) :: String.t()
  def limit(bytes), do: bytes |> size() |> String.replace(".0 ", " ")

  @doc ~s("1 day", "30 days".)
  @spec days(pos_integer()) :: String.t()
  def days(1), do: "1 day"
  def days(days), do: "#{days} days"

  @doc "Whether the file is an image the page can show."
  @spec image?(DeviceFile.t()) :: boolean()
  def image?(%DeviceFile{content_type: content_type}), do: media_type(content_type) in @image_types

  @labels %{
    "application/gzip" => "Gzip archive",
    "application/json" => "JSON",
    "application/octet-stream" => "Binary file",
    "application/pdf" => "PDF",
    "application/vnd.tcpdump.pcap" => "Packet capture",
    "application/x-gzip" => "Gzip archive",
    "application/x-tar" => "Tar archive",
    "application/xml" => "XML",
    "application/zip" => "Zip archive",
    "application/zstd" => "Zstandard archive",
    "audio/mpeg" => "MP3 audio",
    "audio/wav" => "WAV audio",
    "image/gif" => "GIF image",
    "image/jpeg" => "JPEG image",
    "image/png" => "PNG image",
    "image/svg+xml" => "SVG image",
    "image/webp" => "WebP image",
    "text/csv" => "CSV",
    "text/html" => "HTML",
    "text/plain" => "Plain text",
    "video/mp4" => "MP4 video",
    "video/quicktime" => "QuickTime video",
    "video/webm" => "WebM video"
  }

  @doc """
  What kind of file the device said it is, in words where it's a common kind and
  as the device wrote it otherwise.
  """
  @spec type_label(DeviceFile.t()) :: String.t()
  def type_label(%DeviceFile{content_type: nil}), do: "Type not given"
  def type_label(%DeviceFile{content_type: content_type}), do: @labels[media_type(content_type)] || content_type

  @archives ~w(application/gzip application/x-gzip application/x-tar application/zip application/zstd)

  @doc "The icon for the kind of file it is. Whole class names, so Tailwind finds them."
  @spec icon(DeviceFile.t()) :: String.t()
  def icon(%DeviceFile{ref: nil}), do: "lucide-files"

  def icon(%DeviceFile{content_type: content_type}) do
    case media_type(content_type) do
      type when type in @archives -> "lucide-file-archive"
      "application/json" -> "lucide-file-text"
      "application/xml" -> "lucide-file-text"
      "text/" <> _rest -> "lucide-file-text"
      "image/" <> _rest -> "lucide-image"
      "video/" <> _rest -> "lucide-film"
      "audio/" <> _rest -> "lucide-file-music"
      _other -> "lucide-file"
    end
  end

  @doc "Why a file failed or was refused, in a line, or `nil` for any other."
  @spec why(DeviceFile.t()) :: String.t() | nil
  def why(%DeviceFile{reason: :not_received}), do: "The file never arrived. The device can send it again."

  def why(%DeviceFile{reason: :size_mismatch}),
    do: "The wrong size arrived, so it wasn't kept. The device can send it again."

  def why(%DeviceFile{reason: :too_large, limit: limit}), do: "Over the #{limit(limit)} limit for one file"

  def why(%DeviceFile{reason: :daily_limit, limit: 1}), do: "This device has already sent its 1 file for the day"

  def why(%DeviceFile{reason: :daily_limit, limit: limit}),
    do: "This device has already sent its #{limit} files for the day"

  def why(%DeviceFile{reason: :storage_full}), do: "The organization has no file storage left"
  def why(%DeviceFile{reason: nil}), do: nil

  # Without its parameters, such as `; charset=utf-8`.
  defp media_type(nil), do: nil
  defp media_type(content_type), do: content_type |> String.split(";") |> hd() |> String.trim() |> String.downcase()

  defp decimal(number), do: :erlang.float_to_binary(number, decimals: 1)
end
