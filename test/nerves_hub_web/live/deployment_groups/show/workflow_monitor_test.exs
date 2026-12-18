defmodule NervesHubWeb.Live.DeploymentGroups.Show.WorkflowMonitorTest do
  @moduledoc """
  A monitor step on a group's page, the groups list and the Settings tab:
  watching, stopped, ended early, and the devices it watches.
  """
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Devices
  alias NervesHub.Devices.Connections
  alias NervesHub.Firmwares
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Status
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.Orchestrator.WorkflowCoordinator
  alias NervesHub.ManagedDeployments.Workflows
  alias NervesHub.Repo

  defp definition(monitor) do
    %{
      "version" => 1,
      "steps" => [
        %{"name" => "Canary", "matching_conditions" => %{"tags" => ["canary"]}},
        Map.merge(
          %{
            "name" => "Watch canaries",
            "type" => "monitor",
            "duration_minutes" => 1440,
            "failure_tolerance" => %{"devices" => 2}
          },
          monitor
        )
      ]
    }
  end

  defp monitor_group(%{user: user, org: org, org_key: org_key, product: product, tmp_dir: tmp_dir}, monitor \\ %{}) do
    firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.0", dir: tmp_dir})

    deployment_group =
      Fixtures.deployment_group_fixture(firmware, %{is_active: true, name: "Watched Group", user: user})

    {:ok, deployment_group} =
      ManagedDeployments.update_deployment_group(deployment_group, %{workflow_definition: definition(monitor)}, user)

    canaries =
      for _ <- 1..3 do
        device =
          Fixtures.device_fixture(org, product, firmware, %{tags: ["canary"], deployment_id: deployment_group.id})

        {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
        :ok = Connections.device_connected(connection.id)
        device
      end

    next_firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.1.0", dir: tmp_dir})

    {:ok, {release, _}} =
      ManagedDeployments.create_deployment_release(deployment_group, next_firmware, nil, user, %{}, broadcast: false)

    {:ok, deployment_group} = ManagedDeployments.get_deployment_group(deployment_group.id)

    # The canary step claims them, they take the release, and the monitor
    # step starts watching.
    assert Workflows.claim_devices(deployment_group, step(release, 1)) == 3
    {:ok, metadata} = Firmwares.metadata_from_firmware(next_firmware)

    canaries =
      Enum.map(canaries, fn device ->
        {:ok, device} = Devices.update_firmware_metadata(device, metadata, :validated, false)

        Fixtures.update_attempt(device, :succeeded,
          firmware: next_firmware,
          deployment_group: deployment_group,
          health_status_before: :healthy,
          ended_at: DateTime.add(DateTime.utc_now(), -3, :hour)
        )

        device
      end)

    WorkflowCoordinator.schedule_updates(deployment_group)
    WorkflowCoordinator.schedule_updates(deployment_group)
    assert step(release, 2).status == :in_progress

    %{deployment_group: deployment_group, release: release, canaries: canaries}
  end

  defp step(release, number), do: release.id |> Workflows.release_steps() |> Enum.find(&(&1.number == number))

  defp unhealthy(device) do
    {:ok, _} = Fixtures.device_health_fixture(%{device_id: device.id, status: :unhealthy})
    device
  end

  defp visit_group(conn, %{org: org, product: product, deployment_group: deployment_group}) do
    visit(conn, "/org/#{org.name}/#{product.name}/deployment_groups/#{deployment_group.name}")
  end

  describe "while it watches" do
    setup context, do: monitor_group(context)

    test "the group is Monitoring, and the step counts down", %{conn: conn, canaries: [worse | _]} = context do
      unhealthy(worse)

      conn
      |> visit_group(context)
      |> assert_has("#deployment-group-header", text: "Monitoring")
      |> assert_has("#step-2", text: "1 got worse")
      |> assert_has("#step-2 > div:not([data-step-popover])", text: "h left")
      |> assert_has("#step-popover-2", text: "Step 2 of 3 · Watching")
      |> assert_has("#step-popover-2", text: "Watches Canary for 24 hours")
      |> assert_has("#step-popover-2", text: "1 of the 2 that stop it")
      |> refute_has("#unreached")
      |> assert_has("#watch-title", text: "Watch canaries")
      |> assert_has("#watch", text: "The 3 devices Canary updated, each compared with its health before updating")
      |> assert_has("#watch", text: "left of 24 h")
      |> assert_has("#watch-#{worse.id}", text: worse.identifier)
      |> assert_has("#watch-#{worse.id}", text: "Healthy")
      |> assert_has("#watch-#{worse.id}", text: "Unhealthy")
      |> assert_has("#watch", text: "+ 2 the same as before")
    end

    test "Show all draws a square for every device", %{conn: conn, canaries: [worse | _]} = context do
      unhealthy(worse)

      conn
      |> visit_group(context)
      |> refute_has("#watch", text: "Same as before")
      |> unwrap(&(&1 |> element("#watch-show-all") |> render_click()))
      |> assert_has("#watch [aria-label='Devices watched'] li", count: 3)
      |> assert_has("#watch", text: "Same as before 2")
      |> refute_has("#watch", text: "the same as before")
    end

    test "ending the watch early asks first, then moves on", %{conn: conn, release: release} = context do
      conn
      |> visit_group(context)
      |> click_button("End watch early")
      |> assert_has("#end-watch h2", text: "End Watch canaries early?")
      |> assert_has("#end-watch", text: "0 of the 3 devices got worse")
      |> within("#end-watch", &click_button(&1, "End watch and continue"))
      |> assert_has("div", text: "Watch canaries ended early. The release carries on with the next step.")
      |> refute_has("#watch")

      assert step(release, 2).status == :skipped
    end

    test "the X dismisses the detection behind a device's status",
         %{conn: conn, canaries: [worse | _], product: product, user: user} = context do
      # Flapping counts as Unhealthy here, so it's what made the device worse.
      {:ok, _} = HealthDetections.save_health_status(product, %{"flapping" => "unhealthy"}, user)

      detection = Fixtures.flapping_detection_fixture(worse)
      Repo.transaction(fn -> Status.update([worse.id]) end)

      conn
      |> visit_group(context)
      |> assert_has("#watch-#{worse.id}", text: "Flapping connections")
      |> unwrap(&(&1 |> element("#watch-dismiss-#{worse.id}") |> render_click()))
      |> assert_has("#watch-dismiss h2", text: "Dismiss Flapping connections on #{worse.identifier}?")
      |> within("#watch-dismiss-form", &choose(&1, "Expected change", exact: false))
      |> click_button("#watch-dismiss button[form=watch-dismiss-form]", "Dismiss")
      |> assert_has("div", text: "dismissed on #{worse.identifier}")
      |> refute_has("#watch-#{worse.id}")

      assert %Detection{end_reason: :dismissed, feedback: :expected} = Repo.reload(detection)
    end
  end

  describe "once it stops" do
    setup context do
      context = Map.merge(context, monitor_group(context))
      context.canaries |> Enum.take(2) |> Enum.each(&unhealthy/1)
      WorkflowCoordinator.schedule_updates(context.deployment_group)
      assert step(context.release, 2).status == :error
      context
    end

    test "says how many got worse, with Skip step and Watch again", %{conn: conn} = context do
      conn
      |> visit_group(context)
      |> assert_has("#deployment-group-header", text: "Stopped")
      |> assert_has("#deployment-group-callout", text: "Step 2, Watch canaries, stopped.")
      |> assert_has("#deployment-group-callout", text: "2 of the 3 devices it watches got worse after updating to")
      |> assert_has("#deployment-group-callout", text: "reaching the step’s limit of 2")
      |> assert_has("#step-2", text: "2 got worse")
      |> assert_has("#step-popover-2", text: "Step 2 of 3 · Stopped")
      |> assert_has("#step-popover-2", text: "2 of the 2 that stop it")
      |> assert_has("#watch", text: "of 24 h watched")
      |> assert_has("#watch", text: "Got worse 2 · limit 2")
    end

    test "Watch again is refused while the devices that stopped it are still worse",
         %{conn: conn, release: release} = context do
      conn
      |> visit_group(context)
      |> click_button("Watch again")
      |> assert_has("div",
        text:
          "Watching again would stop the step at once: 2 devices it watches are still worse. Dismiss what's behind their status, or skip the step."
      )

      assert step(release, 2).status == :error
    end

    test "Watch again starts a new watch once fewer are worse than stop it",
         %{conn: conn, release: release, canaries: [recovered | _]} = context do
      {:ok, _} = Fixtures.device_health_fixture(%{device_id: recovered.id, status: :healthy})

      conn
      |> visit_group(context)
      |> click_button("Watch again")
      |> assert_has("div", text: "Watch canaries is watching again, for another 24 hours.")

      assert step(release, 2).status == :in_progress
      refute WorkflowCoordinator.schedule_updates(context.deployment_group)
      assert step(release, 2).status == :in_progress
    end

    test "skipping asks first, in the watch's words", %{conn: conn, release: release} = context do
      conn
      |> visit_group(context)
      |> within("#deployment-group-callout", &click_button(&1, "Skip step"))
      |> assert_has("#skip-step", text: "even though 2 devices got worse after updating")
      |> assert_has("#skip-step", text: "Watch again starts a new 24 hours instead")
      |> within("#skip-step", &click_button(&1, "Skip step"))
      |> assert_has("div", text: "Watch canaries skipped. The release carries on with the next step.")

      assert step(release, 2).status == :skipped
    end

    test "the groups list holds it under Needs you, with why each counts",
         %{conn: conn, org: org, product: product} = context do
      conn
      |> visit("/org/#{org.name}/#{product.name}/deployment_groups")
      |> assert_has("#needs-you-#{context.deployment_group.id}", text: "2 of the 3 devices it watches got worse")
      |> assert_has("#needs-you-#{context.deployment_group.id}", text: "2 Unhealthy")
      |> assert_has("#needs-you-#{context.deployment_group.id} button", text: "Watch again")
    end
  end

  test "a group watching is running on its own in the list", %{conn: conn, org: org, product: product} = context do
    context = Map.merge(context, monitor_group(context))

    conn
    |> visit("/org/#{org.name}/#{product.name}/deployment_groups")
    |> refute_has("#needs-you-#{context.deployment_group.id}")
    |> assert_has("tr, [role=row], article", text: "Monitoring")
    |> assert_has("tr, [role=row], article", text: "Watching 3")
  end

  describe "the Settings tab" do
    setup context, do: monitor_group(context)

    test "lists the monitor step with what it watches and when it stops", %{conn: conn} = context do
      conn
      |> visit(
        "/org/#{context.org.name}/#{context.product.name}/deployment_groups/#{context.deployment_group.name}/settings"
      )
      |> assert_has("#workflow-steps li", text: "Monitor")
      |> assert_has("#workflow-steps li", text: "Watches Canary for 24 hours")
      |> assert_has("#workflow-steps li", text: "Compared with their health before updating")
      |> assert_has("#workflow-steps li", text: "Stops when 2 get worse")
      |> refute_has("#workflow-nothing-to-watch")
    end

    test "warns when nothing in the product counts toward its level",
         %{conn: conn, product: product, user: user} = context do
      {:ok, _} = HealthDetections.save_health_status(product, %{"threshold_alert" => "warning"}, user)

      conn
      |> visit(
        "/org/#{context.org.name}/#{context.product.name}/deployment_groups/#{context.deployment_group.name}/settings"
      )
      |> assert_has("#workflow-nothing-to-watch",
        text: "counts toward Unhealthy yet, so Watch canaries only catches devices that revert or go quiet."
      )
    end
  end
end
