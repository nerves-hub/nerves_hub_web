defmodule NervesHub.Accounts.User do
  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query

  alias __MODULE__
  alias Ecto.Changeset
  alias NervesHub.Accounts.EmailAddress
  alias NervesHub.Accounts.OrgUser
  alias NervesHub.Accounts.User.DisplayPreferences
  alias NervesHub.Accounts.UserToken
  alias NervesHub.Repo

  @type t :: %__MODULE__{}

  @password_min_length 8

  @required_params [:name, :email]

  schema "users" do
    has_many(:user_tokens, UserToken)

    has_many(:org_users, OrgUser, where: [deleted_at: nil])
    has_many(:orgs, through: [:org_users, :org], where: [deleted_at: nil])

    # The username column has been repurposed as a name field
    field(:name, :string, source: :username)
    field(:email, :string)
    field(:password, :string, virtual: true, redact: true)
    field(:password_confirmation, :string, virtual: true, redact: true)
    field(:password_hash, :string, redact: true)

    field(:profile_picture_url, :string)

    field(:google_id, :string)
    field(:google_hd, :string)
    field(:google_last_synced_at, :naive_datetime)

    field(:confirmed_at, :naive_datetime)

    # When the user last proved they read mail sent to the account's current
    # address (`prove_email/1`). `confirmed_at` isn't that proof: every account
    # that existed when it was added got one, and until email changes needed
    # confirming an address could be moved onto an account without one. So
    # whatever trusts the address without a link emailed to it, as the Account
    # page's invitations do, checks this. Anything that changes the email
    # without that proof has to clear it.
    field(:email_verified_at, :naive_datetime)

    field(:deleted_at, :utc_datetime)

    # TODO: look into removing :password
    field(:current_password, :string, virtual: true, redact: true)

    # Platform authentication for routes like the Oban dashboard
    field(:server_role, Ecto.Enum, values: [:admin, :view])

    embeds_one :display_preferences, DisplayPreferences, on_replace: :update

    timestamps()
  end

  defp changeset(%User{} = user, params, opts \\ []) do
    user
    |> cast(params, [:name, :email, :password])
    |> maybe_hash_password(opts)
    |> password_validations()
    |> update_change(:name, &trim/1)
    |> validate_format(:name, ~r/^[a-zA-Z\'\- ]+$/, message: "has invalid character(s)")
    |> validate_email(opts)
    |> validate_required(@required_params)
  end

  def registration_changeset(user, attrs, opts \\ []) do
    user
    |> cast(attrs, [:name, :email, :password])
    |> validate_name(opts)
    |> validate_email(opts)
    |> validate_password(opts)
  end

  def oauth_changeset(%User{} = user, %Ueberauth.Auth{info: info} = auth, opts \\ []) do
    oauth_attrs = [:name, :email, :profile_picture_url, :google_id, :google_hd]

    attrs = %{
      name: info.name,
      email: info.email,
      profile_picture_url: info.image,
      google_id: auth.uid,
      google_hd: auth.extra.raw_info.user["hd"]
    }

    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    user
    |> cast(attrs, oauth_attrs)
    |> validate_name(opts)
    |> validate_email(opts)
    |> validate_required([:google_id])
    |> unique_constraint(:google_id)
    |> put_change(:google_last_synced_at, now)
    |> prove_email()
  end

  def update_selected_default_columns_changeset(user, column_set, selected_columns) do
    display_preferences_changeset(user, %{column_set => selected_columns})
  end

  def display_preferences_changeset(user, attrs) do
    user
    |> cast(%{display_preferences: attrs}, [])
    |> cast_embed(:display_preferences, required: true)
  end

  @doc """
  Records that the user has proved they read mail sent to the address in
  `changeset`, setting `email_verified_at`, and `confirmed_at` if it isn't set.

  Only for changes that prove it, which tie whoever reads the address's mail
  to whoever holds the account: a link emailed to the address that is followed
  in a browser signed in to the account (or soon signed in to it), or that
  sets the account's password, or Google vouching for the address.
  """
  @spec prove_email(Changeset.t()) :: Changeset.t()
  def prove_email(changeset) do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    changeset
    |> put_change(:email_verified_at, now)
    |> maybe_add_confirmed_at(now)
  end

  defp maybe_add_confirmed_at(%{data: %{confirmed_at: nil}} = changeset, now),
    do: put_change(changeset, :confirmed_at, now)

  defp maybe_add_confirmed_at(changeset, _now), do: changeset

  defp validate_name(changeset, _opts) do
    changeset
    |> update_change(:name, &trim/1)
    |> validate_required([:name])
    |> validate_length(:name, min: 2, max: 100)
    |> validate_format(:name, ~r/^[^<>\/\\@:;{}\[\]|_=+*#\d]+$/u, message: "has invalid character(s)")
    |> validate_no_url(:name)
  end

  # Bots register accounts with web addresses in the name field, eg. "Buy now
  # at example.com". The character check above blocks most of them (slashes,
  # colons, digits), this catches the bare `something.tld` variants.
  @url_regex ~r/(\bhttps?\b|\bwww\b|[[:alnum:]-]+\.(com|net|org|io|ru|cn|xyz|info|biz|top|shop|site|online|club|link|live|store))/iu

  defp validate_no_url(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      if Regex.match?(@url_regex, value) do
        [{field, "cannot contain a web address"}]
      else
        []
      end
    end)
  end

  defp validate_email(changeset, _opts) do
    changeset
    |> validate_required([:email])
    |> validate_format(:email, ~r/^[^\s]+@[^\s]+$/, message: "must have the @ sign and no spaces")
    |> EmailAddress.validate(:email)
    |> validate_length(:email, max: 160)
    |> unique_constraint(:email)
  end

  defp validate_password(changeset, opts) do
    changeset
    |> validate_required([:password])
    |> validate_length(:password, min: 12, max: 72)
    # Examples of additional password validation:
    # |> validate_format(:password, ~r/[a-z]/, message: "at least one lower case character")
    # |> validate_format(:password, ~r/[A-Z]/, message: "at least one upper case character")
    # |> validate_format(:password, ~r/[!?@#$%^&*_0-9]/, message: "at least one digit or punctuation character")
    |> maybe_hash_password(opts)
  end

  defp maybe_hash_password(changeset, opts) do
    hash_password? = Keyword.get(opts, :hash_password, true)
    password = get_change(changeset, :password)

    if hash_password? && password && changeset.valid? do
      changeset
      # If using Bcrypt, then further validate it is at most 72 bytes long
      |> validate_length(:password, max: 72, count: :bytes)
      # Hashing could be done with `Ecto.Changeset.prepare_changes/2`, but that
      # would keep the database transaction open longer and hurt performance.
      |> put_change(:password_hash, Bcrypt.hash_pwd_salt(password))
      |> delete_change(:password)
    else
      changeset
    end
  end

  def creation_changeset(%User{} = user, params) do
    changeset(user, params)
    |> validate_required([:password, :password_hash])
  end

  @doc """
  A User changeset for changing the password.

  ## Options

    * `:hash_password` - Hashes the password so it can be stored securely
      in the database and ensures the password field is cleared to prevent
      leaks in the logs. If password hashing is not needed and clearing the
      password field is not desired (like when using this changeset for
      validations on a LiveView form), this option can be set to `false`.
      Defaults to `true`.
  """
  def password_changeset(user, attrs, opts \\ []) do
    user
    |> cast(attrs, [:password])
    |> validate_confirmation(:password, message: "does not match password")
    |> validate_password(opts)
  end

  @doc """
  Validates the current password otherwise adds an error to the changeset.
  """
  def validate_current_password(changeset, password) do
    changeset = cast(changeset, %{current_password: password}, [:current_password])

    if valid_password?(changeset.data, password) do
      changeset
    else
      add_error(changeset, :current_password, "is not correct")
    end
  end

  # Name and email only. Passwords change through `password_changeset/2`, which
  # checks the current password and the length and sends the notification email.
  #
  # An account that signs in with Google takes its email from Google on every
  # Google sign-in (`oauth_changeset/3`), so with `email_follows_google: true`
  # (`NervesHub.Accounts.email_follows_google?/1`) it can't be changed here.
  def update_changeset(%User{} = user, params, opts \\ []) do
    user
    |> changeset(Map.drop(params, ["password", :password]))
    |> email_follows_google(Keyword.get(opts, :email_follows_google, false))
    |> email_password_update_valid?(user, params)
  end

  defp email_follows_google(changeset, follows?) do
    if follows? and Map.has_key?(changeset.changes, :email) do
      changeset
      |> delete_change(:email)
      |> add_error(:email, "follows your Google account, so it changes there")
    else
      changeset
    end
  end

  @doc """
  Removes the password from an account that signs in with Google, so Google is
  the only way in. `NervesHub.Accounts.remove_password/2` checks Google sign-in
  is still possible first.
  """
  def remove_password_changeset(%User{} = user) do
    change(user, password_hash: nil)
  end

  @doc """
  Unlinks the account's Google account, so it signs in with its password only.
  `NervesHub.Accounts.disconnect_google/2` checks it has one first.
  """
  def disconnect_google_changeset(%User{} = user) do
    change(user, google_id: nil, google_hd: nil, google_last_synced_at: nil)
  end

  @doc """
  Confirms the account by setting `confirmed_at`.
  """
  def confirm_changeset(user) do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
    change(user, confirmed_at: now)
  end

  @doc """
  Checks the new address in an `update_changeset/2`, before it's emailed a
  confirmation link: its format, and that no other account has it. Checking
  here rather than when the link is followed saves mailing an address that
  couldn't be used.
  """
  def validate_new_email(changeset) do
    changeset
    |> validate_email([])
    |> unsafe_validate_unique(:email, Repo, query: Repo.exclude_deleted(User))
  end

  @doc """
  Changes the email to an address whose confirmation link the user has
  followed, which proves it and also confirms the account if it wasn't already.
  """
  def email_changeset(%User{} = user, email) do
    user
    |> cast(%{email: email}, [:email])
    |> validate_email([])
    |> prove_email()
  end

  @doc """
  Verifies the password.

  If there is no user or the user doesn't have a password, we call
  `Bcrypt.no_user_verify/0` to avoid timing attacks.
  """
  def valid_password?(%__MODULE__{password_hash: hashed_password}, password)
      when is_binary(hashed_password) and byte_size(password) > 0 do
    Bcrypt.verify_pass(password, hashed_password)
  end

  def valid_password?(_, _) do
    Bcrypt.no_user_verify()
  end

  def with_all_orgs(%User{} = u) do
    Repo.preload(u, :orgs)
  end

  def with_all_orgs(user_query) do
    preload(user_query, :orgs)
  end

  def with_org_keys(%User{} = u) do
    Repo.preload(u, orgs: [:org_keys])
  end

  def with_org_keys(user_query) do
    preload(user_query, orgs: [:org_keys])
  end

  def role_or_higher(:view), do: [:view, :manage, :admin]
  def role_or_higher(:manage), do: [:manage, :admin]
  def role_or_higher(:admin), do: [:admin]

  defp password_validations(%Changeset{} = changeset) do
    changeset
    |> validate_length(
      :password,
      min: @password_min_length,
      message: "should be at least %{count} characters"
    )
  end

  defp email_password_update_valid?(%Changeset{changes: changes} = changeset, %User{} = user, %{
         "current_password" => curr_pass
       })
       when curr_pass != "" do
    case Map.has_key?(changes, :email) or Map.has_key?(changes, :password) do
      true ->
        if valid_password?(user, curr_pass) do
          changeset
        else
          changeset
          |> add_error(:current_password, "Current password is incorrect.")
        end

      false ->
        changeset
    end
  end

  defp email_password_update_valid?(%Changeset{changes: %{email: _}} = changeset, _, _) do
    changeset
    |> add_error(
      :current_password,
      "You must confirm your current password in order to change your password."
    )
  end

  defp email_password_update_valid?(%Changeset{} = changeset, _, _), do: changeset

  @doc """
  The time length that a password reset token is valid.
  A keyword list with :minutes, :hours, etc.
  """
  def password_reset_window() do
    [hours: 8]
  end

  defp trim(string) when is_binary(string) do
    string
    |> String.split(" ", trim: true)
    |> Enum.join(" ")
  end

  defp trim(string), do: string
end
