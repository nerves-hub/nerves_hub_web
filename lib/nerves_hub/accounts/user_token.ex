defmodule NervesHub.Accounts.UserToken do
  use Ecto.Schema

  import Ecto.Query

  alias NervesHub.Accounts.User
  alias NervesHub.Accounts.UserToken
  alias NervesHub.Utils.Base62

  @rand_size 32
  @hash_algorithm :sha512

  @confirm_validity_in_days 1
  @change_email_validity_in_days 1
  @verify_email_validity_in_days 1
  @password_reset_validity_in_days 1
  @session_validity_in_days 60

  @type t :: %__MODULE__{}

  schema "user_tokens" do
    belongs_to(:user, User)

    field(:token, :binary)
    field(:context, :string)
    field(:note, :string)

    field(:last_used, :utc_datetime)

    # The new address a change of email token was mailed to
    field(:sent_to, :string)

    # This is needed to keep the old token format working.
    # Safe to remove once we only support the new format.
    field(:old_token, :string)

    timestamps()
  end

  @doc """
  How long a password reset link works, in hours, for the pages that say so.
  """
  def password_reset_validity_in_hours(), do: @password_reset_validity_in_days * 24

  @doc """
  Generates a token that will be stored in a signed place,
  such as session or cookie. As they are signed, those
  tokens do not need to be hashed.

  The reason why we store session tokens in the database, even
  though Phoenix already provides a session cookie, is because
  Phoenix' default session cookies are not persisted, they are
  simply signed and potentially encrypted. This means they are
  valid indefinitely, unless you change the signing/encryption
  salt.

  Therefore, storing them allows individual user
  sessions to be expired.
  """
  def build_session_token(user, note) do
    token = :crypto.strong_rand_bytes(@rand_size)
    {token, %__MODULE__{token: token, context: "session", user_id: user.id, note: trim(note)}}
  end

  @doc """
  The id of every socket opened with a session token: the session's
  `live_socket_id`. Broadcasting `"disconnect"` to it closes them all.
  """
  @spec live_socket_id(binary()) :: String.t()
  def live_socket_id(token), do: "users_sessions:#{Base.url_encode64(token)}"

  @doc """
  Builds a token and its hash to be used in instances where a tokens storage is not
  guaranteed to be secure.

  For example, the non-hashed token can be sent to the user's email while the
  hashed part is stored in the database. The original token cannot be reconstructed,
  which means anyone with read-only access to the database cannot directly use
  the token in the application to gain access.
  """
  def build_hashed_token(user, context, note) do
    token = base62_safe_token()
    crc = :erlang.crc32(token)

    hashed_token = :crypto.hash(@hash_algorithm, token)

    friendly_token = "nhu_" <> Base62.encode(<<token::binary, crc::32>>)

    {friendly_token,
     %__MODULE__{
       token: hashed_token,
       context: context,
       note: trim(note),
       user_id: user.id
     }}
  end

  defp base62_safe_token() do
    case :crypto.strong_rand_bytes(@rand_size) do
      # Base62 is an integer based calculation and cannot
      # deal with leading null bytes since they are ignored
      # so we generate another one to avoid that problem
      <<0, _::binary>> -> base62_safe_token()
      token -> token
    end
  end

  @doc """
  Checks if the token is valid and returns its underlying lookup query.

  The query returns the User found by the token, if any.

  The token is valid if it matches the value in the database and it has
  not expired (after @session_validity_in_days).
  """
  def verify_session_token_query(token) do
    query =
      from(token in by_token_and_context_query(token, "session"),
        join: user in assoc(token, :user),
        where: token.inserted_at > ago(@session_validity_in_days, "day"),
        where: is_nil(user.deleted_at),
        select: user
      )

    {:ok, query}
  end

  @doc """
  Checks if the token is valid and returns its underlying lookup query.

  The query returns a tuple of User and UserToken `{user, user_token}`
  """
  @spec verify_api_token_query(String.t()) ::
          {:ok, Ecto.Query.t()} | {:error, :invalid_crc | :crc_mismatch}
  # TODO: This first match is the V1 token that will need to be removed when deprecated
  def verify_api_token_query(<<"nhu_", hmac::30-bytes, crc_str::6-bytes>> = token) do
    with {:ok, crc_bin} <- Base62.decode(crc_str),
         crc = :crypto.bytes_to_integer(crc_bin),
         :ok <- assert_crc(hmac, crc) do
      query =
        from(ut in __MODULE__,
          join: user in assoc(ut, :user),
          where: is_nil(user.deleted_at),
          where: ut.context == "api",
          where: ut.old_token == ^token,
          select: {user, ut}
        )

      {:ok, query}
    else
      {:error, _} -> {:error, :invalid_token}
      err -> {:error, err}
    end
  end

  def verify_api_token_query(token) do
    verify_token_query(token, "api")
  end

  @doc """
  Checks if the token is valid and returns its underlying lookup query.

  The query returns the user found by the token, if any.

  The given token is valid if it matches its hashed counterpart in the
  database. This function also checks if the token is being used within a
  certain period.

  The default contexts supported by this function are either
  "confirm", for account confirmation emails, and "reset_password",
  for resetting the password.
  """
  def verify_account_confirmation_token_query(token) do
    verify_token_query(token, "confirm")
  end

  @doc """
  Checks if the token is valid and returns its underlying lookup query.

  The query returns the user found by the token, if any.

  The given token is valid if it matches its hashed counterpart in the
  database. This function also checks if the token is being used within a
  certain period.

  The default contexts supported by this function are either
  "confirm", for account confirmation emails, and "reset_password",
  for resetting the password.
  """
  def verify_reset_password_token_query(token) do
    verify_token_query(token, "reset_password")
  end

  @doc """
  Checks a change of email token, and returns its lookup query.

  The query returns a tuple of User and UserToken `{user, user_token}`. The
  token's `sent_to` is the new address, and `context` is `"change:"` followed by
  the email the account had when the change was asked for.
  """
  def verify_change_email_token_query(token, "change:" <> _ = context) do
    verify_token_query(token, context)
  end

  @doc """
  Checks an email verification token, and returns its lookup query.

  The query returns a tuple of User and UserToken `{user, user_token}`. The
  token's `context` is `"verify_email:"` followed by the address it was mailed
  to, so changing the email leaves the link unusable.
  """
  def verify_email_verification_token_query(token, "verify_email:" <> _ = context) do
    verify_token_query(token, context)
  end

  defp verify_token_query(<<"nhu_", token_with_crc::binary>>, context) do
    with {:ok, <<token::32-bytes, crc::32>>} <- Base62.decode(token_with_crc),
         :ok <- assert_crc(token, crc) do
      hashed_token = :crypto.hash(@hash_algorithm, token)

      query =
        from(ut in by_token_and_context_query(hashed_token, context),
          join: user in assoc(ut, :user),
          where: is_nil(user.deleted_at),
          select: {user, ut}
        )

      {:ok, query}
    else
      {:error, _} -> {:error, :invalid_token}
      err -> {:error, err}
    end
  end

  defp verify_token_query(_, _), do: {:error, :invalid_token}

  @spec token_still_valid?(atom() | pos_integer(), UserToken.t()) :: boolean
  def token_still_valid?(type_or_validity_in_days, token)

  def token_still_valid?(:confirm, token) do
    token_still_valid?(@confirm_validity_in_days, token)
  end

  def token_still_valid?(:change_email, token) do
    token_still_valid?(@change_email_validity_in_days, token)
  end

  def token_still_valid?(:verify_email, token) do
    token_still_valid?(@verify_email_validity_in_days, token)
  end

  def token_still_valid?(:password_reset, token) do
    token_still_valid?(@password_reset_validity_in_days, token)
  end

  def token_still_valid?(validity_in_days, token) do
    valid_until = NaiveDateTime.add(token.inserted_at, validity_in_days, :day)

    NaiveDateTime.before?(NaiveDateTime.utc_now(), valid_until)
  end

  defp assert_crc(token, crc) do
    if :erlang.crc32(token) == crc do
      :ok
    else
      :crc_mismatch
    end
  end

  @doc """
  Returns the token struct for the given token value and context.
  """
  def by_token_and_context_query(token, context) do
    from(__MODULE__, where: [token: ^token, context: ^context])
  end

  @doc """
  Gets all tokens for the given user for the given contexts.
  """
  def by_user_and_contexts_query(user, :all) do
    from(t in __MODULE__, where: t.user_id == ^user.id)
  end

  def by_user_and_contexts_query(user, [_ | _] = contexts) do
    from(t in __MODULE__, where: t.user_id == ^user.id and t.context in ^contexts)
  end

  defp trim(string) when is_binary(string) do
    string
    |> String.split(" ", trim: true)
    |> Enum.join(" ")
  end

  defp trim(string), do: string
end
