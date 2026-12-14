defmodule NervesHub.Workers.ExpireScriptRunnerOutput do
  @moduledoc """
  Cron: clears script run output older than `SCRIPT_RUNNER_OUTPUT_DAYS_TO_RETAIN`
  days, at most `SCRIPT_RUNNER_OUTPUT_EXPIRE_ROW_LIMIT` rows per pass. See
  `NervesHub.ScriptRunners.expire_output/2`.
  """

  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 5,
    unique: [states: [:available, :scheduled, :executing, :retryable]]

  alias NervesHub.ScriptRunners

  @default_days_to_retain 3
  @default_limit 100_000

  @impl Oban.Worker
  def perform(_job) do
    days = Application.get_env(:nerves_hub, :script_runner_output_days_to_retain, @default_days_to_retain)
    limit = Application.get_env(:nerves_hub, :script_runner_output_expire_row_limit, @default_limit)

    _ = ScriptRunners.expire_output(to_timeout(day: days), limit)

    :ok
  end
end
