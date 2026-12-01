defmodule NervesHub.Workers.BackfillUpdateAttempts do
  @moduledoc """
  Fills in the update history `device_update_attempts` doesn't have: the
  product of each attempt a node on an earlier release made, and the outcomes
  ClickHouse kept from before the table did. See
  `NervesHub.Devices.UpdateHistoryBackfill`.

  Not scheduled. Run it once every node runs the release that added
  `device_update_attempts.product_id`:

      NervesHub.Workers.BackfillUpdateAttempts.new(%{}) |> Oban.insert()

  It copies what ClickHouse has from the last `UPDATE_ATTEMPTS_DAYS_TO_KEEP`
  days (older attempts would be deleted at once) until the table began
  keeping attempts. `"before"`, an ISO 8601 time, copies until then instead,
  but never past when the table began keeping them: after that it has every
  outcome ClickHouse does. Running it again copies nothing twice.
  """

  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 3,
    unique: [states: [:available, :scheduled, :executing, :retryable]]

  alias NervesHub.Devices.UpdateHistoryBackfill

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    filled = UpdateHistoryBackfill.fill_products()

    copied =
      with true <- Application.get_env(:nerves_hub, :analytics_enabled, false),
           %DateTime{} = before <- before(args) do
        since = DateTime.add(DateTime.utc_now(), -days_to_keep(), :day)
        UpdateHistoryBackfill.copy_from_clickhouse(since, before)
      else
        _ -> 0
      end

    Logger.info("Backfilled update attempts: #{filled} given a product, #{copied} copied from ClickHouse")

    :ok
  end

  defp before(%{"before" => before}) do
    {:ok, before, _offset} = DateTime.from_iso8601(before)

    case UpdateHistoryBackfill.kept_since() do
      nil -> before
      kept_since -> Enum.min([before, kept_since], DateTime)
    end
  end

  defp before(_args), do: UpdateHistoryBackfill.kept_since()

  defp days_to_keep(), do: Application.get_env(:nerves_hub, :update_attempts_days_to_keep, 365)
end
