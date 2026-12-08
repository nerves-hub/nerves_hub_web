defmodule NervesHubWeb.SessionControllerTest do
  use NervesHubWeb.ConnCase.Browser, async: false

  import NervesHub.Support.Emails
  import Swoosh.TestAssertions

  alias NervesHub.Accounts
  alias NervesHub.Accounts.UserToken
  alias NervesHub.Fixtures
  alias NervesHub.Repo

  @remember_me_cookie "_nerves_hub_user_remember_me"
  @remember_me_label "Keep me signed in for #{NervesHubWeb.Auth.remember_me_days()} days"

  describe "already signed in" do
    test "visiting the login page redirects to the signed in landing page", %{conn: conn} do
      conn
      |> visit(~p"/login")
      |> assert_path(~p"/orgs")
    end

    test "visiting the registration page redirects to the signed in landing page", %{conn: conn} do
      Application.put_env(:nerves_hub, :sign_up_methods, [:password, :google])

      conn
      |> visit(~p"/register")
      |> assert_path(~p"/orgs")
    end

    test "confirming an account still works, since a session says nothing about being confirmed" do
      Application.put_env(:nerves_hub, :sign_up_methods, [:password, :google])

      {:ok, user} =
        Accounts.create_user(%{
          name: "Sgt Pepper",
          email: "confirm-while-signed-in@geocities.com",
          password: "JohnRingoPaulGeorge"
        })

      {encoded_token, user_token} = UserToken.build_hashed_token(user, "confirm", nil)
      Repo.insert!(user_token)

      # signed in as somebody else entirely
      someone_else = Fixtures.user_fixture()
      session_token = Accounts.create_user_session_token(someone_else)

      build_conn()
      |> init_test_session(%{"user_token" => session_token})
      |> visit(~p"/confirm/#{encoded_token}")
      |> assert_path(~p"/orgs")
      # and still as them: following the link doesn't sign in to the account it confirms
      |> visit(~p"/account/delete")
      |> assert_has("span", text: someone_else.email)

      assert Repo.reload(user).confirmed_at
      refute Repo.reload(user).email_verified_at
    end

    test "confirming while signed in to the account proves its address at once" do
      Application.put_env(:nerves_hub, :sign_up_methods, [:password, :google])

      {:ok, user} =
        Accounts.create_user(%{
          name: "Sgt Pepper",
          email: "confirm-while-signed-in@geocities.com",
          password: "JohnRingoPaulGeorge"
        })

      {encoded_token, user_token} = UserToken.build_hashed_token(user, "confirm", nil)
      Repo.insert!(user_token)

      build_conn()
      |> init_test_session(%{"user_token" => Accounts.create_user_session_token(user)})
      |> visit(~p"/confirm/#{encoded_token}")
      |> assert_path(~p"/orgs")

      assert Repo.reload(user).email_verified_at
    end
  end

  describe "confirm account" do
    # Following the link proves the address, not that whoever follows it chose
    # the account's password, so it doesn't sign them in.
    test "and ask the user to sign in" do
      Application.put_env(:nerves_hub, :sign_up_methods, [:password, :google])

      params = %{
        name: "Sgt Pepper",
        email: "sgtpepper@geocities.com",
        password: "JohnRingoPaulGeorge"
      }

      {:ok, user} = Accounts.create_user(params)

      {encoded_token, user_token} = UserToken.build_hashed_token(user, "confirm", nil)
      Repo.insert!(user_token)

      build_conn()
      |> visit(~p"/confirm/#{encoded_token}")
      |> assert_path(~p"/login")
      |> assert_has("[role='alert']", text: "Your email address is confirmed. Sign in to continue.")
      |> visit(~p"/orgs")
      |> assert_path(~p"/login")

      assert Repo.reload(user).confirmed_at

      platform_name = Application.get_env(:nerves_hub, :support_email_platform_name)

      send_queued_emails()

      assert_email_sent(fn email ->
        assert email.subject == "#{platform_name}: Welcome Sgt Pepper!"
        assert to_string(email.text_body) =~ "Welcome to #{platform_name}!"
        assert email.html_body =~ "Welcome to #{platform_name}!"
      end)
    end

    # Signing in shows the account is theirs, and following the link in the
    # same browser shows they read its mail.
    test "and signing in from the same browser proves the address" do
      {user, encoded_token} = unconfirmed_user_with_link()

      build_conn()
      |> visit(~p"/confirm/#{encoded_token}")
      |> assert_path(~p"/login")
      |> fill_in("Email", with: "sgtpepper@geocities.com")
      |> fill_in("Password", with: "JohnRingoPaulGeorge")
      |> submit()
      |> assert_path(~p"/orgs")

      assert Repo.reload(user).email_verified_at
    end

    # Whoever signed up with someone else's address signs in from their own.
    test "but signing in from another browser doesn't" do
      {user, encoded_token} = unconfirmed_user_with_link()

      build_conn()
      |> visit(~p"/confirm/#{encoded_token}")
      |> assert_path(~p"/login")

      build_conn()
      |> visit(~p"/login")
      |> fill_in("Email", with: "sgtpepper@geocities.com")
      |> fill_in("Password", with: "JohnRingoPaulGeorge")
      |> submit()
      |> assert_path(~p"/orgs")

      assert Repo.reload(user).confirmed_at
      refute Repo.reload(user).email_verified_at
    end

    test "and send new confirm account email if the token is older than 1 day" do
      Application.put_env(:nerves_hub, :sign_up_methods, [:password, :google])

      params = %{
        name: "Sgt Pepper",
        email: "sgtpepper@geocities.com",
        password: "JohnRingoPaulGeorge"
      }

      {:ok, user} = Accounts.create_user(params)

      {encoded_token, user_token} = UserToken.build_hashed_token(user, "confirm", nil)

      twenty_five_hours_ago =
        NaiveDateTime.utc_now()
        |> NaiveDateTime.add(-25, :hour)
        |> NaiveDateTime.truncate(:second)

      user_token
      |> Map.put(:inserted_at, twenty_five_hours_ago)
      |> Repo.insert!()

      build_conn()
      |> visit(~p"/confirm/#{encoded_token}")
      |> assert_path(~p"/confirm/#{encoded_token}")
      |> assert_has("p",
        text: "It looks like your confirmation link has expired. A new link has been sent to your email."
      )

      platform_name = Application.get_env(:nerves_hub, :support_email_platform_name)

      send_queued_emails()

      assert_email_sent(fn email ->
        assert email.subject == "#{platform_name}: Confirm your account"
        assert to_string(email.text_body) =~ "Please use the link below to confirm your account:"
        assert email.html_body =~ "Please click the button below to confirm your account:"
      end)
    end
  end

  describe "login page" do
    setup do
      previous = Application.fetch_env(:nerves_hub, :sign_up_methods)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:nerves_hub, :sign_up_methods, value)
          :error -> Application.delete_env(:nerves_hub, :sign_up_methods)
        end
      end)
    end

    test "links to sign up when registrations are open" do
      Application.put_env(:nerves_hub, :sign_up_methods, [:password, :google])

      build_conn()
      |> visit(~p"/login")
      |> assert_has("a[href='/register']", text: "Create one")
      |> refute_has("p", text: "Ask your platform admin for an invite.")
    end

    test "points to Google instead of the sign up form when sign up is open to Google only" do
      Application.put_env(:nerves_hub, :sign_up_methods, [:google])

      build_conn()
      |> visit(~p"/login")
      |> assert_has("p", text: "Don't have an account? Sign in with Google to create one.")
      |> refute_has("a[href='/register']")
    end

    test "points to the platform admin instead of sign up when registrations are closed" do
      Application.put_env(:nerves_hub, :sign_up_methods, [])

      build_conn()
      |> visit(~p"/login")
      |> assert_has("p", text: "Don't have an account? Ask your platform admin for an invite.")
      |> refute_has("a[href='/register']")
    end
  end

  describe "create session" do
    test "redirected to the orgs page when logging in" do
      %{
        name: "Sgt Pepper",
        email: "sgtpepper@geocities.com",
        password: "JohnRingoPaulGeorge"
      }
      |> Fixtures.user_fixture()
      |> Fixtures.org_fixture(%{name: "LonelyHeartsClubBand"})

      build_conn()
      |> visit(~p"/login")
      |> assert_has("h1", text: "Sign in to #{platform_name()}")
      |> fill_in("Email", with: "sgtpepper@geocities.com")
      |> fill_in("Password", with: "JohnRingoPaulGeorge")
      |> submit()
      |> assert_path(~p"/orgs")
    end

    test "redirected to original URL when logging in" do
      %{
        name: "Sgt Pepper",
        email: "sgtpepper@geocities.com",
        password: "JohnRingoPaulGeorge"
      }
      |> Fixtures.user_fixture()
      |> Fixtures.org_fixture(%{name: "LonelyHeartsClubBand"})

      build_conn()
      |> visit(~p"/orgs/new")
      |> assert_has("h1", text: "Sign in to #{platform_name()}")
      |> fill_in("Email", with: "sgtpepper@geocities.com")
      |> fill_in("Password", with: "JohnRingoPaulGeorge")
      |> submit()
      |> assert_path(~p"/orgs/new")
    end
  end

  describe "remember me" do
    setup do
      %{
        name: "Sgt Pepper",
        email: "sgtpepper@geocities.com",
        password: "JohnRingoPaulGeorge"
      }
      |> Fixtures.user_fixture()
      |> Fixtures.org_fixture(%{name: "LonelyHeartsClubBand"})

      :ok
    end

    test "ticking it keeps the user signed in once the session cookie is gone" do
      session =
        build_conn()
        |> visit(~p"/login")
        |> fill_in("Email", with: "sgtpepper@geocities.com")
        |> fill_in("Password", with: "JohnRingoPaulGeorge")
        |> check(@remember_me_label)
        |> submit()
        |> assert_path(~p"/orgs")

      # PhoenixTest carries each response's cookies into the next request, as a
      # browser does, so the cookie set by the login POST is on the request that
      # followed its redirect.
      remember_me = session.conn.req_cookies[@remember_me_cookie]
      assert remember_me

      # A new browser session: no session cookie, only the remember-me one.
      build_conn()
      |> Phoenix.ConnTest.put_req_cookie(@remember_me_cookie, remember_me)
      |> visit(~p"/orgs")
      |> assert_path(~p"/orgs")
    end

    test "leaving it unticked sets no remember-me cookie" do
      session =
        build_conn()
        |> visit(~p"/login")
        |> fill_in("Email", with: "sgtpepper@geocities.com")
        |> fill_in("Password", with: "JohnRingoPaulGeorge")
        |> submit()
        |> assert_path(~p"/orgs")

      refute Map.has_key?(session.conn.req_cookies, @remember_me_cookie)
    end

    test "stays ticked when the password is wrong" do
      build_conn()
      |> visit(~p"/login")
      |> fill_in("Email", with: "sgtpepper@geocities.com")
      |> fill_in("Password", with: "not the password")
      |> check(@remember_me_label)
      |> submit()
      |> assert_has("[role='alert'] p", text: "That email and password don't match")
      |> assert_has("#remember-me[checked]")
      |> assert_has("input[type='email'][value='sgtpepper@geocities.com']")
      |> refute_has("input[type='password'][value]")
    end
  end

  describe "external login redirects" do
    setup do
      previous = Application.get_env(:nerves_hub, :external_login_return_urls)

      Application.put_env(:nerves_hub, :external_login_return_urls, [
        "https://admin.example.com"
      ])

      on_exit(fn ->
        if previous do
          Application.put_env(:nerves_hub, :external_login_return_urls, previous)
        else
          Application.delete_env(:nerves_hub, :external_login_return_urls)
        end
      end)

      user =
        %{
          name: "Sgt Pepper",
          email: "sgtpepper@geocities.com",
          password: "JohnRingoPaulGeorge"
        }
        |> Fixtures.user_fixture()

      Fixtures.org_fixture(user, %{name: "LonelyHeartsClubBand"})

      %{user: user}
    end

    test "GET /login stores an allow-listed external return_to in the session" do
      return_to = "https://admin.example.com/oauth/authorize?client_id=abc"

      conn = get(build_conn(), ~p"/login?#{[return_to: return_to]}")

      assert get_session(conn, :login_redirect_path) == return_to
    end

    test "GET /login ignores a non-allow-listed external return_to" do
      conn = get(build_conn(), ~p"/login?#{[return_to: "https://evil.example.com/steal"]}")

      refute get_session(conn, :login_redirect_path)
    end

    test "GET /login ignores a protocol-relative return_to" do
      conn = get(build_conn(), ~p"/login?#{[return_to: "//evil.example.com"]}")

      refute get_session(conn, :login_redirect_path)
    end

    test "logging in redirects to the stored allow-listed external URL" do
      return_to = "https://admin.example.com/oauth/authorize?client_id=abc"

      conn =
        build_conn()
        |> init_test_session(%{"login_redirect_path" => return_to})
        |> post(~p"/login", %{
          "user" => %{"email" => "sgtpepper@geocities.com", "password" => "JohnRingoPaulGeorge"}
        })

      assert redirected_to(conn) == return_to
    end

    test "logging in falls back to the default path for a non-allow-listed URL" do
      conn =
        build_conn()
        |> init_test_session(%{"login_redirect_path" => "https://evil.example.com/steal"})
        |> post(~p"/login", %{
          "user" => %{"email" => "sgtpepper@geocities.com", "password" => "JohnRingoPaulGeorge"}
        })

      assert redirected_to(conn) == ~p"/orgs"
    end

    test "the external return_to survives the full login round-trip" do
      return_to = "https://admin.example.com/oauth/authorize?client_id=abc"

      conn =
        build_conn()
        |> get(~p"/login?#{[return_to: return_to]}")
        |> recycle()
        |> post(~p"/login", %{
          "user" => %{"email" => "sgtpepper@geocities.com", "password" => "JohnRingoPaulGeorge"}
        })

      assert redirected_to(conn) == return_to
    end
  end

  defp platform_name(), do: Application.get_env(:nerves_hub, :support_email_platform_name)

  defp unconfirmed_user_with_link() do
    Application.put_env(:nerves_hub, :sign_up_methods, [:password, :google])

    {:ok, user} =
      Accounts.create_user(%{name: "Sgt Pepper", email: "sgtpepper@geocities.com", password: "JohnRingoPaulGeorge"})

    {encoded_token, user_token} = UserToken.build_hashed_token(user, "confirm", nil)
    Repo.insert!(user_token)

    {user, encoded_token}
  end
end
