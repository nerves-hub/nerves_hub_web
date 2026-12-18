defmodule NervesHub.AuditLogsTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.AuditLogs
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.Fixtures
  alias NervesHub.Repo
  alias NervesHub.Support.Queries

  describe "truncate" do
    test "delete audit log entries older than 3 days" do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user)

      Fixtures.add_audit_logs(10, org.id, 10)

      assert {:ok, 7} = AuditLogs.truncate(org.id, 3)

      assert Repo.aggregate(AuditLog, :count) == 3
    end

    test "delete audit log entries older than 8 days" do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user)

      Fixtures.add_audit_logs(10, org.id, 10)

      assert {:ok, 2} = AuditLogs.truncate(org.id, 8)

      assert Repo.aggregate(AuditLog, :count) == 8
    end

    test "only deletes audit log from the specified org" do
      user = Fixtures.user_fixture()

      org = Fixtures.org_fixture(user)
      org2 = Fixtures.org_fixture(user, %{name: "Test-Org2"})

      Fixtures.add_audit_logs(10, org.id, 10)
      Fixtures.add_audit_logs(100, org2.id, 10)

      assert {:ok, 7} = AuditLogs.truncate(org.id, 3)

      assert Repo.aggregate(AuditLog, :count) == 13
    end
  end

  describe "kind" do
    setup do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user)

      %{user: user, org: org}
    end

    test "is stored when given", %{user: user, org: org} do
      :ok = AuditLogs.audit!(user, org, "rebooted", kind: :device_rebooted)

      assert [%AuditLog{kind: :device_rebooted}] = AuditLogs.logs_for(org)
    end

    test "is nil when not given, as on rows written before kinds", %{user: user, org: org} do
      :ok = AuditLogs.audit!(user, org, "did something")

      assert [%AuditLog{kind: nil}] = AuditLogs.logs_for(org)
    end

    test "is kept beside a reference id", %{user: user, org: org} do
      ref = Ecto.UUID.generate()

      AuditLogs.audit_with_ref!(user, org, "sent an archive", ref, kind: :archive_sent)

      assert [%AuditLog{kind: :archive_sent, reference_id: ^ref}] = AuditLogs.logs_for(org)
    end

    test "rejects a kind it doesn't know", %{user: user, org: org} do
      changeset = user |> AuditLog.build(org, "did something", kind: :made_up) |> AuditLog.changeset()

      refute changeset.valid?
      assert {_, error} = changeset.errors[:kind]
      assert error[:validation] == :inclusion
    end
  end

  describe "audit_all!/1" do
    setup do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user)

      %{user: user, org: org}
    end

    test "writes every entry as audit!/4 would, in one INSERT", %{user: user, org: org} do
      long = String.duplicate("x", 600)

      {:ok, [insert]} =
        Queries.capture(fn ->
          AuditLogs.audit_all!([
            {user, org, "rebooted", [kind: :device_rebooted]},
            {user, org, long, []}
          ])
        end)

      assert insert =~ ~s(INSERT INTO "audit_logs")

      assert [%AuditLog{kind: :device_rebooted}, %AuditLog{kind: nil, description: truncated}] =
               org |> AuditLogs.logs_for() |> Enum.sort_by(&String.length(&1.description))

      assert String.length(truncated) == 500
      assert Enum.all?(AuditLogs.logs_for(org), &(&1.actor_id == user.id and &1.org_id == org.id))
    end

    test "writes none when one can't be written", %{user: user, org: org} do
      assert_raise Ecto.InvalidChangesetError, fn ->
        AuditLogs.audit_all!([{user, org, "rebooted", []}, {user, org, "did something", [kind: :made_up]}])
      end

      assert AuditLogs.logs_for(org) == []
    end

    test "writes nothing for no entries" do
      assert Queries.capture(fn -> AuditLogs.audit_all!([]) end) == {:ok, []}
    end
  end

  describe "actor_devices/1" do
    setup do
      Fixtures.standard_fixture()
    end

    test "loads the devices that wrote the entries, keyed by id", context do
      %{user: user, device: device, deployment_group: deployment_group} = context

      :ok = AuditLogs.audit!(user, deployment_group, "User did something")
      :ok = AuditLogs.audit!(device, deployment_group, "Device did something")
      :ok = AuditLogs.audit!(deployment_group, deployment_group, "Group did something")

      assert deployment_group |> AuditLogs.logs_for() |> AuditLogs.actor_devices() == %{
               device.id => %{identifier: device.identifier, deleted?: false}
             }
    end

    test "marks a deleted device", %{device: device, deployment_group: deployment_group} do
      :ok = AuditLogs.audit!(device, deployment_group, "Device did something")
      {:ok, _} = NervesHub.Devices.delete_device(device)

      device_id = device.id

      assert %{^device_id => %{deleted?: true}} =
               deployment_group |> AuditLogs.logs_for() |> AuditLogs.actor_devices()
    end
  end
end
