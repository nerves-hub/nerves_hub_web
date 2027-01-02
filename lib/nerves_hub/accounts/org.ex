defmodule NervesHub.Accounts.Org do
  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query

  alias __MODULE__
  alias NervesHub.Accounts.OrgKey
  alias NervesHub.Accounts.OrgRole
  alias NervesHub.Accounts.OrgUser
  alias NervesHub.Devices.CACertificate
  alias NervesHub.Devices.Device
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @params [:name]

  # Labels, at least two, without a trailing dot or a wildcard.
  @hostname_format ~r/\A(?!-)[a-z0-9-]{1,63}(?<!-)(\.(?!-)[a-z0-9-]{1,63}(?<!-))+\z/

  @type id :: pos_integer() | nil
  @type t :: %__MODULE__{id: id()}

  @derive {Phoenix.Param, key: :name}
  schema "orgs" do
    has_many(:org_keys, OrgKey)
    has_many(:products, Product, where: [deleted_at: nil])
    has_many(:devices, Device, where: [deleted_at: nil])
    has_many(:ca_certificates, CACertificate)

    has_many(:org_users, OrgUser, where: [deleted_at: nil])
    has_many(:org_roles, OrgRole, where: [deleted_at: nil])
    has_many(:users, through: [:org_users, :user])

    field(:name, :string)
    field(:deleted_at, :utc_datetime)
    field(:audit_log_days_to_keep, :integer)

    # Members without two-factor authentication can't reach the org until they
    # turn it on. See `NervesHub.Accounts.TwoFactor`.
    field(:require_two_factor, :boolean, default: false)

    # Hostnames this org's devices connect to. Several orgs can share one, and only
    # they can connect to it. Not in any changeset an org's own users can reach, or
    # one org could claim another's.
    field(:device_hostnames, {:array, :string}, default: [])

    # What the org's devices may send and keep, in bytes, files a day for each
    # device, and days. Null is unlimited. Like the hostnames, they're for
    # whoever runs the instance and in no changeset the org's own users can
    # reach. See `NervesHub.DeviceFiles`.
    field(:file_size_limit, :integer)
    field(:file_daily_limit, :integer)
    field(:file_storage_limit, :integer)
    field(:file_record_days_to_keep, :integer)

    # The bytes its devices have stored and are sending. Changed only by
    # `NervesHub.DeviceFiles`, and out of date in any copy of this struct.
    field(:file_storage_used, :integer, default: 0)

    embeds_one :settings, __MODULE__.Settings do
      field(:firmware_proxy_url, :string)
    end

    field(:connected_devices_count, :integer, virtual: true, default: 0)
    field(:disconnected_devices_count, :integer, virtual: true, default: 0)

    timestamps()
  end

  def changeset(%Org{} = org, params \\ %{}) do
    org
    |> cast(params, @params)
    |> validate_required(@params)
    |> unique_constraint(:name)
    |> validate_format(:name, ~r/^[A-Za-z0-9-_]+$/)
  end

  @doc """
  Turns the org's two-factor requirement on or off. Only through
  `NervesHub.Accounts.TwoFactor.set_org_requirement/3`, which checks the
  admin making the change has it on themselves.
  """
  def require_two_factor_changeset(%Org{} = org, required) when is_boolean(required) do
    change(org, require_two_factor: required)
  end

  def device_hostnames_changeset(%Org{} = org, hostnames) do
    org
    |> cast(%{device_hostnames: Enum.map(hostnames, &normalize_hostname/1)}, [:device_hostnames])
    |> update_change(:device_hostnames, &Enum.uniq/1)
    |> validate_change(:device_hostnames, fn :device_hostnames, hostnames ->
      for hostname <- hostnames,
          byte_size(hostname) > 253 or not Regex.match?(@hostname_format, hostname) do
        {:device_hostnames, "#{inspect(hostname)} must be a full hostname, with no wildcard"}
      end
    end)
  end

  # What a `bigint` and an `integer` column hold.
  @max_bigint 9_223_372_036_854_775_807
  @max_integer 2_147_483_647

  @doc """
  Sets the org's limits on its devices' files. Only through
  `NervesHub.Accounts.set_org_file_limits/2`.
  """
  def file_limits_changeset(%Org{} = org, attrs) do
    bytes = [greater_than_or_equal_to: 0, less_than_or_equal_to: @max_bigint]

    org
    |> cast(attrs, [:file_size_limit, :file_daily_limit, :file_storage_limit, :file_record_days_to_keep])
    |> validate_number(:file_size_limit, bytes)
    |> validate_number(:file_storage_limit, bytes)
    |> validate_number(:file_daily_limit, greater_than_or_equal_to: 0, less_than_or_equal_to: @max_integer)
    # The daily limit is counted from the records, so they have to last a day.
    |> validate_number(:file_record_days_to_keep,
      greater_than_or_equal_to: 1,
      less_than_or_equal_to: @max_integer
    )
  end

  @doc "DNS names aren't case sensitive, and a client may send a trailing dot."
  @spec normalize_hostname(String.t()) :: String.t()
  def normalize_hostname(hostname) do
    hostname |> String.trim() |> String.trim_trailing(".") |> String.downcase()
  end

  def add_user(struct, params) do
    struct
    |> cast(params, [:role, :org_role_id])
    |> OrgRole.validate_assignment()
    |> unique_constraint(
      :org_users,
      name: "org_users_index",
      message: "is already member"
    )
  end

  def change_user_role(struct, params \\ %{}) do
    struct
    |> cast(params, [:role, :org_role_id])
    |> OrgRole.validate_assignment()
  end

  def creation_changeset(%Org{} = org, params) do
    org
    |> changeset(params)
  end

  def update_changeset(%Org{} = org, params) do
    org
    |> changeset(params)
  end

  def delete_changeset(%Org{} = org) do
    deleted_at = DateTime.truncate(DateTime.utc_now(), :second)

    change(org, deleted_at: deleted_at)
  end

  def with_org_keys(%Org{} = o) do
    o
    |> Repo.preload(:org_keys)
  end

  def with_org_keys(org_query) do
    org_query
    |> preload(:org_keys)
  end
end
