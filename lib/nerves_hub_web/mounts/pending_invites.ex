defmodule NervesHubWeb.Mounts.PendingInvites do
  @moduledoc """
  Counts the invitations waiting on the signed in user into their scope's
  `pending_invites`, for the dot on their avatar, the count in their menu and
  the count on the Account page's Invitations tab.

  It counts as each page mounts, so an invitation sent while a page is open
  shows on the next one.
  """

  import Phoenix.Component

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Accounts.User

  def on_mount(:default, _params, _session, %{assigns: %{current_scope: %Scope{user: %User{} = user} = scope}} = socket) do
    {:cont, assign(socket, :current_scope, %{scope | pending_invites: Accounts.count_pending_invites_for_user(user)})}
  end

  def on_mount(:default, _params, _session, socket), do: {:cont, socket}
end
