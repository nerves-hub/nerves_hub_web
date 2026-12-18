defmodule NervesHub.ManagedDeployments.WorkflowValidator do
  @moduledoc """
  Checks an uploaded workflow definition against the JSON schema.

  Definitions are written by hand, so the useful thing is to say what is wrong
  and where, the way a CI config would. Errors read as
  `steps/1/concurrent_updates: Type mismatch. Expected Integer but got String.`

  The schema is read at compile time. It sits next to this module rather than in
  `priv/`, and only compiled files travel into a release, so reading it at
  runtime would work in development and fail once deployed.
  """

  @schema_path Path.join(__DIR__, "workflow-definition.schema.json")
  @external_resource @schema_path

  @schema @schema_path |> File.read!() |> JSON.decode!() |> ExJsonSchema.Schema.resolve()

  @doc """
  Validate a decoded workflow definition.

  Returns every problem rather than the first, so a definition can be fixed in
  one pass.

  Beyond the schema, a `monitor` step needs `duration_minutes`, and an
  `update_devices` step before it: it watches the devices earlier steps
  updated, so one with none would have nothing to watch. And a step's
  matching conditions limit it with `match_limit` or `match_percent`, not
  both. These are checked here rather than in the schema, whose conditional
  errors don't say which field is wrong.
  """
  @spec validate(term()) :: :ok | {:error, [String.t()]}
  def validate(definition) when is_map(definition) do
    case ExJsonSchema.Validator.validate(@schema, definition) do
      :ok -> check_steps(definition["steps"])
      {:error, errors} -> {:error, Enum.map(errors, &describe/1)}
    end
  end

  def validate(_definition), do: {:error, ["The workflow definition must be a JSON object."]}

  defp check_steps(steps) do
    {errors, _updated?} =
      steps
      |> Enum.with_index()
      |> Enum.reduce({[], false}, fn {step, index}, {errors, updated?} ->
        case Map.get(step, "type", "update_devices") do
          "update_devices" ->
            {limit_errors(step, index) ++ errors, true}

          "monitor" ->
            {monitor_errors(step, index, updated?) ++ errors, updated?}

          _other ->
            {errors, updated?}
        end
      end)

    if errors == [], do: :ok, else: {:error, Enum.reverse(errors)}
  end

  defp limit_errors(%{"matching_conditions" => %{"match_limit" => _, "match_percent" => _}}, index) do
    [
      "steps/#{index}/matching_conditions: Give match_limit or match_percent, not both: a step covers a number of devices or a share of them."
    ]
  end

  defp limit_errors(_step, _index), do: []

  # Prepended in reverse, as `check_steps/1` gathers them.
  defp monitor_errors(step, index, updated?) do
    [
      !updated? &&
        "steps/#{index}/type: A monitor step watches the devices earlier steps updated, so it needs an update_devices step before it.",
      !Map.has_key?(step, "duration_minutes") &&
        "steps/#{index}/duration_minutes: A monitor step needs duration_minutes, how many minutes it watches."
    ]
    |> Enum.filter(& &1)
    |> Enum.reverse()
  end

  # The library reports a JSON pointer; "#/steps/1/name" reads better to someone
  # editing the file as "steps/1/name".
  defp describe({message, "#" <> path}) when path not in ["", "/"] do
    "#{String.trim_leading(path, "/")}: #{message}"
  end

  defp describe({message, _root}), do: message
end
