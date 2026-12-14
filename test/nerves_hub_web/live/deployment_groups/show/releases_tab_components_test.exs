defmodule NervesHubWeb.Live.DeploymentGroups.Show.ReleasesTabComponentsTest do
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.AnalyticsRepo
  alias NervesHub.ComponentArtifacts
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.ManagedDeployments.Workflows
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @lock %{namespace: "zwave", vendor: "0129", model: "lock", vendor_name: "Yale", model_name: "Door lock"}
  @probe %{namespace: "zwave", vendor: "0129", model: "probe"}

  setup context do
    %{org: org, product: product, firmware: firmware, deployment_group: deployment_group, user: user} = context

    AnalyticsRepo.query!("TRUNCATE TABLE device_component_history")
    on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_component_history") end)

    {:ok, product} = product |> Product.changeset(%{"extensions" => %{"components" => true}}) |> Repo.update()
    device = Fixtures.device_fixture(org, product, firmware, %{deployment_id: deployment_group.id})

    Fixtures.device_components_fixture(device, [
      component(@lock, "a", %{"firmware" => "2.2.1", "keypad_config" => "7"}),
      component(@lock, "b", %{"firmware" => "2.2.1"}),
      component(@probe, "c", %{"firmware" => "1.0"})
    ])

    firmware_artifact = Fixtures.component_artifact_fixture(product, user, @lock, %{"version" => "2.2.2"})

    keypad_artifact =
      Fixtures.component_artifact_fixture(product, user, @lock, %{"key" => "keypad_config", "version" => "8"})

    %{product: product, firmware_artifact: firmware_artifact, keypad_artifact: keypad_artifact}
  end

  defp component(model, serial, versions) do
    %{
      "namespace" => model.namespace,
      "vendor" => model.vendor,
      "model" => model.model,
      "vendor_name" => model[:vendor_name],
      "model_name" => model[:model_name],
      "serial" => serial,
      "versions" => versions
    }
  end

  defp new_release_path(org, product, deployment_group),
    do: ~p"/org/#{org}/#{product}/deployment_groups/#{deployment_group}/releases?new=release"

  test "offers each model's uploaded versions, and creates a release carrying them", context do
    %{conn: conn, org: org, product: product, deployment_group: deployment_group} = context
    new_firmware = Fixtures.firmware_fixture(context.org_key, product, %{version: "2.0.0", dir: context.tmp_dir})

    conn
    |> visit(new_release_path(org, product, deployment_group))
    |> assert_has("#new-release-components", text: "2 models on this group’s devices")
    |> assert_has("#new-release-components", text: "2 on 1 device · now 2.2.1")
    |> assert_has("#new-release-components", text: "1 reports it · now 7")
    |> assert_has("#new-release-components", text: "1 never has, so it can’t confirm it")
    |> assert_has("#new-release-components", text: "0129 probe has nothing uploaded")
    |> select("Firmware", option: new_firmware.version, exact_option: false)
    |> select("Yale Door lock firmware", option: "2.2.2 · newest")
    |> select("Yale Door lock keypad_config", option: "8 · newest")
    |> assert_has("#new-release-component-changes",
      text: "Components then go to Yale Door lock 2.2.2 and keypad_config 8"
    )
    |> assert_has("#new-release-what-happens", text: "1 Yale Door lock component has never reported keypad_config")
    |> submit()
    |> assert_has("p", text: "Release 2 created with 2.0.0")
    |> assert_has("#deployment-group-releases", text: "2 component artifacts")

    {:ok, release} = ManagedDeployments.get_deployment_release_by_number(deployment_group, 2)

    assert Enum.sort(DeploymentRelease.component_artifact_ids(release)) ==
             Enum.sort([context.firmware_artifact.id, context.keypad_artifact.id])
  end

  test "carries only an artifact the select it's posted under offers", context do
    %{conn: conn, org: org, product: product, deployment_group: deployment_group} = context
    new_firmware = Fixtures.firmware_fixture(context.org_key, product, %{version: "2.0.0", dir: context.tmp_dir})

    # The keypad configuration posted under the firmware's select.
    params = %{
      "deployment_release" => %{
        "firmware" => to_string(new_firmware.id),
        "component_artifacts" => %{"0" => to_string(context.keypad_artifact.id)}
      }
    }

    conn
    |> visit(new_release_path(org, product, deployment_group))
    |> unwrap(&(&1 |> element("#release-form") |> render_submit(params)))

    {:ok, release} = ManagedDeployments.get_deployment_release_by_number(deployment_group, 2)
    assert DeploymentRelease.component_artifact_ids(release) == []
  end

  test "says when a version picked was deleted before the release was saved", context do
    %{conn: conn, org: org, product: product, deployment_group: deployment_group} = context
    new_firmware = Fixtures.firmware_fixture(context.org_key, product, %{version: "2.0.0", dir: context.tmp_dir})

    session =
      conn
      |> visit(new_release_path(org, product, deployment_group))
      |> select("Firmware", option: new_firmware.version, exact_option: false)
      |> select("Yale Door lock keypad_config", option: "8 · newest")

    {:ok, _} = ComponentArtifacts.delete(product, context.user, context.keypad_artifact)

    session
    |> submit()
    |> assert_has("#new-release", text: "includes a version that was deleted")

    assert {:error, :not_found} = ManagedDeployments.get_deployment_release_by_number(deployment_group, 2)
  end

  test "says a release that keeps the firmware skips the workflow", context do
    %{conn: conn, org: org, product: product, deployment_group: deployment_group, user: user} = context

    definition = %{"version" => 1, "steps" => [%{"name" => "Sign-off", "type" => "approval_required"}]}

    {:ok, deployment_group} =
      ManagedDeployments.update_deployment_group(deployment_group, %{workflow_definition: definition}, user)

    # A release made with the workflow has its steps.
    current_firmware = Fixtures.firmware_fixture(context.org_key, product, %{version: "2.0.0", dir: context.tmp_dir})
    {:ok, _} = ManagedDeployments.create_deployment_release(deployment_group, current_firmware, nil, user, %{})

    conn
    |> visit(new_release_path(org, product, deployment_group))
    |> select("Firmware", option: "2.0.0 · #{String.slice(current_firmware.uuid, 0..7)} · what the group sends now")
    |> select("Yale Door lock keypad_config", option: "8 · newest")
    |> assert_has("#new-release", text: "Only components change in this one.")
    |> assert_has("#new-release-skips-workflow", text: "Skips the workflow")
    |> assert_has("#new-release-component-changes", text: "Components go to Yale Door lock keypad_config 8.")
    |> assert_has("#new-release-component-changes", text: "Everything else stays as 2.0.0 sends it.")
    |> assert_has("#new-release-what-happens", text: "The 1 device that doesn’t have it yet still gets it")
    |> assert_has("#new-release-what-happens", text: "without the workflow’s steps")
    |> submit()
    |> assert_has("p", text: "Release 3 created with 2.0.0")
    |> assert_has("#deployment-group-releases", text: "1 component artifact")

    {:ok, release} = ManagedDeployments.get_deployment_release_by_number(deployment_group, 3)
    assert Workflows.release_steps(release.id) == []

    # The next release that changes the firmware starts the workflow again.
    next_firmware = Fixtures.firmware_fixture(context.org_key, product, %{version: "2.1.0", dir: context.tmp_dir})

    conn
    |> visit(new_release_path(org, product, deployment_group))
    |> select("Firmware", option: next_firmware.version, exact_option: false)
    |> assert_has("#new-release-what-happens", text: "Starts again at step 1, Sign-off.")
  end

  test "marks the latest upload newest, across the end of a month", context do
    %{conn: conn, org: org, product: product, deployment_group: deployment_group, user: user} = context
    newer = Fixtures.component_artifact_fixture(product, user, @lock, %{"version" => "2.2.3"})

    uploaded_on(context.firmware_artifact, ~U[2026-11-30 12:00:00.000000Z])
    uploaded_on(newer, ~U[2026-12-01 12:00:00.000000Z])

    conn
    |> visit(new_release_path(org, product, deployment_group))
    |> assert_has("#new-release-artifact-0 option", text: "2.2.3 · newest")
    |> refute_has("#new-release-artifact-0 option", text: "2.2.2 · newest")
  end

  defp uploaded_on(artifact, inserted_at) do
    artifact |> Ecto.Changeset.change(inserted_at: inserted_at) |> Repo.update!()
  end

  test "starts each key at what the current release carries", context do
    %{conn: conn, org: org, product: product, deployment_group: deployment_group, user: user} = context
    deployment_group = ManagedDeployments.load_current_release(deployment_group)

    {:ok, _} =
      ManagedDeployments.create_deployment_release(deployment_group, context.firmware, nil, user, %{},
        component_artifacts: [context.keypad_artifact]
      )

    conn
    |> visit(new_release_path(org, product, deployment_group))
    |> refute_has("#new-release-artifact-0 option[selected]")
    |> assert_has("#new-release-artifact-1 option[selected]", text: "8 · as now")
    |> assert_has("#deployment-group-releases [id$=-components]", text: "Yale Door lock keypad_config 8")
  end

  test "keeps what the current release carries for a model no device in the group reports", context do
    %{conn: conn, org: org, product: product, deployment_group: deployment_group, user: user} = context
    meter = %{namespace: "zwave", vendor: "0129", model: "meter"}

    elsewhere = Fixtures.device_fixture(org, product, context.firmware)
    Fixtures.device_components_fixture(elsewhere, [component(meter, "d", %{"firmware" => "3.0"})])
    meter_artifact = Fixtures.component_artifact_fixture(product, user, meter, %{"version" => "3.1"})

    {:ok, _} =
      deployment_group
      |> ManagedDeployments.load_current_release()
      |> ManagedDeployments.create_deployment_release(context.firmware, nil, user, %{},
        component_artifacts: [meter_artifact, context.keypad_artifact]
      )

    new_firmware = Fixtures.firmware_fixture(context.org_key, product, %{version: "2.0.0", dir: context.tmp_dir})

    conn
    |> visit(new_release_path(org, product, deployment_group))
    |> refute_has("#new-release-components", text: "meter")
    |> select("Firmware", option: new_firmware.version, exact_option: false)
    |> refute_has("#new-release", text: "Only components change in this one.")
    |> submit()
    |> assert_has("p", text: "Release 3 created with 2.0.0")

    {:ok, release} = ManagedDeployments.get_deployment_release_by_number(deployment_group, 3)

    assert Enum.sort(DeploymentRelease.component_artifact_ids(release)) ==
             Enum.sort([meter_artifact.id, context.keypad_artifact.id])
  end
end
