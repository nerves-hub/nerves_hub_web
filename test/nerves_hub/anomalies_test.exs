defmodule NervesHub.AnomaliesTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.Devices
  alias NervesHub.Devices.DeviceFirmware
  alias NervesHub.Extensions.PubSub
  alias NervesHub.Firmwares.FirmwareMetadata
  alias NervesHub.Fixtures
  alias NervesHub.Products.Product
  alias NervesHub.Workers.ComputeAnomalyBands
  alias Phoenix.Socket.Broadcast

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    owner = Fixtures.user_fixture()
    org = Fixtures.org_fixture(owner)
    product = Fixtures.product_fixture(owner, org)
    org_key = Fixtures.org_key_fixture(org, owner, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    %{owner: owner, org: org, product: product, firmware: firmware, device: device}
  end

  defp attrs(device, overrides \\ %{}) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    Map.merge(
      %{
        device_id: device.id,
        key: "mem_used_mb",
        detector: "basic",
        detector_version: "1",
        started_at: DateTime.add(now, -45, :minute),
        detected_at: now,
        usual_low: 1180.0,
        typical: 1210.0,
        usual_high: 1240.0,
        latest: 1302.0,
        latest_at: DateTime.add(now, -15, :minute),
        peak: 1302.0,
        last_outside_at: DateTime.add(now, -15, :minute),
        firmware_uuid: nil
      },
      overrides
    )
  end

  defp set_mode(product, mode), do: product |> Product.anomalies_changeset(mode) |> Repo.update!()

  defp scope(user), do: Scope.for_user(Repo.reload!(user))
  defp scope(user, org), do: user |> scope() |> Scope.put_org(org)

  defp server_admin(user) do
    user |> Ecto.Changeset.change(server_role: :admin) |> Repo.update!()
  end

  defp kinds(device) do
    AuditLog
    |> where(resource_id: ^device.id)
    |> where([a], not is_nil(a.kind))
    |> select([a], a.kind)
    |> Repo.all()
  end

  # Walks a term, and fails on any struct but a `DateTime`, which every node
  # has.
  defp assert_plain(%DateTime{} = term), do: term
  defp assert_plain(term) when is_struct(term), do: flunk("#{inspect(term.__struct__)} isn't plain data")

  defp assert_plain(term) when is_map(term) do
    Enum.each(term, fn {key, value} ->
      assert_plain(key)
      assert_plain(value)
    end)
  end

  defp assert_plain(term) when is_list(term), do: Enum.each(term, &assert_plain/1)
  defp assert_plain(term) when is_tuple(term), do: term |> Tuple.to_list() |> assert_plain()
  defp assert_plain(term) when is_atom(term) or is_number(term) or is_binary(term), do: term

  describe "suspect/2" do
    setup %{product: product}, do: %{product: set_mode(product, :preview)}

    test "raises one anomaly per device, metric and detector", %{product: product, device: device} do
      assert {:ok, %{id: id, stage: :suspected}} = Anomalies.suspect(product.id, attrs(device))
      assert {:error, :already_open} = Anomalies.suspect(product.id, attrs(device))

      # Another metric, or another detector, is an episode of its own.
      assert {:ok, %{id: other}} = Anomalies.suspect(product.id, attrs(device, %{key: "cpu_usage_percent"}))
      assert {:ok, %{id: third}} = Anomalies.suspect(product.id, attrs(device, %{detector: "other"}))

      assert length(Enum.uniq([id, other, third])) == 3
      assert Repo.aggregate(Anomaly, :count) == 3
    end

    test "returns a plain map with the range it left", %{product: product, device: device} do
      assert {:ok, anomaly} = Anomalies.suspect(product.id, attrs(device))

      refute is_struct(anomaly)
      assert %{usual_low: 1180.0, typical: 1210.0, usual_high: 1240.0, org_id: org_id} = anomaly
      assert org_id == product.org_id
    end

    test "raises a new one once the open one has ended", %{product: product, device: device} do
      {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))
      {:ok, _} = Anomalies.finish(id, :recovered, %{ended_at: DateTime.utc_now()})

      assert {:ok, %{id: new_id}} = Anomalies.suspect(product.id, attrs(device))
      refute new_id == id
    end

    test "refuses a device that isn't in the product", context do
      %{owner: owner, org: org, device: device} = context
      other = owner |> Fixtures.product_fixture(org, %{name: "Other"}) |> set_mode(:preview)

      assert {:error, :not_found} = Anomalies.suspect(other.id, attrs(device))
      assert Repo.aggregate(Anomaly, :count) == 0
    end

    test "refuses a product that's off, which nothing judges", %{product: product, device: device} do
      set_mode(product, :off)

      assert {:error, :off} = Anomalies.suspect(product.id, attrs(device))
      assert Repo.aggregate(Anomaly, :count) == 0
    end

    test "announces it on the device's topic", %{product: product, device: device} do
      PubSub.subscribe_reports(device.id)

      {:ok, _} = Anomalies.suspect(product.id, attrs(device))

      assert_receive %Broadcast{event: "anomalies:updated"}
    end
  end

  describe "confirm/2, finish/3 and record_check/2" do
    setup %{product: product}, do: %{product: set_mode(product, :preview)}

    test "confirming sets the stage and when", %{product: product, device: device} do
      {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))
      at = DateTime.truncate(DateTime.utc_now(), :second)

      assert {:ok, %{stage: :confirmed, confirmed_at: ^at, latest: 1350.0}} =
               Anomalies.confirm(id, %{confirmed_at: at, latest: 1350.0})

      assert {:error, :not_suspected} = Anomalies.confirm(id, %{confirmed_at: at})
    end

    test "finishing ends it with its reason, and it can't be changed after", %{product: product, device: device} do
      {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))
      at = DateTime.truncate(DateTime.utc_now(), :second)

      assert {:ok, %{end_reason: :reset, ended_at: ^at}} = Anomalies.finish(id, :reset, %{ended_at: at})

      assert {:error, :not_found} = Anomalies.finish(id, :offline, %{ended_at: at})
      assert {:error, :not_found} = Anomalies.record_check(id, %{latest: 1.0})
      assert {:error, :not_found} = Anomalies.confirm(id, %{confirmed_at: at})
    end

    test "a check records the latest reading and peak", %{product: product, device: device} do
      {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))
      at = DateTime.truncate(DateTime.utc_now(), :second)

      assert {:ok, %{latest: 1320.0, peak: 1400.0, latest_at: ^at, stage: :suspected}} =
               Anomalies.record_check(id, %{latest: 1320.0, peak: 1400.0, latest_at: at})
    end
  end

  describe "visible?/2" do
    test "follows the product's mode, and preview only for a server admin", %{owner: owner, product: product} do
      member = scope(owner)
      admin = owner |> server_admin() |> scope()

      refute Anomalies.visible?(member, set_mode(product, :off))
      refute Anomalies.visible?(admin, set_mode(product, :off))

      refute Anomalies.visible?(member, set_mode(product, :preview))
      assert Anomalies.visible?(admin, set_mode(product, :preview))

      assert Anomalies.visible?(member, set_mode(product, :on))
      assert Anomalies.visible?(admin, set_mode(product, :on))
    end
  end

  describe "a person's reads" do
    test "return nothing unless the product's mode lets the scope see them", context do
      %{owner: owner, product: product, device: device} = context
      product = set_mode(product, :preview)
      {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))
      member = scope(owner)
      admin = owner |> server_admin() |> scope()
      from = DateTime.add(DateTime.utc_now(), -1, :day)
      until = DateTime.utc_now()

      assert Anomalies.open_for_device(member, device) == []
      assert Anomalies.for_device(member, device, from, until) == []
      assert [%Anomaly{id: ^id}] = Anomalies.open_for_device(admin, device)
      assert [%Anomaly{id: ^id}] = Anomalies.for_device(admin, device, from, until)

      # Off hides what was found from everyone. The mode is set directly, as
      # switching off would also end the anomaly.
      set_mode(product, :off)
      assert Anomalies.for_device(member, device, from, until) == []
      assert Anomalies.for_device(admin, device, from, until) == []

      set_mode(product, :on)
      assert [%Anomaly{id: ^id}] = Anomalies.open_for_device(member, device)
    end

    test "keep a member limited to tagged devices to theirs", context do
      %{org: org, product: product, firmware: firmware, device: untagged} = context
      tagged = Fixtures.device_fixture(org, product, firmware, %{tags: ["support"]})
      set_mode(product, :on)

      {:ok, _} = Anomalies.suspect(product.id, attrs(untagged))
      {:ok, %{id: tagged_id}} = Anomalies.suspect(product.id, attrs(tagged))

      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})

      assert Anomalies.open_for_device(scope(member), untagged) == []
      assert [%Anomaly{id: ^tagged_id}] = Anomalies.open_for_device(scope(member), tagged)
    end

    test "stay behind when the device moves to another organization", context do
      %{owner: owner, org: org, product: product, device: device} = context
      set_mode(product, :on)
      {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))

      other_owner = Fixtures.user_fixture()
      other_org = Fixtures.org_fixture(other_owner)
      other_product = other_owner |> Fixtures.product_fixture(other_org) |> set_mode(:on)

      moved =
        device
        |> Ecto.Changeset.change(org_id: other_org.id, product_id: other_product.id)
        |> Repo.update!()

      newcomer = scope(other_owner, other_org)
      assert Anomalies.open_for_device(newcomer, moved) == []
      assert Anomalies.for_device(newcomer, moved, DateTime.add(DateTime.utc_now(), -1, :day), DateTime.utc_now()) == []
      assert {:error, :not_found} = Anomalies.dismiss(newcomer, id, :expected, nil)

      # Its old organization doesn't see the device any more either.
      assert {:error, :not_found} = Anomalies.dismiss(scope(owner, org), id, :expected, nil)
    end

    test "end when the device moves to another product, with their Activity left where they were raised", context do
      %{owner: owner, org: org, product: product, device: device} = context
      set_mode(product, :on)
      {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))
      {:ok, %{id: recovered}} = Anomalies.suspect(product.id, attrs(device, %{key: "cpu_usage_percent"}))
      {:ok, _} = Anomalies.finish(recovered, :recovered, %{ended_at: DateTime.utc_now()})

      other_org = Fixtures.org_fixture(owner, %{name: "receiving-org"})
      other_product = owner |> Fixtures.product_fixture(other_org) |> set_mode(:on)

      assert {:ok, _moved} = Devices.move(device, other_product, owner)

      assert %Anomaly{end_reason: :moved, ended_at: %DateTime{}} = Repo.get!(Anomaly, id)
      assert %Anomaly{end_reason: :recovered} = Repo.get!(Anomaly, recovered)
      assert Anomalies.open_for_product(product.id, "basic") == []

      [moved_entry] =
        AuditLog
        |> where(resource_id: ^device.id, kind: :anomaly_ended)
        |> where([a], like(a.description, "%moved to another product%"))
        |> Repo.all()

      assert moved_entry.org_id == org.id
    end

    test "for_device/4 returns the episodes open at any time in the period", context do
      %{product: product, device: device} = context
      set_mode(product, :on)
      now = DateTime.truncate(DateTime.utc_now(), :second)

      {:ok, %{id: old}} = Anomalies.suspect(product.id, attrs(device, %{started_at: DateTime.add(now, -3, :day)}))
      {:ok, _} = Anomalies.finish(old, :recovered, %{ended_at: DateTime.add(now, -2, :day)})

      {:ok, %{id: recent}} =
        Anomalies.suspect(product.id, attrs(device, %{started_at: DateTime.add(now, -20, :hour)}))

      {:ok, _} = Anomalies.finish(recent, :recovered, %{ended_at: DateTime.add(now, -10, :hour)})
      {:ok, %{id: open}} = Anomalies.suspect(product.id, attrs(device))

      assert [%{id: ^recent}, %{id: ^open}] =
               Anomalies.for_device(scope(context.owner), device, DateTime.add(now, -1, :day), now)
    end
  end

  describe "parse_feedback/1" do
    test "takes the two answers a dismissal form sends, and nothing else" do
      assert Anomalies.parse_feedback("expected") == {:ok, :expected}
      assert Anomalies.parse_feedback("not_a_problem") == {:ok, :not_a_problem}
      assert Anomalies.parse_feedback("recovered") == :error
      assert Anomalies.parse_feedback(nil) == :error
    end
  end

  describe "dismiss/4" do
    test "ends it with the feedback, who gave it and when", %{owner: owner, org: org, product: product, device: device} do
      set_mode(product, :on)
      {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))

      assert {:ok, anomaly} = Anomalies.dismiss(scope(owner, org), id, :expected, "  New cache size  ")

      assert %Anomaly{end_reason: :dismissed, feedback: :expected, note: "New cache size"} = anomaly
      assert anomaly.feedback_by_id == owner.id
      assert anomaly.ended_at
      assert anomaly.feedback_at

      assert {:error, :not_found} = Anomalies.dismiss(scope(owner, org), id, :not_a_problem, nil)
    end

    test "refuses a note that's too long", %{owner: owner, org: org, product: product, device: device} do
      set_mode(product, :on)
      {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))

      assert {:error, %Ecto.Changeset{}} =
               Anomalies.dismiss(scope(owner, org), id, :not_a_problem, String.duplicate("a", 281))

      assert %Anomaly{ended_at: nil} = Repo.get!(Anomaly, id)
    end

    test "can't reach an anomaly the scope can't see", %{owner: owner, org: org, product: product, device: device} do
      set_mode(product, :preview)
      {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))

      assert {:error, :not_found} = Anomalies.dismiss(scope(owner, org), id, :expected, nil)

      stranger = Fixtures.user_fixture()
      set_mode(product, :on)
      assert {:error, :not_found} = Anomalies.dismiss(scope(stranger, org), id, :expected, nil)
    end

    test "keeps to the scope's organization, where the permission was checked", context do
      %{owner: owner, product: product, device: device} = context
      set_mode(product, :on)
      {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))

      # The owner may dismiss in their own organization, but not by way of
      # another one they belong to.
      other_org = Fixtures.org_fixture(owner, %{name: "other-org"})
      assert {:error, :not_found} = Anomalies.dismiss(scope(owner, other_org), id, :expected, nil)
      assert %Anomaly{ended_at: nil} = Repo.get!(Anomaly, id)
    end

    test "says when an update came before it", %{owner: owner, org: org, device: device} = context do
      set_mode(context.product, :on)
      now = DateTime.truncate(DateTime.utc_now(), :second)
      device = Repo.reload!(device)

      {:ok, %{id: id}} = Anomalies.suspect(context.product.id, attrs(device))
      [anomaly] = Anomalies.open_for_device(scope(owner, org), device)

      install = fn version, at ->
        Repo.insert!(%DeviceFirmware{
          device_id: device.id,
          firmware_metadata: %FirmwareMetadata{
            uuid: Ecto.UUID.generate(),
            version: version,
            product: "valid product",
            architecture: "x86_64",
            platform: "platform"
          },
          inserted_at: %{at | microsecond: {0, 6}}
        })
      end

      Repo.delete_all(where(DeviceFirmware, device_id: ^device.id))
      assert Anomalies.update_before(anomaly) == nil

      # Its first firmware isn't an update.
      install.("2.4.0", DateTime.add(now, -10, :day))
      assert Anomalies.update_before(anomaly) == nil

      install.("2.4.1", DateTime.add(now, -2, :day))
      assert Anomalies.update_before(anomaly) == "2.4.1"
      assert id == anomaly.id
    end
  end

  describe "Activity entries" do
    test "are written for each stage while the product is on", %{
      owner: owner,
      org: org,
      product: product,
      device: device
    } do
      set_mode(product, :on)
      at = DateTime.truncate(DateTime.utc_now(), :second)

      {:ok, %{id: first}} = Anomalies.suspect(product.id, attrs(device))
      {:ok, _} = Anomalies.confirm(first, %{confirmed_at: at})
      {:ok, _} = Anomalies.record_check(first, %{latest: 1300.0})
      {:ok, _} = Anomalies.finish(first, :recovered, %{ended_at: at})

      {:ok, %{id: second}} = Anomalies.suspect(product.id, attrs(device))
      {:ok, _} = Anomalies.dismiss(scope(owner, org), second, :not_a_problem, "Just a test")

      assert Enum.sort(kinds(device)) ==
               Enum.sort([
                 :anomaly_suspected,
                 :anomaly_confirmed,
                 :anomaly_ended,
                 :anomaly_suspected,
                 :anomaly_dismissed
               ])

      descriptions = AuditLog |> where(resource_id: ^device.id) |> select([a], a.description) |> Repo.all()

      assert "Memory anomaly suspected on device #{device.identifier}: 1,302 MB, usually 1,180–1,240 MB" in descriptions

      assert Enum.any?(
               descriptions,
               &(&1 =~ "dismissed the memory anomaly on device #{device.identifier} as not a problem: \"Just a test\"")
             )
    end

    test "aren't written in preview", %{owner: owner, org: org, product: product, device: device} do
      set_mode(product, :preview)
      admin = owner |> server_admin() |> scope(org)
      at = DateTime.truncate(DateTime.utc_now(), :second)

      {:ok, %{id: first}} = Anomalies.suspect(product.id, attrs(device))
      {:ok, _} = Anomalies.confirm(first, %{confirmed_at: at})
      {:ok, _} = Anomalies.finish(first, :offline, %{ended_at: at})
      {:ok, %{id: second}} = Anomalies.suspect(product.id, attrs(device))
      {:ok, _} = Anomalies.dismiss(admin, second, :expected, nil)

      assert kinds(device) == []
    end
  end

  describe "modes" do
    test "members switch between off and on, but not out of preview", %{product: product} do
      assert {:ok, %Product{anomalies: :on} = product} = Anomalies.switch(product, :on)
      assert {:ok, %Product{anomalies: :off} = product} = Anomalies.switch(product, :off)

      {:ok, product} = Anomalies.set_preview(product, :preview)
      assert {:error, :in_preview} = Anomalies.switch(product, :on)
      assert {:error, :in_preview} = Anomalies.switch(product, :off)

      assert {:ok, %Product{anomalies: :off} = product} = Anomalies.set_preview(product, :off)

      # Once members turn it on, it's theirs to turn off.
      {:ok, product} = Anomalies.switch(product, :on)
      assert {:error, :on} = Anomalies.set_preview(product, :off)
      assert {:error, :on} = Anomalies.set_preview(product, :preview)
    end

    test "work out the usual ranges at once when a product starts being judged", %{product: product} do
      args = %{product_id: product.id}

      {:ok, product} = Anomalies.switch(product, :on)
      assert_enqueued(worker: ComputeAnomalyBands, args: args)

      # Switching off, or on again when it already is, queues nothing more.
      Repo.delete_all(Oban.Job)
      {:ok, _on} = Anomalies.switch(product, :on)
      {:ok, product} = Anomalies.switch(product, :off)
      refute_enqueued(worker: ComputeAnomalyBands)

      {:ok, product} = Anomalies.set_preview(product, :preview)
      assert_enqueued(worker: ComputeAnomalyBands, args: args)

      # A refused change, or leaving preview, queues nothing.
      Repo.delete_all(Oban.Job)
      assert {:error, :in_preview} = Anomalies.switch(product, :on)
      {:ok, _off} = Anomalies.set_preview(product, :off)
      refute_enqueued(worker: ComputeAnomalyBands)
    end

    test "go by the product's mode as stored, not the copy a page loaded", %{product: product} do
      # `product` stays as loaded, off, throughout.
      {:ok, _preview} = Anomalies.set_preview(product, :preview)
      assert {:error, :in_preview} = Anomalies.switch(product, :on)
      assert Repo.reload!(product).anomalies == :preview

      {:ok, _off} = Anomalies.set_preview(product, :off)
      {:ok, _on} = Anomalies.switch(product, :on)
      assert {:error, :on} = Anomalies.set_preview(product, :preview)
      assert Repo.reload!(product).anomalies == :on
    end

    test "switching off ends the open anomalies, with Activity entries only if it was on", context do
      %{product: product, device: device} = context
      {:ok, product} = Anomalies.switch(product, :on)
      {:ok, %{id: open}} = Anomalies.suspect(product.id, attrs(device))
      {:ok, %{id: recovered}} = Anomalies.suspect(product.id, attrs(device, %{key: "cpu_usage_percent"}))
      {:ok, %{ended_at: recovered_at}} = Anomalies.finish(recovered, :recovered, %{ended_at: DateTime.utc_now()})
      PubSub.subscribe_reports(device.id)

      assert {:ok, %Product{anomalies: :off} = product} = Anomalies.switch(product, :off)

      assert %Anomaly{end_reason: :switched_off, ended_at: %DateTime{}} = Repo.get!(Anomaly, open)
      assert %Anomaly{end_reason: :recovered, ended_at: ^recovered_at} = Repo.get!(Anomaly, recovered)
      assert_receive %Broadcast{event: "anomalies:updated"}

      descriptions = AuditLog |> where(resource_id: ^device.id) |> select([a], a.description) |> Repo.all()

      assert Enum.any?(
               descriptions,
               &(&1 =~
                   "Memory anomaly ended on device #{device.identifier}: anomalies were switched off for its product")
             )

      # Turning it on again brings nothing back open.
      {:ok, product} = Anomalies.switch(product, :on)
      assert Anomalies.open_for_product(product.id, "basic") == []

      # Out of preview, it ends them too, and writes nothing, as preview doesn't.
      {:ok, product} = Anomalies.switch(product, :off)
      {:ok, product} = Anomalies.set_preview(product, :preview)
      {:ok, %{id: previewed}} = Anomalies.suspect(product.id, attrs(device))
      ended_entries = Enum.count(kinds(device), &(&1 == :anomaly_ended))

      {:ok, _off} = Anomalies.set_preview(product, :off)
      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, previewed)
      assert Enum.count(kinds(device), &(&1 == :anomaly_ended)) == ended_entries
    end

    test "get_product/1 finds a product by ID, in any organization, unless it was deleted", context do
      %{product: product, org: org} = context
      assert {:ok, %Product{id: id, org: %{id: org_id}}} = Anomalies.get_product(product.id)
      assert {id, org_id} == {product.id, org.id}

      # A number too long for an ID, as a URL can carry, isn't one.
      assert {:error, :not_found} = Anomalies.get_product(99_999_999_999_999_999_999)

      product |> Ecto.Changeset.change(deleted_at: DateTime.truncate(DateTime.utc_now(), :second)) |> Repo.update!()
      assert {:error, :not_found} = Anomalies.get_product(product.id)
    end

    test "find_products/1 finds a product by ID or by part of its name, in any organization", context do
      %{product: product, org: org} = context
      other_org = Fixtures.org_fixture(Fixtures.user_fixture())
      other = Fixtures.product_fixture(context.owner, other_org, %{name: "#{product.name}-gateway"})

      assert [%Product{id: id, org: %{id: org_id}}] = Anomalies.find_products(" #{product.id} ")
      assert {id, org_id} == {product.id, org.id}

      assert product.name |> Anomalies.find_products() |> Enum.map(& &1.id) |> Enum.sort() ==
               Enum.sort([product.id, other.id])

      assert Anomalies.find_products("%") == []
      assert Anomalies.find_products("99999999999999999999") == []
      assert Anomalies.find_products("") == []
    end
  end

  # What another application in the cluster calls, and the shapes it gets
  # back. It has none of NervesHub's modules, so anything but plain data
  # arrives as a map it can't use, and a renamed or missing key breaks it.
  describe "called over :erpc" do
    @fields ~w(id org_id product_id device_id key direction detector detector_version stage started_at
               detected_at confirmed_at usual_low typical usual_high latest latest_at peak last_outside_at
               firmware_uuid ended_at end_reason feedback feedback_by_id feedback_at note metadata)a

    setup %{product: product}, do: %{product: set_mode(product, :preview)}

    defp external(device, overrides \\ %{}) do
      attrs(device, Map.merge(%{detector: "external", detector_version: "2026.12.1"}, overrides))
    end

    defp assert_fields(anomaly) do
      assert anomaly |> Map.keys() |> Enum.sort() == Enum.sort(@fields)
      assert_plain(anomaly)
    end

    test "suspect/2 takes atom-keyed attributes and returns a plain map of every field", context do
      %{product: product, device: device, firmware: firmware} = context
      metadata = %{"forecast" => [1250.0, 1262.5], "model" => %{"name" => "m", "quantile" => 0.9}}

      assert {:ok, anomaly} =
               Anomalies.suspect(product.id, external(device, %{metadata: metadata, firmware_uuid: firmware.uuid}))

      assert_fields(anomaly)

      assert %{detector: "external", detector_version: "2026.12.1", stage: :suspected, direction: :up} = anomaly
      assert %DateTime{} = anomaly.started_at
      assert anomaly.firmware_uuid == firmware.uuid
      assert anomaly.metadata == metadata
      assert {anomaly.org_id, anomaly.product_id, anomaly.device_id} == {product.org_id, product.id, device.id}
    end

    test "record_check/2, confirm/2 and finish/3 return the same plain map, and atoms for errors", context do
      %{product: product, device: device} = context
      {:ok, %{id: id}} = Anomalies.suspect(product.id, external(device))
      at = DateTime.truncate(DateTime.utc_now(), :second)

      assert {:ok, checked} =
               Anomalies.record_check(id, %{latest: 1320.0, latest_at: at, peak: 1400.0, last_outside_at: at})

      assert_fields(checked)
      assert %{latest: 1320.0, peak: 1400.0} = checked

      assert {:ok, confirmed} = Anomalies.confirm(id, %{confirmed_at: at, metadata: %{"score" => 4.2}})
      assert_fields(confirmed)
      assert %{stage: :confirmed, confirmed_at: ^at, metadata: %{"score" => 4.2}} = confirmed
      assert {:error, :not_suspected} = Anomalies.confirm(id, %{confirmed_at: at})

      assert {:ok, ended} = Anomalies.finish(id, :recovered, %{ended_at: at})
      assert_fields(ended)
      assert %{end_reason: :recovered, ended_at: ^at} = ended

      assert {:error, :not_found} = Anomalies.record_check(id, %{latest: 1.0})
      assert {:error, :not_found} = Anomalies.confirm(id, %{confirmed_at: at})
      assert {:error, :not_found} = Anomalies.finish(id, :offline, %{ended_at: at})
      assert {:error, :not_found} = Anomalies.finish(id + 1_000_000, :offline, %{ended_at: at})
    end

    test "open_for_product/2 returns plain maps of that detector's open anomalies only", context do
      %{product: product, device: device} = context
      {:ok, %{id: basic}} = Anomalies.suspect(product.id, attrs(device))
      {:ok, %{id: external}} = Anomalies.suspect(product.id, external(device))
      {:ok, %{id: ended}} = Anomalies.suspect(product.id, external(device, %{key: "cpu_usage_percent"}))
      {:ok, _} = Anomalies.finish(ended, :offline, %{ended_at: DateTime.utc_now()})

      assert [%{id: ^external} = anomaly] = Anomalies.open_for_product(product.id, "external")
      assert_fields(anomaly)

      assert [%{id: ^basic}] = Anomalies.open_for_product(product.id, "basic")
      assert Anomalies.open_for_product(product.id, "another") == []
    end

    test "dismissed_since/2 returns plain maps of what was dismissed, and when", context do
      %{owner: owner, org: org, product: product, device: device} = context
      {:ok, %{id: id}} = Anomalies.suspect(product.id, external(device))
      {:ok, _} = owner |> server_admin() |> scope(org) |> Anomalies.dismiss(id, :not_a_problem, "Planned load test")

      assert [dismissed] = Anomalies.dismissed_since(product.id, DateTime.add(DateTime.utc_now(), -1, :hour))
      assert_plain(dismissed)
      assert dismissed |> Map.keys() |> Enum.sort() == [:detector, :device_id, :feedback_at, :key]
      assert %{device_id: device_id, key: "mem_used_mb", detector: "external", feedback_at: %DateTime{}} = dismissed
      assert device_id == device.id

      assert Anomalies.dismissed_since(product.id, DateTime.add(DateTime.utc_now(), 1, :hour)) == []
    end

    test "judged_product_ids/0 returns the IDs of the products in preview or on", context do
      %{owner: owner, org: org, product: preview} = context
      on = owner |> Fixtures.product_fixture(org, %{name: "on"}) |> set_mode(:on)
      _off = Fixtures.product_fixture(owner, org, %{name: "off"})

      owner
      |> Fixtures.product_fixture(org, %{name: "deleted"})
      |> set_mode(:on)
      |> Ecto.Changeset.change(deleted_at: DateTime.truncate(DateTime.utc_now(), :second))
      |> Repo.update!()

      ids = Anomalies.judged_product_ids()

      assert Enum.all?(ids, &is_integer/1)
      assert Enum.sort(ids) == Enum.sort([preview.id, on.id])
    end

    test "two detectors each keep an anomaly open on the same device and metric", context do
      %{product: product, device: device} = context
      {:ok, %{id: basic}} = Anomalies.suspect(product.id, attrs(device))
      {:ok, %{id: external}} = Anomalies.suspect(product.id, external(device))

      assert {:error, :already_open} = Anomalies.suspect(product.id, external(device))

      {:ok, _} = Anomalies.finish(external, :recovered, %{ended_at: DateTime.utc_now()})

      assert [%{id: ^basic, ended_at: nil}] = Anomalies.open_for_product(product.id, "basic")
      assert Anomalies.open_for_product(product.id, "external") == []
    end
  end

  test "format helpers read as a person reads them" do
    assert Anomalies.format_value("mem_used_mb", 1302.4) == "1,302 MB"
    assert Anomalies.format_value("cpu_usage_percent", 76.6) == "77%"
    assert Anomalies.format_value("load_1min", 3.64) == "3.6"
    assert Anomalies.format_range("mem_used_mb", 1180.0, 1240.0) == "1,180–1,240 MB"
    assert Anomalies.format_range("disk_used_percentage", 64.2, 64.4) == "64%"
    assert Anomalies.format_duration(45 * 60) == "45 min"
    assert Anomalies.format_duration(6 * 3600 + 30 * 60) == "6 h 30 min"
    assert Anomalies.format_duration(2 * 86_400 + 4 * 3600) == "2 days 4 h"
  end
end
