defmodule NervesHub.Accounts do
  import Ecto.Query

  alias Ecto.Changeset
  alias Ecto.Multi
  alias NervesHub.Accounts.Invite
  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.OrgKey
  alias NervesHub.Accounts.OrgMetric
  alias NervesHub.Accounts.OrgRole
  alias NervesHub.Accounts.OrgRoles
  alias NervesHub.Accounts.OrgUser
  alias NervesHub.Accounts.Permissions
  alias NervesHub.Accounts.PubSub, as: AccessPubSub
  alias NervesHub.Accounts.RemoveAccount
  alias NervesHub.Accounts.Scope
  alias NervesHub.Accounts.Starring
  alias NervesHub.Accounts.TwoFactor
  alias NervesHub.Accounts.User
  alias NervesHub.Accounts.UserCLISession
  alias NervesHub.Accounts.UserNotifier
  alias NervesHub.Accounts.UserToken
  alias NervesHub.Archives.Archive
  alias NervesHub.CLISessionCache
  alias NervesHub.DeviceEvents
  alias NervesHub.Devices.CACertificate
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.Pinning
  alias NervesHub.Devices.Visibility
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.Products
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias Phoenix.Channel.Server, as: ChannelServer

  @typedoc """
  Why an invite can't be rescinded or resent: it was accepted, it was declined,
  or no invite with that token belongs to the org.
  """
  @type invite_unavailable() :: :not_found | :accepted | :declined

  @spec create_org(User.t(), map) ::
          {:ok, Org.t()}
          | {:error, Changeset.t()}
  def create_org(%User{} = user, params) do
    Multi.new()
    |> Multi.insert(:org, Org.creation_changeset(%Org{}, params))
    |> Multi.insert(:org_user, fn %{org: org} ->
      org_user = %OrgUser{
        org_id: org.id,
        user_id: user.id,
        role: :admin
      }

      Org.add_user(org_user, %{})
    end)
    |> Repo.transact()
    |> case do
      {:ok, result} ->
        {:ok, result.org}

      {:error, :org, changeset, _} ->
        {:error, changeset}
    end
  end

  @doc """
  Sets up a new user's first organization: the org, with the user as its
  admin, and its first product with a shared secret, so a device can connect
  straight away.

  All or nothing. A product name that fails validation leaves no org behind,
  so the user is still offered the form rather than an org with no product.
  The error says which of the two was refused.
  """
  @spec create_org_with_product(User.t(), map(), map()) ::
          {:ok, %{org: Org.t(), product: Product.t()}}
          | {:error, :org | :product, Changeset.t()}
  def create_org_with_product(%User{} = user, org_params, product_params) do
    Repo.transact(fn ->
      with {:org, {:ok, org}} <- {:org, create_org(user, org_params)},
           {:product, {:ok, product}} <-
             {:product, Products.create_product(org, product_params)},
           {:product, {:ok, _auth}} <- {:product, Products.create_shared_secret_auth(product)} do
        {:ok, %{org: org, product: product}}
      else
        {step, {:error, changeset}} -> {:error, {step, changeset}}
      end
    end)
    |> case do
      {:ok, created} -> {:ok, created}
      {:error, {step, changeset}} -> {:error, step, changeset}
    end
  end

  @doc """
  Deletes an org, and its products with it.

  Its devices stay, but can't connect, and the connections they have open are
  closed once the org is deleted.
  """
  @spec soft_delete_org(Org.t()) :: {:ok, Org.t()} | {:error, Changeset.t()}
  def soft_delete_org(%Org{} = org) do
    deleted_at = DateTime.truncate(DateTime.utc_now(), :second)
    products = org |> Ecto.assoc(:products) |> select([p], p.id)

    Multi.new()
    |> Multi.update_all(:soft_delete_products, products, set: [deleted_at: deleted_at])
    |> Multi.update(:soft_delete_org, Org.delete_changeset(org))
    |> Repo.transact()
    |> case do
      {:ok, %{soft_delete_products: {_count, product_ids}}} ->
        :ok = DeviceEvents.products_deleted(product_ids)
        {:ok, org}

      {:error, _, changeset, _} ->
        {:error, changeset}
    end
  end

  def change_user(user, params \\ %{})

  def change_user(%User{id: nil} = user, params) do
    User.creation_changeset(user, params)
  end

  def change_user(%User{} = user, params) do
    User.update_changeset(user, params, email_follows_google: email_follows_google?(user))
  end

  @doc """
  Persists a user's selected default columns for the given column set.
  """
  def update_user_default_columns(%User{} = user, column_set, selected_columns) do
    user
    |> User.update_selected_default_columns_changeset(column_set, selected_columns)
    |> Repo.update()
  end

  @doc """
  Saves where a user has arranged the device details tab's boxes: `left` and
  `right` list box names top to bottom. See
  `NervesHub.Accounts.User.DisplayPreferences.device_details_layout/1`.
  """
  @spec update_user_device_details_layout(User.t(), [atom() | String.t()], [atom() | String.t()]) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def update_user_device_details_layout(%User{} = user, left, right) do
    user
    |> User.display_preferences_changeset(%{device_details_left: left, device_details_right: right})
    |> Repo.update()
  end

  @doc """
  Saves the style a user has picked for location maps, one of
  `NervesHub.Accounts.User.DisplayPreferences.map_styles/0`. Nil (or an empty
  string) goes back to following the light or dark theme.
  """
  @spec update_user_map_style(User.t(), atom() | String.t() | nil) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def update_user_map_style(%User{} = user, map_style) do
    user
    |> User.display_preferences_changeset(%{map_style: map_style})
    |> Repo.update()
  end

  @doc """
  Saves how a user has picked to draw the device Health tab's charts, one of
  `NervesHub.Accounts.User.DisplayPreferences.health_chart_styles/0`.
  """
  @spec update_user_health_chart_style(User.t(), atom() | String.t()) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def update_user_health_chart_style(%User{} = user, style) do
    user
    |> User.display_preferences_changeset(%{health_chart_style: style})
    |> Repo.update()
  end

  @doc """
  Saves how a user has picked to lay out the deployment groups list, one of
  `NervesHub.Accounts.User.DisplayPreferences.deployment_group_views/0`.
  """
  @spec update_user_deployment_group_view(User.t(), atom() | String.t()) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def update_user_deployment_group_view(%User{} = user, view) do
    user
    |> User.display_preferences_changeset(%{deployment_group_view: view})
    |> Repo.update()
  end

  @doc """
  Saves how a user has picked to lay out a device's Components tab, one of
  `NervesHub.Accounts.User.DisplayPreferences.component_views/0`.
  """
  @spec update_user_component_view(User.t(), atom() | String.t()) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def update_user_component_view(%User{} = user, view) do
    user
    |> User.display_preferences_changeset(%{component_view: view})
    |> Repo.update()
  end

  @doc """
  Saves whether a user keeps the Health signals page's strips of a group's
  devices open (`:shown`) or hidden (`:hidden`).
  """
  @spec update_user_peer_strips(User.t(), atom() | String.t()) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def update_user_peer_strips(%User{} = user, shown) do
    user
    |> User.display_preferences_changeset(%{peer_strips: shown})
    |> Repo.update()
  end

  @doc """
  Creates a new user, and an org if one does not exist yet
  """
  @spec create_user(map()) :: {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def create_user(user_params) do
    %User{}
    |> User.registration_changeset(user_params)
    |> Repo.insert()
  end

  @doc """
  Generates default onboarding names for a new user based on their name.

  Slugifies the user's name to create suggested names:
  - An org named `<slug>-team`
  - A product named `<slug>ifier`

  Returns `{org_name, product_name}`.
  """
  @spec generate_onboarding_names(String.t()) :: {String.t(), String.t()}
  def generate_onboarding_names(user_name) do
    slug = slugify_name(user_name)
    {"#{slug}-team", "#{slug}ifier"}
  end

  defp slugify_name(name) do
    case Slug.slugify(name) do
      nil -> "user-#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"
      slug -> slug
    end
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the users password.

  ## Examples

      iex> change_user_password(user)
      %Ecto.Changeset{data: %User{}}

  """
  def change_user_password(%User{} = user, attrs \\ %{}) do
    User.password_changeset(user, attrs, hash_password: false)
  end

  @doc """
  Updates the Users password.

  ## Examples

      iex> update_user_password(user, "valid password", %{password: ...})
      {:ok, %User{}}

      iex> update_user_password(user, "invalid password", %{password: ...})
      {:error, %Ecto.Changeset{}}

  """
  def update_user_password(%User{id: user_id}, password, attrs, reset_url) do
    # Checked against the row as it is now, not the caller's copy: a page
    # loaded before the password was removed would otherwise put one back
    # with the old password.
    Repo.transact(fn ->
      User
      |> where(id: ^user_id)
      |> lock("FOR UPDATE")
      |> Repo.one!()
      |> User.password_changeset(attrs)
      |> User.validate_current_password(password)
      |> Repo.update()
    end)
    |> case do
      {:ok, user} ->
        _ = deliver_user_password_updated(user, reset_url)
        {:ok, user}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc ~S"""
  Queues an email confirming that a users password has been updated.

  ## Examples

      iex> deliver_user_password_updated(user, &url(~p"/reset-password/#{&1}"))
      {:ok, %Oban.Job{}}

  """
  def deliver_user_password_updated(%User{} = user, reset_url_fun) when is_function(reset_url_fun, 1) do
    {encoded_token, user_token} = UserToken.build_hashed_token(user, "reset_password", nil)
    Repo.insert!(user_token)
    UserNotifier.deliver_password_updated(user, reset_url_fun.(encoded_token))
  end

  @doc """
  Whether this server offers Google sign-in, which it does when it has a
  Google client ID (`GOOGLE_CLIENT_ID`).
  """
  @spec google_sign_in_enabled?() :: boolean()
  def google_sign_in_enabled?(), do: Application.get_env(:nerves_hub, :enable_google_auth) == true

  @doc """
  The ways `user` can sign in: `:password`, `:google`, both, or (for a Google
  account on a server that has since turned Google sign-in off) neither.
  """
  @spec sign_in_methods(User.t()) :: [:password | :google]
  def sign_in_methods(%User{} = user) do
    Enum.filter([:password, :google], &sign_in_method?(user, &1))
  end

  defp sign_in_method?(%User{password_hash: hash}, :password), do: is_binary(hash)
  defp sign_in_method?(%User{} = user, :google), do: email_follows_google?(user)

  @doc """
  Whether the account's email comes from Google: it is linked to a Google
  account and this server offers Google sign-in, so the next one will
  overwrite it. On a server that has turned Google sign-in off, the account
  changes its email like any other.

  It is also whether the account can sign in with Google
  (`sign_in_methods/1`).
  """
  @spec email_follows_google?(User.t()) :: boolean()
  def email_follows_google?(%User{google_id: google_id}) do
    is_binary(google_id) and google_sign_in_enabled?()
  end

  @doc """
  Gives an account without a password one, for an account that signs in with
  Google. Changing a password that exists is `update_user_password/4`, which
  asks for the old one.

  Whoever calls this has made sure the user signed in recently, since a signed
  in browser is all it otherwise needs.
  """
  @spec set_user_password(User.t(), map(), (String.t() -> String.t())) ::
          {:ok, User.t()} | {:error, :already_set | Changeset.t()}
  def set_user_password(%User{id: user_id}, attrs, reset_url) do
    # Decided on the row as it is now, not on the caller's copy, which may be
    # from before a password was set in another tab or by a reset.
    Repo.transact(fn ->
      User
      |> where(id: ^user_id)
      |> lock("FOR UPDATE")
      |> Repo.one!()
      |> case do
        %User{password_hash: nil} = user -> user |> User.password_changeset(attrs) |> Repo.update()
        %User{} -> {:error, :already_set}
      end
    end)
    |> case do
      {:ok, user} ->
        _ = deliver_user_password_updated(user, reset_url)
        {:ok, user}

      error ->
        error
    end
  end

  @doc """
  Removes the password from an account that signs in with Google, so only
  Google signs it in. Refused with `:last_sign_in_method` unless Google sign-in
  works for it, so nobody can lock themselves out.

  Every session but `keep_token` (the one asking) is signed out, as whoever
  holds them may have got in with the password, and the user is emailed to
  say so.

  Whoever calls this has made sure the user signed in recently.
  """
  @spec remove_password(User.t(), binary() | nil) ::
          {:ok, User.t()} | {:error, :no_password | :last_sign_in_method | Changeset.t()}
  def remove_password(%User{} = user, keep_token) do
    change_sign_in_methods(user, keep_token, :password_removed, fn user ->
      cond do
        not sign_in_method?(user, :password) -> {:error, :no_password}
        not sign_in_method?(user, :google) -> {:error, :last_sign_in_method}
        true -> {:ok, User.remove_password_changeset(user)}
      end
    end)
  end

  @doc """
  Unlinks the Google account from an account that has a password, so only the
  password signs it in. Refused with `:last_sign_in_method` when it has no
  password.

  Every session but `keep_token` (the one asking) is signed out, as whoever
  holds them may have got in with Google, and the user is emailed to say so.

  Whoever calls this has made sure the user signed in recently.
  """
  @spec disconnect_google(User.t(), binary() | nil) ::
          {:ok, User.t()} | {:error, :not_connected | :last_sign_in_method | Changeset.t()}
  def disconnect_google(%User{} = user, keep_token) do
    change_sign_in_methods(user, keep_token, :google_disconnected, fn user ->
      cond do
        is_nil(user.google_id) -> {:error, :not_connected}
        not sign_in_method?(user, :password) -> {:error, :last_sign_in_method}
        true -> {:ok, User.disconnect_google_changeset(user)}
      end
    end)
  end

  # `change_fun` decides on the account's row as it is now, locked until the
  # change commits, rather than on the caller's copy, which may be stale: two
  # tabs could otherwise each remove a different way in and leave none.
  defp change_sign_in_methods(%User{id: user_id}, keep_token, change, change_fun) do
    Multi.new()
    |> Multi.run(:changeset, fn repo, _changes ->
      User
      |> where(id: ^user_id)
      |> lock("FOR UPDATE")
      |> repo.one!()
      |> change_fun.()
    end)
    |> Multi.update(:user, fn %{changeset: changeset} -> changeset end)
    |> Multi.run(:signed_out, fn repo, %{user: user} ->
      query = UserToken.by_user_and_contexts_query(user, ["session"])
      query = if is_binary(keep_token), do: where(query, [t], t.token != ^keep_token), else: query

      {_count, tokens} = repo.delete_all(select(query, [t], t.token))
      {:ok, tokens}
    end)
    |> Repo.transact()
    |> case do
      {:ok, %{user: user, signed_out: tokens}} ->
        for token <- tokens, do: disconnect_socket(UserToken.live_socket_id(token))
        {:ok, _job} = UserNotifier.deliver_sign_in_method_changed(user, change)
        {:ok, user}

      {:error, :changeset, reason, _} ->
        {:error, reason}

      {:error, :user, changeset, _} ->
        {:error, changeset}
    end
  end

  @doc """
  Links the Google account `auth` is for to `user`, who is signed in and has
  just signed in to Google from their account page.

  Refused with `:email_not_verified` unless Google has verified the address,
  then makes the checks of `link_google_account/2`: the address is the
  account's, the account is confirmed, and it has no Google account yet. The
  user is emailed once it's connected. Whoever calls this has made sure the
  user signed in recently.
  """
  @spec connect_google_account(User.t(), Ueberauth.Auth.t()) ::
          {:ok, User.t()}
          | {:error,
             :email_not_verified
             | :expired
             | :email_mismatch
             | :unconfirmed
             | :already_linked
             | :invalid
             | Changeset.t()}
  def connect_google_account(%User{} = user, %Ueberauth.Auth{} = auth) do
    if google_email_verified?(auth) do
      with {:ok, user} <- link_google_account(user, pending_google_link(auth)) do
        {:ok, _job} = UserNotifier.deliver_sign_in_method_changed(user, :google_connected)
        {:ok, user}
      end
    else
      {:error, :email_not_verified}
    end
  end

  @doc """
  Adds a user to an org.
  `params` are passed to `Org.add_user/2`, and give the user a built-in `role`
  or one of the org's custom roles as `org_role_id`.
  """
  @spec add_org_user(Org.t(), User.t(), map()) ::
          {:ok, OrgUser.t()} | {:error, Ecto.Changeset.t()}
  def add_org_user(%Org{} = org, %User{} = user, params) do
    org_user = %OrgUser{org_id: org.id, user_id: user.id}

    changeset =
      org_user
      |> Org.add_user(params)
      |> OrgRoles.validate_org_role()

    multi =
      Multi.new()
      |> Multi.insert(:org_user, changeset)

    case Repo.transact(multi) do
      {:ok, result} ->
        {:ok, Repo.preload(result.org_user, [:user, :org_role])}

      {:error, :org_user, changeset, _} ->
        {:error, changeset}
    end
  end

  def remove_org_user(%Org{} = org, %User{} = user) do
    count = Repo.aggregate(Ecto.assoc(org, :org_users), :count, :id)

    if count == 1 do
      {:error, :last_user}
    else
      org_user = Repo.get_by(Ecto.assoc(org, :org_users), user_id: user.id)

      maybe_soft_delete_org_user(org_user)
    end
  end

  defp maybe_soft_delete_org_user(nil), do: :ok

  defp maybe_soft_delete_org_user(org_user), do: soft_delete_org_user(org_user)

  @doc """
  Removes a member from the org.

  Pages they have open in the org send them back to their list of orgs, and
  their consoles, local shells and device event streams on its devices close
  (see `NervesHub.Accounts.PubSub`). Their pins on its devices and their star
  on it go.
  """
  @spec soft_delete_org_user(OrgUser.t()) :: :ok | {:error, Changeset.t()}
  def soft_delete_org_user(org_user) do
    with {:ok, %{org_id: org_id, user_id: user_id}} <-
           Repo.soft_delete(org_user),
         {_, nil} <- Pinning.unpin_org_devices(user_id, org_id),
         {_, nil} <- Starring.unstar_org(user_id, org_id) do
      _ = AccessPubSub.broadcast_membership_changed(org_id, user_id)
      :ok
    end
  end

  @doc """
  Gives a member a different role: a built-in role, by name or atom, or one of
  their org's custom roles.

  Pages they have open in the org mount again under the new role, and consoles,
  local shells and device event streams the new role doesn't allow close (see
  `NervesHub.Accounts.PubSub`).
  """
  @spec change_org_user_role(OrgUser.t(), atom() | String.t() | OrgRole.t()) ::
          {:ok, OrgUser.t()} | {:error, Changeset.t()}
  def change_org_user_role(%OrgUser{} = ou, %OrgRole{} = org_role) do
    ou
    |> Org.change_user_role(%{role: nil, org_role_id: org_role.id})
    |> OrgRoles.validate_org_role()
    |> Repo.update()
    |> preload_org_role()
    |> broadcast_membership_changed()
  end

  def change_org_user_role(%OrgUser{} = ou, role) do
    ou
    |> Org.change_user_role(%{role: role, org_role_id: nil})
    |> Repo.update()
    |> preload_org_role()
    |> broadcast_membership_changed()
  end

  defp broadcast_membership_changed({:ok, org_user}) do
    _ = AccessPubSub.broadcast_membership_changed(org_user.org_id, org_user.user_id)
    {:ok, org_user}
  end

  defp broadcast_membership_changed(error), do: error

  defp preload_org_role({:ok, org_user}), do: {:ok, Repo.preload(org_user, :org_role, force: true)}
  defp preload_org_role(error), do: error

  def get_org_user!(%Scope{org: org}, %User{} = user) do
    get_org_user_query(org, user.id)
    |> Repo.one!()
  end

  def get_org_user!(%Scope{org: org}, user_id) do
    get_org_user_query(org, user_id)
    |> Repo.one!()
  end

  def get_org_user!(org, user) do
    get_org_user_query(org, user)
    |> Repo.one!()
  end

  def get_org_user(org, %User{id: id}) do
    get_org_user(org, id)
  end

  def get_org_user(org, user_id) do
    get_org_user_query(org, user_id)
    |> Repo.fetch()
  end

  defp get_org_user_query(org, user_id) do
    OrgUser
    |> where([ou], ou.org_id == ^org.id)
    |> where([ou], ou.user_id == ^user_id)
    |> join(:inner, [ou], u in assoc(ou, :user), as: :user)
    |> preload([ou, user: user], [:org_role, user: user])
    |> Repo.exclude_deleted()
  end

  def get_org_users(org) do
    from(
      ou in OrgUser,
      where: ou.org_id == ^org.id,
      order_by: [desc_nulls_last: ou.role]
    )
    |> join(:inner, [ou], u in assoc(ou, :user), as: :user)
    |> preload([ou, user: user], [:org_role, user: user])
    |> where([ou, user: user], is_nil(user.deleted_at))
    |> Repo.exclude_deleted()
    |> Repo.all()
  end

  @doc """
  The organization's members whose role grants `permission`, with each one's
  user and role loaded, by name. For a page that says who can do something,
  such as approving a workflow step.
  """
  @spec members_with_permission(Org.t(), Permissions.permission()) :: [OrgUser.t()]
  def members_with_permission(org, permission) do
    org
    |> get_org_users()
    |> Enum.filter(&Permissions.granted?(Permissions.for_role(&1.org_role || &1.role), permission))
    |> Enum.sort_by(&String.downcase(&1.user.name || ""))
  end

  def get_org_admins(org) do
    User
    |> join(:inner, [u], ou in assoc(u, :org_users), as: :memberships)
    |> where(
      [memberships: memberships],
      memberships.role == :admin and
        memberships.org_id == ^org.id and
        is_nil(memberships.deleted_at)
    )
    |> Repo.exclude_deleted()
    |> Repo.all()
  end

  @doc """
  The ids of the orgs where the user is a current member with at least `role`.

  A custom role counts only as `:view`, and deleted orgs are left out.
  """
  @spec org_ids_with_role(User.t(), :view | :manage | :admin) :: [pos_integer()]
  def org_ids_with_role(%User{id: user_id}, role) do
    OrgUser
    |> join(:inner, [ou], o in assoc(ou, :org))
    |> where(user_id: ^user_id)
    |> where_role_or_higher(role)
    |> where([ou], is_nil(ou.deleted_at))
    |> where([_, o], is_nil(o.deleted_at))
    |> select([ou], ou.org_id)
    |> Repo.all()
  end

  # A custom role makes someone a member, but a role-level check can't tell what
  # else it grants, so it counts only as `:view`.
  defp where_role_or_higher(query, :view) do
    where(query, [ou], ou.role in ^User.role_or_higher(:view) or not is_nil(ou.org_role_id))
  end

  defp where_role_or_higher(query, role) do
    where(query, [ou], ou.role in ^User.role_or_higher(role))
  end

  def get_user_orgs(%User{} = user, preloads \\ []) do
    from(
      o in Org,
      full_join: ou in OrgUser,
      on: ou.org_id == o.id,
      where: ou.user_id == ^user.id,
      where: is_nil(ou.deleted_at),
      group_by: o.id
    )
    |> Repo.exclude_deleted()
    |> Repo.all()
    |> Repo.preload(preloads)
  end

  def find_org_user_with_device(user, device_id) do
    OrgUser
    |> join(:left, [ou], o in assoc(ou, :org))
    |> join(:left, [ou, o], p in assoc(o, :products))
    |> join(:left, [ou, o, p], d in assoc(p, :devices))
    |> where([_, _, _, d], d.id == ^device_id)
    |> where([ou], ou.user_id == ^user.id)
    |> where([ou], is_nil(ou.deleted_at))
    |> preload(:org_role)
    |> Repo.one()
  end

  @doc """
  Authenticates a user by their email and password, for the API.

  An account whose email hasn't been confirmed is refused with
  `:email_not_confirmed`, as signing in on the web is: until it is, nobody has
  shown the address is theirs. The password is checked first, so only someone
  who knows it learns the account is unconfirmed.

  An account with two-factor authentication on is refused with
  `:two_factor_required`: a password alone isn't enough for it, so it signs in
  through the browser, as the CLI's login does, or uses an access token.
  """
  @spec authenticate(String.t(), String.t()) ::
          {:ok, User.t()}
          | {:error, :authentication_failed | :email_not_confirmed | :two_factor_required}
  def authenticate(_, nil) do
    Bcrypt.no_user_verify()
    {:error, :authentication_failed}
  end

  def authenticate(email, password) do
    with {:ok, user} <- get_user_by_email(email),
         true <- is_binary(user.password_hash),
         true <- Bcrypt.verify_pass(password, user.password_hash) do
      cond do
        is_nil(user.confirmed_at) -> {:error, :email_not_confirmed}
        TwoFactor.enabled?(user) -> {:error, :two_factor_required}
        true -> {:ok, user}
      end
    else
      _ ->
        # User wasn't found; do dummy check to make user enumeration more difficult
        Bcrypt.no_user_verify()
        {:error, :authentication_failed}
    end
  end

  @doc """
  Gets a user by email and password.

  ## Examples

      iex> get_user_by_email_and_password("foo@example.com", "correct_password")
      %User{}

      iex> get_user_by_email_and_password("foo@example.com", "invalid_password")
      nil

  """
  def get_user_by_email_and_password(email, password) when is_binary(email) and is_binary(password) do
    user =
      User
      |> Repo.exclude_deleted()
      |> Repo.get_by(email: email)

    if User.valid_password?(user, password), do: user
  end

  @spec get_user(integer()) ::
          {:ok, User.t()}
          | {:error, :not_found}
  def get_user(user_id) do
    query = from(u in User, where: u.id == ^user_id)

    query
    |> Repo.exclude_deleted()
    |> Repo.fetch()
  end

  def get_user!(user_id) do
    User
    |> Repo.exclude_deleted()
    |> Repo.get!(user_id)
  end

  def get_user_with_all_orgs_and_products(user_id) do
    User
    |> where(id: ^user_id)
    |> Repo.exclude_deleted()
    |> join(:left, [d], o in assoc(d, :orgs))
    |> join(:left, [d, o], p in assoc(o, :products))
    |> preload([d, o, p], orgs: {o, products: p})
    |> Repo.one!()
  end

  @doc """
  The organizations the scope's user belongs to, each with the user's role in
  it (as `NervesHub.Accounts.OrgUser.assigned_role/1` gives it), and with the
  products preloaded.
  """
  @spec get_orgs_with_roles(Scope.t()) :: [{Org.t(), :admin | :manage | :view | OrgRole.t() | nil}]
  def get_orgs_with_roles(%Scope{user: user}) do
    rows =
      Org
      |> Repo.exclude_deleted()
      |> join(:inner, [o], ou in assoc(o, :org_users), on: ou.user_id == ^user.id)
      |> preload([o], :products)
      |> order_by([o], asc: o.name)
      |> select([o, ou], {o, ou})
      |> Repo.all()

    org_users = rows |> Enum.map(&elem(&1, 1)) |> Repo.preload(:org_role)

    Enum.zip_with(rows, org_users, fn {org, _}, org_user -> {org, OrgUser.assigned_role(org_user)} end)
  end

  @doc """
  How many members each of the given organizations has.
  """
  @spec count_org_users_by_org([pos_integer()]) :: %{pos_integer() => pos_integer()}
  def count_org_users_by_org([]), do: %{}

  def count_org_users_by_org(org_ids) when is_list(org_ids) do
    OrgUser
    |> where([ou], ou.org_id in ^org_ids)
    |> Repo.exclude_deleted()
    |> group_by([ou], ou.org_id)
    |> select([ou], {ou.org_id, count(ou.id)})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  How many products, devices, members, signing keys and certificate
  authorities an organization has. Every organization page shows these in its
  header and tabs.

  Only the devices `user` can see are counted, so a role limited to tagged
  devices isn't told how many others there are.
  """
  @spec org_counts(Org.t(), User.t()) :: %{
          products: non_neg_integer(),
          devices: non_neg_integer(),
          members: non_neg_integer(),
          signing_keys: non_neg_integer(),
          certificates: non_neg_integer()
        }
  def org_counts(%Org{id: org_id}, %User{} = user) do
    %{
      products: Product |> where(org_id: ^org_id) |> Repo.exclude_deleted() |> Repo.aggregate(:count),
      devices:
        Device
        |> where(org_id: ^org_id)
        |> Visibility.where_visible(user)
        |> Repo.exclude_deleted()
        |> Repo.aggregate(:count),
      members: OrgUser |> where(org_id: ^org_id) |> Repo.exclude_deleted() |> Repo.aggregate(:count),
      signing_keys: OrgKey |> where(org_id: ^org_id) |> Repo.aggregate(:count),
      certificates: CACertificate |> where(org_id: ^org_id) |> Repo.aggregate(:count)
    }
  end

  @doc """
  How many devices the scope's user can see in an org are connected, and how
  many aren't, as `{connected, disconnected}`: for the whole org under `:org`,
  and for each of its products that isn't deleted, keyed by product id, under
  `:products`. A product with no devices the user can see has `{0, 0}`, and a
  device with no connection row counts as disconnected.

  Every count comes from one pass over the org's devices, grouped by product.
  """
  @spec get_org_device_counts(Scope.t(), pos_integer()) :: %{
          org: {non_neg_integer(), non_neg_integer()},
          products: %{pos_integer() => {non_neg_integer(), non_neg_integer()}}
        }
  def get_org_device_counts(%Scope{user: user}, org_id) do
    product_ids =
      Product
      |> Repo.exclude_deleted()
      |> where([p], p.org_id == ^org_id)
      |> select([p], p.id)
      |> Repo.all()

    counted =
      Device
      |> Visibility.where_visible(user)
      |> join(:left, [d], lc in assoc(d, :latest_connection))
      |> where([d], d.org_id == ^org_id and d.product_id in ^product_ids)
      |> Repo.exclude_deleted()
      |> group_by([d], d.product_id)
      |> select([d, lc], {
        d.product_id,
        {filter(count(), lc.status == :connected), filter(count(), is_nil(lc.id) or lc.status != :connected)}
      })
      |> Repo.all()
      |> Map.new()

    product_counts = Map.new(product_ids, &{&1, Map.get(counted, &1, {0, 0})})
    connected = product_counts |> Map.values() |> Enum.sum_by(&elem(&1, 0))
    disconnected = product_counts |> Map.values() |> Enum.sum_by(&elem(&1, 1))

    %{org: {connected, disconnected}, products: product_counts}
  end

  def get_user_by_email(email) do
    User
    |> Repo.exclude_deleted()
    |> Repo.get_by(email: email)
    |> case do
      nil -> {:error, :not_found}
      user -> {:ok, user}
    end
  end

  @spec get_all_orgs() :: [Org.t()]
  def get_all_orgs() do
    Org
    |> Repo.exclude_deleted()
    |> Repo.all()
  end

  @spec get_org(integer()) ::
          {:ok, Org.t()}
          | {:error, :org_not_found}
  def get_org(id) do
    Org
    |> Repo.exclude_deleted()
    |> Repo.get(id)
    |> case do
      nil -> {:error, :org_not_found}
      org -> {:ok, org}
    end
  end

  def get_org!(id) do
    Org
    |> Repo.exclude_deleted()
    |> Repo.get!(id)
  end

  def get_org_by_name(org_name) do
    Org
    |> Repo.exclude_deleted()
    |> Repo.get_by(name: org_name)
    |> case do
      nil -> {:error, :org_not_found}
      org -> {:ok, org}
    end
  end

  def get_membership_by_org_name!(%Scope{} = current_scope, org_name) do
    OrgUser
    |> join(:left, [ou], u in assoc(ou, :user))
    |> join(:left, [ou], o in assoc(ou, :org))
    |> where([ou, _, _], is_nil(ou.deleted_at))
    |> where([_, _, o], is_nil(o.deleted_at))
    |> where([_, _, o], o.name == ^org_name)
    |> where([_, u], u.id == ^current_scope.user.id)
    |> preload([_, u, o], [:org_role, org: o, user: u])
    |> Repo.one!()
  end

  @spec update_org(Org.t(), map) ::
          {:ok, Org.t()}
          | {:error, Changeset.t()}
  def update_org(%Org{} = org, attrs) do
    org
    |> Org.update_changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Sets the hostnames an org's devices connect to.

  Whoever calls this decides which org gets a hostname, so it's for a server admin
  and not for an org's own users.
  """
  @spec set_org_device_hostnames(Org.t(), [String.t()]) ::
          {:ok, Org.t()} | {:error, Changeset.t()}
  def set_org_device_hostnames(%Org{} = org, hostnames) do
    org
    |> Org.device_hostnames_changeset(hostnames)
    |> Repo.update()
  end

  @doc """
  Sets what an org's devices may send and keep (docs/device_files.md). Any left
  out of `attrs` stay as they are, and `nil` is unlimited:

    * `:file_size_limit` - bytes in one file
    * `:file_daily_limit` - files one device may send in 24 hours
    * `:file_storage_limit` - bytes the org has stored, across its products
    * `:file_record_days_to_keep` - days the record of a file that failed or was
      refused is kept, which **deletes the older ones** within an hour

  They apply to the next file a device asks to send. Lowering one of the first
  three deletes nothing.

  Like `set_org_device_hostnames/2`, this is for whoever runs the instance and
  not for an org's own users.
  """
  @spec set_org_file_limits(Org.t(), map()) :: {:ok, Org.t()} | {:error, Changeset.t()}
  def set_org_file_limits(%Org{} = org, attrs) do
    # From the row as it is now. Lifting a limit from an `org` loaded before the
    # limit was set would otherwise change nothing, and say it had.
    org
    |> Repo.reload!()
    |> Org.file_limits_changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Whether a device of this org may connect on this hostname. Claimed by no org is
  anyone's, which is what keeps the platform's own hostnames working for every org.
  """
  @spec device_hostname_allowed?(Org.id(), String.t()) :: boolean()
  def device_hostname_allowed?(org_id, hostname) do
    hostnames = [Org.normalize_hostname(hostname)]

    claimed_by =
      Org
      |> where([o], is_nil(o.deleted_at))
      |> where([o], fragment("? @> ?", o.device_hostnames, type(^hostnames, {:array, :string})))
      |> select([o], o.id)
      |> Repo.all()

    claimed_by == [] or org_id in claimed_by
  end

  @doc """
  Add a signing key to `org` on `user`'s behalf. `params` can set only the
  key's name, key and scheme.
  """
  @spec create_org_key(Org.t(), User.t(), map()) ::
          {:ok, OrgKey.t()}
          | {:error, Changeset.t()}
  def create_org_key(%Org{} = org, %User{} = user, params) do
    org
    |> OrgKey.create_changeset(user, params)
    |> Repo.insert()
  end

  @doc """
  Fetch the org's firmware signing keys of one scheme for the given device.

  Keys of different schemes are different formats — an fwup Ed25519 key, an
  ESP-IDF RSA key and a RAUC certificate have nothing in common — so a caller
  always wants exactly one scheme, never the org's whole keyring.
  """
  @spec fetch_firmware_signing_keys(integer(), OrgKey.scheme()) :: [OrgKey.t()]
  def fetch_firmware_signing_keys(device_id, scheme) do
    OrgKey
    |> join(:inner, [ok], d in assoc(ok, :org))
    |> join(:inner, [ok, o], d in assoc(o, :devices))
    |> where([ok, o, d], d.id == ^device_id and ok.scheme == ^scheme)
    |> Repo.all()
  end

  @doc """
  When a device moves orgs, copy the signing keys for its current firmware into
  the target org if they are not already present, recorded as created by `user`.

  `device` is the device as it was before the move, since its `org_id` is where
  the keys are copied from. Returns the keys copied.

  Best effort: a key the target org cannot take, because it already has a
  different key under the same name, is skipped. The insert skips conflicts
  rather than raising, because `Devices.move/3` runs this in the move's
  transaction, and a unique violation would abort it.
  """
  @spec maybe_copy_firmware_keys(Device.t(), Org.t(), User.t()) :: {:ok, [OrgKey.t()]}
  def maybe_copy_firmware_keys(%{firmware_metadata: %{uuid: uuid}, org_id: source}, %Org{id: target}, %User{} = user) do
    existing_target_keys = from(k in OrgKey, where: [org_id: ^target], select: k.key)

    # More than one firmware can carry the uuid, one per product it was
    # uploaded to, and each may have been signed with a different key.
    from(
      k in OrgKey,
      join: f in Firmware,
      on: [org_key_id: k.id],
      where: f.uuid == ^uuid and k.org_id == ^source,
      where: k.key not in subquery(existing_target_keys),
      distinct: true,
      select: %{name: k.name, key: k.key, scheme: k.scheme}
    )
    |> Repo.all()
    |> Enum.flat_map(fn attrs ->
      %OrgKey{}
      |> OrgKey.changeset(Map.merge(attrs, %{org_id: target, created_by_id: user.id}))
      |> Repo.insert(on_conflict: :nothing)
      |> case do
        # A conflict inserts nothing, and leaves the returned key without an id.
        {:ok, %OrgKey{id: id} = key} when not is_nil(id) -> [key]
        _ -> []
      end
    end)
    |> then(&{:ok, &1})
  end

  def maybe_copy_firmware_keys(_device, _target, _user), do: {:ok, []}

  @doc """
  How many firmware and archives name each of an organization's signing keys,
  keyed by key id. Keys nothing names are left out.

  A key with anything here can't be deleted. Deleted firmware counts too: the
  rows stay, and still hold the key.
  """
  @spec org_key_usage(Org.t()) :: %{pos_integer() => %{firmware: non_neg_integer(), archives: non_neg_integer()}}
  def org_key_usage(%Org{id: org_id}) do
    firmware = count_by_org_key(Firmware, org_id)
    archives = count_by_org_key(Archive, org_id)

    (Map.keys(firmware) ++ Map.keys(archives))
    |> Enum.uniq()
    |> Map.new(&{&1, %{firmware: Map.get(firmware, &1, 0), archives: Map.get(archives, &1, 0)}})
  end

  defp count_by_org_key(schema, org_id) do
    from(s in schema,
      join: k in OrgKey,
      on: k.id == s.org_key_id,
      where: k.org_id == ^org_id,
      group_by: s.org_key_id,
      select: {s.org_key_id, count(s.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @spec list_org_keys(Scope.t() | pos_integer(), boolean()) :: [OrgKey.t()]
  def list_org_keys(scope_or_org_id, load_created_by \\ true)

  def list_org_keys(%Scope{org: org}, load_created_by) do
    list_org_keys(org.id, load_created_by)
  end

  def list_org_keys(org_id, load_created_by) do
    OrgKey
    |> where(org_id: ^org_id)
    |> then(fn query ->
      if load_created_by do
        preload(query, :created_by)
      else
        query
      end
    end)
    |> order_by(:id)
    |> Repo.all()
  end

  def get_org_key(%Scope{org: org}, tk_id) do
    get_org_key_query(org.id, tk_id)
    |> Repo.fetch()
  end

  def get_org_key(%Org{id: org_id}, tk_id) do
    get_org_key_query(org_id, tk_id)
    |> Repo.fetch()
  end

  def get_org_key!(%Org{id: org_id}, tk_id) do
    get_org_key_query(org_id, tk_id)
    |> Repo.one!()
  end

  defp get_org_key_query(org_id, tk_id) do
    from(
      tk in OrgKey,
      where: tk.org_id == ^org_id,
      where: tk.id == ^tk_id
    )
  end

  def get_org_key_by_name(%Org{id: org_id}, name) do
    query =
      from(
        k in OrgKey,
        where: k.org_id == ^org_id,
        where: k.name == ^name
      )

    query
    |> Repo.fetch()
  end

  def update_org_key(%OrgKey{} = org_key, params) do
    org_key
    |> change_org_key(params)
    |> Repo.update()
  end

  def delete_org_key(%OrgKey{} = org_key) do
    org_key
    |> OrgKey.delete_changeset(%{})
    |> Repo.delete()
  end

  def change_org_key(org_key, params \\ %{})

  def change_org_key(%OrgKey{id: nil} = org_key, params) do
    OrgKey.changeset(org_key, params)
  end

  def change_org_key(%OrgKey{id: _id} = org_key, params) do
    OrgKey.update_changeset(org_key, params)
  end

  @doc """
  Invites someone to join an org.

  Invitations always need to be accepted by the invitee, whether or not they
  already have an account on the platform.
  """
  @spec invite(map(), Org.t(), User.t()) :: {:ok, Invite.t()} | {:error, Changeset.t()}
  def invite(params, org, invited_by) do
    params =
      Map.merge(params, %{
        "org_id" => org.id,
        "token" => Ecto.UUID.generate(),
        "invited_by_id" => invited_by.id
      })

    %Invite{}
    |> Invite.changeset(params)
    |> OrgRoles.validate_org_role()
    |> validate_invitee_is_not_a_member(org)
    |> validate_invite_is_not_pending(org)
    |> Repo.insert()
  end

  defp validate_invitee_is_not_a_member(changeset, org) do
    with email when is_binary(email) <- Changeset.get_field(changeset, :email),
         {:ok, user} <- get_user_by_email(email),
         {:ok, _org_user} <- get_org_user(org, user) do
      Changeset.add_error(changeset, :email, "is already a member of this organization")
    else
      _ -> changeset
    end
  end

  defp validate_invite_is_not_pending(changeset, org) do
    email = Changeset.get_field(changeset, :email)

    if is_binary(email) and pending_invite_exists?(org, email) do
      Changeset.add_error(changeset, :email, "has already been invited to this organization")
    else
      changeset
    end
  end

  defp pending_invite_exists?(org, email) do
    Invite
    |> where([i], i.org_id == ^org.id)
    |> where([i], i.email == ^email)
    |> pending()
    |> Repo.exists?()
  end

  @invite_validity_hours 48

  @doc """
  How long an invite stays valid after it was last sent, in seconds.
  """
  def invite_validity_seconds(), do: @invite_validity_hours * 60 * 60

  # An invite is live for `@invite_validity_hours` after it was last sent.
  # Keying off `updated_at` rather than `inserted_at` is what lets a resend put
  # an expired invite back in play - an invite that has never been resent has
  # the two timestamps set to the same value.
  defp pending(query) do
    query
    |> unaccepted()
    |> where([i], i.updated_at >= fragment("NOW() - (? * INTERVAL '1 hour')", ^@invite_validity_hours))
  end

  defp unaccepted(query) do
    query
    |> where([i], i.accepted == false)
    |> where([i], is_nil(i.declined_at))
  end

  @doc """
  Gets an invite via it's token, checking validity within 48 hours.

  Returns `{:ok, %Invite{}}` or `{:error, :invite_not_found}`
  """
  @spec get_valid_invite(String.t()) ::
          {:ok, Invite.t()}
          | {:error, :invite_not_found}
  def get_valid_invite(token) do
    Invite
    |> where(token: ^token)
    |> pending()
    |> preload([:invited_by, :org_role])
    |> Repo.one()
    |> case do
      nil -> {:error, :invite_not_found}
      invite -> {:ok, invite}
    end
  end

  def get_invites_for_org(org) do
    Invite
    |> where([i], i.org_id == ^org.id)
    |> unaccepted()
    |> preload([:invited_by, :org_role])
    |> Repo.all()
  end

  @doc """
  The invitations waiting on a user, most recently sent first, with the org,
  who sent each one and any custom role it offers.

  An invitation is waiting on a user when it is pending and addressed to their
  email, from an org that still exists and that they aren't already a member
  of. Joining from this list takes no invite link, so it trusts the account's
  address, and an account that hasn't proved it reads mail sent there
  (`User.prove_email/1`) has none. That includes accounts confirmed before the
  proof was recorded, since an address could once be moved onto an account
  without confirming it. Their invitations still reach them by email.
  """
  @spec list_pending_invites_for_user(User.t()) :: [Invite.t()]
  def list_pending_invites_for_user(%User{} = user) do
    user
    |> pending_invites_for_user()
    |> order_by([i], desc: i.updated_at, desc: i.id)
    |> preload([:org, :invited_by, :org_role])
    |> Repo.all()
  end

  @doc """
  How many invitations are waiting on a user, counted as
  `list_pending_invites_for_user/1` lists them.
  """
  @spec count_pending_invites_for_user(User.t()) :: non_neg_integer()
  def count_pending_invites_for_user(%User{} = user) do
    user
    |> pending_invites_for_user()
    |> Repo.aggregate(:count)
  end

  @doc """
  One of the invitations waiting on a user, by its id, preloaded as
  `list_pending_invites_for_user/1` preloads them.

  An invite addressed to someone else is as missing as one that never existed,
  so a user can't learn of other people's invites by guessing ids.
  """
  @spec get_pending_invite_for_user(User.t(), integer()) ::
          {:ok, Invite.t()} | {:error, :invite_not_found}
  def get_pending_invite_for_user(%User{} = user, id) when is_integer(id) do
    user
    |> pending_invites_for_user()
    |> where([i], i.id == ^id)
    |> preload([:org, :invited_by, :org_role])
    |> Repo.one()
    |> case do
      nil -> {:error, :invite_not_found}
      invite -> {:ok, invite}
    end
  end

  defp pending_invites_for_user(%User{email_verified_at: nil}), do: where(Invite, false)

  defp pending_invites_for_user(%User{} = user) do
    member =
      OrgUser
      |> where([ou], ou.org_id == parent_as(:invite).org_id)
      |> where([ou], ou.user_id == ^user.id)
      |> where([ou], is_nil(ou.deleted_at))

    from(i in Invite, as: :invite)
    |> where([i], i.email == ^user.email)
    |> pending()
    |> join(:inner, [i], o in assoc(i, :org))
    |> where([_i, o], is_nil(o.deleted_at))
    |> where(not exists(member))
  end

  @doc """
  Rotates an outstanding invite's token so it can be sent again.

  The previous link stops working, and the 48 hour window starts over - which
  is the point, since an invite is usually resent because it expired or went
  astray. An expired invite can still be resent.
  """
  @spec resend_invite(Org.t(), String.t()) ::
          {:ok, Invite.t()} | {:error, invite_unavailable()} | {:error, Changeset.t()}
  def resend_invite(org, token) do
    with {:ok, invite} <- fetch_outstanding_invite(org, token, [:invited_by]) do
      invite
      |> Invite.changeset(%{token: Ecto.UUID.generate()})
      |> Repo.update()
    end
  end

  @spec delete_invite(Org.t(), String.t()) ::
          {:ok, Invite.t()} | {:error, invite_unavailable()} | {:error, Changeset.t()}
  def delete_invite(org, token) do
    with {:ok, invite} <- fetch_outstanding_invite(org, token) do
      Repo.delete(invite)
    end
  end

  # Rescinding and resending both need an invite that is still outstanding.
  # Looking it up without `unaccepted/1` is what lets the caller tell an invite
  # that was accepted from one that was declined - filtering both out of the
  # query reports them alike, and the two mean very different things to the
  # admin who is looking at a stale page.
  @spec fetch_outstanding_invite(Org.t(), String.t(), list(atom())) ::
          {:ok, Invite.t()} | {:error, invite_unavailable()}
  defp fetch_outstanding_invite(org, token, preloads \\ []) do
    Invite
    |> where([i], i.org_id == ^org.id)
    |> where([i], i.token == ^token)
    |> preload(^preloads)
    |> Repo.one()
    |> case do
      nil -> {:error, :not_found}
      %Invite{accepted: true} -> {:error, :accepted}
      %Invite{declined_at: nil} = invite -> {:ok, invite}
      %Invite{} -> {:error, :declined}
    end
  end

  @doc """
  Signs a user in with Google, creating their account on their first visit.

  Google vouches for the email address only when it says it has verified it,
  and even then it only proves who owns the address, not who owns an account
  with that address on it. So a sign-in succeeds for:

    * the account already linked to this Google account (`google_id`), whose
      email and profile follow Google's, so a user whose Google email changes
      keeps their account
    * a new account, when `sign_up_allowed?(:google)` or someone has invited
      the address to an org

  An existing account with the address that isn't linked to this Google
  account is refused:

    * when it isn't linked to any Google account, with `:link_required`.
      Anyone could have registered the address without confirming it, or
      (before email changes needed confirming) moved it onto their own account.
      Its owner links it by signing in with its password, or resetting it, see
      `pending_google_link/1` and `link_google_account/2`.
    * when it's linked to another Google account, with
      `:google_account_mismatch`, so an address that has passed to a new Google
      account doesn't sign in as whoever held it before.
  """
  @spec update_or_create_user_from_ueberauth(Ueberauth.Auth.t()) ::
          {:ok, User.t()}
          | {:error,
             :missing_google_account_id
             | :email_not_verified
             | :sign_up_closed
             | :link_required
             | :google_account_mismatch}
          | {:error, Ecto.Changeset.t()}
  def update_or_create_user_from_ueberauth(%Ueberauth.Auth{uid: google_id} = auth) do
    cond do
      # Without one, the sign-in can't be tied to a Google account
      not is_binary(google_id) or google_id == "" -> {:error, :missing_google_account_id}
      not google_email_verified?(auth) -> {:error, :email_not_verified}
      true -> sign_in_with_google(auth)
    end
  end

  defp google_email_verified?(%Ueberauth.Auth{extra: %{raw_info: %{user: %{"email_verified" => true}}}}), do: true
  defp google_email_verified?(_auth), do: false

  defp sign_in_with_google(%Ueberauth.Auth{uid: google_id, info: info} = auth) do
    case find_google_user(google_id, info.email) do
      %User{google_id: ^google_id} = user ->
        user
        |> User.oauth_changeset(auth)
        |> Repo.update()

      %User{google_id: nil} ->
        {:error, :link_required}

      %User{} ->
        {:error, :google_account_mismatch}

      nil ->
        if sign_up_allowed?(:google) or invited?(info.email) do
          create_google_user(auth)
        else
          {:error, :sign_up_closed}
        end
    end
  end

  # The account linked to this Google account, whatever its email is now, or
  # else the account with Google's email.
  defp find_google_user(google_id, email) do
    google_user =
      User
      |> where(google_id: ^google_id)
      |> Repo.exclude_deleted()
      |> Repo.one()

    google_user ||
      User
      |> where(email: ^email)
      |> Repo.exclude_deleted()
      |> Repo.one()
  end

  defp create_google_user(auth) do
    with {:ok, user} <-
           %User{}
           |> User.oauth_changeset(auth)
           |> Repo.insert() do
      {:ok, _} = UserNotifier.deliver_welcome_email(user)

      {:ok, user}
    end
  end

  @doc """
  Whether anyone can create an account with `method`: `:password` for the sign
  up form, `:google` for Google sign-in. `SIGN_UP_METHODS` sets the methods, and
  with none of them only someone with a pending invite can create an account.
  """
  @spec sign_up_allowed?(:password | :google) :: boolean()
  def sign_up_allowed?(method) when method in [:password, :google] do
    method in Application.get_env(:nerves_hub, :sign_up_methods, [])
  end

  # Whether an org is waiting on this address to accept an invite. Registering
  # from the invite page is how an invitee joins a platform that's otherwise
  # closed, and signing up with Google from there has to work too.
  defp invited?(email) do
    Invite
    |> where([i], i.email == ^email)
    |> pending()
    |> Repo.exists?()
  end

  @pending_google_link_seconds 10 * 60

  @doc """
  The Google account a sign-in that returned `{:error, :link_required}` was for,
  to keep in the session until the user signs in with the account's password.
  `link_google_account/2` then links the two.
  """
  @spec pending_google_link(Ueberauth.Auth.t()) :: map()
  def pending_google_link(%Ueberauth.Auth{} = auth) do
    %{
      "google_id" => auth.uid,
      "google_hd" => auth.extra.raw_info.user["hd"],
      "email" => auth.info.email,
      "requested_at" => System.system_time(:second)
    }
  end

  @doc """
  Links a Google account to a user who has just signed in with their password,
  or reset it.

  `pending` is from `pending_google_link/1`. The password proves the account is
  theirs, and Google proved the address is, so the link is only made when the
  account's email is still the one Google verified, the account is confirmed
  and not linked to a Google account already, and the Google sign-in was in the
  last ten minutes. The time limit stops a Google sign-in left behind on a
  shared computer from being claimed by the next person to sign in there.
  Linking records the address as proven (`User.prove_email/1`).
  """
  @spec link_google_account(User.t(), map()) ::
          {:ok, User.t()}
          | {:error, :expired | :email_mismatch | :unconfirmed | :already_linked | :invalid | Changeset.t()}
  def link_google_account(%User{} = user, %{
        "google_id" => google_id,
        "google_hd" => google_hd,
        "email" => email,
        "requested_at" => requested_at
      })
      when is_binary(google_id) and google_id != "" and is_integer(requested_at) do
    cond do
      System.system_time(:second) - requested_at > @pending_google_link_seconds ->
        {:error, :expired}

      String.downcase(email) != String.downcase(user.email) ->
        {:error, :email_mismatch}

      is_nil(user.confirmed_at) ->
        {:error, :unconfirmed}

      not is_nil(user.google_id) ->
        {:error, :already_linked}

      true ->
        user
        |> Changeset.change(google_id: google_id, google_hd: google_hd)
        |> Changeset.unique_constraint(:google_id)
        |> User.prove_email()
        |> Repo.update()
    end
  end

  # A session written by a different version of `pending_google_link/1`
  def link_google_account(%User{}, _pending), do: {:error, :invalid}

  @doc """
  Creates the account of someone who registered from an invite, with the
  invited address, and adds them to the org.

  The account starts unconfirmed unless `email_confirmed: true` is given, which
  is only for a registration from the link emailed to the invited address.
  Admins can copy the invite's other link, so registering from that doesn't
  prove the address is the invitee's.
  """
  @spec create_user_from_invite(Invite.t(), Org.t(), map(), keyword()) ::
          {:ok, OrgUser.t()} | {:error, Ecto.Changeset.t()}
  def create_user_from_invite(invite, org, user_params, opts \\ []) do
    user_params = Map.put(user_params, "email", invite.email)

    changeset =
      if Keyword.get(opts, :email_confirmed, false) do
        %User{} |> User.registration_changeset(user_params) |> User.prove_email()
      else
        User.registration_changeset(%User{}, user_params)
      end

    Repo.transact(fn ->
      with {:ok, user} <- Repo.insert(changeset),
           {:ok, user} <- add_org_user(org, user, invited_role(invite)),
           {:ok, _invite} <- set_invite_accepted(invite) do
        {:ok, user}
      end
    end)
  end

  defp invited_role(%Invite{role: role, org_role_id: org_role_id}), do: %{role: role, org_role_id: org_role_id}

  @doc """
  Updates a user's details from the account page.

  A new name is saved straight away. A new email address isn't: it takes the
  current password, and then the address is emailed a link (made by
  `confirm_url_fun` from a token) that changes the account's email when the user
  follows it, see `update_user_email/2`. Otherwise anyone could claim an address
  they don't own, and whatever trusts the account's email (invites, Google
  sign-in) would trust them.

  Returns the address the link was sent to, or `nil` if the email didn't change.
  """
  @spec update_user(User.t(), map(), (String.t() -> String.t())) ::
          {:ok, User.t(), String.t() | nil}
          | {:error, Changeset.t()}
  def update_user(%User{} = user, user_params, confirm_url_fun) when is_function(confirm_url_fun, 1) do
    changeset = change_user(user, user_params)

    case Changeset.fetch_change(changeset, :email) do
      {:ok, new_email} ->
        request_email_change(changeset, new_email, confirm_url_fun)

      :error ->
        with {:ok, user} <- Repo.update(changeset) do
          {:ok, user, nil}
        end
    end
  end

  defp request_email_change(changeset, new_email, confirm_url_fun) do
    changeset =
      changeset
      |> User.validate_new_email()
      |> Changeset.delete_change(:email)

    with {:ok, user} <- Repo.update(changeset) do
      {encoded_token, user_token} = UserToken.build_hashed_token(user, change_email_context(user), nil)
      Repo.insert!(%{user_token | sent_to: new_email})

      {:ok, _} = UserNotifier.deliver_update_email_instructions(user, new_email, confirm_url_fun.(encoded_token))

      {:ok, user, new_email}
    end
  end

  @doc """
  Changes a user's email to the address a link from `update_user/3` was sent to.

  `user` is whoever is signed in. The link only works for the account that asked
  for the change, and only while that account still has the email it had then,
  so being able to read the new address's mail isn't enough on its own.
  Following it confirms the account, since the address has now been proven.
  """
  @spec update_user_email(User.t(), String.t()) ::
          {:ok, User.t()} | {:error, :invalid_token | Changeset.t()}
  def update_user_email(%User{id: user_id} = user, token) do
    context = change_email_context(user)

    with {:ok, query} <- UserToken.verify_change_email_token_query(token, context),
         {%User{id: ^user_id}, user_token} <- Repo.one(query),
         true <- UserToken.token_still_valid?(:change_email, user_token) do
      Multi.new()
      |> Multi.update(:user, User.email_changeset(user, user_token.sent_to))
      |> Multi.delete_all(:tokens, UserToken.by_user_and_contexts_query(user, [context]))
      |> Repo.transact()
      |> case do
        {:ok, %{user: user}} -> {:ok, user}
        {:error, :user, changeset, _} -> {:error, changeset}
      end
    else
      _ -> {:error, :invalid_token}
    end
  end

  # Tying the token to the email it was issued against means changing the email
  # by any route leaves older links unusable.
  defp change_email_context(%User{email: email}), do: "change:#{email}"

  @doc """
  Emails the user a link (made by `url_fun` from a token) that verifies their
  address when they follow it signed in, see `verify_user_email/2`.

  For an account that hasn't proved its address yet (`User.prove_email/1`),
  such as one that was confirmed before proving it was recorded. Sends nothing
  and returns `{:error, :already_verified}` for an account that has.
  """
  @spec deliver_email_verification(User.t(), (String.t() -> String.t())) ::
          {:ok, Oban.Job.t()} | {:error, :already_verified}
  def deliver_email_verification(%User{email_verified_at: nil} = user, url_fun) when is_function(url_fun, 1) do
    {encoded_token, user_token} = UserToken.build_hashed_token(user, verify_email_context(user), nil)
    Repo.insert!(%{user_token | sent_to: user.email})

    UserNotifier.deliver_email_verification(user, url_fun.(encoded_token))
  end

  def deliver_email_verification(%User{}, _url_fun), do: {:error, :already_verified}

  @doc """
  Records the address as proven, from a link `deliver_email_verification/2`
  emailed to it.

  `user` is whoever is signed in. The link only works for the account it was
  sent for, and only while that account still has the address, so reading the
  address's mail and holding the account go together.
  """
  @spec verify_user_email(User.t(), String.t()) :: {:ok, User.t()} | {:error, :invalid_token | Changeset.t()}
  def verify_user_email(%User{id: user_id} = user, token) do
    context = verify_email_context(user)

    with {:ok, query} <- UserToken.verify_email_verification_token_query(token, context),
         {%User{id: ^user_id}, user_token} <- Repo.one(query),
         true <- UserToken.token_still_valid?(:verify_email, user_token) do
      Multi.new()
      |> Multi.update(:user, user |> Changeset.change() |> User.prove_email())
      |> Multi.delete_all(:tokens, UserToken.by_user_and_contexts_query(user, [context]))
      |> Repo.transact()
      |> case do
        {:ok, %{user: user}} -> {:ok, user}
        {:error, :user, changeset, _} -> {:error, changeset}
      end
    else
      _ -> {:error, :invalid_token}
    end
  end

  defp verify_email_context(%User{email: email}), do: "verify_email:#{email}"

  @doc """
  Accepts an invite on behalf of a user who already has an account.

  The invite is only accepted if it was addressed to that user's email.
  """
  @spec accept_invite(Invite.t(), User.t()) ::
          {:ok, OrgUser.t()}
          | {:error, :email_mismatch}
          | {:error, :org_not_found}
          | {:error, Ecto.Changeset.t()}
  def accept_invite(%Invite{} = invite, %User{} = user) do
    if invite_addressed_to?(invite, user) do
      Repo.transact(fn ->
        with {:ok, org} <- get_org(invite.org_id),
             {:ok, org_user} <- add_org_user(org, user, invited_role(invite)),
             {:ok, _invite} <- set_invite_accepted(invite) do
          {:ok, org_user}
        end
      end)
    else
      {:error, :email_mismatch}
    end
  end

  @doc """
  Declines an invite, taking it out of the org's outstanding invites.
  """
  @spec decline_invite(Invite.t()) :: {:ok, Invite.t()} | {:error, Ecto.Changeset.t()}
  def decline_invite(%Invite{} = invite) do
    invite
    |> Invite.changeset(%{declined_at: DateTime.utc_now()})
    |> Repo.update()
  end

  @doc """
  Whether an invite was addressed to the given user.
  """
  @spec invite_addressed_to?(Invite.t(), User.t()) :: boolean()
  def invite_addressed_to?(%Invite{email: email}, %User{email: user_email}) do
    String.downcase(email) == String.downcase(user_email)
  end

  @spec set_invite_accepted(Invite.t()) :: {:ok, Invite.t()} | {:error, Ecto.Changeset.t()}
  defp set_invite_accepted(invite) do
    invite
    |> Invite.changeset(%{accepted: true})
    |> Repo.update()
  end

  def create_org_metrics(run_utc_time) do
    query =
      from(
        o in Org,
        select: o.id
      )

    today = Date.utc_today()

    case DateTime.from_iso8601("#{today}T#{run_utc_time}Z") do
      {:ok, timestamp, _} ->
        query
        |> Repo.exclude_deleted()
        |> Repo.all()
        |> Enum.each(&create_org_metric(&1, timestamp))

      error ->
        error
    end
  end

  def create_org_metric(org_id, timestamp) do
    devices = NervesHub.Devices.get_device_count_by_org_id(org_id)

    bytes_stored =
      NervesHub.Firmwares.get_firmware_by_org_id(org_id)
      |> Enum.reduce(0, &(&1.size + &2))

    params = %{
      org_id: org_id,
      devices: devices,
      bytes_stored: bytes_stored,
      timestamp: timestamp
    }

    %OrgMetric{}
    |> OrgMetric.changeset(params)
    |> Repo.insert()
  end

  defdelegate remove_account(user_id), to: RemoveAccount

  @doc """
  Create Base62 encoded user token.

  The core token uses `:crypto.strong_rand_bytes(32)`

  And the final token format is "nh{prefix}_{Base62.encode(token <> crc32(token))}"

  Currently supported prefixes:
    * `u` - User token

  Inspired by [GitHub authentication token formats](https://github.blog/2021-04-05-behind-githubs-new-authentication-token-formats/)
  """
  @spec create_user_session_token(User.t(), String.t() | nil) :: binary()
  def create_user_session_token(%User{} = user, note \\ nil) do
    {encoded_token, user_token} = UserToken.build_session_token(user, note)
    Repo.insert!(user_token)
    encoded_token
  end

  @doc """
  Create a 47 character Base64 URL encoded user token.

  Token format is "nh{prefix}_{Base64 encoded :crypto.strong_rand_bytes(32)}"

  Currently supported prefixes:
    * `u` - User token

  Inspired by [GitHub authentication token formats](https://github.blog/2021-04-05-behind-githubs-new-authentication-token-formats/)
  """
  @spec create_user_api_token(User.t(), String.t()) :: String.t()
  def create_user_api_token(%User{} = user, note) do
    {encoded_token, user_token} = UserToken.build_hashed_token(user, "api", note)
    Repo.insert!(user_token)
    encoded_token
  end

  @doc """
  Get a UserToken preloaded with the User
  """
  @spec get_user_token(String.t()) :: {:ok, UserToken.t()} | {:error, :not_found}
  def get_user_token("nh" <> _ = friendly_token) do
    with {:ok, query} <- UserToken.verify_api_token_query(friendly_token),
         {%User{}, user_token} <- Repo.one(query) do
      {:ok, user_token}
    else
      _ -> {:error, :not_found}
    end
  end

  def get_user_token(token) do
    from(UserToken, where: [token: ^token], preload: [:user])
    |> Repo.fetch()
  end

  def get_user_token(user, id) do
    case Repo.get_by(UserToken, id: id, user_id: user.id) do
      nil ->
        {:error, :not_found}

      user_token ->
        {:ok, user_token}
    end
  end

  def get_user_api_tokens(user) do
    UserToken
    |> where(user_id: ^user.id)
    |> where(context: "api")
    |> Repo.all()
  end

  def delete_user_token(user, token_id) do
    {:ok, token} = get_user_token(user, token_id)
    Repo.delete(token)
  end

  @doc """
  Gets the User with the given signed token.
  """
  def get_user_by_session_token(token) do
    {:ok, query} = UserToken.verify_session_token_query(token)
    Repo.one(query)
  end

  @doc """
  Fetches the user by API token.
  """
  def fetch_user_by_api_token(token) do
    with {:ok, query} <- UserToken.verify_api_token_query(token),
         {user, user_token} <- Repo.one(query) do
      {:ok, user, user_token}
    else
      _ -> :error
    end
  end

  @doc """
  Fetches the user by account confirm token.
  """
  def fetch_user_by_confirm_token(token) do
    with {:ok, query} <- UserToken.verify_account_confirmation_token_query(token),
         {user, user_token} <- Repo.one(query) do
      {:ok, user, user_token}
    else
      _ -> :error
    end
  end

  @doc """
  Update the API token as just used.
  """
  def mark_last_used(user_token) do
    changeset = Ecto.Changeset.change(user_token, %{last_used: DateTime.utc_now(:second)})

    case Repo.update(changeset) do
      {:ok, _user_token} -> :ok
      _ -> :error
    end
  end

  @doc """
  Deletes the signed token with the given context.
  """
  def delete_user_session_token(token) do
    Repo.delete_all(UserToken.by_token_and_context_query(token, "session"))
    :ok
  end

  ## Confirmation

  @doc ~S"""
  Queues the confirmation email instructions for the given user.

  ## Examples

      iex> deliver_user_confirmation_instructions(user, &url(~p"/confirm/#{&1}"))
      {:ok, %Oban.Job{}}

      iex> deliver_user_confirmation_instructions(confirmed_user, &url(~p"/confirm/#{&1}"))
      {:error, :already_confirmed}

  """
  def deliver_user_confirmation_instructions(%User{} = user, confirmation_url_fun)
      when is_function(confirmation_url_fun, 1) do
    if user.confirmed_at do
      {:error, :already_confirmed}
    else
      {encoded_token, user_token} = UserToken.build_hashed_token(user, "confirm", nil)
      Repo.insert!(user_token)
      UserNotifier.deliver_confirmation_instructions(user, confirmation_url_fun.(encoded_token))
    end
  end

  @doc """
  Confirms a user who followed the link emailed to their address, and deletes
  their confirmation tokens.

  The link proves whoever followed it reads the address, not that they chose
  the account's password: anyone can sign up with someone else's address. So
  the address is only recorded as proven (`User.prove_email/1`) with
  `proves_email: true`, for a link followed in a session already signed in to
  the account. Otherwise the caller keeps `pending_email_proof/1` in the
  session for a sign-in to the account there.
  """
  @spec confirm_user(User.t(), keyword()) :: {:ok, User.t()} | :error
  def confirm_user(user, opts \\ []) do
    confirm_user_multi(user, Keyword.get(opts, :proves_email, false))
    |> Repo.transact()
    |> case do
      {:ok, %{user: user}} ->
        {:ok, user}

      {:error, _} ->
        :error
    end
  end

  defp confirm_user_multi(user, proves_email?) do
    changeset = User.confirm_changeset(user)
    changeset = if proves_email?, do: User.prove_email(changeset), else: changeset

    Ecto.Multi.new()
    |> Ecto.Multi.update(:user, changeset)
    |> Ecto.Multi.delete_all(:tokens, UserToken.by_user_and_contexts_query(user, ["confirm"]))
  end

  @pending_email_proof_seconds 10 * 60

  @doc """
  What to keep in the session when someone not signed in to the account
  follows its confirmation link, for `prove_pending_email/2`.
  """
  @spec pending_email_proof(User.t()) :: map()
  def pending_email_proof(%User{} = user) do
    %{"user_id" => user.id, "email" => user.email, "confirmed_at" => System.system_time(:second)}
  end

  @doc """
  Records `user`'s address as proven once they sign in where its confirmation
  link was followed, from the `pending_email_proof/1` left there.

  Signing in shows the account is theirs, and following the link in the same
  browser shows they read its mail, so the two together prove the address.
  As with a pending Google link, only within ten minutes of following the
  link, so a link followed on a shared computer can't be claimed by the next
  person to sign in there, and only while the account still has the address.
  """
  @spec prove_pending_email(User.t(), map()) ::
          {:ok, User.t()} | {:error, :expired | :email_mismatch | :invalid | Changeset.t()}
  def prove_pending_email(%User{id: user_id, email: email} = user, %{
        "user_id" => user_id,
        "email" => pending_email,
        "confirmed_at" => confirmed_at
      })
      when is_binary(pending_email) and is_integer(confirmed_at) do
    cond do
      System.system_time(:second) - confirmed_at > @pending_email_proof_seconds ->
        {:error, :expired}

      String.downcase(pending_email) != String.downcase(email) ->
        {:error, :email_mismatch}

      true ->
        user
        |> Changeset.change()
        |> User.prove_email()
        |> Repo.update()
    end
  end

  def prove_pending_email(%User{}, _pending), do: {:error, :invalid}

  ## Reset password

  @doc ~S"""
  Queues the reset password email for the given user, unless they have logged in with Google auth.

  ## Examples

      iex> deliver_user_reset_password_instructions(user, &url(~p"/password-reset/#{&1}"))
      {:ok, %Oban.Job{}}

  """
  def deliver_user_reset_password_instructions(%User{google_id: google_id} = user, _reset_password_url_fun, login_url)
      when not is_nil(google_id) do
    UserNotifier.deliver_login_with_google_reminder(user, login_url)
  end

  def deliver_user_reset_password_instructions(%User{} = user, reset_password_url_fun, _login_url)
      when is_function(reset_password_url_fun, 1) do
    {encoded_token, user_token} = UserToken.build_hashed_token(user, "reset_password", nil)
    Repo.insert!(user_token)
    UserNotifier.deliver_reset_password_instructions(user, reset_password_url_fun.(encoded_token))
  end

  @doc """
  Gets the user by reset password token.

  ## Examples

      iex> get_user_by_reset_password_token("validtoken")
      %User{}

      iex> get_user_by_reset_password_token("invalidtoken")
      nil

  """
  def get_user_by_reset_password_token(token) do
    with {:ok, query} <- UserToken.verify_reset_password_token_query(token),
         {%User{} = user, token} <- Repo.one(query),
         true <- UserToken.token_still_valid?(:password_reset, token) do
      user
    else
      _ -> nil
    end
  end

  @doc """
  Resets the user password, and signs the account out everywhere by deleting
  all its tokens, API tokens included, and closing the pages and consoles
  already open with them.

  The reset link was mailed to the account's address, so following it proves
  the user can read mail sent there, and confirms the account if it wasn't
  already.

  ## Examples

      iex> reset_user_password(user, %{password: "new long password", password_confirmation: "new long password"})
      {:ok, %User{}}

      iex> reset_user_password(user, %{password: "valid", password_confirmation: "not the same"})
      {:error, %Ecto.Changeset{}}

  """
  def reset_user_password(user, attrs) do
    tokens = select(UserToken.by_user_and_contexts_query(user, :all), [t], %{context: t.context, token: t.token})

    Ecto.Multi.new()
    |> Ecto.Multi.update(:user, user |> User.password_changeset(attrs) |> User.prove_email())
    |> Ecto.Multi.delete_all(:tokens, tokens)
    |> Repo.transact()
    |> case do
      {:ok, %{user: user, tokens: {_count, deleted}}} ->
        disconnect_sockets(user, deleted)
        _ = UserNotifier.deliver_reset_password_confirmation(user)

        {:ok, user}

      {:error, :user, changeset, _} ->
        {:error, changeset}
    end
  end

  # Pages and consoles opened before the reset stay open on the deleted tokens
  # until their sockets reconnect, so they are closed now. A session's sockets
  # share its `live_socket_id`. API sockets are known by the user alone
  # (`NervesHubWeb.APISocket.id/1`), which is right here, as the reset revokes
  # every one of the user's API tokens.
  defp disconnect_sockets(user, deleted_tokens) do
    for %{context: "session", token: token} <- deleted_tokens do
      disconnect_socket(UserToken.live_socket_id(token))
    end

    disconnect_socket("api_socket:#{user.id}")
  end

  @doc """
  Signs `user` out of every browser session but the one holding `keep_token`
  (all of them when it is `nil`), and closes the pages and consoles those
  sessions have open. API tokens are left alone.
  """
  @spec delete_other_user_session_tokens(User.t(), binary() | nil) :: :ok
  def delete_other_user_session_tokens(%User{} = user, keep_token) do
    query = UserToken.by_user_and_contexts_query(user, ["session"])
    query = if is_binary(keep_token), do: where(query, [t], t.token != ^keep_token), else: query

    {_count, deleted} = Repo.delete_all(select(query, [t], t.token))

    for token <- deleted, do: disconnect_socket(UserToken.live_socket_id(token))

    :ok
  end

  defp disconnect_socket(socket_id) do
    :ok = ChannelServer.broadcast(NervesHub.PubSub, socket_id, "disconnect", %{})
  end

  @doc """
  Confirms the CLI login `token` for `user`, minting the API token the CLI
  collects next time it polls.

  Confirming a login `user` already confirmed is `:ok` and mints nothing more.
  One somebody else confirmed is `{:error, :already_verified}`.

  The login's owner node runs this (see `NervesHub.CLISessionCache.get_and_update/2`),
  so a Confirm submitted twice and split across two web nodes still mints one
  token.
  """
  @spec verify_cli_session_token(User.t(), String.t()) :: :ok | {:error, :already_verified | :not_found}
  def verify_cli_session_token(%User{id: user_id}, token) do
    CLISessionCache.get_and_update(token, {__MODULE__, :confirm_cli_session, [user_id]})
  end

  # The operations below run in the owner's CLISessionCache process, which may
  # be on another node, and possibly one on a different build during a deploy.
  # They are public so the cache can call them by name, and take plain data.

  @doc false
  def confirm_cli_session({:ok, %{status: :waiting} = cli_session}, user_id) do
    # Building the token only reads the user's id.
    user_token = create_user_api_token(%User{id: user_id}, cli_session.note)

    {:ok, {:put, %{cli_session | status: :ready, user_id: user_id, user_token: user_token}}}
  end

  def confirm_cli_session({:ok, %{status: status, user_id: user_id}}, user_id) when status in [:ready, :collected],
    do: {:ok, :noop}

  def confirm_cli_session({:ok, %{status: status}}, _user_id) when status in [:ready, :collected],
    do: {{:error, :already_verified}, :noop}

  def confirm_cli_session(_current, _user_id), do: {{:error, :not_found}, :noop}

  @cli_code_range 10_000_000..99_999_999

  # The note becomes the API token's note when the login is confirmed, so it has
  # to fit that column: UTF-8, and no more than 255 characters. Postgres can't
  # store a NUL either.
  @cli_note_max_length 255

  # It is also shown, as the CLI wrote it, to whoever confirms the login. Control
  # and formatting characters, such as the ones that reverse the direction of
  # text, could make it read as something it isn't there.
  @cli_note_unprintable ~r/[\p{Cc}\p{Cf}]/u

  @doc """
  Starts a CLI login, which waits five minutes for someone signed in to the web
  to confirm it.

  The CLI polls with the session's token and shows its user the confirmation
  code, which they type in on the web to find the login. The web never sees the
  token. `requested_from` is the address the CLI's request came from, shown to
  whoever confirms the login.

  `note` labels the API token the login ends with. A note that isn't a string,
  is longer than 255 characters, or holds control or formatting characters is
  refused before anything is stored.
  """
  @spec generate_cli_session_token(term(), String.t() | nil) ::
          {:ok, UserCLISession.t()} | {:error, :invalid_note | :invalid_request}
  def generate_cli_session_token(note, requested_from \\ nil) do
    if valid_cli_note?(note) do
      start_cli_session(note, requested_from)
    else
      {:error, :invalid_note}
    end
  end

  defp valid_cli_note?(nil), do: true

  # A character is at most four bytes, so a longer note is refused unread.
  defp valid_cli_note?(note) when is_binary(note) and byte_size(note) <= @cli_note_max_length * 4 do
    String.valid?(note) and length(String.codepoints(note)) <= @cli_note_max_length and
      not String.match?(note, @cli_note_unprintable)
  end

  defp valid_cli_note?(_note), do: false

  defp start_cli_session(note, requested_from) do
    token = Ecto.UUID.generate()
    now = DateTime.utc_now()

    cli_session = %UserCLISession{
      token: token,
      status: :waiting,
      requested_at: DateTime.to_unix(now),
      requested_from: requested_from,
      expires_at: now |> DateTime.add(5, :minute) |> DateTime.to_unix(),
      confirmation_code: unused_cli_confirmation_code(),
      note: note
    }

    CLISessionCache.get_and_update(token, {__MODULE__, :store_new_cli_session, [cli_session]})
  end

  @doc false
  def store_new_cli_session(:error, cli_session), do: {{:ok, cli_session}, {:put, cli_session}}
  def store_new_cli_session({:ok, _existing}, _cli_session), do: {{:error, :invalid_request}, :noop}

  # Typed in by hand to find the login, so it has to be unpredictable, and
  # unique among the logins still waiting. Eight digits, because the CLIs already
  # out there read it as an integer.
  defp unused_cli_confirmation_code() do
    random = :binary.decode_unsigned(:crypto.strong_rand_bytes(8))
    code = @cli_code_range.first + rem(random, Range.size(@cli_code_range))

    case CLISessionCache.with_confirmation_code(code) do
      [] -> code
      _in_use -> unused_cli_confirmation_code()
    end
  end

  @doc """
  The CLI login that `code` was shown for, if `user` may confirm it.

  That is a login still waiting for confirmation, or one `user` already
  confirmed, so that confirming twice isn't an error. Spaces and dashes in the
  code are ignored. A code shared by two logins finds neither, since there's no
  telling which one the person typing it started.
  """
  @spec find_cli_session_by_code(User.t(), term()) :: {:ok, UserCLISession.t()} | {:error, :not_found}
  def find_cli_session_by_code(%User{id: user_id}, code) when is_binary(code) do
    with {:ok, code} <- parse_cli_confirmation_code(code),
         [cli_session] <- CLISessionCache.with_confirmation_code(code),
         %{status: status, user_id: confirmed_by} when status == :waiting or confirmed_by == user_id <-
           cli_session do
      {:ok, cli_session}
    else
      _ -> {:error, :not_found}
    end
  end

  # The code comes straight from the form, which can send a list or a map.
  def find_cli_session_by_code(%User{}, _code), do: {:error, :not_found}

  defp parse_cli_confirmation_code(code) do
    code
    |> String.replace(~r/[\s-]/u, "")
    |> Integer.parse()
    |> case do
      {code, ""} when code in @cli_code_range -> {:ok, code}
      _ -> :error
    end
  end

  @doc """
  Polls the CLI login `token`, handing its API token to the first poll after
  someone confirms it.

  A `:waiting` login comes back as it is. A `:ready` one comes back with its API
  token, and is stored on every web node as `:collected` with the token dropped,
  so later polls, whoever makes them, find `:collected` and no token. An expired
  login isn't found at all.

  Every poll is answered by the login's owner node (see
  `NervesHub.CLISessionCache.get_and_update/2`), so the token goes out once,
  whichever node each poll reaches. A CLI that missed the response carrying the
  token has to start another login. The token it missed stays on the account,
  under the login's note, until the user revokes it.
  """
  @spec check_cli_session_ready(String.t()) :: {:ok, UserCLISession.t()} | {:error, :not_found}
  def check_cli_session_ready(token) do
    CLISessionCache.get_and_update(token, {__MODULE__, :collect_cli_session, []})
  end

  @doc false
  def collect_cli_session(current) do
    now = DateTime.to_unix(DateTime.utc_now())

    case current do
      # The cache only clears expired logins once a minute.
      {:ok, %{expires_at: expires_at}} when expires_at < now ->
        {{:error, :not_found}, :noop}

      {:ok, %{status: :ready} = cli_session} ->
        {{:ok, cli_session}, {:put, %{cli_session | status: :collected, user_token: nil}}}

      {:ok, %{status: status} = cli_session} when status in [:waiting, :collected] ->
        {{:ok, cli_session}, :noop}

      _ ->
        {{:error, :not_found}, :noop}
    end
  end
end
