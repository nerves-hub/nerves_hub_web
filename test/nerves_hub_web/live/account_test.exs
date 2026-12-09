defmodule NervesHubWeb.Live.AccountTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  import NervesHub.Support.Emails
  import Swoosh.TestAssertions

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Invite
  alias NervesHub.Fixtures
  alias NervesHub.Repo
  alias NervesHubWeb.Plugs.Attack

  describe "update" do
    test "can update username", %{conn: conn, user: user} do
      conn
      |> visit("/account")
      |> assert_has("h2", text: "Your details")
      |> fill_in("Name", with: "My Newest Name")
      |> click_button("Save profile")
      |> assert_path("/account")
      |> assert_has("div", text: "Account updated")

      updated_user = Accounts.get_user(user.id) |> elem(1)

      assert updated_user.name == "My Newest Name"
    end

    test "can update password", %{conn: conn, user: user} do
      conn
      |> visit("/account")
      |> click_button("#change-password", "Change")
      |> within("#password-form", fn session ->
        session
        |> fill_in("Current password", with: "test_password")
        |> fill_in("New password", with: "foobarbazhumbug")
        |> fill_in("Confirm new password", with: "foobarbazhumbug")
        |> submit()
      end)
      |> assert_path("/account")
      |> assert_has("div", text: "Your password is changed.")
      |> refute_has("#password-form")

      updated_user = Accounts.get_user(user.id) |> elem(1)

      refute updated_user.password_hash == user.password_hash
    end

    test "requires current password to update email", %{conn: conn} do
      conn
      |> visit("/account")
      |> within("#details-form", fn session ->
        session
        |> fill_in("Email", with: "ringo@drums.com")
        |> submit()
      end)
      |> assert_path("/account")
      |> assert_has("div",
        text: "You must confirm your current password in order to change your password."
      )
    end

    test "a new email only takes effect once the link emailed to it is followed", %{conn: conn, user: user} do
      conn
      |> visit("/account")
      |> within("#details-form", fn session ->
        session
        |> fill_in("Email", with: "ringo@drums.com")
        |> fill_in("Current password", with: "test_password")
        |> submit()
      end)
      |> assert_path("/account")
      |> assert_has("div", text: "We've emailed a link to ringo@drums.com.")

      assert Accounts.get_user(user.id) |> elem(1) |> Map.fetch!(:email) == user.email

      send_queued_emails()

      assert_email_sent(to: "ringo@drums.com", subject: "NervesHub: Confirm your new email address")
    end

    test "requires valid current password to update password", %{conn: conn} do
      conn
      |> visit("/account")
      |> click_button("#change-password", "Change")
      |> within("#password-form", fn session ->
        session
        |> fill_in("Current password", with: "not the current password")
        |> fill_in("New password", with: "12345678")
        |> fill_in("Confirm new password", with: "12345678")
        |> submit()
      end)
      |> assert_path("/account")
      |> assert_has("div", text: "is not correct")
      |> within("#password-form", fn session ->
        session
        |> fill_in("Current password", with: "test_password")
        |> fill_in("New password", with: "1234567891011")
        |> fill_in("Confirm new password", with: "12345678")
        |> submit()
      end)
      |> assert_path("/account")
      |> assert_has("div", text: "does not match password")
      |> within("#password-form", fn session ->
        session
        |> fill_in("Current password", with: "test_password")
        |> fill_in("New password", with: "1234567891011")
        |> fill_in("Confirm new password", with: "1234567891011")
        |> submit()
      end)
      |> assert_path("/account")
      |> assert_has("div", text: "Your password is changed.")

      send_queued_emails()

      assert_email_sent(subject: "NervesHub: Your password has been updated")
    end

    test "keeps counting the user's organizations after a save", %{conn: conn} do
      conn
      |> visit("/account")
      |> assert_has("#account-summary", text: "Member of 1 organization")
      |> fill_in("Name", with: "My Newest Name")
      |> click_button("Save profile")
      |> assert_has("div", text: "Account updated")
      |> assert_has("#account-summary", text: "Member of 1 organization")
    end

    # Otherwise guessing here would get round the limit on `/account/confirm`.
    test "limits tries at the current password, along with confirming it's you", %{conn: conn, user: user} do
      for _ <- 1..5, do: Attack.confirm_identity_throttle(user.id)

      conn
      |> visit("/account")
      |> click_button("#change-password", "Change")
      |> within("#password-form", fn session ->
        session
        |> fill_in("Current password", with: "test_password")
        |> fill_in("New password", with: "foobarbazhumbug")
        |> fill_in("Confirm new password", with: "foobarbazhumbug")
        |> submit()
      end)
      |> assert_has("#password-form", text: "Too many tries")

      {:ok, updated_user} = Accounts.get_user(user.id)

      assert updated_user.password_hash == user.password_hash
    end

    # The details form has no password field, but nothing stops a request
    # adding one.
    test "won't change the password through the details form", %{conn: conn, user: user} do
      conn
      |> visit("/account")
      |> unwrap(fn view ->
        view
        |> element("#details-form")
        |> render_submit(%{"user" => %{"password" => "x"}})
      end)
      |> assert_has("div", text: "Account updated")

      {:ok, updated_user} = Accounts.get_user(user.id)

      assert updated_user.password_hash == user.password_hash
    end
  end

  test "has three tabs, with everything but access tokens and invitations on Profile", %{conn: conn} do
    conn
    |> visit("/account")
    |> assert_has("#account-tabs a", count: 3)
    |> assert_has("#account-tabs a[aria-current]", text: "Profile")
    |> assert_has("#details-form")
    |> assert_has("#sign-in-methods")
    |> assert_has("#two-factor-summary")
    |> assert_has("#delete-account")
    |> click_link("#account-tabs a", "Access tokens")
    |> assert_path("/account/tokens")
    |> assert_has("#access-tokens")
  end

  describe "delete" do
    test "requires the user to confirm their username", %{conn: conn, user: user} do
      conn
      |> visit("/account/delete")
      |> assert_has("h2", text: "Are you absolutely sure?")
      |> click_button("I understand the consequences, delete this account")
      |> assert_path("/account/delete")
      |> assert_has("div", text: "Please type #{user.email} to confirm.")
    end

    test "requires the user to confirm their username (it has to be correct)", %{
      conn: conn,
      user: user
    } do
      conn
      |> visit("/account/delete")
      |> assert_has("h2", text: "Are you absolutely sure?")
      |> fill_in("Please type #{user.email} to confirm.", with: "#{user.email}-nah")
      |> click_button("I understand the consequences, delete this account")
      |> assert_path("/account/delete")
      |> assert_has("div", text: "Please type #{user.email} to confirm.")
    end

    test "deletes your account", %{conn: conn, user: user} do
      conn
      |> visit("/account/delete")
      |> assert_has("h2", text: "Are you absolutely sure?")
      |> fill_in("Please type #{user.email} to confirm.", with: user.email)
      |> click_button("I understand the consequences, delete this account")
      |> assert_path("/login")
      |> assert_has("div", text: "Your account has successfully been deleted")
    end
  end

  describe "verifying the email address" do
    setup %{user: user} do
      %{user: user |> Ecto.Changeset.change(email_verified_at: nil) |> Repo.update!()}
    end

    test "emails a link from the profile that verifies it and shows the invitations waiting", %{conn: conn, user: user} do
      admin = Fixtures.user_fixture(%{name: "Ana Ruiz"})
      org = Fixtures.org_fixture(admin, %{name: "Halcyon"})
      {:ok, invite} = Accounts.invite(%{"email" => user.email, "role" => "manage"}, org, admin)

      conn
      |> visit("/account")
      |> assert_has("#verify-email", text: "Verify your email address.")
      |> click_button("#verify-email button", "Send link")
      |> assert_has("div", text: "We've emailed a link to #{user.email}.")
      |> assert_has("#verify-email button", text: "Send again")

      send_queued_emails()

      [_, token] =
        assert_email_sent(fn email ->
          assert {_name, address} = hd(email.to)
          assert address == user.email
          assert email.subject =~ "Verify your email address"
          Regex.run(~r{/account/verify-email/(nhu_\w+)}, email.text_body)
        end)

      conn
      |> visit("/account/verify-email/#{token}")
      |> assert_path("/account/invitations")
      |> assert_has("div", text: "#{user.email} is verified.")
      |> assert_has("#invite-#{invite.id}")
      |> visit("/account")
      |> refute_has("#verify-email")
    end

    test "refuses a link that isn't valid", %{conn: conn, user: user} do
      conn
      |> visit("/account/verify-email/nhu_notarealtoken")
      |> assert_path("/account")
      |> assert_has("div", text: "That link is invalid or has expired.")

      refute Repo.reload(user).email_verified_at
    end

    test "sends three links at most in ten minutes", %{conn: conn, user: user} do
      for _ <- 1..3, do: Attack.email_verification_throttle(user.id)

      conn
      |> visit("/account")
      |> click_button("#verify-email button", "Send link")
      |> assert_has("div", text: "We've sent a few links already.")
      |> assert_has("#verify-email button", text: "Send link")

      send_queued_emails()
      refute_email_sent()
    end
  end

  describe "invitations" do
    setup %{user: user} do
      admin = Fixtures.user_fixture(%{name: "Ana Ruiz"})
      org = Fixtures.org_fixture(admin, %{name: "Halcyon"})
      {:ok, invite} = Accounts.invite(%{"email" => user.email, "role" => "manage"}, org, admin)

      %{invite: invite, inviting_org: org}
    end

    test "lists them, and marks the avatar and the menu while there are any", %{conn: conn, invite: invite} do
      conn
      |> visit("/orgs")
      |> assert_has("#user-menu-toggle .invites-dot")
      |> assert_has("#user-menu-toggle", text: "Your profile, 1 invitation")
      |> assert_has("#theme-invitations", text: "Invitations")
      |> click_link("#theme-invitations", "Invitations")
      |> assert_path("/account/invitations")
      |> assert_has("#account-tabs a[aria-current=page]", text: "Invitations")
      |> assert_has("#account-tabs a[aria-current=page]", text: "1")
      |> within("#invite-#{invite.id}", fn session ->
        session
        |> assert_has("h3", text: "Halcyon")
        |> assert_has("p", text: "Ana Ruiz invited you as Manage")
        |> assert_has("p", text: "expires in 47 hours")
      end)
    end

    test "shows none, and no dot, once there aren't any", %{conn: conn, invite: invite} do
      {:ok, _} = Accounts.decline_invite(invite)

      conn
      |> visit("/account/invitations")
      |> assert_has("#no-invitations", text: "No invitations right now")
      |> refute_has(".invites-dot")
      |> refute_has("#theme-invitations")
    end

    test "joining one adds the user to the org", %{conn: conn, invite: invite, inviting_org: org, user: user} do
      conn
      |> visit("/account/invitations")
      |> within("#invite-#{invite.id}", &click_button(&1, "Join"))
      |> assert_path("/org/Halcyon")
      |> assert_has("div", text: "Welcome to Halcyon!")

      assert {:ok, _org_user} = Accounts.get_org_user(org, user)
      assert Repo.reload(invite).accepted
    end

    test "declining one asks first", %{conn: conn, invite: invite} do
      conn
      |> visit("/account/invitations")
      |> within("#invite-#{invite.id}", &click_button(&1, "Decline"))
      |> assert_has("#decline-invite-dialog", text: "Decline the invitation to Halcyon?")
      |> click_button("#decline-invite-dialog button", "Decline invitation")
      |> assert_has("div", text: "You declined the invitation to Halcyon.")
      |> assert_has("#no-invitations")
      |> refute_has(".invites-dot")

      assert Repo.reload(invite).declined_at
    end

    test "one withdrawn since the page loaded can't be joined", %{
      conn: conn,
      invite: invite,
      inviting_org: org,
      user: user
    } do
      session = visit(conn, "/account/invitations")

      {:ok, _} = Accounts.delete_invite(org, invite.token)

      session
      |> within("#invite-#{invite.id}", &click_button(&1, "Join"))
      |> assert_path("/account/invitations")
      |> assert_has("div", text: "That invitation can't be used any more.")
      |> assert_has("#no-invitations")

      assert Accounts.get_org_user(org, user) == {:error, :not_found}
    end

    test "an account that hasn't proved its address is told they arrive by email", %{
      conn: conn,
      invite: invite,
      inviting_org: org,
      user: user
    } do
      user |> Ecto.Changeset.change(email_verified_at: nil) |> Repo.update!()

      conn
      |> visit("/orgs")
      |> refute_has(".invites-dot")
      |> refute_has("#theme-invitations")
      |> visit("/account/invitations")
      |> assert_has("#invitations-by-email", text: "Invitations arrive by email")
      |> refute_has("#invite-#{invite.id}")
      |> refute_has("#no-invitations")
      |> unwrap(fn view -> render_click(view, "join-invite", %{"invite_id" => to_string(invite.id)}) end)
      |> assert_has("div", text: "That invitation can't be used any more.")

      assert Accounts.get_org_user(org, user) == {:error, :not_found}
    end

    test "one addressed to someone else can't be acted on by its id", %{conn: conn, inviting_org: org} do
      admin = Repo.preload(org, :users).users |> hd()
      {:ok, theirs} = Accounts.invite(%{"email" => "someone.else@test.org", "role" => "view"}, org, admin)

      conn
      |> visit("/account/invitations")
      |> unwrap(fn view -> render_click(view, "decline-invite", %{"invite_id" => to_string(theirs.id)}) end)
      |> assert_has("div", text: "That invitation can't be used any more.")

      refute Repo.get!(Invite, theirs.id).declined_at
    end
  end

  describe "generate new access token" do
    test "accepts a token note", %{conn: conn, user: user} do
      conn
      |> visit("/account/tokens")
      |> assert_has("div", text: "No access tokens have been created")
      # PhoenixTest doesn't work with JS commands in the phx-click
      # |> click_button("Generate Access Token")
      |> assert_has("div", text: "New access token")
      |> fill_in("Note", with: "An amazing token")
      |> click_button("Create access token")
      |> assert_path("/account/tokens")
      |> assert_has("div", text: "Token created")
      |> assert_has("div", text: "New Token:")
      |> assert_has("code", text: "nhu_")
      |> assert_has("h3", text: "An amazing token")

      assert Enum.count(Accounts.get_user_api_tokens(user)) == 1
    end

    test "token note can be blank", %{conn: conn, user: user} do
      conn
      |> visit("/account/tokens")
      |> assert_has("div", text: "No access tokens have been created")
      # PhoenixTest doesn't work with JS commands in the phx-click
      # |> click_button("Generate Access Token")
      |> assert_has("div", text: "New access token")
      |> click_button("Create access token")
      |> assert_path("/account/tokens")
      |> assert_has("div", text: "Token created")
      |> assert_has("div", text: "New Token:")
      |> assert_has("code", text: "nhu_")
      |> assert_has("h3", text: "Unnamed")

      assert Enum.count(Accounts.get_user_api_tokens(user)) == 1
    end

    test "token note will be trimmed", %{conn: conn} do
      conn
      |> visit("/account/tokens")
      |> assert_has("div", text: "No access tokens have been created")
      # PhoenixTest doesn't work with JS commands in the phx-click
      # |> click_button("Generate Access Token")
      |> assert_has("div", text: "New access token")
      |> fill_in("Note", with: "    An    amazing    token    ")
      |> click_button("Create access token")
      |> assert_path("/account/tokens")
      |> assert_has("div", text: "Token created")
      |> assert_has("div", text: "New Token:")
      |> assert_has("code", text: "nhu_")
      |> assert_has("h3", text: "An amazing token")
    end
  end

  test "delete an access token", %{conn: conn, user: user} do
    Accounts.create_user_api_token(user, "Boop")

    conn
    |> visit("/account/tokens")
    |> assert_has("h3", text: "Boop")
    |> click_button("button[phx-click=\"delete-access-token\"]", "Delete")
    |> assert_has("div", text: "Token deleted")
    |> refute_has("h3", text: "Boop")

    assert Enum.empty?(Accounts.get_user_api_tokens(user))
  end
end
