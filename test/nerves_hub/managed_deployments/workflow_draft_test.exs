defmodule NervesHub.ManagedDeployments.WorkflowDraftTest do
  use ExUnit.Case, async: true

  alias NervesHub.ManagedDeployments.WorkflowDraft
  alias NervesHub.ManagedDeployments.WorkflowValidator

  defp draft(steps), do: WorkflowDraft.from_definition(%{"steps" => steps})

  defp canary(), do: %{"name" => "Canary", "matching_conditions" => %{"match_percent" => 5}}

  describe "from_definition/1" do
    test "a group without a workflow starts with the one step that updates every device" do
      assert [%{"type" => "catch_all", "name" => "Remaining devices"}] = WorkflowDraft.from_definition(nil)
    end

    test "ends a definition on a catch_all, as a release would" do
      assert [%{"name" => "Canary"}, %{"type" => "catch_all"}] = draft([canary()])
    end

    test "keeps a catch_all the definition ends on" do
      steps = [canary(), %{"type" => "catch_all", "name" => "The rest"}]
      assert draft(steps) == steps
    end

    test "saves as an upload would, and validates" do
      definition = [canary()] |> draft() |> WorkflowDraft.to_definition()

      assert %{"version" => 1, "steps" => [_, _]} = definition
      assert :ok = WorkflowValidator.validate(definition)
    end
  end

  describe "new steps" do
    test "each kind of step validates as it's added" do
      for kind <- [:update, :monitor, :approval] do
        {:ok, steps, 1} = WorkflowDraft.insert(draft([canary()]), kind, 1)
        assert :ok = steps |> WorkflowDraft.to_definition() |> WorkflowValidator.validate(), "#{kind}"
      end
    end

    test "lands before the catch_all at the latest" do
      {:ok, steps, 1} = WorkflowDraft.insert(draft([canary()]), :approval, 99)

      assert Enum.map(steps, &WorkflowDraft.kind/1) == [:update, :approval, :catch_all]
    end

    test "can't make a workflow longer than ten steps" do
      steps = draft(List.duplicate(canary(), 9))

      refute WorkflowDraft.room?(steps)
      assert {:error, :full} = WorkflowDraft.insert(steps, :update, 0)
    end
  end

  describe "move/3 and remove/2" do
    test "moves a step, keeping the catch_all last" do
      steps = draft([canary(), %{"type" => "approval_required", "name" => "Sign-off"}])

      assert {:ok, moved, 0} = WorkflowDraft.move(steps, 1, 0)
      assert Enum.map(moved, &WorkflowDraft.kind/1) == [:approval, :update, :catch_all]

      assert {:ok, moved, 1} = WorkflowDraft.move(steps, 0, 5)
      assert Enum.map(moved, &WorkflowDraft.kind/1) == [:approval, :update, :catch_all]
    end

    test "won't move or remove the catch_all" do
      steps = draft([canary()])

      assert :error = WorkflowDraft.move(steps, 1, 0)
      assert :error = WorkflowDraft.remove(steps, 1)
      assert {:ok, [%{"type" => "catch_all"}]} = WorkflowDraft.remove(steps, 0)
    end
  end

  describe "change/3" do
    test "reads a limit as a number of devices, a share, or none" do
      steps = draft([canary()])

      assert [%{"matching_conditions" => %{"match_limit" => 25} = conditions} | _] =
               WorkflowDraft.change(steps, 0, %{"limit" => "25", "limit_unit" => "devices"})

      refute Map.has_key?(conditions, "match_percent")

      assert [%{"matching_conditions" => %{"match_percent" => 30}} | _] =
               WorkflowDraft.change(steps, 0, %{"limit" => "30", "limit_unit" => "percent"})

      assert [%{"matching_conditions" => %{"match_limit" => nil}} | _] =
               WorkflowDraft.change(steps, 0, %{"limit" => " ", "limit_unit" => "percent"})
    end

    test "keeps what isn't a number as typed, for problems/1 to point at" do
      steps = WorkflowDraft.change(draft([canary()]), 0, %{"concurrent_updates" => "ten"})

      assert [%{"concurrent_updates" => "ten"} | _] = steps
      assert %{0 => [%{field: :concurrent_updates}]} = WorkflowDraft.problems(steps)
    end

    test "reads a watch's length in its unit" do
      {:ok, steps, 1} = WorkflowDraft.insert(draft([canary()]), :monitor, 1)

      assert [_, %{"duration_minutes" => 120, "compare_to_before" => false, "level" => "warning"} | _] =
               WorkflowDraft.change(steps, 1, %{
                 "duration" => "2",
                 "duration_unit" => "hours",
                 "compare_to_before" => "false",
                 "level" => "warning"
               })
    end

    test "keeps what a hand-written step carries beyond the panel" do
      step = Map.put(canary(), "anything_else", true)
      [changed | _] = WorkflowDraft.change(draft([step]), 0, %{"name" => "Canaries"})

      assert changed["anything_else"]
      assert changed["name"] == "Canaries"
    end

    test "drops an emptied description" do
      steps = draft([Map.put(canary(), "description", "First")])
      [changed | _] = WorkflowDraft.change(steps, 0, %{"description" => ""})

      refute Map.has_key?(changed, "description")
    end
  end

  describe "tags and interfaces" do
    test "adds and removes tags, keeping the limit" do
      steps = draft([canary()])
      steps = WorkflowDraft.add_tag(steps, 0, " gothenburg ")
      steps = WorkflowDraft.add_tag(steps, 0, "gothenburg")

      assert [%{"matching_conditions" => %{"tags" => ["gothenburg"], "match_percent" => 5}} | _] = steps

      assert [%{"matching_conditions" => conditions} | _] = WorkflowDraft.remove_tag(steps, 0, "gothenburg")
      assert conditions == %{"match_percent" => 5}
    end

    test "a step without conditions gets no limit when it's given a tag" do
      steps = draft([%{"name" => "Everyone"}])

      assert [%{"matching_conditions" => %{"tags" => ["a"], "match_limit" => nil}} | _] =
               WorkflowDraft.add_tag(steps, 0, "a")
    end

    test "turns interfaces on and off, and Any clears them" do
      steps =
        draft([canary()])
        |> WorkflowDraft.toggle_interface(0, "wifi")
        |> WorkflowDraft.toggle_interface(0, "ethernet")

      assert [%{"matching_conditions" => %{"network_interfaces" => ["wifi", "ethernet"]}} | _] = steps

      assert [%{"matching_conditions" => %{"network_interfaces" => ["ethernet"]}} | _] =
               WorkflowDraft.toggle_interface(steps, 0, "wifi")

      assert [%{"matching_conditions" => conditions} | _] = WorkflowDraft.toggle_interface(steps, 0, "any")
      refute Map.has_key?(conditions, "network_interfaces")

      assert WorkflowDraft.toggle_interface(steps, 0, "carrier-pigeon") == steps
    end
  end

  describe "problems/1" do
    test "a draft that validates has none" do
      assert WorkflowDraft.problems(draft([canary()])) == %{}
    end

    test "a watch before any update step can be moved after the first" do
      watch = %{"type" => "monitor", "name" => "Watch", "duration_minutes" => 60}
      steps = draft([watch, canary()])

      assert %{0 => [%{field: :watch, fix: {:move, 0, 1}}]} = WorkflowDraft.problems(steps)
      assert WorkflowDraft.problem_count(WorkflowDraft.problems(steps)) == 1
    end

    test "a watch with no update step anywhere has no fix to offer" do
      watch = %{"type" => "monitor", "name" => "Watch", "duration_minutes" => 60}

      assert %{0 => [%{field: :watch, fix: nil}]} = WorkflowDraft.problems(draft([watch]))
    end

    test "names a step without a name, and a share over 100" do
      steps = draft([%{"name" => " ", "failure_tolerance" => %{"percent" => 150}}])

      assert %{0 => problems} = WorkflowDraft.problems(steps)
      assert %{field: :name, message: "Give it a name.", fix: nil} in problems
      assert Enum.any?(problems, &(&1.field == :tolerance and &1.message =~ "1 to 100"))
    end

    test "a catch_all that isn't last" do
      steps = [%{"type" => "catch_all", "name" => "Early"}, canary(), %{"type" => "catch_all", "name" => "Rest"}]

      assert %{0 => [%{message: "It takes whatever the steps before it leave, so it comes last."} | _]} =
               WorkflowDraft.problems(steps)
    end
  end
end
