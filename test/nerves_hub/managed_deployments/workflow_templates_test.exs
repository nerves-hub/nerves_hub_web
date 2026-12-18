defmodule NervesHub.ManagedDeployments.WorkflowTemplatesTest do
  use ExUnit.Case, async: true

  alias NervesHub.ManagedDeployments.WorkflowDraft
  alias NervesHub.ManagedDeployments.WorkflowTemplates
  alias NervesHub.ManagedDeployments.WorkflowValidator

  # Every device carries "fleet", which says nothing about where it is.
  @fleet %{
    total: 100,
    buckets: [
      %{tags: MapSet.new(["fleet", "gothenburg"]), interface: :wifi, count: 50},
      %{tags: MapSet.new(["fleet", "stockholm"]), interface: :cellular, count: 30},
      %{tags: MapSet.new(["fleet", "oslo"]), interface: :ethernet, count: 20}
    ]
  }

  @no_tags %{total: 10, buckets: [%{tags: MapSet.new(), interface: :wifi, count: 10}]}

  test "every template is a workflow a group can save, ending on everyone else" do
    for template <- [WorkflowTemplates.get(:scratch, @fleet) | WorkflowTemplates.list(@fleet)] do
      definition = WorkflowDraft.to_definition(template.steps)

      assert :ok = WorkflowValidator.validate(definition), "#{template.key}"
      assert WorkflowDraft.from_definition(definition) == template.steps, "#{template.key} ends on a catch_all"
      assert template.name == WorkflowTemplates.name(template.key)
    end
  end

  test "site by site takes the two tags most devices carry, past one they all do" do
    assert WorkflowTemplates.biggest_tags(@fleet, 2) == ["gothenburg", "stockholm"]

    %{steps: steps} = WorkflowTemplates.get(:site_by_site, @fleet)

    assert [
             %{"matching_conditions" => %{"tags" => ["gothenburg"]}},
             _,
             %{"matching_conditions" => %{"tags" => ["stockholm"]}} | _
           ] =
             steps
  end

  test "site by site isn't offered without two tags to go by" do
    assert WorkflowTemplates.get(:site_by_site, @no_tags) == nil
    refute Enum.any?(WorkflowTemplates.list(@no_tags), &(&1.key == :site_by_site))
    assert length(WorkflowTemplates.list(@fleet)) == length(WorkflowTemplates.keys())
  end

  # A step that covers every device it matches waits for offline ones too,
  # and the web UI only offers to skip a failed step, so it would hold a
  # release for good.
  test "every update step covers a share or a count, never every device it matches" do
    for template <- WorkflowTemplates.list(@fleet),
        %{"type" => "update_devices", "matching_conditions" => conditions} <- template.steps do
      assert is_integer(conditions["match_percent"]) or is_integer(conditions["match_limit"]),
             "#{template.key} has a step with no limit"
    end
  end

  test "takes a key as an event sends it" do
    assert %{key: :rings} = WorkflowTemplates.get("rings", @fleet)
    assert WorkflowTemplates.get("unknown", @fleet) == nil
  end
end
