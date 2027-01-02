defmodule NervesHub.Workers.CheckDeviceFile do
  @moduledoc """
  Asks storage whether it has a device's file, then answers the device.

  Storage is a network request away, so it isn't asked while the device's message
  is being handled. `asked` says what the device sent: `request`, which is
  answered with another URL when the file isn't there, or `uploaded`, which is
  told so.

  A device that hears nothing asks again, so a storage that doesn't answer isn't
  retried here.
  """
  use Oban.Worker,
    queue: :device_files,
    max_attempts: 1,
    unique: [period: :infinity, keys: [:file_id, :asked], states: [:available, :scheduled]]

  alias NervesHub.DeviceFiles
  alias NervesHub.Extensions.FileUploads
  alias NervesHub.Extensions.PubSub

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"device_id" => device_id, "file_id" => file_id, "asked" => asked}}) do
    case DeviceFiles.check(device_id, file_id, String.to_existing_atom(asked)) do
      {:error, reason} ->
        Logger.warning("Couldn't ask storage about device file #{file_id}: #{inspect(reason)}")
        {:cancel, "storage didn't answer"}

      answer ->
        with {event, payload} <- FileUploads.frame(answer) do
          PubSub.send_to_extension(device_id, :file_uploads, {:answer, event, payload})
        end

        :ok
    end
  end
end
