defmodule NervesHub.ManagedDeployments.WorkflowPreviewTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments.WorkflowDraft
  alias NervesHub.ManagedDeployments.WorkflowPreview
  alias NervesHub.Repo

  # A fleet as `fleet/1` reads it: 60 in Gothenburg over Wi-Fi, 30 in
  # Stockholm over cellular, 10 that have never connected.
  @fleet %{
    total: 100,
    buckets: [
      %{tags: MapSet.new(["gothenburg"]), interface: :wifi, count: 60},
      %{tags: MapSet.new(["stockholm"]), interface: :cellular, count: 30},
      %{tags: MapSet.new([]), interface: nil, count: 10}
    ]
  }

  defp counts(steps), do: steps |> WorkflowDraft.from_definition() |> WorkflowPreview.counts(@fleet)
  defp devices(counts), do: Enum.map(counts, & &1.devices)

  defp update(conditions), do: %{"name" => "Step", "matching_conditions" => conditions}

  describe "counts/2" do
    test "a share is of what earlier steps left, and the rest goes to the last step" do
      counts =
        counts(%{
          "steps" => [
            update(%{"match_percent" => 10}),
            update(%{"match_percent" => 50})
          ]
        })

      # 90 have connected: 10% is 9, half the 81 left is 41, and the never
      # connected 10 only ever reach the last step.
      assert devices(counts) == [9, 41, 50]
      assert Enum.map(counts, & &1.left) == [100, 91, 50]
    end

    test "tags and interfaces narrow what a step matches" do
      counts =
        counts(%{
          "steps" => [
            update(%{"tags" => ["gothenburg"], "match_limit" => nil}),
            update(%{"network_interfaces" => ["cellular"], "match_limit" => 5})
          ]
        })

      assert devices(counts) == [60, 5, 35]
      assert Enum.map(counts, & &1.matching) == [60, 30, 35]
    end

    test "conditions that say nothing of a limit take 10, as they always have" do
      assert devices(counts(%{"steps" => [update(%{"tags" => ["stockholm"]})]})) == [10, 90]
    end

    test "a step without conditions takes every device that has connected" do
      assert devices(counts(%{"steps" => [%{"name" => "Everyone"}]})) == [90, 10]
    end

    test "a watch watches every earlier update, or only the one before it" do
      watch = fn watch -> %{"type" => "monitor", "name" => "Watch", "duration_minutes" => 60, "watch" => watch} end

      steps = [update(%{"match_limit" => 3}), update(%{"match_limit" => 4})]

      assert [3, 4, 7, 93] = devices(counts(%{"steps" => steps ++ [watch.("all_updated")]}))
      assert [3, 4, 4, 93] = devices(counts(%{"steps" => steps ++ [watch.("previous_step")]}))
    end

    test "sign-off takes no devices" do
      assert [9, 0, 91] =
               devices(
                 counts(%{
                   "steps" => [update(%{"match_percent" => 10}), %{"type" => "approval_required", "name" => "Sign-off"}]
                 })
               )
    end
  end

  describe "step_minutes/3" do
    test "an update step goes in batches, a watch for its length, and sign-off is unknown" do
      steps =
        WorkflowDraft.from_definition(%{
          "steps" => [
            %{"name" => "Canary", "matching_conditions" => %{"match_limit" => 53}, "concurrent_updates" => 5},
            %{"type" => "monitor", "name" => "Watch", "duration_minutes" => 1440},
            %{"type" => "approval_required", "name" => "Sign-off"}
          ]
        })

      counts = [%{devices: 53}, %{devices: 53}, %{devices: 0}, %{devices: 432}]

      # 11 batches of 4 minutes, then 44 batches of 10.
      assert WorkflowPreview.step_minutes(steps, counts, 240) == [44, 1440, nil, 176]
    end
  end

  describe "fleet/1" do
    setup do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user)
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user)
      firmware = Fixtures.firmware_fixture(org_key, product)
      deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user})

      %{org: org, product: product, firmware: firmware, deployment_group: deployment_group}
    end

    defp device(context, tags, interface) do
      %{org: org, product: product, firmware: firmware, deployment_group: deployment_group} = context
      device = Fixtures.device_fixture(org, product, firmware, %{tags: tags, deployment_id: deployment_group.id})

      if interface do
        {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id)
        :ok = Connections.device_connected(connection.id)
        connection |> Ecto.Changeset.change(network_interface: interface) |> Repo.update!()
      end

      device
    end

    test "rolls the group's devices up by tags and interface", context do
      device(context, ["gothenburg"], :wifi)
      device(context, ["gothenburg"], :wifi)
      device(context, ["stockholm"], :cellular)
      device(context, nil, nil)

      %{total: 4, buckets: buckets} = WorkflowPreview.fleet(context.deployment_group)

      assert %{count: 2, interface: :wifi} = Enum.find(buckets, &MapSet.member?(&1.tags, "gothenburg"))
      assert %{count: 1, interface: :cellular} = Enum.find(buckets, &MapSet.member?(&1.tags, "stockholm"))
      assert %{count: 1} = Enum.find(buckets, &is_nil(&1.interface))
    end

    test "leaves out deleted devices and other groups' devices", context do
      %{org: org, product: product, firmware: firmware} = context
      deleted = device(context, ["a"], :wifi)
      {:ok, _} = NervesHub.Devices.delete_device(deleted)
      Fixtures.device_fixture(org, product, firmware, %{tags: ["a"]})

      assert %{total: 0, buckets: []} = WorkflowPreview.fleet(context.deployment_group)
    end

    test "the devices a new group would start with", context do
      %{org: org, product: product, firmware: firmware} = context
      Fixtures.device_fixture(org, product, firmware, %{tags: ["a", "b"]})
      Fixtures.device_fixture(org, product, firmware, %{tags: ["a"]})
      device(context, ["a", "b"], :wifi)

      assert %{total: 1} = WorkflowPreview.unassigned_fleet(product, ["a", "b"])
      assert %{total: 2} = WorkflowPreview.unassigned_fleet(product, ["a", "b"], match: :any)
      assert %{total: 2} = WorkflowPreview.unassigned_fleet(product, [])
    end

    test "a new group's devices run its firmware's platform, architecture and version", context do
      %{org: org, product: product, firmware: firmware} = context
      Fixtures.device_fixture(org, product, firmware)
      Fixtures.device_fixture(org, product, firmware, %{platform: "elsewhere"})

      assert %{total: 2} = WorkflowPreview.unassigned_fleet(product, [])
      assert %{total: 1} = WorkflowPreview.unassigned_fleet(product, [], platform: firmware.platform)
      assert %{total: 0} = WorkflowPreview.unassigned_fleet(product, [], architecture: "something-else")

      assert %{total: 2} = WorkflowPreview.unassigned_fleet(product, [], version: "== #{firmware.version}")
      assert %{total: 0} = WorkflowPreview.unassigned_fleet(product, [], version: "> 99.0.0")

      # The form refuses one that doesn't parse, so it narrows nothing here.
      assert %{total: 2} = WorkflowPreview.unassigned_fleet(product, [], version: "soon")
    end

    test "how long an update takes: the group's, the product's, or an assumed 5 minutes", context do
      %{deployment_group: deployment_group, product: product, firmware: firmware} = context
      assert WorkflowPreview.typical_update(deployment_group) == {300, :assumed}

      device = device(context, [], :wifi)
      now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

      for {seconds, group_id} <- [{120, nil}, {240, deployment_group.id}, {600, deployment_group.id}] do
        Repo.insert!(%DeviceUpdateAttempt{
          device_id: device.id,
          product_id: product.id,
          deployment_id: group_id,
          firmware_id: firmware.id,
          firmware_uuid: firmware.uuid,
          status: :succeeded,
          inserted_at: NaiveDateTime.add(now, -seconds),
          updated_at: now,
          ended_at: DateTime.from_naive!(now, "Etc/UTC")
        })
      end

      assert WorkflowPreview.typical_update(deployment_group) == {240, :group}
      assert WorkflowPreview.typical_update(product) == {240, :product}
    end
  end
end
