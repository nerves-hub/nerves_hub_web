defmodule NervesHub.AnomaliesTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Anomalies.Metric
  alias NervesHub.Anomalies.RangeRun
  alias NervesHub.AuditLogs
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.Devices
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceFirmware
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Extensions.PubSub
  alias NervesHub.Firmwares.FirmwareMetadata
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.Products.Product
  alias NervesHub.Support.Queries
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

    test "refuses a device id that isn't an id", %{product: product, device: device} do
      assert {:error, :not_found} = Anomalies.suspect(product.id, attrs(device, %{device_id: "abc"}))
      assert Anomalies.suspect_all(product.id, [attrs(device, %{device_id: "abc"})]) == [{:error, :not_found}]
    end

    test "refuses a metric the product doesn't watch, or doesn't watch that way", context do
      %{product: product, device: device, owner: owner} = context

      assert {:error, :not_watched} = Anomalies.suspect(product.id, attrs(device, %{key: "temperature"}))
      assert {:error, :not_watched} = Anomalies.suspect(product.id, attrs(device, %{direction: :down}))

      # A check that read the list before a save, and raises after it.
      cpu = %{key: "cpu_usage_percent", direction: :up, resolution: 1.0, min_change: 5.0}
      {:ok, _product} = Anomalies.save_metrics(product, [cpu], owner)

      assert {:error, :not_watched} = Anomalies.suspect(product.id, attrs(device))
      assert {:ok, _} = Anomalies.suspect(product.id, attrs(device, %{key: "cpu_usage_percent"}))

      # The peers detector judges its own families.
      assert {:ok, _} = Anomalies.suspect(product.id, attrs(device, %{key: "cpu_temp", detector: "peers"}))
      assert Repo.aggregate(Anomaly, :count) == 2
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

  describe "confirm/2, finish/3, record_check/2 and record_checks/1" do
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

    test "checks of many anomalies are recorded in one read and one write", %{product: product, device: device} do
      [first, second, ended, refused] =
        for key <- ~w(mem_used_mb cpu_usage_percent load_15min load_5min) do
          {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device, %{key: key, metadata: %{"score" => 4.0}}))
          id
        end

      {:ok, _} = Anomalies.finish(ended, :recovered, %{ended_at: DateTime.utc_now()})
      at = DateTime.truncate(DateTime.utc_now(), :second)
      missing = first + 1_000_000

      checks = [
        {first, %{latest: 1320.0, peak: 1400.0, latest_at: at, last_outside_at: at, metadata: %{"score" => 5.0}}},
        # What a check leaves out stays as it was.
        {second, %{latest: 1250.0}},
        {ended, %{latest: 1.0}},
        {refused, %{latest: 1.0, metadata: %{"evidence" => String.duplicate("x", 5_000)}}},
        {missing, %{latest: 1.0}}
      ]

      {results, queries} = Queries.capture(fn -> Anomalies.record_checks(checks) end)

      assert %{
               ^first => {:ok, %{latest: 1320.0, peak: 1400.0, latest_at: ^at, metadata: %{"score" => 5.0}}},
               ^second => {:ok, %{latest: 1250.0, peak: 1302.0, metadata: %{"score" => 4.0}}},
               ^ended => {:error, :not_found},
               ^refused => {:error, %Ecto.Changeset{errors: [metadata: _]}},
               ^missing => {:error, :not_found}
             } = results

      assert map_size(results) == 5

      assert %Anomaly{latest: 1320.0, peak: 1400.0, last_outside_at: ^at} = Repo.get!(Anomaly, first)
      assert %Anomaly{latest: 1250.0, peak: 1302.0, metadata: %{"score" => 4.0}} = Repo.get!(Anomaly, second)
      assert %Anomaly{latest: 1302.0, end_reason: :recovered} = Repo.get!(Anomaly, ended)
      assert %Anomaly{latest: 1302.0, metadata: %{"score" => 4.0}} = Repo.get!(Anomaly, refused)

      assert [select, update] = queries
      assert select =~ ~r/^SELECT/
      assert update =~ ~r/^UPDATE/

      assert Anomalies.record_checks([]) == %{}
    end
  end

  describe "suspect_all/2, confirm_all/1 and finish_all/1" do
    setup %{product: product}, do: %{product: set_mode(product, :preview)}

    test "raise many in one INSERT, refusing each as suspect/2 would", context do
      %{org: org, product: product, firmware: firmware, device: device} = context
      second = Fixtures.device_fixture(org, product, firmware)
      {:ok, _} = Anomalies.suspect(product.id, attrs(device, %{key: "cpu_usage_percent"}))

      {results, queries} =
        Queries.capture(fn ->
          Anomalies.suspect_all(product.id, [
            attrs(device),
            attrs(second),
            # The same device, metric and detector twice raises one.
            attrs(device),
            attrs(device, %{key: "cpu_usage_percent"}),
            attrs(device, %{key: "temperature"}),
            attrs(device, %{device_id: -1}),
            attrs(device, %{key: "load_5min", latest: nil}),
            attrs(device, %{key: "cpu_temp", detector: "peers"})
          ])
        end)

      assert [
               {:ok, %{id: first, device_id: device_id, key: "mem_used_mb", stage: :suspected, latest: 1302.0}},
               {:ok, %{device_id: second_id}},
               {:error, :already_open},
               {:error, :already_open},
               {:error, :not_watched},
               {:error, :not_found},
               {:error, %Ecto.Changeset{errors: [latest: _]}},
               {:ok, %{detector: "peers", key: "cpu_temp"}}
             ] = results

      assert {device_id, second_id} == {device.id, second.id}
      assert %Anomaly{kind: :anomaly, org_id: org_id, metadata: %{}} = Repo.get!(Anomaly, first)
      assert org_id == org.id
      assert Repo.aggregate(Anomaly, :count) == 4
      assert [insert] = Enum.filter(queries, &(&1 =~ ~r/^INSERT/))
      assert insert =~ ~s(INSERT INTO "device_health_detections")
    end

    test "announce each, and write Activity entries while the product is on", %{product: product, device: device} do
      set_mode(product, :on)
      PubSub.subscribe_reports(device.id)

      {[{:ok, _}, {:ok, _}], queries} =
        Queries.capture(fn ->
          Anomalies.suspect_all(product.id, [attrs(device), attrs(device, %{key: "cpu_usage_percent"})])
        end)

      assert_receive %Broadcast{event: "anomalies:updated"}
      assert_receive %Broadcast{event: "anomalies:updated"}
      assert kinds(device) == [:anomaly_suspected, :anomaly_suspected]
      assert [_insert] = Enum.filter(queries, &(&1 =~ ~r/^INSERT INTO "audit_logs"/))
    end

    test "refuse every one in a product that's off or missing", %{product: product, device: device} do
      assert Anomalies.suspect_all(-1, [attrs(device)]) == [{:error, :not_found}]

      set_mode(product, :off)
      list = [attrs(device), attrs(device, %{key: "cpu_usage_percent"})]
      assert Anomalies.suspect_all(product.id, list) == [{:error, :off}, {:error, :off}]
      assert Repo.aggregate(Anomaly, :count) == 0

      assert Anomalies.suspect_all(product.id, []) == []
    end

    test "confirm and end many in one UPDATE, as confirm/2 and finish/3 would", context do
      %{product: product, device: device} = context

      [first, second, confirmed, ended, refused] =
        for key <- ~w(mem_used_mb cpu_usage_percent load_15min load_5min disk_used_percentage) do
          {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device, %{key: key, metadata: %{"score" => 4.0}}))
          id
        end

      at = DateTime.truncate(DateTime.utc_now(), :second)
      {:ok, _} = Anomalies.confirm(confirmed, %{confirmed_at: at})
      {:ok, _} = Anomalies.finish(ended, :recovered, %{ended_at: at})
      missing = first + 1_000_000

      {confirmations, queries} =
        Queries.capture(fn ->
          Anomalies.confirm_all([
            {first, %{confirmed_at: at, latest: 1350.0}},
            {second, %{confirmed_at: at}},
            {confirmed, %{confirmed_at: at}},
            {ended, %{confirmed_at: at}},
            {refused, %{confirmed_at: at, metadata: %{"evidence" => String.duplicate("x", 5_000)}}},
            {missing, %{confirmed_at: at}}
          ])
        end)

      assert %{
               ^first => {:ok, %{stage: :confirmed, confirmed_at: ^at, latest: 1350.0, peak: 1302.0}},
               ^second => {:ok, %{stage: :confirmed, latest: 1302.0, metadata: %{"score" => 4.0}}},
               ^confirmed => {:error, :not_suspected},
               ^ended => {:error, :not_found},
               ^refused => {:error, %Ecto.Changeset{errors: [metadata: _]}},
               ^missing => {:error, :not_found}
             } = confirmations

      assert map_size(confirmations) == 6
      assert [_update] = Enum.filter(queries, &(&1 =~ ~r/^UPDATE "device_health_detections"/))
      assert %Anomaly{stage: :suspected, confirmed_at: nil} = Repo.get!(Anomaly, refused)

      {endings, queries} =
        Queries.capture(fn ->
          Anomalies.finish_all([
            {first, :offline, %{ended_at: at}},
            {second, :reset, %{ended_at: at, latest: 1.0}},
            {refused, :recovered, %{ended_at: at}},
            {ended, :offline, %{ended_at: at}},
            {missing, :offline, %{ended_at: at}}
          ])
        end)

      assert %{
               ^first => {:ok, %{end_reason: :offline, ended_at: ^at, stage: :confirmed, confirmed_at: ^at}},
               ^second => {:ok, %{end_reason: :reset, latest: 1.0}},
               ^refused => {:ok, %{end_reason: :recovered, stage: :suspected}},
               ^ended => {:error, :not_found},
               ^missing => {:error, :not_found}
             } = endings

      assert map_size(endings) == 5
      assert [_update] = Enum.filter(queries, &(&1 =~ ~r/^UPDATE "device_health_detections"/))

      assert %Anomaly{end_reason: :offline, stage: :confirmed, latest: 1350.0} = Repo.get!(Anomaly, first)
      assert %Anomaly{end_reason: :reset, latest: 1.0} = Repo.get!(Anomaly, second)
      assert %Anomaly{end_reason: :recovered, ended_at: ^at} = Repo.get!(Anomaly, ended)

      assert Anomalies.confirm_all([]) == %{}
      assert Anomalies.finish_all([]) == %{}
    end

    test "work out each device's status, announce each, and write Activity entries while on", context do
      %{owner: owner, org: org, product: product, firmware: firmware, device: device} = context
      second = Fixtures.device_fixture(org, product, firmware)
      {:ok, product} = HealthDetections.save_health_status(set_mode(product, :on), %{"anomaly" => "warning"}, owner)

      [first_id, second_id] =
        for device <- [device, second] do
          {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))
          id
        end

      PubSub.subscribe_reports(device.id)
      at = DateTime.truncate(DateTime.utc_now(), :second)

      {%{^first_id => {:ok, _}, ^second_id => {:ok, _}}, queries} =
        Queries.capture(fn ->
          Anomalies.confirm_all([{first_id, %{confirmed_at: at}}, {second_id, %{confirmed_at: at}}])
        end)

      assert [_insert] = Enum.filter(queries, &(&1 =~ ~r/^INSERT INTO "audit_logs"/))

      assert_receive %Broadcast{event: "anomalies:updated"}
      assert %DeviceHealth{status: :warning} = Repo.get_by!(DeviceHealth, device_id: device.id)
      assert %DeviceHealth{status: :warning} = Repo.get_by!(DeviceHealth, device_id: second.id)

      {%{^first_id => {:ok, _}, ^second_id => {:ok, _}}, queries} =
        Queries.capture(fn ->
          Anomalies.finish_all([{first_id, :recovered, %{ended_at: at}}, {second_id, :offline, %{ended_at: at}}])
        end)

      assert [_insert] = Enum.filter(queries, &(&1 =~ ~r/^INSERT INTO "audit_logs"/))

      assert_receive %Broadcast{event: "anomalies:updated"}
      refute Repo.get_by!(DeviceHealth, device_id: device.id).status == :warning
      refute Repo.get_by!(DeviceHealth, device_id: second.id).status == :warning

      for device <- [device, second] do
        assert Enum.sort(kinds(device)) == Enum.sort([:anomaly_suspected, :anomaly_confirmed, :anomaly_ended])
      end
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

  describe "judged?/1" do
    test "is whether the product is in judged_product_ids/0", %{product: product} do
      for mode <- [:off, :preview, :on] do
        product = set_mode(product, mode)
        assert Anomalies.judged?(product) == product.id in Anomalies.judged_product_ids()
      end

      refute Anomalies.judged?(set_mode(product, :off))
      assert Anomalies.judged?(set_mode(product, :preview))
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

  describe "rate/3" do
    test "says once whether one that ended was useful, with an Activity entry", context do
      %{owner: owner, org: org, product: product, device: device} = context
      set_mode(product, :on)
      {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))
      {:ok, _} = Anomalies.finish(id, :recovered, %{ended_at: DateTime.utc_now()})

      assert {:ok, %Anomaly{rating: :useful} = anomaly} = Anomalies.rate(scope(owner, org), id, :useful)
      assert anomaly.rated_by_id == owner.id
      assert anomaly.rated_at

      assert {:error, :already_rated} = Anomalies.rate(scope(owner, org), id, :not_useful)
      assert %Anomaly{rating: :useful} = Repo.get!(Anomaly, id)
      assert [%{detector: "basic", useful: 1, not_useful: 0}] = Anomalies.counts_by_detector(product)

      assert :anomaly_useful in kinds(device)

      assert AuditLog
             |> where(resource_id: ^device.id, kind: :anomaly_useful)
             |> select([a], a.description)
             |> Repo.one!() =~ "marked the memory anomaly on device #{device.identifier} useful"
    end

    test "refuses one still open, one dismissed and one of the peers detector's", context do
      %{owner: owner, org: org, product: product, device: device} = context
      set_mode(product, :on)
      member = scope(owner, org)

      {:ok, %{id: open}} = Anomalies.suspect(product.id, attrs(device))
      assert {:error, :not_found} = Anomalies.rate(member, open, :useful)

      {:ok, _} = Anomalies.dismiss(member, open, :expected, nil)
      assert {:error, :not_found} = Anomalies.rate(member, open, :useful)

      {:ok, %{id: peers}} = Anomalies.suspect(product.id, attrs(device, %{detector: "peers"}))
      {:ok, _} = Anomalies.finish(peers, :recovered, %{ended_at: DateTime.utc_now()})
      assert {:error, :not_found} = Anomalies.rate(member, peers, :not_useful)
    end

    test "can't reach one the scope can't see, and writes nothing in preview", context do
      %{owner: owner, org: org, product: product, device: device} = context
      set_mode(product, :preview)
      {:ok, %{id: id}} = Anomalies.suspect(product.id, attrs(device))
      {:ok, _} = Anomalies.finish(id, :offline, %{ended_at: DateTime.utc_now()})

      assert {:error, :not_found} = Anomalies.rate(scope(owner, org), id, :useful)

      other_org = Fixtures.org_fixture(owner, %{name: "other-org"})
      admin = server_admin(owner)
      assert {:error, :not_found} = Anomalies.rate(scope(admin, other_org), id, :useful)

      assert {:ok, %Anomaly{rating: :not_useful}} = Anomalies.rate(scope(admin, org), id, :not_useful)
      refute :anomaly_not_useful in kinds(device)
    end
  end

  describe "the Health signals page's reads" do
    setup %{org: org, product: product, firmware: firmware, device: device} do
      product = set_mode(product, :on)
      now = DateTime.truncate(DateTime.utc_now(), :second)
      second = Fixtures.device_fixture(org, product, firmware, %{identifier: "kiosk-load"})
      third = Fixtures.device_fixture(org, product, firmware, %{tags: ["support"]})

      {:ok, %{id: confirmed}} =
        Anomalies.suspect(
          product.id,
          attrs(device, %{started_at: DateTime.add(now, -2, :day), firmware_uuid: firmware.uuid})
        )

      {:ok, _} = Anomalies.confirm(confirmed, %{confirmed_at: DateTime.add(now, -1, :day)})

      {:ok, %{id: suspected}} =
        Anomalies.suspect(product.id, attrs(second, %{key: "load_5min", started_at: DateTime.add(now, -1, :hour)}))

      {:ok, %{id: recovered}} =
        Anomalies.suspect(
          product.id,
          attrs(third, %{key: "cpu_usage_percent", started_at: DateTime.add(now, -3, :day)})
        )

      {:ok, _} = Anomalies.finish(recovered, :recovered, %{ended_at: DateTime.add(now, -1, :day)})

      {:ok, %{id: long_ago}} =
        Anomalies.suspect(
          product.id,
          attrs(second, %{key: "disk_used_percentage", started_at: DateTime.add(now, -12, :day)})
        )

      {:ok, _} = Anomalies.finish(long_ago, :reset, %{ended_at: DateTime.add(now, -10, :day)})

      # The devices list shows the peers detector's, so the page leaves them out.
      {:ok, _} = Anomalies.suspect(product.id, attrs(third, %{detector: "peers"}))

      %{
        product: product,
        now: now,
        second: second,
        third: third,
        confirmed: confirmed,
        suspected: suspected,
        recovered: recovered,
        long_ago: long_ago
      }
    end

    test "leave out deleted devices, and what the scope can't see", context do
      %{owner: owner, org: org, product: product, device: device} = context

      {:ok, _} = Devices.delete_device(context.second)
      assert owner |> scope(org) |> Anomalies.open_since_by_device(product) |> Map.keys() == [device.id]

      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})
      limited = scope(member, org)

      assert Anomalies.open_since_by_device(limited, product) == %{}

      product = set_mode(product, :preview)
      assert Anomalies.open_since_by_device(scope(owner, org), product) == %{}

      assert owner |> server_admin() |> scope(org) |> Anomalies.open_since_by_device(product) |> Map.keys() == [
               device.id
             ]
    end

    test "name the firmware each was raised on, and the update that reset one", context do
      %{product: product, firmware: firmware, long_ago: long_ago, now: now} = context
      open = Repo.all(where(Anomaly, [a], a.id in ^[context.confirmed, context.suspected]))

      assert Anomalies.firmware_versions(product, open) == %{firmware.uuid => firmware.version}

      raised_on = Ecto.UUID.generate()
      Anomaly |> where(id: ^long_ago) |> Repo.update_all(set: [firmware_uuid: raised_on])
      ended = Repo.all(where(Anomaly, [a], a.id in ^[context.recovered, long_ago]))

      install = fn version, uuid, at ->
        Repo.insert!(%DeviceFirmware{
          device_id: context.second.id,
          firmware_metadata: %FirmwareMetadata{
            uuid: uuid,
            version: version,
            product: "valid product",
            architecture: "x86_64",
            platform: "platform"
          },
          inserted_at: %{at | microsecond: {0, 6}}
        })
      end

      install.("2.4.0", raised_on, DateTime.add(now, -20, :day))
      # Installed again while the anomaly was open: the same firmware, so not
      # what reset it.
      install.("2.4.0", raised_on, DateTime.add(now, -11, :day))
      # The basic detector ends a reset at the start of the quarter-hour first
      # read on the new firmware, which can come before the install was
      # recorded.
      install.("2.4.1", Ecto.UUID.generate(), now |> DateTime.add(-10, :day) |> DateTime.add(7, :minute))
      install.("2.4.2", Ecto.UUID.generate(), DateTime.add(now, -5, :day))

      assert Anomalies.reset_versions(ended) == %{long_ago => "2.4.1"}
    end

    test "count the devices updated in the last day, by version", context do
      %{org: org, product: product, firmware: firmware, now: now} = context
      device = Repo.reload!(context.device)
      member = scope(context.owner, org)

      install = fn device, at ->
        Repo.insert!(%DeviceFirmware{
          device_id: device.id,
          firmware_metadata: device.firmware_metadata,
          inserted_at: %{at | microsecond: {0, 6}}
        })
      end

      device_ids = Device |> where(product_id: ^product.id) |> select([d], d.id) |> Repo.all()
      Repo.delete_all(where(DeviceFirmware, [f], f.device_id in ^device_ids))
      assert Anomalies.recently_updated(member, product, now) == []

      # A first install isn't an update.
      install.(device, DateTime.add(now, -1, :hour))
      assert Anomalies.recently_updated(member, product, now) == []

      fresh = Fixtures.device_fixture(org, product, firmware) |> Repo.reload!()
      install.(fresh, DateTime.add(now, -3, :day))
      install.(fresh, DateTime.add(now, -2, :hour))

      assert Anomalies.recently_updated(member, product, now) == [{firmware.version, 1}]
    end

    test "read the last day of each open one's metric from ClickHouse", context do
      %{product: product, firmware: firmware, now: now} = context
      device = context.device
      open = Repo.all(where(Anomaly, [a], a.id in ^[context.confirmed, context.suspected]))
      until = %{now | minute: div(now.minute, 15) * 15, second: 0}

      :ok =
        Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 4, fn quarter ->
          %{"mem_used_mb" => 1200 + quarter, "cpu_usage_percent" => 5}
        end)

      assert {:ok, points} = Anomalies.last_day(product, open, now)
      assert [{%DateTime{}, 1204.0}, _, _, {%DateTime{}, 1201.0}] = Map.fetch!(points, {device.id, "mem_used_mb"})
      refute Map.has_key?(points, {device.id, "cpu_usage_percent"})

      assert Anomalies.last_day(product, [], now) == {:ok, %{}}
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

  describe "save_metrics/3" do
    setup %{product: product}, do: %{product: set_mode(product, :on)}

    defp metric(key, overrides \\ %{}) do
      Map.merge(%{key: key, direction: :up, resolution: 1.0, min_change: 5.0}, overrides)
    end

    defp defaults(), do: Enum.map(Anomalies.default_metrics(), &Metric.to_map/1)

    defp product_entries(product) do
      AuditLog
      |> where([a], a.resource_type == ^Product and a.resource_id == ^product.id)
      |> select([a], a.description)
      |> Repo.all()
    end

    test "a product watches the defaults until it saves its own", %{product: product, owner: owner} do
      assert product.anomaly_metrics == []
      assert Anomalies.metrics(product) == Anomalies.default_metrics()

      # A product from before the column was added has none at all.
      Repo.update_all(where(Product, id: ^product.id), set: [anomaly_metrics: nil])
      assert Repo.reload!(product).anomaly_metrics == []
      refute Enum.any?(Anomalies.default_metrics(), &(&1.key == "load_1min"))

      chosen = [metric("cpu_usage_percent"), metric("wifi_rssi", %{direction: :down, min_change: 6.0})]
      assert {:ok, product} = Anomalies.save_metrics(product, chosen, owner)

      assert product.anomaly_metrics_version == 1
      assert product |> Anomalies.metrics() |> Enum.map(&Metric.to_map/1) == chosen
      assert Repo.reload!(product).anomaly_metrics |> Enum.map(&Metric.to_map/1) == chosen
    end

    test "stores nothing for the defaults, so a later change to them reaches the product", context do
      %{product: product, owner: owner} = context
      {:ok, product} = Anomalies.save_metrics(product, [metric("cpu_usage_percent")], owner)

      assert {:ok, product} = Anomalies.save_metrics(product, defaults(), owner)
      assert product.anomaly_metrics_version == 2
      assert Repo.reload!(product).anomaly_metrics == []
    end

    test "changes nothing when the list is the one watched now", %{product: product, owner: owner} do
      assert {:ok, %Product{anomaly_metrics_version: 0}} = Anomalies.save_metrics(product, defaults(), owner)
      assert product_entries(product) == []
      refute_enqueued(worker: ComputeAnomalyBands)

      # The same metrics in another order are another list: the order is how
      # they're shown.
      assert {:ok, %Product{anomaly_metrics_version: 1}} =
               Anomalies.save_metrics(product, Enum.reverse(defaults()), owner)
    end

    test "refuses a list that's empty, too long, repeats a metric or has a bad number", context do
      %{product: product, owner: owner} = context

      for metrics <- [
            [],
            for(n <- 1..8, do: metric("metric_#{n}")),
            [metric("cpu_usage_percent"), metric("cpu_usage_percent", %{direction: :down})],
            [metric("cpu_usage_percent", %{min_change: 0})],
            [metric("cpu_usage_percent", %{resolution: -1.0})],
            [metric("cpu_usage_percent", %{min_change: 1.0e15})],
            [metric(String.duplicate("a", 65))],
            [metric("bad\0name")],
            [metric("cpu_usage_percent", %{direction: :sideways})],
            [%{key: "cpu_usage_percent"}]
          ] do
        assert {:error, %Ecto.Changeset{}} = Anomalies.save_metrics(product, metrics, owner)
      end

      assert Repo.reload!(product).anomaly_metrics_version == 0
      assert {:ok, _seven} = Anomalies.save_metrics(product, for(n <- 1..7, do: metric("metric_#{n}")), owner)
    end

    test "refuses a product deleted since it was loaded", %{product: product, owner: owner} do
      product |> Ecto.Changeset.change(deleted_at: DateTime.truncate(DateTime.utc_now(), :second)) |> Repo.update!()
      assert {:error, :not_found} = Anomalies.save_metrics(product, [metric("cpu_usage_percent")], owner)
    end

    test "queues new ranges for the new version", %{product: product, owner: owner} do
      {:ok, product} = Anomalies.save_metrics(product, [metric("cpu_usage_percent")], owner)
      assert_enqueued(worker: ComputeAnomalyBands, args: %{product_id: product.id, metrics_version: 1})

      # A second save while the first's job is waiting gets its own.
      {:ok, product} = Anomalies.save_metrics(product, [metric("cpu_usage_percent", %{min_change: 8.0})], owner)
      assert_enqueued(worker: ComputeAnomalyBands, args: %{product_id: product.id, metrics_version: 2})

      # A product that's off gets its ranges when it's switched on.
      Repo.delete_all(Oban.Job)
      {:ok, product} = Anomalies.switch(product, :off)
      {:ok, _product} = Anomalies.save_metrics(product, [metric("mem_used_mb")], owner)
      refute_enqueued(worker: ComputeAnomalyBands)
    end

    test "ends the anomalies of a metric no longer watched that way, with Activity entries", context do
      %{product: product, owner: owner, device: device} = context
      {:ok, %{id: memory}} = Anomalies.suspect(product.id, attrs(device))
      {:ok, %{id: cpu}} = Anomalies.suspect(product.id, attrs(device, %{key: "cpu_usage_percent"}))
      {:ok, %{id: disk}} = Anomalies.suspect(product.id, attrs(device, %{key: "disk_used_percentage"}))

      {:ok, %{id: external}} =
        Anomalies.suspect(product.id, attrs(device, %{key: "disk_used_percentage", detector: "external"}))

      PubSub.subscribe_reports(device.id)

      # Memory is watched for falls now, CPU only moves its minimum change, and
      # disk is gone, for every detector.
      chosen = [
        metric("mem_used_mb", %{direction: :down, resolution: 25.0, min_change: 50.0}),
        metric("cpu_usage_percent", %{min_change: 10.0})
      ]

      assert {:ok, _product} = Anomalies.save_metrics(product, chosen, owner)

      assert %Anomaly{end_reason: :switched_off, ended_at: %DateTime{}} = Repo.get!(Anomaly, memory)
      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, disk)
      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, external)
      assert %Anomaly{ended_at: nil} = Repo.get!(Anomaly, cpu)

      assert_receive %Broadcast{event: "anomalies:updated"}
      assert Enum.count(kinds(device), &(&1 == :anomaly_ended)) == 3
    end

    test "writes no Activity entries for the anomalies it ends in preview", context do
      %{product: product, owner: owner, device: device} = context
      {:ok, product} = Anomalies.switch(product, :off)
      {:ok, product} = Anomalies.set_preview(product, :preview)
      {:ok, %{id: memory}} = Anomalies.suspect(product.id, attrs(device))

      assert {:ok, _product} = Anomalies.save_metrics(product, [metric("cpu_usage_percent")], owner)

      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, memory)
      refute :anomaly_ended in kinds(device)
    end

    test "leaves the peers detector's episodes alone", context do
      %{product: product, owner: owner, device: device} = context

      {:ok, %{id: peers}} =
        Anomalies.suspect(product.id, attrs(device, %{key: "cpu_temp", detector: "peers", detector_version: "1"}))

      assert {:ok, _product} = Anomalies.save_metrics(product, [metric("cpu_usage_percent")], owner)
      assert %Anomaly{ended_at: nil} = Repo.get!(Anomaly, peers)
    end

    test "writes what changed to the product's audit log", %{product: product, owner: owner} do
      chosen = [metric("mem_used_mb", %{min_change: 80.0}), metric("wifi_rssi", %{direction: :down, min_change: 6.5})]
      {:ok, product} = Anomalies.save_metrics(product, chosen, owner)

      assert [description] = product_entries(product)

      assert description ==
               "#{AuditLogs.actor_name(owner)} changed the metrics anomalies watch in product #{product.name} from " <>
                 "cpu_usage_percent rises by at least 5, load_5min rises by at least 0.5, " <>
                 "load_15min rises by at least 0.5, mem_used_mb rises by at least 50, " <>
                 "disk_used_percentage rises by at least 2 " <>
                 "to mem_used_mb rises by at least 80, wifi_rssi falls by at least 6.5"
    end
  end

  describe "saving over another save" do
    setup %{product: product}, do: %{product: set_mode(product, :on)}

    test "is refused when the list moved on from the version the draft began at", context do
      %{product: product, owner: owner} = context
      cpu = %{key: "cpu_usage_percent", direction: :up, resolution: 1.0, min_change: 5.0}
      disk = %{key: "disk_used_percentage", direction: :up, resolution: 1.0, min_change: 2.0}

      assert {:ok, %Product{anomaly_metrics_version: 1}} = Anomalies.save_metrics(product, [cpu], owner, version: 0)
      assert {:error, :stale} = Anomalies.save_metrics(product, [disk], owner, version: 0)
      assert {:ok, %Product{anomaly_metrics_version: 2}} = Anomalies.save_metrics(product, [disk], owner, version: 1)

      # Without a version, the newest save wins.
      assert {:ok, %Product{anomaly_metrics_version: 3}} = Anomalies.save_metrics(product, [cpu], owner)
    end
  end

  describe "ranges_status/2" do
    test "follows each detector's ranges to the version watched now", %{product: product, owner: owner} do
      now = DateTime.utc_now()
      assert Anomalies.ranges_status(product, now) == :none

      product = set_mode(product, :on)
      assert Anomalies.ranges_status(product, now) == :not_yet

      :ok = Anomalies.record_ranges(product.id, "basic", 0)
      assert {:updated, %DateTime{}} = Anomalies.ranges_status(product, now)

      {:ok, product} =
        Anomalies.save_metrics(
          product,
          [%{key: "cpu_usage_percent", direction: :up, resolution: 1.0, min_change: 5.0}],
          owner
        )

      assert Anomalies.ranges_status(product, now) == :working

      :ok = Anomalies.record_ranges(product.id, "basic", 1)

      # Another detector counts once it has worked ranges out for the
      # product, until a day passes without it doing so again.
      :ok = Anomalies.record_ranges(product.id, "external", 0)
      assert Anomalies.ranges_status(product, now) == :working
      assert {:updated, _at} = Anomalies.ranges_status(product, DateTime.add(now, 25, :hour))

      :ok = Anomalies.record_ranges(product.id, "external", 1)
      assert {:updated, at} = Anomalies.ranges_status(product, now)
      assert DateTime.diff(now, at) < 60
    end
  end

  describe "open_counts/2" do
    test "counts each metric's open anomalies each way, other than the peers detector's", context do
      %{org: org, product: product, owner: owner, device: device, firmware: firmware} = context
      product = set_mode(product, :on)
      other = Fixtures.device_fixture(org, product, firmware)

      signal = %{key: "wifi_rssi", direction: :down, resolution: 1.0, min_change: 6.0}
      {:ok, product} = Anomalies.save_metrics(product, defaults() ++ [signal], owner)

      {:ok, _} = Anomalies.suspect(product.id, attrs(device))
      {:ok, _} = Anomalies.suspect(product.id, attrs(other))
      {:ok, _} = Anomalies.suspect(product.id, attrs(device, %{key: "wifi_rssi", direction: :down}))

      {:ok, _} =
        Anomalies.suspect(product.id, attrs(other, %{key: "cpu_temp", detector: "peers", detector_version: "1"}))

      {:ok, %{id: ended}} = Anomalies.suspect(product.id, attrs(device, %{key: "cpu_usage_percent"}))
      {:ok, _} = Anomalies.finish(ended, :recovered, %{ended_at: DateTime.utc_now()})

      assert Anomalies.open_counts(scope(owner, org), product) == %{
               {"mem_used_mb", :up} => 2,
               {"wifi_rssi", :down} => 1
             }
    end
  end

  describe "open_since_by_device/2 and open_on_devices/3" do
    test "each device's open anomalies, the longest running first, other than the peers detector's", context do
      %{org: org, product: product, owner: owner, device: device, firmware: firmware} = context
      product = set_mode(product, :on)
      other = Fixtures.device_fixture(org, product, firmware)
      peers_only = Fixtures.device_fixture(org, product, firmware)
      now = DateTime.truncate(DateTime.utc_now(), :second)
      earlier = DateTime.add(now, -3, :hour)

      {:ok, later} = Anomalies.suspect(product.id, attrs(device))
      {:ok, first} = Anomalies.suspect(product.id, attrs(device, %{key: "cpu_usage_percent", started_at: earlier}))
      {:ok, others} = Anomalies.suspect(product.id, attrs(other))

      {:ok, _} =
        Anomalies.suspect(product.id, attrs(peers_only, %{key: "cpu_temp", detector: "peers", detector_version: "1"}))

      {:ok, %{id: ended}} =
        Anomalies.suspect(product.id, attrs(other, %{key: "cpu_usage_percent", started_at: earlier}))

      {:ok, _} = Anomalies.finish(ended, :recovered, %{ended_at: now})

      scope = scope(owner, org)

      assert Anomalies.open_since_by_device(scope, product) == %{
               device.id => earlier,
               other.id => others.started_at
             }

      open = Anomalies.open_on_devices(scope, product, [device.id, other.id, peers_only.id])
      assert Map.keys(open) |> Enum.sort() == Enum.sort([device.id, other.id])
      assert Enum.map(open[device.id], & &1.id) == [first.id, later.id]
      assert hd(open[device.id]).device.id == device.id
      assert Anomalies.open_on_devices(scope, product, []) == %{}
    end

    test "nothing where the product's anomalies aren't visible", context do
      %{org: org, product: product, owner: owner, device: device} = context
      product = set_mode(product, :on)
      {:ok, _} = Anomalies.suspect(product.id, attrs(device))
      product = set_mode(product, :preview)

      assert Anomalies.open_since_by_device(scope(owner, org), product) == %{}
      assert Anomalies.open_on_devices(scope(owner, org), product, [device.id]) == %{}
    end
  end

  describe "metric settings" do
    test "a saved resolution is never coarser than the minimum change" do
      assert Anomalies.resolution_for("mem_used_mb", 50.0, 0.001) == 25.0
      assert Anomalies.resolution_for("mem_used_mb", 10.0, 0.001) == 10.0
      assert Anomalies.resolution_for("wifi_rssi", 6.0, 1.0) == 1.0
      assert Anomalies.resolution_for("wifi_rssi", 0.5, 1.0) == 0.5
      assert Anomalies.resolution_for("wifi_rssi", 0.5, 0.0) == 0.5
    end

    test "names and amounts are written as a person reads them" do
      assert Anomalies.metric_label("mem_used_mb", %{"mem_used_mb" => "RAM"}) == "Memory"
      assert Anomalies.metric_label("wifi_rssi", %{"wifi_rssi" => "Wi-Fi signal"}) == "Wi-Fi signal"
      assert Anomalies.metric_label("wifi_rssi", %{}) == "wifi_rssi"

      assert Anomalies.metric_unit("mem_used_mb") == "MB"
      assert Anomalies.metric_unit("wifi_rssi") == ""

      assert Anomalies.format_amount("mem_used_mb", 1200.0) == "1,200 MB"
      assert Anomalies.format_amount("cpu_usage_percent", 4.0) == "4%"
      assert Anomalies.format_amount("wifi_rssi", 6.25) == "6.3"
      assert Anomalies.format_amount("load_5min", 0.052) == "0.052"
      assert Anomalies.format_amount("wifi_rssi", -67.3) == "-67"
      assert Anomalies.format_amount("wifi_rssi", 0) == "0"
      assert Anomalies.format_amount("wifi_rssi", 1.0e-16) == "0"
    end
  end

  # The table keeps other kinds of detection too, which a node on this
  # release reads as nothing, whichever release wrote them.
  describe "detections of other kinds" do
    setup %{device: device, product: product} do
      %{
        product: set_mode(product, :on),
        open: Fixtures.other_kind_detection_fixture(device),
        dismissed: Fixtures.other_kind_detection_fixture(device, end_reason: "dismissed"),
        recovered: Fixtures.other_kind_detection_fixture(device, end_reason: "recovered")
      }
    end

    test "are left out of a person's reads", %{owner: owner, org: org, product: product, device: device} do
      scope = scope(owner, org)
      now = DateTime.utc_now()

      assert Anomalies.open_for_device(scope, device) == []
      assert Anomalies.for_device(scope, device, DateTime.add(now, -1, :day), now) == []
      assert Anomalies.open_for_devices(scope, product, [device.id]) == %{}
      assert Anomalies.open_counts(scope, product) == %{}
      assert Anomalies.open_since_by_device(scope, product) == %{}
      assert Anomalies.open_on_devices(scope, product, [device.id]) == %{}

      assert Anomalies.list_for_product(product) == %{open: [], ended: []}
      assert Anomalies.counts_by_detector(product) == []
    end

    test "are left out of a detector's reads, and refuse its writes", context do
      %{product: product, open: open} = context
      now = DateTime.truncate(DateTime.utc_now(), :second)

      assert Anomalies.open_for_product(product.id, "flapping") == []
      assert Anomalies.dismissed_since(product.id, DateTime.add(now, -1, :day)) == []

      assert Anomalies.record_check(open, %{latest: 1.0, latest_at: now}) == {:error, :not_found}
      assert Anomalies.record_checks([{open, %{latest: 1.0, latest_at: now}}]) == %{open => {:error, :not_found}}
      assert Anomalies.confirm(open, %{confirmed_at: now}) == {:error, :not_found}
      assert Anomalies.confirm_all([{open, %{confirmed_at: now}}]) == %{open => {:error, :not_found}}
      assert Anomalies.finish(open, :recovered, %{ended_at: now}) == {:error, :not_found}
      assert Anomalies.finish_all([{open, :recovered, %{ended_at: now}}]) == %{open => {:error, :not_found}}
    end

    test "can't be dismissed or rated as an anomaly", %{owner: owner, org: org, open: open, recovered: recovered} do
      assert Anomalies.dismiss(scope(owner, org), open, :expected, nil) == {:error, :not_found}
      assert Anomalies.rate(scope(owner, org), recovered, :useful) == {:error, :not_found}
    end

    # A move ends it too, but through `HealthDetections.end_for_move/2`.
    test "stay open when the product's anomalies end", context do
      %{owner: owner, org: org, product: product, device: device, open: open} = context

      cpu = %{key: "cpu_usage_percent", direction: :up, resolution: 1.0, min_change: 5.0}
      {:ok, product} = Anomalies.save_metrics(product, [cpu], owner)
      {:ok, _product} = Anomalies.switch(product, :off)
      other_product = Fixtures.product_fixture(owner, org, %{name: "Other"})
      {:ok, _ended} = Anomalies.end_for_move(device, other_product)

      assert %{rows: [[nil]]} = Repo.query!("SELECT ended_at FROM device_health_detections WHERE id = $1", [open])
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

    test "suspect/2 answers a refusal with an atom", %{product: product, device: device} do
      {:ok, _} = Anomalies.suspect(product.id, external(device))

      assert {:error, :already_open} = Anomalies.suspect(product.id, external(device))
      assert {:error, :not_watched} = Anomalies.suspect(product.id, external(device, %{key: "temperature"}))
      assert {:error, :not_found} = Anomalies.suspect(product.id, external(device, %{device_id: -1}))

      set_mode(product, :off)
      assert {:error, :off} = Anomalies.suspect(product.id, external(device))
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

    test "record_checks/1 returns a map of each ID to what record_check/2 would return", context do
      %{product: product, device: device} = context
      {:ok, %{id: id}} = Anomalies.suspect(product.id, external(device))
      {:ok, %{id: ended}} = Anomalies.suspect(product.id, external(device, %{key: "cpu_usage_percent"}))
      {:ok, _} = Anomalies.finish(ended, :offline, %{ended_at: DateTime.utc_now()})
      at = DateTime.truncate(DateTime.utc_now(), :second)

      results =
        Anomalies.record_checks([
          {id, %{latest: 1320.0, latest_at: at, peak: 1400.0, last_outside_at: at}},
          {ended, %{latest: 1.0}}
        ])

      assert %{^id => {:ok, checked}, ^ended => {:error, :not_found}} = results
      assert map_size(results) == 2
      assert_fields(checked)
      assert %{latest: 1320.0, peak: 1400.0, latest_at: ^at, last_outside_at: ^at} = checked
    end

    test "suspect_all/2, confirm_all/1 and finish_all/1 return what suspect/2, confirm/2 and finish/3 would",
         context do
      %{product: product, device: device} = context
      at = DateTime.truncate(DateTime.utc_now(), :second)

      assert [{:ok, raised}, {:error, :already_open}, {:error, :not_watched}, {:error, :not_found}] =
               Anomalies.suspect_all(product.id, [
                 external(device),
                 external(device),
                 external(device, %{key: "temperature"}),
                 external(device, %{device_id: -1})
               ])

      assert_fields(raised)
      assert %{id: id, detector: "external", detector_version: "2026.12.1", stage: :suspected} = raised

      assert %{^id => {:ok, confirmed}} =
               confirmations = Anomalies.confirm_all([{id, %{confirmed_at: at, metadata: %{"score" => 4.2}}}])

      assert map_size(confirmations) == 1
      assert_fields(confirmed)
      assert %{stage: :confirmed, confirmed_at: ^at, metadata: %{"score" => 4.2}} = confirmed
      assert Anomalies.confirm_all([{id, %{confirmed_at: at}}]) == %{id => {:error, :not_suspected}}

      assert %{^id => {:ok, ended}} = endings = Anomalies.finish_all([{id, :recovered, %{ended_at: at}}])
      assert map_size(endings) == 1
      assert_fields(ended)
      assert %{end_reason: :recovered, ended_at: ^at} = ended

      assert Anomalies.confirm_all([{id, %{confirmed_at: at}}]) == %{id => {:error, :not_found}}
      assert Anomalies.finish_all([{id, :offline, %{ended_at: at}}]) == %{id => {:error, :not_found}}

      set_mode(product, :off)
      assert Anomalies.suspect_all(product.id, [external(device)]) == [{:error, :off}]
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

    test "judged_products/0 returns each judged product's metrics and their version as plain maps", context do
      %{owner: owner, org: org, product: preview} = context
      on = owner |> Fixtures.product_fixture(org, %{name: "on"}) |> set_mode(:on)
      _off = Fixtures.product_fixture(owner, org, %{name: "off"})

      signal = %{key: "wifi_rssi", direction: :down, resolution: 1.0, min_change: 6.0}
      {:ok, _on} = Anomalies.save_metrics(on, [signal], owner)

      assert [first, second] = Anomalies.judged_products()
      assert_plain([first, second])

      for product <- [first, second] do
        assert product |> Map.keys() |> Enum.sort() == [:metrics, :metrics_version, :product_id]

        for metric <- product.metrics do
          assert metric |> Map.keys() |> Enum.sort() == [:direction, :key, :min_change, :resolution]
        end
      end

      # A product that never chose its own watches the defaults, at version 0.
      assert first == %{
               product_id: preview.id,
               metrics_version: 0,
               metrics: Enum.map(Anomalies.default_metrics(), &Metric.to_map/1)
             }

      assert second == %{product_id: on.id, metrics_version: 1, metrics: [signal]}
    end

    test "record_ranges/3 keeps the newest version each detector worked its ranges out with", context do
      %{product: product} = context

      assert :ok = Anomalies.record_ranges(product.id, "external", 2)
      assert :ok = Anomalies.record_ranges(product.id, "basic", 1)

      # A run that began before a save and finished after it.
      assert :ok = Anomalies.record_ranges(product.id, "external", 1)

      assert %RangeRun{metrics_version: 2, ran_at: %DateTime{}} =
               Repo.get_by!(RangeRun, product_id: product.id, detector: "external")

      assert :ok = Anomalies.record_ranges(product.id, "external", 3)
      assert %RangeRun{metrics_version: 3} = Repo.get_by!(RangeRun, product_id: product.id, detector: "external")
      assert %RangeRun{metrics_version: 1} = Repo.get_by!(RangeRun, product_id: product.id, detector: "basic")

      # A product that doesn't exist records nothing, and doesn't raise.
      assert :ok = Anomalies.record_ranges(-1, "external", 1)
      assert Repo.aggregate(RangeRun, :count) == 2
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
    assert Anomalies.format_range("disk_used_percentage", 64.2, 64.4) == "64.2–64.4%"
    assert Anomalies.format_range("disk_used_percentage", 64.2, 64.2) == "64%"
    assert Anomalies.format_duration(45 * 60) == "45 min"
    assert Anomalies.format_duration(6 * 3600 + 30 * 60) == "6 h 30 min"
    assert Anomalies.format_duration(2 * 86_400 + 4 * 3600) == "2 days 4 h"
  end

  test "a narrow range, and a reading beside it, get the decimals that tell them apart" do
    # A flat CPU reads 3% now and 3% usually, though it's well past its range.
    assert Anomalies.format_range("cpu_usage_percent", 2.577, 2.608) == "2.58–2.61%"
    assert Anomalies.format_value("cpu_usage_percent", 2.74, 2.577, 2.608) == "2.74%"
    assert Anomalies.format_value("cpu_usage_percent", 2.74) == "3%"

    # Whole numbers would read "2–3%", with a reading of 3% inside it.
    assert Anomalies.format_range("cpu_usage_percent", 2.4, 2.6) == "2.4–2.6%"
    assert Anomalies.format_value("cpu_usage_percent", 2.74, 2.4, 2.6) == "2.7%"

    # Narrower than 2 more decimals show: as many as there are, as one number.
    assert Anomalies.format_range("cpu_usage_percent", 2.5801, 2.5803) == "2.58%"
    assert Anomalies.format_value("cpu_usage_percent", 2.74, 2.5801, 2.5803) == "2.74%"

    assert Anomalies.format_range("mem_used_mb", 1180.2, 1180.4) == "1,180.2–1,180.4 MB"
    assert Anomalies.format_value("mem_used_mb", 1302.44, 1180.2, 1180.4) == "1,302.4 MB"

    assert Anomalies.format_range("load_5min", 0.31, 0.34) == "0.31–0.34"
    assert Anomalies.format_value("load_5min", 0.62, 0.31, 0.34) == "0.62"

    # A metric a product chose, already at two significant figures.
    assert Anomalies.format_range("queue_depth", 6.31, 6.35) == "6.31–6.35"
    assert Anomalies.format_range("queue_depth", 0.05, 0.07) == "0.05–0.07"

    # A range wide enough to read apart keeps the metric's own decimals.
    assert Anomalies.format_range("mem_used_mb", 1180.0, 1240.0) == "1,180–1,240 MB"
    assert Anomalies.format_value("mem_used_mb", 1302.4, 1180.0, 1240.0) == "1,302 MB"
  end
end
