defmodule NervesHub.DeviceLink.SharedSecretToken do
  @moduledoc """
  Verifies the `x-nh-signature` token a device signs with its shared secret,
  and reads the device identifier out of it.

  The token is a `Plug.Crypto` token, and devices keep producing it with
  `Plug.Crypto.sign/4` or a reimplementation of it:

      key     = PBKDF2(secret, salt, iterations, key_length, digest)
      payload = term_to_binary({identifier, signed_at_ms, max_age})
      token   = "SFMyNTY." <> b64url(payload) <> "." <> b64url(HMAC(key, ...))

  `Plug.Crypto.verify/4` is not used to read it. After checking the HMAC it
  hands the payload to `:erlang.binary_to_term/1`, which builds whatever term
  the bytes describe: structs, maps, and atoms that did not exist before. That
  is only sound when whoever holds the key is trusted, and here the key is a
  device's or a product's shared secret. It sits in firmware, and anyone who
  can create a product can mint one. So a valid signature says who signed the
  payload, and nothing about what it holds.

  The payload has one shape, so this reads that shape straight from the bytes
  and refuses everything else. No term is built from it and no atom is
  created.
  """

  alias Plug.Crypto.KeyGenerator
  alias Plug.Crypto.MessageVerifier

  @typedoc """
  Why a token was refused.

  - `:malformed_token` - not a signed token at all: not three parts, an unknown
    signature algorithm, or bad base64.
  - `:signature_mismatch` - signed with another secret, or over other headers
    than the ones sent.
  - `:invalid_payload` - signed correctly, but doesn't hold a string identifier
    and two integers.
  - `:expired` and `:signed_in_future` - signed correctly, but too long ago or
    too far ahead. These come with who signed it, and how many seconds its
    signing time is from ours: negative when it's behind.
  """
  @type reason() ::
          :malformed_token
          | :signature_mismatch
          | :invalid_payload
          | {:expired | :signed_in_future, %{identifier: String.t(), clock_offset_seconds: integer()}}

  @doc """
  Verify `token` and return the identifier it was signed for.

  Takes the options `Plug.Crypto.verify/4` did: `:key_iterations`,
  `:key_length`, `:key_digest` and `:max_age`, in seconds. The age the token
  asks for itself is ignored. No derived key is cached.

  Also takes `:max_ahead`, how many seconds in the future a token may be
  signed, 0 unless given. One signed further ahead is refused as
  `:signed_in_future`. A token signed ahead stays valid until `:max_age` after
  the time it was signed for, so for up to `:max_ahead` longer than others.

  Raises `ArgumentError` for a key derivation `Plug.Crypto` does not support,
  as `Plug.Crypto.verify/4` did.
  """
  @spec verify(binary(), binary(), binary(), keyword()) ::
          {:ok, String.t()} | {:error, reason()}
  def verify(secret, salt, token, opts) when is_binary(secret) and is_binary(salt) and is_binary(token) do
    # Not cached. `Plug.Crypto` keeps derived keys in an ETS table keyed on the
    # salt and never evicts, and this salt carries the signing time, so no two
    # connections share one: every connect would leave a row behind for the
    # life of the node. A production device node held 150,917 of them (41.5MB
    # of ETS, plus the salts in binary memory) after 12 days.
    key =
      KeyGenerator.generate(secret, salt,
        iterations: Keyword.get(opts, :key_iterations, 1000),
        length: Keyword.get(opts, :key_length, 32),
        digest: Keyword.get(opts, :key_digest, :sha256),
        cache: nil
      )

    with {:ok, payload} <- verify_signature(token, key),
         {:ok, identifier, signed_at_ms} <- parse(payload) do
      now = System.os_time(:millisecond)

      case check_age(signed_at_ms, now, Keyword.fetch!(opts, :max_age), Keyword.get(opts, :max_ahead, 0)) do
        :ok ->
          {:ok, identifier}

        {:error, reason} ->
          {:error, {reason, %{identifier: identifier, clock_offset_seconds: div(signed_at_ms - now, 1000)}}}
      end
    end
  end

  def verify(_secret, _salt, _token, _opts), do: {:error, :malformed_token}

  # `MessageVerifier` answers `:error` for a signature that doesn't match and
  # for something that was never a token.
  defp verify_signature(token, key) do
    case MessageVerifier.verify(token, key) do
      {:ok, payload} -> {:ok, payload}
      :error -> {:error, if(well_formed?(token), do: :signature_mismatch, else: :malformed_token)}
    end
  end

  defp well_formed?(token) do
    with [algorithm, payload, signature] when algorithm in ["SFMyNTY", "SFMzODQ", "SFM1MTI"] <-
           :binary.split(token, ".", [:global]),
         {:ok, _} <- Base.url_decode64(payload, padding: false),
         {:ok, _} <- Base.url_decode64(signature, padding: false) do
      true
    else
      _ -> false
    end
  end

  # `{identifier, signed_at_ms, max_age}` in the external term format: the
  # version byte, SMALL_TUPLE_EXT with three elements, the identifier as
  # BINARY_EXT, then two integers.
  defp parse(<<131, 104, 3, 109, size::32, identifier::binary-size(size), rest::binary>>) do
    with {:ok, signed_at_ms, rest} <- integer(rest),
         {:ok, _max_age, <<>>} <- integer(rest),
         true <- identifier != "" and String.valid?(identifier) do
      {:ok, identifier, signed_at_ms}
    else
      _ -> {:error, :invalid_payload}
    end
  end

  defp parse(_payload), do: {:error, :invalid_payload}

  # The three ways `term_to_binary/1` writes a non-negative integer that fits
  # in 64 bits, which is what NervesHubLink sends, and what the agent, the
  # ESP32 and the AtomVM clients reproduce. SMALL_BIG_EXT is little-endian,
  # and a millisecond timestamp always needs it.
  defp integer(<<97, value, rest::binary>>), do: {:ok, value, rest}

  defp integer(<<98, value::signed-32, rest::binary>>) when value >= 0, do: {:ok, value, rest}

  defp integer(<<110, size, 0, rest::binary>>) when size <= 8 do
    case rest do
      <<digits::binary-size(^size), rest::binary>> -> {:ok, :binary.decode_unsigned(digits, :little), rest}
      _ -> :error
    end
  end

  defp integer(_bytes), do: :error

  # What `Plug.Crypto` does with a token's age, but for `max_ahead`. That only
  # moves the check for a token from the future: added to `now` it would also
  # expire every token that much sooner.
  defp check_age(_signed_at_ms, _now, max_age, _max_ahead) when max_age <= 0, do: {:error, :expired}

  defp check_age(signed_at_ms, now, max_age, max_ahead) do
    cond do
      signed_at_ms > now + trunc(max_ahead * 1000) -> {:error, :signed_in_future}
      signed_at_ms + trunc(max_age * 1000) < now -> {:error, :expired}
      true -> :ok
    end
  end
end
