defmodule NervesHubWeb.Live.DeploymentGroups.WorkflowTest do
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Accounts
  alias NervesHub.ManagedDeployments
  alias NervesHub.Repo

  defp builder_path(org, product, deployment_group, query \\ "") do
    "/org/#{org.name}/#{product.name}/deployment_groups/#{deployment_group.name}/workflow#{query}"
  end

  defp step_names(deployment_group) do
    Repo.reload(deployment_group).workflow_definition["steps"] |> Enum.map(& &1["name"])
  end

  test "a group without a workflow opens on the templates, and one is saved as it's shown", %{
    conn: conn,
    org: org,
    product: product,
    deployment_group: deployment_group
  } do
    conn
    |> visit(builder_path(org, product, deployment_group))
    |> assert_has("#workflow-templates-gallery h2", text: "Start from a template")
    |> assert_has("#workflow-template-canary", text: "Canary, then everyone")
    |> within("#workflow-template-canary", &click_button(&1, "Use"))
    |> refute_has("#workflow-templates-gallery")
    |> assert_has("#workflow-step-0", text: "Canary 5%")
    |> assert_has("#workflow-step-1", text: "Watch canaries")
    |> assert_has("#workflow-step-2", text: "Remaining devices")
    |> assert_has("#workflow-unsaved", text: "Unsaved changes")
    |> click_button("#workflow-save", "Save workflow")
    |> assert_has("[role=alert]", text: "Workflow saved. It applies from the next release.")
    |> refute_has("#workflow-unsaved")

    assert step_names(deployment_group) == ["Canary 5%", "Watch canaries", "Remaining devices"]

    assert %{"steps" => [%{"matching_conditions" => %{"match_percent" => 5}} | _], "version" => 1} =
             Repo.reload(deployment_group).workflow_definition
  end

  test "Visual leaves the templates for the pipeline", %{
    conn: conn,
    org: org,
    product: product,
    deployment_group: deployment_group
  } do
    conn
    |> visit(builder_path(org, product, deployment_group))
    |> assert_has("#workflow-templates-gallery")
    |> click_button("Visual")
    |> refute_has("#workflow-templates-gallery")
    |> assert_has("#workflow-pipeline")
  end

  test "steps are added after the one picked, edited and removed", %{
    conn: conn,
    org: org,
    product: product,
    deployment_group: deployment_group
  } do
    conn
    |> visit(builder_path(org, product, deployment_group, "?template=canary"))
    |> assert_has("#workflow-step-0", text: "Canary 5%")
    |> click_button("#workflow-palette-approval", "Wait for approval")
    |> assert_has("#workflow-step-1", text: "Sign-off")
    |> assert_has("#workflow-step-2", text: "Watch canaries")
    |> assert_has("#workflow-panel", text: "Holds the release after Canary 5% until someone approves it.")
    |> unwrap(fn view ->
      view |> element("#workflow-panel") |> render_change(%{"step" => %{"name" => "Release lead approves"}})
    end)
    |> assert_has("#workflow-step-1", text: "Release lead approves")
    |> click_button("#workflow-step-0", "Canary 5%")
    |> fill_in("At most", with: "25")
    |> assert_has("#workflow-step-0", text: "25% of the group")
    |> unwrap(fn view ->
      view |> element("#workflow-panel") |> render_change(%{"step" => %{"limit" => "25", "limit_unit" => "devices"}})
    end)
    |> assert_has("#workflow-step-0", text: "Up to 25 devices")
    |> click_button("#workflow-step-1", "Release lead approves")
    |> click_button("#workflow-remove-step", "Remove")
    |> refute_has("#workflow-pipeline", text: "Release lead approves")
    |> assert_has("#workflow-step-1", text: "Watch canaries")
  end

  test "a watch with nothing before it to watch stops the save and offers to move it", %{
    conn: conn,
    org: org,
    product: product,
    deployment_group: deployment_group
  } do
    conn
    |> visit(builder_path(org, product, deployment_group, "?template=canary"))
    |> unwrap(fn view -> view |> element("#workflow-move-later") |> render_click() end)
    |> assert_has("#workflow-problem-count", text: "1 problem")
    |> assert_has("#workflow-save[disabled]")
    |> assert_has("#workflow-estimate", text: "Worked out once Watch canaries has something to watch.")
    |> click_button("#workflow-step-0", "Watch canaries")
    |> assert_has("#workflow-step-problems", text: "A watch needs an update step before it.")
    |> click_button("#workflow-fix", "Move it after Canary 5%")
    |> refute_has("#workflow-problem-count")
    |> assert_has("#workflow-step-0", text: "Canary 5%")
    |> assert_has("#workflow-step-1", text: "Watch canaries")
  end

  test "the JSON view edits the same workflow, and refuses what isn't JSON", %{
    conn: conn,
    org: org,
    product: product,
    user: user,
    deployment_group: deployment_group
  } do
    definition = %{"version" => 1, "steps" => [%{"name" => "Canary", "matching_conditions" => %{"tags" => ["canary"]}}]}

    {:ok, deployment_group} =
      ManagedDeployments.update_deployment_group(deployment_group, %{workflow_definition: definition}, user)

    conn
    |> visit(builder_path(org, product, deployment_group))
    |> refute_has("#workflow-templates-gallery")
    |> assert_has("#workflow-step-0", text: "Tagged canary, up to 10")
    |> click_button("JSON")
    |> assert_has("#workflow-json-text", text: ~s("name": "Canary"))
    |> unwrap(fn view -> view |> element("#workflow-json") |> render_change(%{"json" => ~s({"steps": [)}) end)
    |> click_button("Visual")
    |> assert_has("#workflow-json", text: "That isn't JSON")
    |> unwrap(fn view ->
      json = Jason.encode!(%{"steps" => [%{"name" => "Pilots", "matching_conditions" => %{"match_percent" => 2}}]})
      view |> element("#workflow-json") |> render_change(%{"json" => json})
    end)
    |> click_button("Visual")
    |> assert_has("#workflow-step-0", text: "Pilots")
    |> assert_has("#workflow-step-1", text: "Remaining devices")
    |> click_button("#workflow-discard", "Discard")
    |> assert_has("#workflow-step-0", text: "Canary")
  end

  test "a definition typed in the JSON view saves as it's typed", %{
    conn: conn,
    org: org,
    product: product,
    deployment_group: deployment_group
  } do
    json = Jason.encode!(%{"steps" => [%{"name" => "Pilots", "matching_conditions" => %{"match_percent" => 2}}]})

    conn
    |> visit(builder_path(org, product, deployment_group))
    |> click_button("JSON")
    |> unwrap(fn view -> view |> element("#workflow-json") |> render_change(%{"json" => json}) end)
    |> click_button("#workflow-save", "Save workflow")
    |> assert_has("[role=alert]", text: "Workflow saved. It applies from the next release.")
    |> assert_has("#workflow-step-0", text: "Pilots")

    assert step_names(deployment_group) == ["Pilots", "Remaining devices"]
  end

  test "a member who can't update the group sees the workflow without changing it", %{
    conn: conn,
    org: org,
    product: product,
    user: user,
    deployment_group: deployment_group
  } do
    {:ok, _} = Accounts.change_org_user_role(Accounts.get_org_user!(org, user.id), :view)

    conn
    |> visit(builder_path(org, product, deployment_group))
    |> refute_has("#workflow-save")
    |> refute_has("#workflow-templates")
    |> refute_has("#workflow-palette-update")
    |> assert_has("#workflow-panel fieldset[disabled]")
  end

  test "Settings links to the builder, and to each template", %{
    conn: conn,
    org: org,
    product: product,
    deployment_group: deployment_group
  } do
    settings = "/org/#{org.name}/#{product.name}/deployment_groups/#{deployment_group.name}/settings"

    conn
    |> visit(settings)
    |> assert_has("#build-workflow", text: "Build a workflow")
    |> assert_has("#workflow-start-from a", text: "Sign-off before everyone")
    |> click_link("#workflow-start-from a", "Rings")
    |> assert_has("#workflow-step-0", text: "Ring 1")
    |> assert_has("#workflow-step-4", text: "Sign-off")
  end

  test "the sign-off panel names who can approve", %{
    conn: conn,
    org: org,
    product: product,
    user: user,
    deployment_group: deployment_group
  } do
    conn
    |> visit(builder_path(org, product, deployment_group, "?template=sign_off"))
    |> click_button("#workflow-step-1", "Sign-off")
    |> assert_has("#workflow-approvers", text: user.name)
    |> assert_has("#workflow-panel", text: "Nothing hears it yet")
  end
end
