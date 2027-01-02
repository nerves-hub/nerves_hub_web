defmodule NervesHub.Extensions.FileUploads do
  @moduledoc """
  Files a device sends: logs, crash dumps, photos, anything.

      device -> server   file_uploads:request   %{"ref" => "..", "name" => "app.log", "size" => 48213,
                                                  "sha256" => "..", ..}
      server -> device   file_uploads:upload    %{"ref" => "..", "file_id" => "..", "url" => "..", ..}
      device -> server   file_uploads:uploaded  %{"file_id" => ".."}
      server -> device   file_uploads:stored    %{"ref" => "..", "file_id" => ".."}
      server -> device   file_uploads:refused   %{"ref" => "..", "reason" => "too_large", ..}

  The file itself goes over HTTP, straight to storage. docs/device_files.md is
  the contract for client authors, and `NervesHub.DeviceFiles` decides each
  answer.

  Attaching sends nothing in either direction: a device with no files to send
  says nothing.

  ## Answers that come later

  Some answers need storage to be asked first, which a job does
  (`NervesHub.Workers.CheckDeviceFile`). It sends the answer here, as
  `{:answer, event, payload}`, already as the device will read it, since it may
  come from a node on another release.

  ## Rate limit

  A message a second, with a burst of 30, counted before the database is read. A
  device over it is told so, with when to try again.
  """

  @behaviour NervesHub.Extensions

  alias NervesHub.DeviceFiles
  alias NervesHub.DeviceFiles.DeviceFile
  alias NervesHub.DeviceFiles.Request
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.RateLimit.FileUploads, as: RateLimit

  require Logger

  @tokens_per_sec 1
  @max_capacity 30

  @doc "How many messages a device can send at once, before it's held to one a second."
  def max_burst(), do: @max_capacity

  @impl NervesHub.Extensions
  def description() do
    """
    Files the device sends by itself, such as logs, crash dumps and images.
    """
  end

  # Off until whoever runs the instance has checked its storage enforces what
  # an upload is signed for.
  @impl NervesHub.Extensions
  def enabled?(), do: Application.get_env(:nerves_hub, :device_files_enabled, false)

  @impl NervesHub.Extensions
  def attach(state), do: {state, []}

  @impl NervesHub.Extensions
  def detach(state), do: {state, []}

  @impl NervesHub.Extensions
  def handle_in(event, payload, state) when event in ["request", "uploaded"] do
    answer =
      case hit(state.device_info) do
        :ok -> ask(event, state.device_info.device_id, payload)
        {:error, retry_after} -> {:refused, rate_limited(payload, retry_after)}
      end

    {state, pushes(answer)}
  end

  # Something the contract doesn't have. Worth a log line and not worth a crash.
  def handle_in(event, payload, state) do
    Logger.warning(
      "device #{state.device_info.device_id} sent file_uploads #{event}, which the contract doesn't define: #{inspect(payload, limit: 5)}"
    )

    {state, []}
  end

  @impl NervesHub.Extensions
  def handle_info({:answer, event, payload}, state), do: {state, [{:push, event, payload}]}
  def handle_info(_msg, state), do: {state, []}

  defp ask("request", device_id, payload), do: DeviceFiles.request(device_id, payload)
  defp ask("uploaded", device_id, payload), do: DeviceFiles.uploaded(device_id, payload)

  defp pushes(answer) do
    case frame(answer) do
      {event, payload} -> [{:push, event, payload}]
      nil -> []
    end
  end

  @doc "An answer as the device is sent it, or `nil` when there's nothing to send."
  @spec frame(DeviceFiles.answer()) :: {event :: String.t(), payload :: map()} | nil
  def frame({:upload, %DeviceFile{} = file, %{url: url, headers: headers}, expires_in}) do
    {"file_uploads:upload",
     %{
       "ref" => file.ref,
       "file_id" => file.id,
       "method" => "PUT",
       # Data History drops the query string, which holds the signature, from a
       # field with this name.
       "url" => url,
       "headers" => headers,
       "expires_in" => expires_in
     }}
  end

  def frame({:stored, %DeviceFile{} = file}), do: {"file_uploads:stored", %{"ref" => file.ref, "file_id" => file.id}}

  def frame({:refused, %{reason: reason} = refusal}) do
    payload = Map.new(refusal, fn {field, value} -> {to_string(field), value} end)
    {"file_uploads:refused", %{payload | "reason" => to_string(reason)}}
  end

  def frame(answer) when answer in [:checking, :none], do: nil

  defp rate_limited(payload, retry_after) do
    refusal = %{reason: :rate_limited, retry_after: retry_after}

    # `file_uploads:uploaded` names the file by its id.
    with {:error, :invalid} <- Request.ref(payload),
         %{"file_id" => file_id} <- payload,
         {:ok, file_id} <- Ecto.UUID.cast(file_id) do
      Map.put(refusal, :file_id, file_id)
    else
      {:ok, ref} -> Map.put(refusal, :ref, ref)
      _unreadable -> refusal
    end
  end

  # How many seconds until the device's next message would be read, when this
  # one isn't.
  @spec hit(DeviceInfo.t()) :: :ok | {:error, retry_after :: pos_integer()}
  defp hit(%DeviceInfo{device_id: device_id}) do
    case RateLimit.hit("file_uploads_device_#{device_id}", @tokens_per_sec, @max_capacity, 1) do
      {:allow, _count} -> :ok
      {:deny, milliseconds} -> {:error, max(ceil(milliseconds / 1000), 1)}
    end
  end
end
