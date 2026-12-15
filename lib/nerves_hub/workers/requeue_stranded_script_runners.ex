defmodule NervesHub.Workers.RequeueStrandedScriptRunners do
  @moduledoc """
  Cron: gives a new dispatch job to any unfinished run whose dispatcher was
  discarded. See `NervesHub.ScriptRunners.requeue_stranded_runs/0`.
  """

  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 5,
    unique: [states: [:available, :scheduled, :executing, :suspended, :retryable]]

  alias NervesHub.ScriptRunners

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    case ScriptRunners.requeue_stranded_runs() do
      0 ->
        :ok

      count ->
        # Not expected in normal operation, so worth logging.
        Logger.info("Requeued #{count} stranded script #{runs(count)}")

        :ok
    end
  end

  defp runs(1), do: "run"
  defp runs(_many), do: "runs"
end
