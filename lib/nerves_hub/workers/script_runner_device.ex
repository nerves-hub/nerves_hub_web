defmodule NervesHub.Workers.ScriptRunnerDevice do
  @moduledoc """
  Runs a run's script on one device and records the outcome on its row.

  `NervesHub.Workers.ScriptRunnerDispatch` decides how many of these exist, so
  there is no budget to track here. One job per device means a device that never
  answers costs only itself.
  """

  use Oban.Worker,
    queue: :script_runners,
    # Never resend a script without being asked; every outcome is recorded instead.
    max_attempts: 1

  alias NervesHub.ScriptRunners
  alias NervesHub.Scripts.Runner

  @timeout to_timeout(second: 30)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"script_runner_id" => runner_id, "device_id" => device_id}}) do
    Logger.metadata(script_runner_id: runner_id, device_id: device_id)

    # Not in the job args; see `ScriptRunners.script_text/1`.
    case ScriptRunners.script_text(runner_id) do
      nil -> {:cancel, "script runner #{runner_id} no longer exists"}
      text -> run_if_connected(runner_id, device_id, text)
    end
  end

  # The dispatcher checked at claim time; the device may have dropped off, or
  # moved product, while its job waited in the queue.
  defp run_if_connected(runner_id, device_id, text) do
    case ScriptRunners.sendable_device_ids(runner_id, [device_id]) do
      [^device_id] -> run(runner_id, device_id, text)
      [] -> record(runner_id, device_id, :offline, nil)
    end
  end

  # Marked sent first: if this job then dies, the row becomes `:abandoned`
  # instead of being sent again. `0` means the run was deleted, so send nothing.
  defp run(runner_id, device_id, text) do
    case ScriptRunners.mark_sent(runner_id, device_id) do
      0 -> {:cancel, "script runner #{runner_id} no longer has device #{device_id}"}
      _marked -> send_script(runner_id, device_id, text)
    end
  end

  defp send_script(runner_id, device_id, text) do
    # `Runner.send/3` only reads `id`.
    %{id: device_id}
    |> Runner.send(%{text: text}, timeout: @timeout, console_fallback?: false)
    |> classify()
    |> then(fn {status, output} -> record(runner_id, device_id, status, output) end)
  end

  defp record(runner_id, device_id, status, output) do
    _ = ScriptRunners.record_device_result(runner_id, device_id, status, output)

    :telemetry.execute([:nerves_hub, :script_runners, :device], %{count: 1}, %{status: status})

    :ok = ScriptRunners.broadcast_progress(runner_id, :device_finished, %{device_id: device_id, status: status})

    :ok
  end

  defp classify({:ok, output}), do: {:completed, output}

  # A client too old to run scripts. No console fallback for bulk runs.
  defp classify({:error, :unsupported}), do: {:unsupported, nil}

  # `Runner.send/3`'s only binary error today is its own timeout ("device did not
  # respond in N milliseconds"), so the `:failed` branch is defensive. No
  # catch-all: an unexpected result crashes, and the row ends `:abandoned`.
  defp classify({:error, message}) when is_binary(message) do
    if String.contains?(message, "did not respond") do
      {:timed_out, nil}
    else
      {:failed, message}
    end
  end
end
