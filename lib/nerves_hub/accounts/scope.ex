defmodule NervesHub.Accounts.Scope do
  @moduledoc """
  Who is acting and where: the signed in user or the product API key, and the
  org and product a request is about, with the role and permissions held there.

  `pending_invites` is how many invitations are waiting on the user, which the
  web UI counts as each page mounts (`NervesHubWeb.Mounts.PendingInvites`) for
  the dot on their avatar. It's 0 everywhere else.
  """

  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.OrgRole
  alias NervesHub.Accounts.Permissions
  alias NervesHub.Accounts.User
  alias NervesHub.Products.ApiKey
  alias NervesHub.Products.Product

  defstruct api_key: nil,
            org: nil,
            pending_invites: 0,
            permissions: MapSet.new(),
            product: nil,
            role: nil,
            user: nil

  @type t :: %__MODULE__{
          api_key: ApiKey.t() | nil,
          org: Org.t() | nil,
          pending_invites: non_neg_integer(),
          permissions: MapSet.t(Permissions.permission()),
          product: Product.t() | nil,
          role: Permissions.built_in_role() | OrgRole.t() | nil,
          user: User.t() | nil
        }

  def for_user(%User{} = user) do
    %__MODULE__{user: user}
  end

  def for_user(nil), do: nil

  @doc """
  The scope of a request made with a product API key.

  Everything in it comes from the key: its product, that product's
  organization, and the role the key holds, with no user. A key whose custom
  role has since been deleted holds no role, and so no permissions.
  """
  @spec for_api_key(ApiKey.t()) :: t()
  def for_api_key(%ApiKey{product: %Product{org: %Org{} = org} = product} = api_key) do
    %__MODULE__{api_key: api_key, org: org, product: product}
    |> put_role(ApiKey.assigned_role(api_key))
  end

  @doc """
  Who is acting: the API key when the request came with one, otherwise the
  user.

  This is what the audit log records; see `NervesHub.AuditLogs.actor_name/1`.
  """
  @spec actor(t()) :: User.t() | ApiKey.t() | nil
  def actor(%__MODULE__{api_key: %ApiKey{} = api_key}), do: api_key
  def actor(%__MODULE__{user: user}), do: user

  def put_org(%__MODULE__{} = scope, %Org{} = org) do
    %{scope | org: org}
  end

  @doc """
  Sets the user's role in the scope's org, and the permissions it grants.

  Takes a built-in role or a custom `NervesHub.Accounts.OrgRole`, as
  `NervesHub.Accounts.OrgUser.assigned_role/1` returns them.
  """
  def put_role(%__MODULE__{} = scope, role) when is_atom(role) or is_struct(role, OrgRole) do
    %{scope | role: role, permissions: Permissions.for_role(role)}
  end

  def put_product(%__MODULE__{} = scope, %Product{} = product) do
    %{scope | product: product}
  end

  @doc """
  Whether the user sees only some of the org's devices: their custom role is
  limited to tagged devices, or they have no role that could say otherwise.

  Pages and endpoints built from all of a product's devices, like Insights or a
  deployment group, are closed to them. Which devices they do see is decided
  in the database; see `NervesHub.Devices.Visibility`.
  """
  @spec devices_limited?(t()) :: boolean()
  def devices_limited?(%__MODULE__{role: role}) when role in [:admin, :manage, :view], do: false
  def devices_limited?(%__MODULE__{role: %OrgRole{} = role}), do: OrgRole.limited_to_tags?(role)
  def devices_limited?(%__MODULE__{}), do: true
end
