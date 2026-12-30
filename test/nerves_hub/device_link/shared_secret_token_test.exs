defmodule NervesHub.DeviceLink.SharedSecretTokenTest do
  use ExUnit.Case, async: true

  alias NervesHub.DeviceLink.SharedSecretToken
  alias Plug.Crypto.KeyGenerator
  alias Plug.Crypto.MessageVerifier

  @secret "a shared secret"
  @salt "a salt"
  @opts [max_age: 90]

  # A token over any payload at all, signed correctly: what somebody holding a
  # shared secret can send.
  defp token(payload), do: MessageVerifier.sign(payload, KeyGenerator.generate(@secret, @salt))

  defp now_ms(), do: System.os_time(:millisecond)

  # Why a token was refused for its age, and whose it was. Its offset is to the
  # nearest 10 seconds, as time passes between signing and verifying.
  defp refused_for({:error, {reason, %{identifier: identifier, clock_offset_seconds: offset}}}),
    do: {reason, identifier, round(offset / 10) * 10}

  describe "verify/4 with a token from a device" do
    test "returns the identifier Plug.Crypto signed" do
      token = Plug.Crypto.sign(@secret, @salt, "a-device", cache: nil)

      assert SharedSecretToken.verify(@secret, @salt, token, @opts) == {:ok, "a-device"}
    end

    test "follows the key derivation the device named" do
      opts = [key_iterations: 2000, key_length: 64, key_digest: :sha512]
      token = Plug.Crypto.sign(@secret, @salt, "a-device", [cache: nil] ++ opts)

      assert SharedSecretToken.verify(@secret, @salt, token, @opts ++ opts) == {:ok, "a-device"}
      assert SharedSecretToken.verify(@secret, @salt, token, @opts) == {:error, :signature_mismatch}
    end

    # The payload in the test vector that nerves-hub-link-agent and
    # nerves-hub-link-esp32 check their own encoders against. They write the
    # term by hand, as the AtomVM client does.
    test "reads the payload the agent and ESP32 clients write" do
      payload = Base.url_decode64!("g2gDbQAAAAlteS1kZXZpY2VuBgAQ9bMYoAFiAAFRgA", padding: false)
      {"my-device", signed_at_ms, 86_400} = :erlang.binary_to_term(payload)
      max_age = div(now_ms() - signed_at_ms, 1000) + 60

      assert SharedSecretToken.verify(@secret, @salt, token(payload), max_age: max_age) == {:ok, "my-device"}
    end

    test "reads a signing time or age written as any integer the encoders use" do
      for signed_at <- [<<97, 255>>, <<98, 1_000_000::32>>, <<110, 8, 0, 1_000_000::little-64>>],
          max_age <- [<<97, 90>>, <<98, 86_400::32>>, <<110, 4, 0, 86_400::little-32>>] do
        payload = <<131, 104, 3, 109, 8::32, "a-device", signed_at::binary, max_age::binary>>

        assert SharedSecretToken.verify(@secret, @salt, token(payload), max_age: 10_000_000_000) ==
                 {:ok, "a-device"}
      end
    end
  end

  describe "verify/4 with a token it should refuse" do
    test "refuses a signature made with another secret or salt" do
      token = Plug.Crypto.sign(@secret, @salt, "a-device", cache: nil)

      assert SharedSecretToken.verify("another secret", @salt, token, @opts) == {:error, :signature_mismatch}
      assert SharedSecretToken.verify(@secret, "another salt", token, @opts) == {:error, :signature_mismatch}
      assert SharedSecretToken.verify(@secret, @salt, "not a token", @opts) == {:error, :malformed_token}
      assert SharedSecretToken.verify(@secret, @salt, nil, @opts) == {:error, :malformed_token}
    end

    test "tells a token that was never one from a signature that doesn't match" do
      [algorithm, payload, signature] = String.split(Plug.Crypto.sign(@secret, @salt, "a-device", cache: nil), ".")

      for token <- [
            "",
            "#{algorithm}.#{payload}",
            "#{algorithm}.#{payload}.#{signature}.more",
            "another.#{payload}.#{signature}",
            "#{algorithm}.not base64.#{signature}",
            "#{algorithm}.#{payload}.not base64"
          ] do
        assert SharedSecretToken.verify(@secret, @salt, token, @opts) == {:error, :malformed_token}
      end

      changed = "#{algorithm}.#{Base.url_encode64("changed", padding: false)}.#{signature}"
      assert SharedSecretToken.verify(@secret, @salt, changed, @opts) == {:error, :signature_mismatch}
    end

    test "refuses a token older than the max age, and one from the future" do
      old = Plug.Crypto.sign(@secret, @salt, "a-device", cache: nil, signed_at: System.os_time(:second) - 120)
      ahead = Plug.Crypto.sign(@secret, @salt, "a-device", cache: nil, signed_at: System.os_time(:second) + 120)

      assert SharedSecretToken.verify(@secret, @salt, old, @opts) |> refused_for() == {:expired, "a-device", -120}
      assert SharedSecretToken.verify(@secret, @salt, old, max_age: 180) == {:ok, "a-device"}

      assert SharedSecretToken.verify(@secret, @salt, ahead, @opts) |> refused_for() ==
               {:signed_in_future, "a-device", 120}
    end

    test "allows a token from the future up to the max ahead" do
      ahead = Plug.Crypto.sign(@secret, @salt, "a-device", cache: nil, signed_at: System.os_time(:second) + 120)

      assert SharedSecretToken.verify(@secret, @salt, ahead, @opts ++ [max_ahead: 180]) == {:ok, "a-device"}

      assert SharedSecretToken.verify(@secret, @salt, ahead, @opts ++ [max_ahead: 60]) |> refused_for() ==
               {:signed_in_future, "a-device", 120}
    end

    test "expires a token no sooner or later for the max ahead" do
      now = System.os_time(:second)
      recent = Plug.Crypto.sign(@secret, @salt, "a-device", cache: nil, signed_at: now - 60)
      old = Plug.Crypto.sign(@secret, @salt, "a-device", cache: nil, signed_at: now - 120)

      assert SharedSecretToken.verify(@secret, @salt, recent, @opts ++ [max_ahead: 3600]) == {:ok, "a-device"}

      assert SharedSecretToken.verify(@secret, @salt, old, @opts ++ [max_ahead: 3600]) |> refused_for() ==
               {:expired, "a-device", -120}
    end

    test "refuses a correctly signed identifier that isn't a string" do
      for identifier <- [
            %URI{host: "example.com"},
            %{identifier: "a-device"},
            {"a-device", "another"},
            ["a-device"],
            ~c"a-device",
            :a_device,
            nil,
            42,
            1.5,
            "",
            <<255, 254>>,
            <<1::1>>,
            self(),
            make_ref()
          ] do
        payload = :erlang.term_to_binary({identifier, now_ms(), 86_400})

        assert SharedSecretToken.verify(@secret, @salt, token(payload), @opts) == {:error, :invalid_payload}
      end
    end

    test "refuses a correctly signed payload of any other shape" do
      now = now_ms()

      for term <- [
            "a-device",
            {"a-device", now},
            {"a-device", now, 86_400, :more},
            %{data: "a-device", signed: now},
            {"a-device", -now, 86_400},
            {"a-device", now * 1.0, 86_400},
            {"a-device", "#{now}", 86_400},
            {"a-device", Integer.pow(2, 64), 86_400},
            {"a-device", now, :infinity},
            {"a-device", now, -1},
            {"a-device", now, nil}
          ] do
        payload = :erlang.term_to_binary(term)

        assert SharedSecretToken.verify(@secret, @salt, token(payload), @opts) == {:error, :invalid_payload}
      end
    end

    test "refuses bytes that aren't one whole term" do
      good = :erlang.term_to_binary({"a-device", now_ms(), 86_400})
      assert SharedSecretToken.verify(@secret, @salt, token(good), @opts) == {:ok, "a-device"}

      truncated = for size <- 0..(byte_size(good) - 1), do: binary_part(good, 0, size)
      compressed = :erlang.term_to_binary({String.duplicate("a", 1000), now_ms(), 86_400}, compressed: 9)

      # A binary that claims to be 4GB long, and a bignum longer than its bytes.
      overlong = <<131, 104, 3, 109, 0xFFFFFFFF::32, "a-device">>
      short_integer = <<131, 104, 3, 109, 8::32, "a-device", 110, 8, 0, 1, 2, 3>>

      for payload <- [good <> <<0>>, compressed, overlong, short_integer | truncated] do
        assert SharedSecretToken.verify(@secret, @salt, token(payload), @opts) == {:error, :invalid_payload}
      end
    end

    # `:erlang.binary_to_term/1` would create the atom, and atoms are never
    # collected: enough of them and the node goes down.
    test "creates no atom a payload names" do
      name = "shared_secret_token_test_#{System.unique_integer([:positive])}"
      atom = <<119, byte_size(name), name::binary>>
      integers = <<110, 6, 0, now_ms()::little-48, 98, 86_400::32>>

      for payload <- [
            <<131, 104, 3, atom::binary, integers::binary>>,
            <<131, 104, 3, 109, 8::32, "a-device", atom::binary, 98, 86_400::32>>,
            <<131, 104, 3, 109, 8::32, "a-device", 110, 6, 0, now_ms()::little-48, atom::binary>>
          ] do
        assert SharedSecretToken.verify(@secret, @salt, token(payload), @opts) == {:error, :invalid_payload}
      end

      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end
  end
end
