defmodule NervesHub.ScriptRunners.ScriptRunnerFiltering do
  @moduledoc """
  Encapsulates all script runner filtering and sorting logic
  """
  import Ecto.Query

  alias NervesHub.ScriptRunners.ScriptRunnerDevice

  @spec build_filters(Ecto.Query.t(), %{optional(atom) => String.t()}) :: Ecto.Query.t()
  def build_filters(query, filters) do
    Enum.reduce(filters, query, fn {key, value}, query ->
      filter(query, filters, key, value)
    end)
  end

  @spec filter(Ecto.Query.t(), %{optional(atom) => String.t()}, atom, String.t()) ::
          Ecto.Query.t()
  def filter(query, filters, key, value)

  # Filter values are empty strings as default,
  # they should be ignored.
  def filter(query, _filters, _key, "") do
    query
  end

  def filter(query, _filters, :search, value) do
    search_term = "%#{value}%"

    where(query, [sr], ilike(sr.name, ^search_term))
  end

  # The listing's outcome chips. "problems" cuts across the other two: a run
  # still going can already have devices that timed out, and that is worth
  # finding before it finishes. "completed" is the runs that finished with no
  # problems at all.
  def filter(query, _filters, :outcome, "running") do
    where(query, [sr], sr.status in [:pending, :running])
  end

  def filter(query, _filters, :outcome, "problems") do
    where(query, [sr], exists(problem_devices()))
  end

  def filter(query, _filters, :outcome, "completed") do
    where(query, [sr], sr.status == :completed and not exists(problem_devices()))
  end

  # Ignore any undefined filter.
  # This will prevent error 500 responses on deprecated saved bookmarks etc.
  def filter(query, _filters, _key, _value) do
    query
  end

  @doc """
  A correlated subquery for the devices of the run in the outer query, aliased
  `:script_runner`, that finished at one of
  `NervesHub.ScriptRunners.ScriptRunnerDevice.problem_statuses/0`.

  Served by the `(script_runner_id, status, id)` index on
  `script_runner_devices`.
  """
  @spec problem_devices() :: Ecto.Query.t()
  def problem_devices() do
    from(srd in ScriptRunnerDevice,
      where: srd.script_runner_id == parent_as(:script_runner).id,
      where: srd.status in ^ScriptRunnerDevice.problem_statuses(),
      select: 1
    )
  end

  @spec sort(Ecto.Query.t(), {atom(), atom()}) :: Ecto.Query.t()
  def sort(query, sort), do: order_by(query, ^sort)
end
