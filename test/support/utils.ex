defmodule NervesHub.Support.Utils do
  @moduledoc false

  alias NervesHub.Accounts.UserToken
  alias NervesHub.Repo
  alias NervesHub.Utils.Base62
  alias Plug.Crypto.KeyGenerator

  @doc """
  A time zone where it's midday now, for a test of something that counts days
  back from today.

  Around midnight, such a test can write its rows on one day and read them on
  the next. In this zone the day is about twelve hours old and has eleven or
  more to go, whatever time the tests run.
  """
  @spec midday_time_zone() :: String.t()
  def midday_time_zone() do
    behind_utc = DateTime.utc_now().hour - 12

    # These names have their sign the other way round: Etc/GMT+3 is three hours
    # behind UTC.
    if behind_utc < 0, do: "Etc/GMT#{behind_utc}", else: "Etc/GMT+#{behind_utc}"
  end

  def create_v1_user_token!(user) do
    secret =
      <<user.name::binary, user.email::binary, DateTime.to_unix(DateTime.utc_now())::32>>

    <<initial::160>> = KeyGenerator.generate(secret, "user-#{user.id}", length: 20)
    <<rand::30-bytes, _::binary>> = Base62.encode(initial) |> String.pad_leading(30, "0")
    crc = :erlang.crc32(rand) |> Base62.encode() |> String.pad_leading(6, "0")
    token = "nhu_#{rand}#{crc}"

    Repo.insert!(%UserToken{
      old_token: token,
      context: "api",
      note: "I love working with binary",
      user_id: user.id
    })
  end

  def nh1_key_secret_headers(auth, identifier, opts \\ []) do
    opts =
      opts
      |> Keyword.put_new(:key_digest, :sha256)
      |> Keyword.put_new(:key_iterations, 1000)
      |> Keyword.put_new(:key_length, 32)
      |> Keyword.put_new(:signed_at, System.system_time(:second))

    alg = "NH1-HMAC-#{opts[:key_digest]}-#{opts[:key_iterations]}-#{opts[:key_length]}"

    salt = """
    NH1:device-socket:shared-secret:connect

    x-nh-alg=#{alg}
    x-nh-key=#{auth.key}
    x-nh-time=#{opts[:signed_at]}
    """

    [
      {"x-nh-alg", alg},
      {"x-nh-key", auth.key},
      {"x-nh-time", to_string(opts[:signed_at])},
      {"x-nh-signature", Plug.Crypto.sign(auth.secret, salt, identifier, opts)}
    ]
  end
end
