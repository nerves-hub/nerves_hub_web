defmodule NervesHub.Support.Queries do
  @moduledoc """
  Captures the SQL that test code sends through `NervesHub.Repo`, to check
  how many queries something takes or what they say.

  Only queries sent from the calling process are captured. The telemetry
  handler runs in whichever process sends a query, so an async test running
  at the same time doesn't add its own, and neither does a task the code
  under test starts.
  """

  @doc "What `fun` returns, and the SQL of each query it sent, in order."
  @spec capture((-> result)) :: {result, [String.t()]} when result: term()
  def capture(fun) do
    handler_id = "queries-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(handler_id, [:nerves_hub, :repo, :query], &__MODULE__.handle_query/4, %{
        id: handler_id,
        pid: self()
      })

    try do
      result = fun.()
      {result, collect(handler_id)}
    after
      :telemetry.detach(handler_id)
    end
  end

  @doc "The SQL of each query `fun` sent, in order."
  @spec sent((-> term())) :: [String.t()]
  def sent(fun), do: fun |> capture() |> elem(1)

  @doc false
  def handle_query(_event, _measurements, %{query: query}, %{id: id, pid: pid}) do
    if self() == pid, do: send(pid, {id, query})
  end

  defp collect(handler_id) do
    receive do
      {^handler_id, query} -> [query | collect(handler_id)]
    after
      0 -> []
    end
  end
end
