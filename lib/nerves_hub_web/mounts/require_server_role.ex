defmodule NervesHubWeb.Mounts.RequireServerRole do
  @moduledoc """
  Closes a LiveView to anyone without a `server_role`, for the pages under
  `/status`.

  `NervesHubWeb.Plugs.ServerAuth` guards the HTTP request that renders such a
  page, but a LiveView's socket connects on its own, so the page checks
  again here. Which `server_role` may change something is the page's own
  check.
  """
  use NervesHubWeb, :verified_routes

  import Phoenix.LiveView

  alias NervesHub.Accounts.Scope
  alias NervesHub.Accounts.User

  def on_mount(:default, _params, _session, socket) do
    case socket.assigns.current_scope do
      %Scope{user: %User{server_role: role}} when not is_nil(role) ->
        {:cont, socket}

      _scope ->
        socket =
          socket
          |> put_flash(:error, "Unauthorized")
          |> redirect(to: ~p"/")

        {:halt, socket}
    end
  end
end
