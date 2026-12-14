defmodule NervesHub.ComponentArtifacts.ImageRegistryTest do
  use ExUnit.Case, async: true

  alias NervesHub.ComponentArtifacts.ImageRegistry

  @model %{vendor: "ghcr.io", model: "nerves-hub/nerves-hub"}

  @index_type "application/vnd.oci.image.index.v1+json"
  @manifest_type "application/vnd.oci.image.manifest.v1+json"

  defp digest(body), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, body), case: :lower)

  defp config(architecture) do
    Jason.encode!(%{"os" => "linux", "architecture" => architecture, "rootfs" => %{"type" => "layers"}})
  end

  defp manifest(config, layer_sizes) do
    Jason.encode!(%{
      "schemaVersion" => 2,
      "mediaType" => @manifest_type,
      "config" => %{
        "mediaType" => "application/vnd.oci.image.config.v1+json",
        "digest" => digest(config),
        "size" => byte_size(config)
      },
      "layers" =>
        Enum.map(layer_sizes, fn size ->
          %{"mediaType" => "application/vnd.oci.image.layer.v1.tar+gzip", "digest" => digest("#{size}"), "size" => size}
        end)
    })
  end

  defp send_body(conn, status, type, body) do
    conn
    |> Plug.Conn.put_resp_content_type(type, nil)
    |> Plug.Conn.send_resp(status, body)
  end

  defp stub(fun), do: Req.Test.stub(ImageRegistry, fun)

  describe "parse/2" do
    test "reads a tag or a digest as one of the model's images" do
      assert ImageRegistry.parse(" 2.6.1 ", @model) ==
               {:ok, %{host: "ghcr.io", repository: "nerves-hub/nerves-hub", tag: "2.6.1", digest: nil}}

      digest = "sha256:" <> String.duplicate("a", 64)

      assert ImageRegistry.parse("@" <> digest, @model) ==
               {:ok, %{host: "ghcr.io", repository: "nerves-hub/nerves-hub", tag: nil, digest: digest}}
    end

    test "reads a whole reference, which must name the model" do
      digest = "sha256:" <> String.duplicate("b", 64)

      assert {:ok, %{tag: "2.6.1", digest: nil}} = ImageRegistry.parse("ghcr.io/nerves-hub/nerves-hub:2.6.1", @model)
      assert {:ok, %{tag: "latest", digest: nil}} = ImageRegistry.parse("ghcr.io/nerves-hub/nerves-hub", @model)

      assert {:ok, %{tag: "2.6.1", digest: ^digest}} =
               ImageRegistry.parse("ghcr.io/nerves-hub/nerves-hub:2.6.1@#{digest}", @model)

      assert ImageRegistry.parse("ghcr.io/nerves-hub/other:1", @model) ==
               {:error, {:other_image, "ghcr.io/nerves-hub/other"}}
    end

    test "reads Docker Hub names as Docker does" do
      postgres = %{vendor: "docker.io", model: "library/postgres"}

      assert {:ok, %{host: "docker.io", repository: "library/postgres", tag: "16"}} =
               ImageRegistry.parse("postgres:16", postgres)

      assert {:ok, %{repository: "library/postgres"}} =
               ImageRegistry.parse("registry-1.docker.io/postgres:16", postgres)

      assert {:ok, %{host: "registry.example.com:5000", repository: "web", tag: "1"}} =
               ImageRegistry.parse("registry.example.com:5000/web:1", %{
                 vendor: "registry.example.com:5000",
                 model: "web"
               })
    end

    test "refuses a local image, a model that isn't a repository, and anything else unreadable" do
      assert ImageRegistry.parse("2.6.1", %{vendor: "local", model: "web"}) == {:error, :local_image}
      assert ImageRegistry.parse("2.6.1", %{vendor: "ghcr.io", model: "Not A Repo"}) == {:error, :bad_reference}
      assert ImageRegistry.parse("ghcr.io/nerves-hub/nerves-hub:bad tag", @model) == {:error, :bad_reference}
      assert ImageRegistry.parse("ghcr.io/nerves-hub/nerves-hub@sha256:short", @model) == {:error, :bad_reference}
    end
  end

  describe "lookup/2" do
    test "reads an index's platforms, leaving out its attestations, and sizes the ones asked for" do
      arm64 = manifest(config("arm64"), [1000, 2000])
      amd64 = manifest(config("amd64"), [5000])
      attestation = manifest(config("unknown"), [10])

      index =
        Jason.encode!(%{
          "schemaVersion" => 2,
          "mediaType" => @index_type,
          "manifests" => [
            %{
              "mediaType" => @manifest_type,
              "digest" => digest(arm64),
              "platform" => %{"os" => "linux", "architecture" => "arm64", "variant" => "v8"}
            },
            %{
              "mediaType" => @manifest_type,
              "digest" => digest(amd64),
              "platform" => %{"os" => "linux", "architecture" => "amd64"}
            },
            %{
              "mediaType" => @manifest_type,
              "digest" => digest(attestation),
              "platform" => %{"os" => "unknown", "architecture" => "unknown"},
              "annotations" => %{"vnd.docker.reference.type" => "attestation-manifest"}
            }
          ]
        })

      blobs = %{"2.6.1" => index, digest(arm64) => arm64, digest(amd64) => amd64}
      test_pid = self()

      stub(fn conn ->
        "/v2/nerves-hub/nerves-hub/manifests/" <> wanted = conn.request_path
        send(test_pid, {:manifest, wanted})
        send_body(conn, 200, if(wanted == "2.6.1", do: @index_type, else: @manifest_type), Map.fetch!(blobs, wanted))
      end)

      {:ok, reference} = ImageRegistry.parse("2.6.1", @model)

      assert {:ok, image} = ImageRegistry.lookup(reference, size_for: ["arm64"])

      assert image == %{
               digest: digest(index),
               reference: "ghcr.io/nerves-hub/nerves-hub@#{digest(index)}",
               tag: "2.6.1",
               manifest_digests: [digest(arm64), digest(amd64)],
               platforms: ["linux/arm64/v8", "linux/amd64"],
               size: byte_size(config("arm64")) + 3000
             }

      assert_received {:manifest, "2.6.1"}
      arm64_digest = digest(arm64)
      assert_received {:manifest, ^arm64_digest}
      refute_received {:manifest, _amd64}

      assert {:ok, %{size: size}} = ImageRegistry.lookup(reference, size_for: ["arm64", "amd64"])
      assert size == byte_size(config("amd64")) + 5000
    end

    test "takes at most 64 platforms from an index, leaving out one longer than any real one" do
      arm64 = manifest(config("arm64"), [100])
      long = %{"os" => "linux", "architecture" => String.duplicate("a", 59)}

      serve = fn platforms ->
        index =
          Jason.encode!(%{
            "schemaVersion" => 2,
            "mediaType" => @index_type,
            "manifests" =>
              Enum.map(platforms, &%{"mediaType" => @manifest_type, "digest" => digest(arm64), "platform" => &1})
          })

        stub(fn conn ->
          case conn.request_path do
            "/v2/nerves-hub/nerves-hub/manifests/2.6.1" -> send_body(conn, 200, @index_type, index)
            _manifest -> send_body(conn, 200, @manifest_type, arm64)
          end
        end)
      end

      platforms = for i <- 1..64, do: %{"os" => "linux", "architecture" => "arm64", "variant" => "v#{i}"}
      {:ok, reference} = ImageRegistry.parse("2.6.1", @model)

      serve.([long | platforms])
      assert {:ok, image} = ImageRegistry.lookup(reference)
      assert length(image.platforms) == 64
      assert hd(image.platforms) == "linux/arm64/v1"

      serve.([%{"os" => "linux", "architecture" => "arm64", "variant" => "v65"} | platforms])
      assert ImageRegistry.lookup(reference) == {:error, :not_an_image}
    end

    test "asks for an anonymous token when the registry wants one" do
      config = config("arm64")
      manifest = manifest(config, [100])
      test_pid = self()

      stub(fn conn ->
        case {conn.host, conn.request_path, Plug.Conn.get_req_header(conn, "authorization")} do
          {"ghcr.io", "/v2/" <> _path, []} ->
            conn
            |> Plug.Conn.put_resp_header(
              "www-authenticate",
              ~s(Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:nerves-hub/nerves-hub:pull")
            )
            |> Plug.Conn.send_resp(401, "")

          {"ghcr.io", "/token", []} ->
            send(test_pid, {:token_asked, URI.decode_query(conn.query_string)})
            Req.Test.json(conn, %{"token" => "anonymous"})

          {"ghcr.io", "/v2/nerves-hub/nerves-hub/manifests/2.6.1", ["Bearer anonymous"]} ->
            send_body(conn, 200, @manifest_type, manifest)

          {"ghcr.io", "/v2/nerves-hub/nerves-hub/blobs/" <> _digest, ["Bearer anonymous"]} ->
            send_body(conn, 200, "application/octet-stream", config)
        end
      end)

      {:ok, reference} = ImageRegistry.parse("2.6.1", @model)

      assert {:ok, image} = ImageRegistry.lookup(reference)
      assert image.digest == digest(manifest)
      assert image.manifest_digests == []
      assert image.platforms == ["linux/arm64"]
      assert image.size == byte_size(config) + 100

      assert_received {:token_asked, %{"service" => "ghcr.io", "scope" => "repository:nerves-hub/nerves-hub:pull"}}
    end

    test "leaves out a size below zero or past what a bigint holds" do
      config = config("arm64")

      for {layers, size} <- [
            {[100], byte_size(config) + 100},
            {[-byte_size(config) - 1], nil},
            {[9_223_372_036_854_775_807], nil}
          ] do
        manifest = manifest(config, layers)

        stub(fn conn ->
          case conn.request_path do
            "/v2/nerves-hub/nerves-hub/manifests/" <> _wanted -> send_body(conn, 200, @manifest_type, manifest)
            "/v2/nerves-hub/nerves-hub/blobs/" <> _digest -> send_body(conn, 200, "application/octet-stream", config)
          end
        end)

        {:ok, reference} = ImageRegistry.parse(digest(manifest), @model)
        assert {:ok, %{size: ^size}} = ImageRegistry.lookup(reference)
      end
    end

    test "follows a redirect for a blob, without the token when it leaves the registry" do
      config = config("arm64")
      manifest = manifest(config, [100])
      test_pid = self()

      stub(fn conn ->
        authorization = Plug.Conn.get_req_header(conn, "authorization")

        case {conn.host, conn.request_path} do
          {"ghcr.io", "/token"} ->
            Req.Test.json(conn, %{"token" => "anonymous"})

          {"ghcr.io", _path} when authorization == [] ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", ~s(Bearer realm="https://ghcr.io/token"))
            |> Plug.Conn.send_resp(401, "")

          {"ghcr.io", "/v2/nerves-hub/nerves-hub/manifests/" <> _wanted} ->
            send_body(conn, 200, @manifest_type, manifest)

          {"ghcr.io", "/v2/nerves-hub/nerves-hub/blobs/" <> _digest} ->
            conn
            |> Plug.Conn.put_resp_header("location", "https://blobs.example.com/config?signed=1")
            |> Plug.Conn.send_resp(307, "")

          {"blobs.example.com", "/config"} ->
            send(test_pid, {:cdn, authorization})
            send_body(conn, 200, "application/octet-stream", config)
        end
      end)

      {:ok, reference} = ImageRegistry.parse(digest(manifest), @model)

      assert {:ok, %{platforms: ["linux/arm64"], tag: nil}} = ImageRegistry.lookup(reference)
      assert_received {:cdn, []}
    end

    test "refuses a manifest that isn't what its digest says" do
      stub(&send_body(&1, 200, @manifest_type, manifest(config("arm64"), [100])))

      {:ok, reference} = ImageRegistry.parse("sha256:" <> String.duplicate("c", 64), @model)

      assert ImageRegistry.lookup(reference) == {:error, :digest_mismatch}
    end

    test "says when the image isn't there, or isn't public" do
      {:ok, reference} = ImageRegistry.parse("2.6.1", @model)

      stub(&Plug.Conn.send_resp(&1, 404, ""))
      assert ImageRegistry.lookup(reference) == {:error, :not_found}

      stub(&Plug.Conn.send_resp(&1, 401, ""))
      assert ImageRegistry.lookup(reference) == {:error, :needs_credentials}

      stub(fn conn ->
        case conn.request_path do
          "/token" ->
            Plug.Conn.send_resp(conn, 401, "")

          _registry ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", ~s(Bearer realm="https://ghcr.io/token"))
            |> Plug.Conn.send_resp(401, "")
        end
      end)

      assert ImageRegistry.lookup(reference) == {:error, :needs_credentials}

      stub(&send_body(&1, 200, "text/html", "<html></html>"))
      assert ImageRegistry.lookup(reference) == {:error, :not_an_image}

      stub(&Plug.Conn.send_resp(&1, 500, ""))
      assert ImageRegistry.lookup(reference) == {:error, {:unreachable, "ghcr.io answered HTTP 500"}}
    end

    test "won't read a challenge longer than any real one" do
      test_pid = self()
      {:ok, reference} = ImageRegistry.parse("2.6.1", @model)

      challenge = fn size ->
        start = ~s(Bearer realm="https://ghcr.io/token",pad=")
        start <> String.duplicate("a", size - byte_size(start) - 1) <> ~s(")
      end

      for {size, asked?} <- [{4_096, true}, {4_097, false}] do
        stub(fn conn ->
          case conn.request_path do
            "/token" ->
              send(test_pid, :token_asked)
              Req.Test.json(conn, %{"token" => "anonymous"})

            _registry ->
              conn
              |> Plug.Conn.put_resp_header("www-authenticate", challenge.(size))
              |> Plug.Conn.send_resp(401, "")
          end
        end)

        assert ImageRegistry.lookup(reference) == {:error, :needs_credentials}
        if asked?, do: assert_received(:token_asked), else: refute_received(:token_asked)
      end
    end

    test "refuses a token server or redirect at a private address, or one that isn't HTTPS" do
      model = %{vendor: "1.1.1.1", model: "web"}
      {:ok, reference} = ImageRegistry.parse("1", model)

      stub(fn conn ->
        conn
        |> Plug.Conn.put_resp_header("www-authenticate", ~s(Bearer realm="https://10.0.0.1/token"))
        |> Plug.Conn.send_resp(401, "")
      end)

      assert ImageRegistry.lookup(reference, allow_private: false) ==
               {:error, {:unreachable, "10.0.0.1 resolves to a private or reserved address"}}

      stub(fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "http://1.1.1.1/elsewhere")
        |> Plug.Conn.send_resp(302, "")
      end)

      assert ImageRegistry.lookup(reference, allow_private: false) ==
               {:error, {:unreachable, "1.1.1.1 sent NervesHub to an address that isn't HTTPS"}}
    end

    test "gives up after five redirects" do
      stub(fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "/again")
        |> Plug.Conn.send_resp(302, "")
      end)

      {:ok, reference} = ImageRegistry.parse("2.6.1", @model)

      assert ImageRegistry.lookup(reference) == {:error, {:unreachable, "too many redirects"}}
    end

    test "asks Docker Hub's registry host for a Docker Hub image" do
      manifest = manifest(config("arm64"), [100])
      test_pid = self()

      stub(fn conn ->
        send(test_pid, {:host, conn.host, conn.request_path})

        if String.contains?(conn.request_path, "/manifests/"),
          do: send_body(conn, 200, @manifest_type, manifest),
          else: send_body(conn, 200, "application/octet-stream", config("arm64"))
      end)

      {:ok, reference} = ImageRegistry.parse("postgres:16", %{vendor: "docker.io", model: "library/postgres"})

      assert {:ok, %{reference: "docker.io/library/postgres@" <> _digest}} = ImageRegistry.lookup(reference)
      assert_received {:host, "registry-1.docker.io", "/v2/library/postgres/manifests/16"}
    end
  end
end
