defmodule NervesHubWeb.Live.RevokedSessionTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Accounts

  # The page renders while the session is still good, then the session token
  # expires or is revoked before the LiveView connects.
  test "an org page sends a session that's no longer valid to log in", %{conn: conn, org: org, product: product} do
    conn = get(conn, "/org/#{org.name}/#{product.name}/devices")
    assert html_response(conn, 200)

    :ok = Accounts.delete_user_session_token(get_session(conn, "user_token"))

    assert {:error, {:redirect, %{to: "/login"}}} = live(conn)
  end
end
