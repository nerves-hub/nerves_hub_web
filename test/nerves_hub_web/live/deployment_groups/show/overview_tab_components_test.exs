defmodule NervesHubWeb.Live.DeploymentGroups.Show.OverviewTabComponentsTest do
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.AnalyticsRepo
  alias NervesHub.ComponentUpdates
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @lock %{namespace: "zwave", vendor: "0129", model: "lock", vendor_name: "Yale", model_name: "Door lock"}
  @probe %{namespace: "zwave", vendor: "0129", model: "probe"}

  setup context do
    %{org: org, product: product, firmware: firmware, deployment_group: deployment_group, user: user} = context

    AnalyticsRepo.query!("TRUNCATE TABLE device_component_history")
    on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_component_history") end)

    {:ok, product} = product |> Product.changeset(%{"extensions" => %{"components" => true}}) |> Repo.update()
    # A device is only sent its list while its group is active.
    deployment_group = deployment_group |> Ecto.Changeset.change(is_active: true) |> Repo.update!()
    device = Fixtures.device_fixture(org, product, firmware, %{deployment_id: deployment_group.id})

    Fixtures.device_components_fixture(device, [
      component(@lock, "a", %{"firmware" => "2.2.2"}),
      component(@lock, "b", %{"firmware" => "2.2.1"}),
      component(@probe, "c", %{"firmware" => "1.0"})
    ])

    artifact = Fixtures.component_artifact_fixture(product, user, @lock, %{"version" => "2.2.2"})

    %{product: product, deployment_group: deployment_group, device: device, artifact: artifact}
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

  defp release(context, artifacts) do
    deployment_group = ManagedDeployments.load_current_release(context.deployment_group)

    {:ok, _} =
      ManagedDeployments.create_deployment_release(deployment_group, context.firmware, nil, context.user, %{},
        component_artifacts: artifacts
      )
  end

  defp group_path(org, product, deployment_group), do: ~p"/org/#{org}/#{product}/deployment_groups/#{deployment_group}"

  test "shows how each artifact the release carries is going", context do
    %{conn: conn, org: org, product: product, deployment_group: deployment_group, device: device} = context
    release(context, [context.artifact])

    {:ok, [%{"update_id" => update_id}]} = ComponentUpdates.target_versions(device.id)
    device_info = %DeviceInfo{device_id: device.id, product_id: product.id, org_id: org.id}

    :ok =
      ComponentUpdates.record_status(device_info, %{
        "update_id" => update_id,
        "serial" => "b",
        "status" => "failed",
        "reason" => "rejected"
      })

    conn
    |> visit(group_path(org, product, deployment_group))
    |> assert_has("#rollout-components", text: "counted on that one")
    |> assert_has("#rollout-component-#{context.artifact.uuid}", text: "Yale Door lock")
    |> assert_has("#rollout-component-#{context.artifact.uuid}", text: "firmware 2.2.2")
    |> assert_has("#rollout-component-#{context.artifact.uuid}", text: "1/2 · 1 failed")
    |> assert_has("#rollout-component-#{context.artifact.uuid} a[href$='/components/zwave/0129/lock#model-failures']",
      text: "1 failed"
    )
    |> refute_has("#rollout-components", text: "probe")
    |> assert_has("dt", text: "Components")
    |> assert_has("dd a", text: "2.2.2")
  end

  test "says when the release before sent the same version", context do
    %{conn: conn, org: org, product: product, deployment_group: deployment_group, user: user} = context
    keypad = Fixtures.component_artifact_fixture(product, user, @lock, %{"key" => "keypad_config", "version" => "7"})

    release(context, [context.artifact])
    release(context, [context.artifact, keypad])

    conn
    |> visit(group_path(org, product, deployment_group))
    |> assert_has("#rollout-component-#{context.artifact.uuid}", text: "this release doesn’t change it")
    |> assert_has("#rollout-component-#{context.artifact.uuid}", text: "as #{context.firmware.version} sent it")
    |> assert_has("#rollout-component-#{keypad.uuid}", text: "keypad_config 7")
    |> assert_has("#rollout-component-#{keypad.uuid}", text: "0/2")
    |> refute_has("#rollout-component-#{keypad.uuid}", text: "doesn’t change it")
  end

  test "lists a model with an upload that the release leaves out", context do
    %{conn: conn, org: org, product: product, deployment_group: deployment_group, user: user} = context
    _ = Fixtures.component_artifact_fixture(product, user, @probe, %{"version" => "1.1"})
    release(context, [context.artifact])

    conn
    |> visit(group_path(org, product, deployment_group))
    |> assert_has("#rollout-left-out-zwave-0129-probe", text: "Not in this release")
    |> assert_has("#rollout-left-out-zwave-0129-probe", text: "Left as it is on 1 device")
  end

  test "a release without artifacts has no Components part", context do
    %{conn: conn, org: org, product: product, deployment_group: deployment_group} = context

    conn
    |> visit(group_path(org, product, deployment_group))
    |> assert_has("#rollout")
    |> refute_has("#rollout-components")
    |> refute_has("dt", text: "Components")
  end
end
