defmodule NervesHub.ScriptRunners.PubSub do
  @moduledoc """
  A run's progress events, on `:group` rather than `Phoenix.PubSub`.

  A run publishes once per device, and usually no one is watching.
  `Phoenix.PubSub` would send every message to every node regardless;
  `Group.dispatch/3` sends only to nodes with a subscriber. See
  `docs/cross_node_messaging.md`.

  Messages are bare `{:script_runner, event, payload}` tuples.
  """

  @group NervesHub.Group

  @doc """
  Subscribe the calling process to a run's events, until it exits.
  """
  @spec subscribe(integer()) :: :ok
  def subscribe(runner_id) do
    :ok = Group.join(@group, key(runner_id), %{})
  end

  @doc """
  Send an event to a run's subscribers. `:ok` even with none.
  """
  @spec broadcast(integer(), atom(), map()) :: :ok
  def broadcast(runner_id, event, payload) do
    message = {:script_runner, event, Map.put(payload, :script_runner_id, runner_id)}

    Group.dispatch(@group, key(runner_id), message)
  end

  # "/" is Group's hierarchy separator.
  defp key(runner_id), do: "script_runner/#{runner_id}"
end
