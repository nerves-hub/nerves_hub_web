defmodule NervesHub.AccountsTest do
  use NervesHub.DataCase, async: true

  import NervesHub.Support.Emails
  import Swoosh.TestAssertions

  alias Ecto.Changeset
  alias NervesHub.Accounts
  alias NervesHub.Accounts.Invite
  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.OrgKey
  alias NervesHub.Accounts.OrgUser
  alias NervesHub.Accounts.Scope
  alias NervesHub.Accounts.User
  alias NervesHub.Accounts.UserToken
  alias NervesHub.Devices
  alias NervesHub.Fixtures
  alias NervesHub.Products
  alias NervesHub.Support.Utils
  alias NervesHub.Utils.Base62

  @required_org_params %{name: "Org"}

  setup do
    user = Fixtures.user_fixture()

    {:ok,
     %{
       user: user
     }}
  end

  test "create_org with required params", %{user: user} do
    {:ok, %Org{} = result_org} = Accounts.create_org(user, @required_org_params)

    assert result_org.name == @required_org_params.name
  end

  test "create_org with duplicate name", %{user: user} do
    {:ok, %Org{}} = Accounts.create_org(user, @required_org_params)
    assert {:error, %Changeset{}} = Accounts.create_org(user, @required_org_params)
  end

  test "create_org with invalid characters", %{user: user} do
    assert {:error, %Changeset{}} = Accounts.create_org(user, %{name: "Org with space"})
    assert {:error, %Changeset{}} = Accounts.create_org(user, %{name: "Org with %"})
  end

  test "create_org with user" do
    user = Fixtures.user_fixture()
    {:ok, %Org{} = org1} = Accounts.create_org(user, %{name: "An_Org"})
    assert org1 in Accounts.get_user_orgs(user)
  end

  test "create_org without required params", %{user: user} do
    assert {:error, %Changeset{}} = Accounts.create_org(user, %{})
  end

  test "soft_delete_org" do
    user = Fixtures.user_fixture()
    {:ok, %Org{} = org} = Accounts.create_org(user, %{name: "An_Org"})

    assert {:ok, _org} = Accounts.soft_delete_org(org)
    refute is_nil(Repo.reload(org).deleted_at)
  end

  describe "org_ids_with_role/2" do
    test "lists only current orgs where the member holds the role", %{user: user} do
      member = Fixtures.user_fixture()

      [managed, viewed, removed, deleted] =
        for {name, role} <- [{"Managed", :manage}, {"Viewed", :view}, {"Removed", :manage}, {"Deleted", :manage}] do
          {:ok, org} = Accounts.create_org(user, %{name: name})
          {:ok, _org_user} = Accounts.add_org_user(org, member, %{role: role})
          org
        end

      :ok = Accounts.remove_org_user(removed, member)
      {:ok, _org} = Accounts.soft_delete_org(deleted)

      assert Accounts.org_ids_with_role(member, :manage) == [managed.id]
      assert Enum.sort(Accounts.org_ids_with_role(member, :view)) == Enum.sort([managed.id, viewed.id])
      assert Accounts.org_ids_with_role(member, :admin) == []
    end
  end

  test "user cannot have two of the same org" do
    params = %{
      name: "Testy Smith  ",
      org_name: "smiths.com",
      email: "testy@smiths.com",
      password: "test_password"
    }

    {:ok, %User{} = user} = Accounts.create_user(params)
    {:ok, %Org{}} = Accounts.create_org(user, %{name: "An_Org"})

    [result_org] = Accounts.get_user_orgs(user)

    assert {:error, %Changeset{}} = Accounts.add_org_user(result_org, user, %{role: :admin})
  end

  test "add user and remove user from an org" do
    user_params = %{
      name: "Testy Smith",
      email: "testy@smiths.com",
      password: "test_password"
    }

    {:ok, %User{} = user} = Accounts.create_user(user_params)
    {:ok, %Org{} = org_1} = Accounts.create_org(user, %{name: "org1"})

    [result_org_1] = Accounts.get_user_orgs(user)

    assert result_org_1.name == org_1.name
    assert user.name == user_params.name

    tmp_user = Fixtures.user_fixture()
    {:ok, %Org{} = org_2} = Accounts.create_org(tmp_user, %{name: "org2"})
    {:ok, _org_user} = Accounts.add_org_user(org_2, user, %{role: :admin})
    user_orgs = Accounts.get_user_orgs(user)

    assert org_1 in user_orgs
    assert org_2 in user_orgs
    assert Enum.count(user_orgs) == 2

    :ok = Accounts.remove_org_user(org_2, user)
    user_orgs = Accounts.get_user_orgs(user)

    assert user_orgs == [org_1]
  end

  test "Unable to remove the last user from an org" do
    user = Fixtures.user_fixture()
    {:ok, org} = Accounts.create_org(user, %{name: "org1"})

    assert {:error, :last_user} = Accounts.remove_org_user(org, user)
  end

  test "find_org_user_with_device : fetch OrgUser for a user and device id", %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    user2 = Fixtures.user_fixture()

    assert %OrgUser{} = Accounts.find_org_user_with_device(user, device.id)
    assert nil == Accounts.find_org_user_with_device(user2, device.id)
  end

  test "fetch_firmware_signing_keys/2 returns only the org's keys of the requested scheme", %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    fwup_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(fwup_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)
    esp_idf_key = Fixtures.esp_idf_key_fixture(org, user)

    # Another org's keys never belong to this device, whatever their scheme.
    other_org = Fixtures.org_fixture(user, %{name: "other-org"})
    _ = Fixtures.org_key_fixture(other_org, user, tmp_dir)

    assert [%OrgKey{id: id}] = Accounts.fetch_firmware_signing_keys(device.id, :ed25519)
    assert id == fwup_key.id

    assert [%OrgKey{id: id}] = Accounts.fetch_firmware_signing_keys(device.id, :secure_boot_v2_rsa)
    assert id == esp_idf_key.id

    assert [] = Accounts.fetch_firmware_signing_keys(device.id, :x509_certificate)
  end

  describe "update_or_create_user_from_ueberauth/1" do
    # Google sign-in creates an account only when sign up is open to it or the
    # address has a pending invite. Inviting the addresses keeps these tests off
    # the app-wide sign up setting.
    setup %{user: admin} do
      org = Fixtures.org_fixture(admin)

      for email <- ["jane@person.com", "jane@person.example"] do
        {:ok, _invite} = Accounts.invite(%{"email" => email, "role" => "view"}, org, admin)
      end

      %{auth: Fixtures.ueberauth_google_success_fixture()}
    end

    test "creates a user on the first sign-in", %{auth: auth} do
      assert {:ok, %User{} = user} = Accounts.update_or_create_user_from_ueberauth(auth)
      assert user.email == "jane@person.com"
      assert user.google_id == auth.uid
    end

    test "follows the Google account when its email address changes", %{auth: auth} do
      {:ok, user} = Accounts.update_or_create_user_from_ueberauth(auth)

      renamed = put_in(auth.info.email, "jane@person.example")

      assert {:ok, %User{} = signed_in} = Accounts.update_or_create_user_from_ueberauth(renamed)
      assert signed_in.id == user.id
      assert signed_in.email == "jane@person.example"
    end

    # Anyone could have put the address on the account without owning it, so
    # its password has to be given before the two are linked.
    test "asks for the password of a user who hasn't signed in with Google before, instead of linking them by email",
         %{auth: auth} do
      user = Fixtures.user_fixture(%{email: auth.info.email})

      assert Accounts.update_or_create_user_from_ueberauth(auth) == {:error, :link_required}
      assert is_nil(Repo.reload(user).google_id)
    end

    test "doesn't sign in as a user linked to a different Google account", %{auth: auth} do
      {:ok, user} = Accounts.update_or_create_user_from_ueberauth(auth)

      other_account = put_in(auth.uid, "100000000000000000001")

      assert Accounts.update_or_create_user_from_ueberauth(other_account) == {:error, :google_account_mismatch}
      assert Repo.reload(user).google_id == auth.uid
    end

    test "refuses an email address change to one another user holds", %{auth: auth} do
      {:ok, _user} = Accounts.update_or_create_user_from_ueberauth(auth)
      other = Fixtures.user_fixture()

      renamed = put_in(auth.info.email, other.email)

      assert {:error, %Changeset{} = changeset} = Accounts.update_or_create_user_from_ueberauth(renamed)
      assert "has already been taken" in errors_on(changeset).email
    end

    test "creates a new user for a Google account whose user was deleted", %{auth: auth} do
      {:ok, user} = Accounts.update_or_create_user_from_ueberauth(auth)
      {:ok, _} = user |> Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update()

      auth = put_in(auth.info.email, "jane@person.example")

      assert {:ok, %User{} = signed_in} = Accounts.update_or_create_user_from_ueberauth(auth)
      refute signed_in.id == user.id
      assert signed_in.google_id == auth.uid
    end
  end

  describe "authenticate" do
    setup do
      user_params = %{
        orgs: [%{name: "test org 1"}],
        name: "Testy Smith",
        email: "testy@smiths.com",
        password: "test_password"
      }

      {:ok, user} = Accounts.create_user(user_params)
      {:ok, user} = Accounts.confirm_user(user)

      {:ok, %{user: user}}
    end

    test "with valid credentials", %{user: user} do
      target_email = user.email

      assert {:ok, %User{email: ^target_email}} =
               Accounts.authenticate(user.email, "test_password")
    end

    test "with invalid credentials", %{user: user} do
      assert {:error, :authentication_failed} =
               Accounts.authenticate(user.email, "wrong password")
    end

    test "with blank password", %{user: user} do
      assert {:error, :authentication_failed} =
               Accounts.authenticate(user.email, "")
    end

    test "password is nil", %{user: user} do
      assert {:error, :authentication_failed} =
               Accounts.authenticate(user.email, nil)
    end

    test "with non existent user email" do
      assert {:error, :authentication_failed} =
               Accounts.authenticate("non existent email", "wrong password")
    end

    # Nobody has shown the address is theirs, so it can't be used to sign in yet
    test "with an unconfirmed email" do
      {:ok, user} = Accounts.create_user(%{name: "Jane", email: "jane@person.com", password: "test_password"})

      assert Accounts.authenticate(user.email, "test_password") == {:error, :email_not_confirmed}
      assert Accounts.authenticate(user.email, "wrong password") == {:error, :authentication_failed}
    end
  end

  test "authenticate with an email address with a capital letter" do
    expected_email = "ThatsTesty@smiths.com"

    params = %{
      name: "Testy Smith",
      org_name: "smiths.com",
      email: expected_email,
      password: "test_password"
    }

    {:ok, %User{} = user} = Accounts.create_user(params)
    {:ok, user} = Accounts.confirm_user(user)

    assert user.email == expected_email

    assert {:ok, %User{email: ^expected_email}} =
             Accounts.authenticate(user.email, "test_password")
  end

  describe "org_key" do
    test "name must be unique", %{user: user} do
      {:ok, org} = Accounts.create_org(user, @required_org_params)

      {:ok, _} =
        Accounts.create_org_key(org, user, %{
          name: "org's key",
          key: "FMBdNKrU3qlyErQtpqxsq50nGAXz03DCeEXPt2iKBe0="
        })

      assert {:error, %Ecto.Changeset{errors: [name: {"has already been taken", [_ | _]}]}} =
               Accounts.create_org_key(org, user, %{
                 name: "org's key",
                 key: "FMBdNKrU3qlyErQtpqxsq50nGAXz03DCeEXPt2iKBe0="
               })
    end

    test "key must be unique", %{user: user} do
      {:ok, org} = Accounts.create_org(user, @required_org_params)

      {:ok, _} =
        Accounts.create_org_key(org, user, %{
          name: "org's key",
          key: "FMBdNKrU3qlyErQtpqxsq50nGAXz03DCeEXPt2iKBe0="
        })

      {:error, %Ecto.Changeset{}} =
        Accounts.create_org_key(org, user, %{name: "org's second key", key: "foo"})
    end

    test "cannot change org_id once created", %{user: user} do
      org = Fixtures.org_fixture(user)
      first_id = org.id
      org_key = Fixtures.org_key_fixture(org, user)

      other_org = Fixtures.org_fixture(user, %{name: "another_org"})

      assert {:ok, %OrgKey{org_id: ^first_id}} =
               Accounts.update_org_key(org_key, %{org_id: other_org.id})
    end

    test "key must be valid", %{user: user} do
      {:ok, org} = Accounts.create_org(user, @required_org_params)

      assert {:error,
              %Ecto.Changeset{errors: [key: {"invalid key, please check this is a valid Ed25519 public key", []}]}} =
               Accounts.create_org_key(org, user, %{
                 name: "org's key",
                 key: "foobar"
               })
    end
  end

  describe "org_metrics" do
    setup [:setup_org_metric]

    test "create", %{org: org, firmware: firmware} do
      assert {:ok, org_metric} = Accounts.create_org_metric(org.id, DateTime.utc_now())
      assert org_metric.devices == 1
      assert org_metric.bytes_stored == firmware.size
    end
  end

  test "accept invite", %{user: user} do
    org = Fixtures.org_fixture(user)

    {:ok, %Invite{} = invite} =
      Accounts.invite(
        %{"email" => "accepted_invite@test.org", "role" => "view"},
        org,
        user
      )

    assert {:ok, %OrgUser{}} =
             Accounts.create_user_from_invite(invite, org, %{
               "password" => "password123456",
               "name" => "Invited"
             })
  end

  test "accept invite with invalid params", %{user: user} do
    org = Fixtures.org_fixture(user)

    {:ok, %Invite{} = invite} =
      Accounts.invite(
        %{"email" => "failed_accepted_invite@test.org", "role" => "view"},
        org,
        user
      )

    {:error, changeset} = Accounts.create_user_from_invite(invite, org, %{"invalid" => "params"})
    assert "can't be blank" in errors_on(changeset).password
    assert "can't be blank" in errors_on(changeset).name
  end

  describe "org invitations" do
    test "an existing user is invited rather than added", %{user: user} do
      org = Fixtures.org_fixture(user)
      new_user = Fixtures.user_fixture()

      assert {:ok, %Invite{} = invite} =
               Accounts.invite(%{"email" => new_user.email, "role" => "view"}, org, user)

      assert Accounts.get_org_user(org, new_user) == {:error, :not_found}

      assert {:ok, %OrgUser{role: :view}} = Accounts.accept_invite(invite, new_user)
      assert {:ok, %OrgUser{}} = Accounts.get_org_user(org, new_user)

      assert Repo.reload(invite).accepted
    end

    test "an address the mailer can't send to can't be invited", %{user: user} do
      org = Fixtures.org_fixture(user)

      assert {:error, changeset} =
               Accounts.invite(%{"email" => "jane..doe@example.com", "role" => "view"}, org, user)

      assert errors_on(changeset).email == ["is not a valid email address"]
    end

    test "an invite can only be accepted by the user it was sent to", %{user: user} do
      org = Fixtures.org_fixture(user)
      someone_else = Fixtures.user_fixture()

      {:ok, invite} =
        Accounts.invite(%{"email" => "invited@test.org", "role" => "view"}, org, user)

      assert Accounts.accept_invite(invite, someone_else) == {:error, :email_mismatch}
      assert Accounts.get_org_user(org, someone_else) == {:error, :not_found}
    end

    test "a declined invite is no longer valid or outstanding", %{user: user} do
      org = Fixtures.org_fixture(user)

      {:ok, invite} =
        Accounts.invite(%{"email" => "declined@test.org", "role" => "view"}, org, user)

      assert {:ok, _} = Accounts.get_valid_invite(invite.token)

      assert {:ok, declined} = Accounts.decline_invite(invite)
      assert declined.declined_at

      assert Accounts.get_valid_invite(invite.token) == {:error, :invite_not_found}
      assert Accounts.get_invites_for_org(org) == []
    end

    test "a member of the org cannot be invited again", %{user: user} do
      org = Fixtures.org_fixture(user)

      {:error, changeset} =
        Accounts.invite(%{"email" => user.email, "role" => "view"}, org, user)

      assert "is already a member of this organization" in errors_on(changeset).email
    end

    test "an invitee with a pending invite cannot be invited again", %{user: user} do
      org = Fixtures.org_fixture(user)

      {:ok, _} = Accounts.invite(%{"email" => "invited@test.org", "role" => "view"}, org, user)

      {:error, changeset} =
        Accounts.invite(%{"email" => "invited@test.org", "role" => "manage"}, org, user)

      assert "has already been invited to this organization" in errors_on(changeset).email
    end

    test "the pending invite check ignores the case of the email", %{user: user} do
      org = Fixtures.org_fixture(user)

      {:ok, _} = Accounts.invite(%{"email" => "Josh@Example.com", "role" => "view"}, org, user)

      {:error, changeset} =
        Accounts.invite(%{"email" => "josh@example.com", "role" => "view"}, org, user)

      assert "has already been invited to this organization" in errors_on(changeset).email
      assert length(Accounts.get_invites_for_org(org)) == 1
    end

    test "rescinding and resending tell an accepted invite from a declined one", %{user: user} do
      org = Fixtures.org_fixture(user)

      {:ok, accepted} = Accounts.invite(%{"email" => "accepted@test.org", "role" => "view"}, org, user)
      {:ok, declined} = Accounts.invite(%{"email" => "declined@test.org", "role" => "view"}, org, user)

      invitee = Fixtures.user_fixture(%{email: "accepted@test.org"})
      {:ok, _org_user} = Accounts.accept_invite(accepted, invitee)
      {:ok, _} = Accounts.decline_invite(declined)

      assert Accounts.delete_invite(org, accepted.token) == {:error, :accepted}
      assert Accounts.delete_invite(org, declined.token) == {:error, :declined}
      assert Accounts.delete_invite(org, Ecto.UUID.generate()) == {:error, :not_found}

      assert Accounts.resend_invite(org, accepted.token) == {:error, :accepted}
      assert Accounts.resend_invite(org, declined.token) == {:error, :declined}
      assert Accounts.resend_invite(org, Ecto.UUID.generate()) == {:error, :not_found}
    end

    test "an invitee can be re-invited once a previous invite was declined", %{user: user} do
      org = Fixtures.org_fixture(user)

      {:ok, invite} =
        Accounts.invite(%{"email" => "invited@test.org", "role" => "view"}, org, user)

      {:ok, _} = Accounts.decline_invite(invite)

      assert {:ok, %Invite{}} =
               Accounts.invite(%{"email" => "invited@test.org", "role" => "view"}, org, user)
    end
  end

  describe "invitations waiting on a user" do
    setup %{user: admin} do
      %{invitee: Fixtures.user_fixture(%{email: "invitee@test.org"}), admin: admin}
    end

    test "are the pending invites to their address, newest first, whatever its case", %{admin: admin, invitee: invitee} do
      first = Fixtures.org_fixture(admin, %{name: "First"})
      second = Fixtures.org_fixture(admin, %{name: "Second"})

      {:ok, older} = Accounts.invite(%{"email" => "Invitee@Test.org", "role" => "manage"}, first, admin)
      {:ok, newer} = Accounts.invite(%{"email" => "invitee@test.org", "role" => "view"}, second, admin)
      set_invite_sent_at(older, NaiveDateTime.add(NaiveDateTime.utc_now(:second), -1, :hour))

      assert [listed_newer, listed_older] = Accounts.list_pending_invites_for_user(invitee)
      assert listed_newer.id == newer.id
      assert listed_older.id == older.id
      assert listed_newer.org.name == "Second"
      assert listed_newer.invited_by.id == admin.id

      assert Accounts.count_pending_invites_for_user(invitee) == 2
    end

    test "leave out invites that were answered, expired, or are from orgs that are gone or already joined", %{
      admin: admin,
      invitee: invitee
    } do
      invite_from = fn name ->
        org = Fixtures.org_fixture(admin, %{name: name})
        {:ok, invite} = Accounts.invite(%{"email" => invitee.email, "role" => "view"}, org, admin)
        {org, invite}
      end

      {_org, accepted} = invite_from.("Accepted")
      {:ok, _} = Accounts.accept_invite(accepted, invitee)

      {_org, declined} = invite_from.("Declined")
      {:ok, _} = Accounts.decline_invite(declined)

      {_org, expired} = invite_from.("Expired")
      set_invite_sent_at(expired, NaiveDateTime.add(NaiveDateTime.utc_now(:second), -49, :hour))

      {deleted_org, _invite} = invite_from.("Deleted")
      deleted_org |> Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()

      {joined_org, _invite} = invite_from.("Joined")
      {:ok, _} = Accounts.add_org_user(joined_org, invitee, %{role: :view})

      other_org = Fixtures.org_fixture(admin, %{name: "Other"})
      {:ok, _} = Accounts.invite(%{"email" => "someone.else@test.org", "role" => "view"}, other_org, admin)

      assert Accounts.list_pending_invites_for_user(invitee) == []
      assert Accounts.count_pending_invites_for_user(invitee) == 0
    end

    test "are none for an account that hasn't proved its address", %{admin: admin, invitee: invitee} do
      org = Fixtures.org_fixture(admin, %{name: "Halcyon"})
      {:ok, invite} = Accounts.invite(%{"email" => invitee.email, "role" => "view"}, org, admin)

      # Confirmed before proving an address was recorded, as every older account was
      older = invitee |> Changeset.change(email_verified_at: nil) |> Repo.update!()
      unconfirmed = older |> Changeset.change(confirmed_at: nil) |> Repo.update!()

      for user <- [older, unconfirmed] do
        assert Accounts.list_pending_invites_for_user(user) == []
        assert Accounts.count_pending_invites_for_user(user) == 0
        assert Accounts.get_pending_invite_for_user(user, invite.id) == {:error, :invite_not_found}
      end
    end

    test "can be looked up by id only by the user they're addressed to", %{admin: admin, invitee: invitee} do
      org = Fixtures.org_fixture(admin, %{name: "Halcyon"})
      {:ok, invite} = Accounts.invite(%{"email" => invitee.email, "role" => "view"}, org, admin)

      assert {:ok, %Invite{org: %Org{name: "Halcyon"}}} = Accounts.get_pending_invite_for_user(invitee, invite.id)

      someone_else = Fixtures.user_fixture()
      assert Accounts.get_pending_invite_for_user(someone_else, invite.id) == {:error, :invite_not_found}
    end

    defp set_invite_sent_at(invite, at) do
      {1, _} =
        Invite
        |> where([i], i.id == ^invite.id)
        |> Repo.update_all(set: [inserted_at: at, updated_at: at])
    end
  end

  describe "verifying an address by email" do
    # An account from before proving an address was recorded.
    setup do
      older = Fixtures.user_fixture(%{email: "jane@person.com"})
      %{older: older |> Changeset.change(email_verified_at: nil) |> Repo.update!()}
    end

    test "proves it from a link followed by the account it was sent for, once", %{older: older} do
      {:ok, _job} = Accounts.deliver_email_verification(older, &verify_url/1)
      assert_received {:verify_email_token, token}

      assert Accounts.verify_user_email(Fixtures.user_fixture(), token) == {:error, :invalid_token}
      assert {:ok, %User{email_verified_at: %NaiveDateTime{}}} = Accounts.verify_user_email(older, token)
      assert Accounts.verify_user_email(older, token) == {:error, :invalid_token}
    end

    test "won't use a link once the address has changed", %{older: older} do
      {:ok, _job} = Accounts.deliver_email_verification(older, &verify_url/1)
      assert_received {:verify_email_token, token}

      moved = older |> Changeset.change(email: "moved@person.com") |> Repo.update!()

      assert Accounts.verify_user_email(moved, token) == {:error, :invalid_token}
    end

    test "won't use a link older than a day", %{older: older} do
      {:ok, _job} = Accounts.deliver_email_verification(older, &verify_url/1)
      assert_received {:verify_email_token, token}

      two_days_ago = NaiveDateTime.add(NaiveDateTime.utc_now(:second), -2, :day)
      Repo.update_all(UserToken.by_user_and_contexts_query(older, :all), set: [inserted_at: two_days_ago])

      assert Accounts.verify_user_email(older, token) == {:error, :invalid_token}
    end

    test "sends nothing to an address already proven" do
      assert Accounts.deliver_email_verification(Fixtures.user_fixture(), &verify_url/1) == {:error, :already_verified}
      refute_received {:verify_email_token, _token}
    end
  end

  describe "proving an account's address" do
    # An account from before proving an address was recorded: confirmed, but
    # nothing shows it reads the address's mail.
    setup do
      older = Fixtures.user_fixture(%{email: "jane@person.com"})
      %{older: older |> Changeset.change(email_verified_at: nil) |> Repo.update!()}
    end

    test "is recorded by the confirmation link only in a session signed in to the account", %{older: older} do
      assert {:ok, %User{email_verified_at: nil}} = Accounts.confirm_user(older)
      assert {:ok, %User{email_verified_at: %NaiveDateTime{}}} = Accounts.confirm_user(older, proves_email: true)
    end

    test "is recorded by signing in soon after the confirmation link was followed", %{older: older} do
      pending = Accounts.pending_email_proof(older)

      assert Accounts.prove_pending_email(Fixtures.user_fixture(), pending) == {:error, :invalid}

      expired = %{pending | "confirmed_at" => pending["confirmed_at"] - 11 * 60}
      assert Accounts.prove_pending_email(older, expired) == {:error, :expired}

      moved = %{pending | "email" => "elsewhere@example.com"}
      assert Accounts.prove_pending_email(older, moved) == {:error, :email_mismatch}

      assert {:ok, %User{email_verified_at: %NaiveDateTime{}}} = Accounts.prove_pending_email(older, pending)
    end

    test "is recorded by the link that changes the address", %{older: older} do
      {:ok, _user, _new_email} =
        Accounts.update_user(
          older,
          %{"email" => "new@example.com", "current_password" => "test_password"},
          &confirm_url/1
        )

      assert_received {:confirm_email_token, token}

      assert {:ok, %User{email: "new@example.com", email_verified_at: %NaiveDateTime{}}} =
               Accounts.update_user_email(older, token)
    end

    test "is recorded by a password reset", %{older: older} do
      password = "a new long password"

      assert {:ok, %User{email_verified_at: %NaiveDateTime{}}} =
               Accounts.reset_user_password(older, %{password: password, password_confirmation: password})
    end

    test "is recorded by signing in with Google", %{older: older} do
      auth = Fixtures.ueberauth_google_success_fixture()
      older |> Changeset.change(google_id: auth.uid) |> Repo.update!()

      assert {:ok, %User{id: id, email_verified_at: %NaiveDateTime{}}} =
               Accounts.update_or_create_user_from_ueberauth(auth)

      assert id == older.id
    end

    test "is recorded by linking a Google account", %{older: older} do
      pending = Accounts.pending_google_link(Fixtures.ueberauth_google_success_fixture())

      assert {:ok, %User{email_verified_at: %NaiveDateTime{}}} = Accounts.link_google_account(older, pending)
    end

    test "is recorded by registering from the invite link emailed to the address, not a copied one", %{user: admin} do
      org = Fixtures.org_fixture(admin)
      params = %{"password" => "password123456", "name" => "Invited"}
      {:ok, emailed} = Accounts.invite(%{"email" => "emailed@test.org", "role" => "view"}, org, admin)
      {:ok, copied} = Accounts.invite(%{"email" => "copied@test.org", "role" => "view"}, org, admin)

      {:ok, _} = Accounts.create_user_from_invite(emailed, org, params, email_confirmed: true)
      {:ok, _} = Accounts.create_user_from_invite(copied, org, params)

      assert {:ok, %User{email_verified_at: %NaiveDateTime{}}} = Accounts.get_user_by_email("emailed@test.org")
      assert {:ok, %User{email_verified_at: nil}} = Accounts.get_user_by_email("copied@test.org")
    end
  end

  test "can create a valid base 62 encoded user token", %{user: user} do
    assert <<"nhu_", token::binary>> =
             Accounts.create_user_api_token(user, "Test token")

    assert {:ok, <<_token::32-bytes, _crc::32>>} = Base62.decode(token)
  end

  test "old tokens are allowed", %{user: %{id: id} = user} do
    user_token = Utils.create_v1_user_token!(user)
    {:ok, query} = UserToken.verify_api_token_query(user_token.old_token)
    assert {%{id: ^id}, _user_token} = Repo.one!(query)
  end

  describe "create_user_session_token/1" do
    test "it creates a session token for the user", %{user: user} do
      token = Accounts.create_user_session_token(user)
      user_by_token = Accounts.get_user_by_session_token(token)
      assert user.id == user_by_token.id

      {:ok, user_token} = Accounts.get_user_token(token)
      assert user_token.context == "session"
      assert user_token.token
    end

    test "it sets a note on the user_token", %{user: user} do
      token = Accounts.create_user_session_token(user, "A nice note")
      {:ok, user_token} = Accounts.get_user_token(token)
      assert user_token.note == "A nice note"
    end
  end

  describe "UserToken CRCs" do
    test "if the crc doesn't match, return :crc_mismatch", %{user: user} do
      token = Accounts.create_user_api_token(user, "Test token")

      <<"nh", _u, "_", token_with_crc::binary>> = token

      {:ok, <<token::32-bytes, crc::32>>} = Base62.decode(token_with_crc)

      encoded_token = Base62.encode(<<token::32-bytes, crc + 1::32>>)

      assert {:error, :crc_mismatch} = UserToken.verify_api_token_query("nhu_#{encoded_token}")
    end

    test "rejects unsupported token prefix", %{user: user} do
      token = Accounts.create_user_api_token(user, "Test token")

      <<"nhu_", only_token::binary>> = token

      assert {:error, :invalid_token} = UserToken.verify_api_token_query(only_token)
    end

    test "rejects non-base62 characters", %{user: user} do
      token = Accounts.create_user_api_token(user, "Test token")

      partial = String.slice(token, 0, byte_size(token) - 1)

      assert {:error, :invalid_token} = UserToken.verify_api_token_query("#{partial}.")
    end
  end

  describe "Google sign-in" do
    test "refuses an email address Google hasn't verified" do
      google_auth = Fixtures.ueberauth_google_success_fixture()

      unverified = put_in(google_auth.extra.raw_info.user["email_verified"], false)
      assert Accounts.update_or_create_user_from_ueberauth(unverified) == {:error, :email_not_verified}

      unsaid = update_in(google_auth.extra.raw_info.user, &Map.delete(&1, "email_verified"))
      assert Accounts.update_or_create_user_from_ueberauth(unsaid) == {:error, :email_not_verified}
    end

    # A missing uid must not match every account that has no Google account yet
    test "refuses a sign-in without a Google account id" do
      user = Fixtures.user_fixture(%{email: "jane@person.com"})
      google_auth = %{Fixtures.ueberauth_google_success_fixture() | uid: nil}

      assert Accounts.update_or_create_user_from_ueberauth(google_auth) == {:error, :missing_google_account_id}
      assert is_nil(Repo.reload(user).google_id)
    end

    test "a pending link doesn't connect an account that's linked to a Google account already" do
      user = Fixtures.user_fixture(%{email: "jane@person.com"})
      {:ok, user} = user |> Changeset.change(google_id: "100000000000000000001") |> Repo.update()
      pending = Accounts.pending_google_link(Fixtures.ueberauth_google_success_fixture())

      assert Accounts.link_google_account(user, pending) == {:error, :already_linked}
      assert Repo.reload(user).google_id == "100000000000000000001"
    end

    test "a pending link connects the account with the address Google verified" do
      user = Fixtures.user_fixture(%{email: "Jane@Person.com"})
      google_auth = Fixtures.ueberauth_google_success_fixture()

      assert {:ok, user} = Accounts.link_google_account(user, Accounts.pending_google_link(google_auth))
      assert user.google_id == google_auth.uid
      assert user.google_hd == "person.com"
    end

    test "a pending link doesn't connect an account with another address" do
      user = Fixtures.user_fixture()
      pending = Accounts.pending_google_link(Fixtures.ueberauth_google_success_fixture())

      assert Accounts.link_google_account(user, pending) == {:error, :email_mismatch}
      assert is_nil(Repo.reload(user).google_id)
    end

    test "a pending link doesn't connect an unconfirmed account" do
      {:ok, user} = Accounts.create_user(%{name: "Jane", email: "jane@person.com", password: "test_password"})
      pending = Accounts.pending_google_link(Fixtures.ueberauth_google_success_fixture())

      assert Accounts.link_google_account(user, pending) == {:error, :unconfirmed}
    end

    test "a pending link it doesn't recognise is ignored" do
      user = Fixtures.user_fixture(%{email: "jane@person.com"})

      assert Accounts.link_google_account(user, %{"uid" => "735086597857067149793"}) == {:error, :invalid}
    end

    test "a pending link expires after ten minutes" do
      user = Fixtures.user_fixture(%{email: "jane@person.com"})
      pending = Accounts.pending_google_link(Fixtures.ueberauth_google_success_fixture())
      pending = Map.update!(pending, "requested_at", &(&1 - 10 * 60 - 1))

      assert Accounts.link_google_account(user, pending) == {:error, :expired}
    end
  end

  describe "changing email" do
    test "a new address only takes effect once the link emailed to it is followed", %{user: user} do
      assert {:ok, updated, "new@example.com"} =
               Accounts.update_user(
                 user,
                 %{"email" => "new@example.com", "current_password" => "test_password"},
                 &confirm_url/1
               )

      assert updated.email == user.email
      assert_received {:confirm_email_token, token}

      send_queued_emails()
      assert_email_sent(to: "new@example.com", subject: "NervesHub: Confirm your new email address")

      assert {:ok, %User{email: "new@example.com"}} = Accounts.update_user_email(updated, token)

      # used up
      user = Repo.reload(user)
      assert Accounts.update_user_email(user, token) == {:error, :invalid_token}
    end

    test "the link only works for the account that asked for the change", %{user: user} do
      other = Fixtures.user_fixture()

      {:ok, _user, _email} =
        Accounts.update_user(
          user,
          %{"email" => "new@example.com", "current_password" => "test_password"},
          &confirm_url/1
        )

      assert_received {:confirm_email_token, token}

      assert Accounts.update_user_email(other, token) == {:error, :invalid_token}
      assert Repo.reload(other).email == other.email
      assert Repo.reload(user).email == user.email
    end

    test "a link stops working once the email has changed", %{user: user} do
      params = %{"current_password" => "test_password"}

      {:ok, _user, _email} = Accounts.update_user(user, Map.put(params, "email", "first@example.com"), &confirm_url/1)
      assert_received {:confirm_email_token, first_token}

      {:ok, _user, _email} = Accounts.update_user(user, Map.put(params, "email", "second@example.com"), &confirm_url/1)
      assert_received {:confirm_email_token, second_token}

      assert {:ok, user} = Accounts.update_user_email(user, second_token)
      assert Accounts.update_user_email(user, first_token) == {:error, :invalid_token}
      assert Repo.reload(user).email == "second@example.com"
    end

    test "a link expires after a day", %{user: user} do
      {:ok, _user, _email} =
        Accounts.update_user(
          user,
          %{"email" => "new@example.com", "current_password" => "test_password"},
          &confirm_url/1
        )

      assert_received {:confirm_email_token, token}

      Repo.update_all(UserToken, set: [inserted_at: NaiveDateTime.add(NaiveDateTime.utc_now(), -2, :day)])

      assert Accounts.update_user_email(user, token) == {:error, :invalid_token}
    end

    test "an address another account has is refused without emailing it", %{user: user} do
      other = Fixtures.user_fixture()

      assert {:error, changeset} =
               Accounts.update_user(
                 user,
                 %{"email" => other.email, "current_password" => "test_password"},
                 &confirm_url/1
               )

      assert {"has already been taken", _opts} = changeset.errors[:email]
      refute_received {:confirm_email_token, _token}
    end

    test "following the link confirms an unconfirmed account" do
      {:ok, user} = Accounts.create_user(%{name: "Jane", email: "jane@person.com", password: "test_password"})

      {:ok, _user, _email} =
        Accounts.update_user(
          user,
          %{"email" => "new@example.com", "current_password" => "test_password"},
          &confirm_url/1
        )

      assert_received {:confirm_email_token, token}

      assert {:ok, %User{confirmed_at: %NaiveDateTime{}}} = Accounts.update_user_email(user, token)
    end
  end

  defp verify_url(token) do
    send(self(), {:verify_email_token, token})
    "http://localhost/account/verify-email/#{token}"
  end

  defp confirm_url(token) do
    send(self(), {:confirm_email_token, token})
    "http://localhost/account/confirm-email/#{token}"
  end

  def setup_org_metric(%{user: user, tmp_dir: tmp_dir}) do
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)
    _ = create_firmware_transfer(org, firmware)

    [org: org, product: product, org_key: org_key, firmware: firmware, device: device]
  end

  def create_firmware_transfer(org, firmware) do
    {:ok, firmware_transfer} =
      NervesHub.Firmwares.create_firmware_transfer(%{
        org_id: org.id,
        firmware_uuid: firmware.uuid,
        bytes_sent: firmware.size,
        bytes_total: firmware.size,
        remote_ip: "127.0.0.1",
        timestamp: DateTime.utc_now()
      })

    firmware_transfer
  end

  describe "set_org_device_hostnames/2" do
    setup %{user: user} do
      %{org: Fixtures.org_fixture(user, %{name: "hostname_org"})}
    end

    test "normalizes them, and drops repeats", %{org: org} do
      assert {:ok, %{device_hostnames: ["link.example.com", "b.example.com"]}} =
               Accounts.set_org_device_hostnames(org, [
                 " Link.Example.com. ",
                 "link.example.com",
                 "b.example.com"
               ])
    end

    for bad <- ["localhost", "*.example.com", "a b.example.com", "https://link.example.com"] do
      test "refuses #{inspect(bad)}", %{org: org} do
        assert {:error, changeset} = Accounts.set_org_device_hostnames(org, [unquote(bad)])
        assert %{device_hostnames: [_]} = errors_on(changeset)
      end
    end

    test "can't be reached through an org's own settings", %{org: org} do
      {:ok, org} = Accounts.update_org(org, %{device_hostnames: ["link.example.com"]})

      assert org.device_hostnames == []
    end
  end

  describe "get_orgs_with_roles/1" do
    test "lists the user's orgs with their role in each, products preloaded", %{user: user} do
      own = Fixtures.org_fixture(user, %{name: "Beta"})
      product = Fixtures.product_fixture(user, own)

      other_user = Fixtures.user_fixture()
      joined = Fixtures.org_fixture(other_user, %{name: "Alpha"})
      {:ok, _} = Accounts.add_org_user(joined, user, %{role: :view})

      _not_a_member = Fixtures.org_fixture(other_user)

      assert [{alpha, :view}, {beta, :admin}] = Accounts.get_orgs_with_roles(Scope.for_user(user))
      assert alpha.id == joined.id
      assert beta.id == own.id
      assert Enum.map(beta.products, & &1.id) == [product.id]
    end
  end

  describe "count_org_users_by_org/1" do
    test "counts each org's members", %{user: user} do
      org = Fixtures.org_fixture(user)
      {:ok, _} = Accounts.add_org_user(org, Fixtures.user_fixture(), %{role: :view})
      solo = Fixtures.org_fixture(user)

      assert Accounts.count_org_users_by_org([org.id, solo.id]) == %{org.id => 2, solo.id => 1}
      assert Accounts.count_org_users_by_org([]) == %{}
    end
  end

  describe "org_counts/2" do
    test "counts an org's products, devices, members, signing keys and certificate authorities", %{user: user} do
      org = Fixtures.org_fixture(user)
      product = Fixtures.product_fixture(user, org)
      {:ok, _} = Devices.create_device(product, %{identifier: "counted-1"})
      {:ok, _} = Devices.create_device(product, %{identifier: "counted-2"})
      {:ok, _} = Accounts.add_org_user(org, Fixtures.user_fixture(), %{role: :view})
      _ = Fixtures.org_key_fixture(org, user)
      _ = Fixtures.ca_certificate_fixture(org)

      other = Fixtures.org_fixture(user)
      _ = Fixtures.product_fixture(user, other)

      assert Accounts.org_counts(org, user) == %{products: 1, devices: 2, members: 2, signing_keys: 1, certificates: 1}
    end

    test "counts only the devices a role limited to tags can see", %{user: user} do
      org = Fixtures.org_fixture(user)
      product = Fixtures.product_fixture(user, org)
      {:ok, _} = Devices.create_device(product, %{identifier: "tagged", tags: ["support"]})
      {:ok, _} = Devices.create_device(product, %{identifier: "untagged"})

      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})

      assert %{devices: 1} = Accounts.org_counts(org, member)
      assert %{devices: 2} = Accounts.org_counts(org, user)
    end
  end

  describe "org_key_usage/1" do
    @tag :tmp_dir
    test "counts the firmware and archives each of an org's keys signed", %{user: user, tmp_dir: tmp_dir} do
      org = Fixtures.org_fixture(user)
      product = Fixtures.product_fixture(user, org)
      used = Fixtures.org_key_fixture(org, user, tmp_dir)
      unused = Fixtures.org_key_fixture(org, user, tmp_dir)
      _ = Fixtures.firmware_fixture(used, product, %{dir: tmp_dir})
      _ = Fixtures.firmware_fixture(used, product, %{dir: tmp_dir})
      _ = Fixtures.archive_fixture(used, product, %{dir: tmp_dir})

      other = Fixtures.org_fixture(user)
      other_key = Fixtures.org_key_fixture(other, user, tmp_dir)
      _ = Fixtures.firmware_fixture(other_key, Fixtures.product_fixture(user, other), %{dir: tmp_dir})

      usage = Accounts.org_key_usage(org)

      assert usage == %{used.id => %{firmware: 2, archives: 1}}
      refute Map.has_key?(usage, unused.id)
    end
  end

  describe "create_org_with_product/3" do
    test "creates the org with the user as admin, and a product with a shared secret", %{user: user} do
      assert {:ok, %{org: org, product: product}} =
               Accounts.create_org_with_product(user, %{name: "Doggos"}, %{name: "Ball"})

      assert org.name == "Doggos"
      assert product.org_id == org.id
      assert {:ok, %OrgUser{role: :admin}} = Accounts.get_org_user(org, user)
      assert [_secret] = Products.load_shared_secret_auth(product).shared_secret_auths
    end

    test "leaves no org behind when the product is refused", %{user: user} do
      assert {:error, :product, changeset} = Accounts.create_org_with_product(user, %{name: "Doggos"}, %{name: ""})

      assert %{name: ["can't be blank"]} = errors_on(changeset)
      assert {:error, :org_not_found} = Accounts.get_org_by_name("Doggos")
    end

    test "says when the org is the one refused", %{user: user} do
      assert {:error, :org, changeset} = Accounts.create_org_with_product(user, %{name: ""}, %{name: "Ball"})

      assert %{name: ["can't be blank"]} = errors_on(changeset)
    end
  end

  describe "members_with_permission/2" do
    test "lists the members whose role grants it, built-in or custom" do
      admin = Fixtures.user_fixture(%{name: "Ana Lind"})
      org = Fixtures.org_fixture(admin)

      viewer = Fixtures.user_fixture(%{name: "Vera"})
      {:ok, _} = Accounts.add_org_user(org, viewer, %{role: :view})

      lead = Fixtures.user_fixture(%{name: "Mira Holm"})
      role = Fixtures.org_role_fixture(org, %{name: "Release lead", permissions: ["deployment_group:release:manage"]})
      {:ok, org_user} = Accounts.add_org_user(org, lead, %{role: :view})
      {:ok, _} = Accounts.change_org_user_role(org_user, role)

      members = Accounts.members_with_permission(org, :"deployment_group:release:manage")

      assert Enum.map(members, & &1.user.name) == ["Ana Lind", "Mira Holm"]
      assert %{org_role: %{name: "Release lead"}} = List.last(members)
    end
  end
end
