defmodule NervesHubWeb.Plugs.ConfigureUploads do
  @moduledoc """
  Serves firmware and archives from local disk, to anyone who has the address.

  Both folders can be the same one, `FIRMWARE_UPLOAD_PATH`, which also holds the
  files only a signed URL may reach (`NervesHub.Uploads.File.signed_only?/1`).
  Those are refused at either address, as though they weren't there.
  """
  use NervesHubWeb, :plug

  alias NervesHub.Uploads.File, as: LocalUploads
  alias NervesHubWeb.Plugs.FileUpload
  alias NervesHubWeb.Plugs.StaticUploads

  @mounts [NervesHub.Firmwares.Upload.File, LocalUploads]

  def init(_opts), do: []

  def call(conn, _opts) do
    cond do
      not local_uploads?() -> conn
      signed_only?(conn.path_info) -> conn |> send_resp(404, "Not found") |> halt()
      true -> conn |> FileUpload.call([]) |> StaticUploads.call([])
    end
  end

  # `Plug.Static` decodes each part of the path before looking on disk, so this
  # does too.
  defp signed_only?([mount, folder | _rest]) do
    Enum.any?(@mounts, &(Application.get_env(:nerves_hub, &1, [])[:public_path] == "/" <> mount)) and
      LocalUploads.signed_only?(decode(folder))
  end

  defp signed_only?(_path_info), do: false

  # Something that can't be decoded is left for `Plug.Static` to refuse.
  defp decode(folder) do
    URI.decode(folder)
  rescue
    ArgumentError -> folder
  end

  defp local_uploads?() do
    Application.get_env(:nerves_hub, :firmware_upload) == NervesHub.Firmwares.Upload.File
  end
end
