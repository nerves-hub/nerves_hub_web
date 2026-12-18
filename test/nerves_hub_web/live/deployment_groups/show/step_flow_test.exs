defmodule NervesHubWeb.Live.DeploymentGroups.Show.StepFlowTest do
  @moduledoc """
  A release's steps on a group's Overview: a pill or an icon per step, which
  the server guesses from the titles' length, and a popover per step.
  """
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Devices.Connections
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.Workflows

  @ten_steps [
    %{"name" => "Canary 1%", "matching_conditions" => %{"tags" => ["canary"], "match_limit" => 2}},
    %{"name" => "Watch canaries", "type" => "monitor", "duration_minutes" => 240},
    %{"name" => "Ring 2 · 10%", "matching_conditions" => %{"tags" => ["ring-2"]}},
    %{"name" => "Watch ring 2", "type" => "monitor", "duration_minutes" => 1440},
    %{"name" => "Sign-off", "type" => "approval_required"},
    %{
      "name" => "Gothenburg sites",
      "matching_conditions" => %{"tags" => ["gothenburg"]},
      "failure_tolerance" => %{"percent" => 10}
    },
    %{"name" => "Watch Gothenburg", "type" => "monitor", "duration_minutes" => 720},
    %{"name" => "Cellular devices", "matching_conditions" => %{"network_interfaces" => ["cellular"]}},
    %{"name" => "Watch cellular", "type" => "monitor", "duration_minutes" => 1440},
    %{"name" => "Remaining devices", "type" => "catch_all"}
  ]

  defp group_with(%{user: user, org: org, org_key: org_key, product: product, tmp_dir: tmp_dir}, steps) do
    firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.0", dir: tmp_dir})

    deployment_group =
      Fixtures.deployment_group_fixture(firmware, %{is_active: true, name: "Flow Group", user: user})

    {:ok, deployment_group} =
      ManagedDeployments.update_deployment_group(
        deployment_group,
        %{workflow_definition: %{"version" => 1, "steps" => steps}},
        user
      )

    for _ <- 1..2 do
      device = Fixtures.device_fixture(org, product, firmware, %{tags: ["canary"], deployment_id: deployment_group.id})
      {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
      :ok = Connections.device_connected(connection.id)
    end

    next_firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.1.0", dir: tmp_dir})

    {:ok, {release, _}} =
      ManagedDeployments.create_deployment_release(deployment_group, next_firmware, nil, user, %{}, broadcast: false)

    {:ok, deployment_group} = ManagedDeployments.get_deployment_group(deployment_group.id)

    %{deployment_group: deployment_group, release: release}
  end

  defp visit_group(conn, %{org: org, product: product, deployment_group: deployment_group}) do
    visit(conn, "/org/#{org.name}/#{product.name}/deployment_groups/#{deployment_group.name}")
  end

  describe "ten steps" do
    setup context, do: group_with(context, @ten_steps)

    test "each is drawn, in order, and too long for pills", %{conn: conn} = context do
      session = visit_group(conn, context)

      session
      |> assert_has("#step-flow[data-flow=icons]")
      |> assert_has("#step-flow li[id^=step-]", count: 10)
      |> assert_has("#step-1 button", text: "Canary 1%")
      |> assert_has("#step-10 button", text: "Remaining devices")

      for {step, number} <- Enum.with_index(@ten_steps, 1) do
        assert_has(session, "#step-popover-#{number}", text: "Step #{number} of 10")
        assert_has(session, "#step-popover-#{number}", text: step["name"])
      end
    end

    test "the step under way says how far it has got, and its popover what's next",
         %{conn: conn, deployment_group: deployment_group, release: release} = context do
      [canary | _] = Workflows.release_steps(release.id)
      {:ok, canary} = Workflows.start_step(deployment_group, canary)
      assert Workflows.claim_devices(deployment_group, canary) == 2

      conn
      |> visit_group(context)
      |> assert_has("#step-1", text: "0/2")
      |> assert_has("#step-popover-1", text: "Step 1 of 10 · Updating")
      |> assert_has("#step-popover-1", text: "Tagged canary, up to 2 devices")
      |> assert_has("#step-popover-1 dl", text: "To go")
      |> assert_has("#step-popover-1", text: "Watch canaries")
      |> assert_has("#step-popover-2", text: "Step 2 of 10 · Not yet")
      |> assert_has("#step-popover-2", text: "After Canary 1%")
      |> assert_has("#step-popover-10", text: "The release is done")
      # It hasn't claimed its devices, so its share can't be counted yet.
      |> assert_has("#step-popover-6 dl", text: "10% failing")
    end
  end

  test "a short workflow starts as titled pills", %{conn: conn} = context do
    context =
      Map.merge(
        context,
        group_with(context, [%{"name" => "Canary"}, %{"name" => "Everyone", "type" => "catch_all"}])
      )

    conn
    |> visit_group(context)
    |> assert_has("#step-flow[data-flow=pills]")
    |> assert_has("#step-flow li[id^=step-]", count: 2)
    |> assert_has("#step-popover-2", text: "Step 2 of 2 · Not yet")
  end
end
