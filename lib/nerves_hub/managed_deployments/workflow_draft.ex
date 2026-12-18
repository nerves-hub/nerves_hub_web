defmodule NervesHub.ManagedDeployments.WorkflowDraft do
  @moduledoc """
  A workflow being edited in the workflow builder, before it's saved.

  A draft is the definition's list of steps, each the map an uploaded
  definition holds (string keys, as `workflow-definition.schema.json` names
  them), so what the builder saves is what an upload would be, and a
  definition someone wrote by hand opens as they wrote it. The builder always
  ends on a `catch_all`, which it adds when a definition leaves it out, as a
  release would (`DeploymentRelease.workflow_step_changesets/1`), so the
  steps it shows are the steps a release walks through.

  Nothing here touches the database. Checking a draft runs
  `WorkflowValidator`, and its errors are put in words for the field they're
  about (`problems/1`).
  """

  alias NervesHub.ManagedDeployments.WorkflowValidator

  @type step :: %{optional(String.t()) => term()}
  @type problem :: %{field: atom(), message: String.t(), fix: nil | {:move, non_neg_integer(), non_neg_integer()}}

  # The most steps a definition takes, the catch_all included.
  @max_steps 10

  @default_at_once 10

  @doc "The most steps a workflow takes, the last one included."
  def max_steps(), do: @max_steps

  @doc """
  A draft from a saved definition, or from nothing for a group without one.

  Ends on a catch_all, adding one if the definition doesn't.
  """
  @spec from_definition(map() | nil) :: [step()]
  def from_definition(%{"steps" => steps}) when is_list(steps) do
    steps
    |> Enum.filter(&is_map/1)
    |> ensure_catch_all()
  end

  def from_definition(_definition), do: ensure_catch_all([])

  @doc "The definition a draft saves as."
  @spec to_definition([step()]) :: map()
  def to_definition(steps), do: %{"version" => 1, "steps" => steps}

  defp ensure_catch_all(steps) do
    if match?(%{"type" => "catch_all"}, List.last(steps)),
      do: steps,
      else: steps ++ [new_step(:catch_all)]
  end

  @doc """
  The kind of step a step map is, as the builder draws it. A step without a
  type updates devices.
  """
  @spec kind(step()) :: :update | :monitor | :approval | :catch_all | :unknown
  def kind(step) do
    case Map.get(step, "type", "update_devices") do
      "update_devices" -> :update
      "monitor" -> :monitor
      "approval_required" -> :approval
      "catch_all" -> :catch_all
      _other -> :unknown
    end
  end

  @doc """
  A new step of `kind`, with values to change rather than blanks to fill in.
  """
  @spec new_step(:update | :monitor | :approval | :catch_all) :: step()
  def new_step(:update) do
    %{
      "type" => "update_devices",
      "name" => "Update devices",
      "matching_conditions" => %{"match_percent" => 10},
      "concurrent_updates" => @default_at_once,
      "failure_tolerance" => %{"devices" => 1}
    }
  end

  def new_step(:monitor) do
    %{
      "type" => "monitor",
      "name" => "Watch health",
      "duration_minutes" => 24 * 60,
      "watch" => "all_updated",
      "level" => "unhealthy",
      "compare_to_before" => true,
      "failure_tolerance" => %{"devices" => 1}
    }
  end

  def new_step(:approval), do: %{"type" => "approval_required", "name" => "Sign-off"}

  def new_step(:catch_all) do
    %{"type" => "catch_all", "name" => "Remaining devices", "concurrent_updates" => @default_at_once}
  end

  @doc "Whether a draft has room for another step."
  @spec room?([step()]) :: boolean()
  def room?(steps), do: length(steps) < @max_steps

  @doc """
  Adds a step of `kind` at `index`, before the catch_all at the latest.
  `{:error, :full}` when the draft has no room.
  """
  @spec insert([step()], :update | :monitor | :approval, non_neg_integer()) ::
          {:ok, [step()], non_neg_integer()} | {:error, :full}
  def insert(steps, kind, index) when kind in [:update, :monitor, :approval] do
    if room?(steps) do
      index = index |> max(0) |> min(last_index(steps))
      {:ok, List.insert_at(steps, index, new_step(kind)), index}
    else
      {:error, :full}
    end
  end

  @doc """
  Moves the step at `from` to `to`. The catch_all stays last: it can't be
  moved, and nothing can be moved after it.
  """
  @spec move([step()], non_neg_integer(), non_neg_integer()) :: {:ok, [step()], non_neg_integer()} | :error
  def move(steps, from, to) do
    last = last_index(steps)

    if from in 0..(last - 1)//1 do
      to = to |> max(0) |> min(last - 1)
      {step, rest} = List.pop_at(steps, from)
      {:ok, List.insert_at(rest, to, step), to}
    else
      :error
    end
  end

  @doc "Removes the step at `index`, unless it's the catch_all."
  @spec remove([step()], non_neg_integer()) :: {:ok, [step()]} | :error
  def remove(steps, index) do
    if index in 0..(last_index(steps) - 1)//1,
      do: {:ok, List.delete_at(steps, index)},
      else: :error
  end

  defp last_index(steps), do: length(steps) - 1

  @doc """
  Puts what the step panel's form sent into the step at `index`.

  Only what the panel for that kind of step shows is read, so anything else
  a hand-written step carries is kept. A number that isn't one is kept as it
  was typed, for `problems/1` to point at, rather than dropped.
  """
  @spec change([step()], non_neg_integer(), map()) :: [step()]
  def change(steps, index, params) do
    List.update_at(steps, index, fn step -> change_step(step, kind(step), params) end)
  end

  defp change_step(step, kind, params) do
    step
    |> put_text("name", params["name"])
    |> put_text("description", params["description"])
    |> change_fields(kind, params)
  end

  defp change_fields(step, :update, params) do
    step
    |> put_number("concurrent_updates", params["concurrent_updates"])
    |> put_limit(params)
    |> put_tolerance(params)
  end

  defp change_fields(step, :monitor, params) do
    step
    |> put_duration(params)
    |> put_choice("watch", params["watch"], ~w(all_updated previous_step))
    |> put_choice("level", params["level"], ~w(unhealthy warning))
    |> put_boolean("compare_to_before", params["compare_to_before"])
    |> put_tolerance(params)
  end

  defp change_fields(step, :catch_all, params), do: put_number(step, "concurrent_updates", params["concurrent_updates"])
  defp change_fields(step, _kind, _params), do: step

  # A description left empty isn't saved as an empty one.
  defp put_text(step, _key, nil), do: step
  defp put_text(step, "description", ""), do: Map.delete(step, "description")
  defp put_text(step, key, text), do: Map.put(step, key, String.trim(text))

  defp put_number(step, _key, nil), do: step
  defp put_number(step, key, text), do: Map.put(step, key, number(text))

  defp put_choice(step, key, value, choices) do
    if value in choices, do: Map.put(step, key, value), else: step
  end

  defp put_boolean(step, _key, nil), do: step
  defp put_boolean(step, key, value), do: Map.put(step, key, value == "true")

  # "At most": a number of devices, a share of them, or empty for no limit.
  defp put_limit(step, %{"limit" => limit, "limit_unit" => unit}) do
    conditions =
      step
      |> Map.get("matching_conditions", %{})
      |> Map.drop(["match_limit", "match_percent"])

    limit =
      case {String.trim(limit), unit} do
        {"", _unit} -> %{"match_limit" => nil}
        {text, "percent"} -> %{"match_percent" => number(text)}
        {text, _devices} -> %{"match_limit" => number(text)}
      end

    Map.put(step, "matching_conditions", Map.merge(conditions, limit))
  end

  defp put_limit(step, _params), do: step

  defp put_tolerance(step, %{"tolerance" => tolerance, "tolerance_unit" => unit}) do
    key = if unit == "percent", do: "percent", else: "devices"
    Map.put(step, "failure_tolerance", %{key => number(tolerance)})
  end

  defp put_tolerance(step, _params), do: step

  defp put_duration(step, %{"duration" => duration, "duration_unit" => unit}) do
    minutes =
      case number(duration) do
        n when is_integer(n) -> n * Map.get(%{"minutes" => 1, "hours" => 60, "days" => 1440}, unit, 1)
        other -> other
      end

    Map.put(step, "duration_minutes", minutes)
  end

  defp put_duration(step, _params), do: step

  # A whole number, or what was typed when it isn't one.
  defp number(text) when is_binary(text) do
    case Integer.parse(String.trim(text)) do
      {n, ""} -> n
      _other -> String.trim(text)
    end
  end

  defp number(other), do: other

  @doc "Adds a tag to an update step's matching conditions."
  @spec add_tag([step()], non_neg_integer(), String.t()) :: [step()]
  def add_tag(steps, index, tag) do
    case String.trim(tag) do
      "" -> steps
      tag -> update_conditions(steps, index, "tags", &Enum.uniq(&1 ++ [tag]))
    end
  end

  @doc "Removes a tag from an update step's matching conditions."
  @spec remove_tag([step()], non_neg_integer(), String.t()) :: [step()]
  def remove_tag(steps, index, tag), do: update_conditions(steps, index, "tags", &List.delete(&1, tag))

  @doc """
  Turns an interface an update step matches on or off. `"any"` clears them,
  so the step matches devices however they connect.
  """
  @spec toggle_interface([step()], non_neg_integer(), String.t()) :: [step()]
  def toggle_interface(steps, index, "any"), do: update_conditions(steps, index, "network_interfaces", fn _ -> [] end)

  def toggle_interface(steps, index, interface) when interface in ~w(wifi ethernet cellular unknown) do
    update_conditions(steps, index, "network_interfaces", fn interfaces ->
      if interface in interfaces, do: List.delete(interfaces, interface), else: interfaces ++ [interface]
    end)
  end

  def toggle_interface(steps, _index, _interface), do: steps

  # Conditions left with nothing in them are dropped, as a step that leaves
  # them out covers every device. One that limits how many keeps the rest.
  defp update_conditions(steps, index, key, fun) do
    List.update_at(steps, index, fn step ->
      conditions = Map.get(step, "matching_conditions", %{"match_limit" => nil})
      value = fun.(Map.get(conditions, key, []))
      conditions = if value == [], do: Map.delete(conditions, key), else: Map.put(conditions, key, value)

      Map.put(step, "matching_conditions", conditions)
    end)
  end

  @doc """
  What stops a draft being saved, by the index of the step it's about, or
  `nil` for the workflow as a whole.

  Beyond what `WorkflowValidator` checks, every step needs a name with
  something in it, and the catch_all comes last. A watch with no update step
  before it gets a way to fix it: moving it after the first one.
  """
  @spec problems([step()]) :: %{(non_neg_integer() | nil) => [problem()]}
  def problems(steps) do
    validated =
      case WorkflowValidator.validate(to_definition(steps)) do
        :ok -> []
        {:error, messages} -> Enum.map(messages, &problem(&1, steps))
      end

    (validated ++ builder_problems(steps))
    |> Enum.uniq()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "How many problems a draft has, in all."
  @spec problem_count(%{(non_neg_integer() | nil) => [problem()]}) :: non_neg_integer()
  def problem_count(problems), do: problems |> Map.values() |> List.flatten() |> length()

  @no_name %{field: :name, message: "Give it a name.", fix: nil}

  defp builder_problems(steps) do
    last = length(steps) - 1

    {problems, _updated?} =
      steps
      |> Enum.with_index()
      |> Enum.flat_map_reduce(false, fn {step, index}, updated? ->
        {step_problems(step, index, last, updated?, steps), updated? or kind(step) == :update}
      end)

    problems
  end

  # The validator only says a watch has nothing to watch once the rest of the
  # definition fits the schema; the builder says so as soon as it's true.
  defp step_problems(step, index, last, updated?, steps) do
    Enum.filter(
      [
        blank_name?(step) && {index, @no_name},
        (kind(step) == :monitor and not updated?) && {index, watch_problem(index, steps)},
        (kind(step) == :catch_all and index != last) &&
          {index,
           %{
             field: :workflow,
             message: "It takes whatever the steps before it leave, so it comes last.",
             fix: nil
           }}
      ],
      & &1
    )
  end

  defp watch_problem(index, steps) do
    first_update = Enum.find_index(steps, &(kind(&1) == :update))

    %{
      field: :watch,
      message:
        "A watch needs an update step before it. It watches the devices earlier steps updated, and none come before it.",
      fix: first_update && {:move, index, first_update}
    }
  end

  defp blank_name?(%{"name" => name}) when is_binary(name), do: String.trim(name) == ""
  defp blank_name?(_step), do: true

  # The validator's messages read "steps/1/concurrent_updates: Type
  # mismatch...", or "steps/1: ..." for the step as a whole.
  defp problem("steps/" <> rest = message, steps) do
    with {index, path} <- Integer.parse(rest),
         step when is_map(step) <- Enum.at(steps, index) do
      {index, describe(path, step, index, steps)}
    else
      _other -> {nil, %{field: :workflow, message: message, fix: nil}}
    end
  end

  defp problem(message, _steps), do: {nil, %{field: :workflow, message: message, fix: nil}}

  defp describe("/type:" <> _rest, %{"type" => "monitor"}, index, steps), do: watch_problem(index, steps)

  defp describe(": Required property name" <> _rest, _step, _index, _steps), do: @no_name

  defp describe("/" <> path, step, _index, _steps) do
    [field, message] = String.split(path, ": ", parts: 2)
    %{field: field_name(field), message: field_message(field, message, step), fix: nil}
  end

  defp describe(": " <> message, _step, _index, _steps), do: %{field: :workflow, message: message, fix: nil}

  defp field_name("name"), do: :name
  defp field_name("description"), do: :description
  defp field_name("concurrent_updates"), do: :concurrent_updates
  defp field_name("duration_minutes"), do: :duration
  defp field_name("failure_tolerance" <> _rest), do: :tolerance
  defp field_name("matching_conditions" <> _rest), do: :limit
  defp field_name(_other), do: :workflow

  defp field_message("name", _message, _step), do: "Its name takes 50 characters at most."
  defp field_message("description", _message, _step), do: "Its description takes 100 characters at most."
  defp field_message("concurrent_updates", _message, _step), do: "Updating at once takes a whole number above 0."
  defp field_message("duration_minutes", _message, _step), do: "How long it watches takes a whole number above 0."

  defp field_message("failure_tolerance" <> _rest, _message, %{"failure_tolerance" => %{"percent" => _}}),
    do: "A share of the devices takes a whole number from 1 to 100."

  defp field_message("failure_tolerance" <> _rest, _message, _step),
    do: "Stopping the release takes a whole number above 0."

  defp field_message("matching_conditions/match_percent", _message, _step),
    do: "A share of the devices takes a whole number from 1 to 100."

  defp field_message("matching_conditions/match_limit", _message, _step),
    do: "At most takes a whole number above 0, or nothing for no limit."

  defp field_message(field, message, _step), do: "#{field}: #{message}"
end
