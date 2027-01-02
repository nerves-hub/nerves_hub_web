defmodule NervesHub.Uploads.SignedUploadsTest do
  @moduledoc """
  Signed uploads and downloads on local disk, over real HTTP: the checks a bucket
  has to pass, and that nothing but a signed URL reaches a device's file.
  """

  # Not async: these move the endpoint's URL, which every signed URL is built on.
  use ExUnit.Case, async: false
  use AssertEventually, timeout: 2000, interval: 20

  alias NervesHub.Uploads
  alias NervesHub.Uploads.S3

  @content "a device's log\n"
  @sha256 :sha256 |> :crypto.hash(@content) |> Base.encode16(case: :lower)

  setup do
    endpoint = Application.get_env(:nerves_hub, NervesHubWeb.Endpoint)
    port = endpoint[:http][:port]
    Application.put_env(:nerves_hub, NervesHubWeb.Endpoint, put_in(endpoint, [:url, :port], port))
    on_exit(fn -> Application.put_env(:nerves_hub, NervesHubWeb.Endpoint, endpoint) end)

    key = "device_files/#{System.unique_integer([:positive])}/#{Ecto.UUID.generate()}"
    on_exit(fn -> key |> Uploads.File.path() |> Path.dirname() |> File.rm_rf!() end)

    %{key: key, base: "http://localhost:#{port}"}
  end

  defp sign(key, opts \\ []) do
    [size: byte_size(@content), sha256: @sha256, content_type: "text/plain", expires_in: 60]
    |> Keyword.merge(opts)
    |> then(&Uploads.sign_put(key, &1))
  end

  defp put(%{url: url, headers: headers}, body \\ @content) do
    Req.put!(url, headers: headers, body: body, retry: false).status
  end

  test "passes every check a bucket has to" do
    assert Uploads.check_signed_uploads() |> Enum.reject(&match?({_check, :ok}, &1)) == []
    assert Path.wildcard(Uploads.File.path("device_files/checks/*")) == []
  end

  describe "a stored file" do
    setup %{key: key} do
      assert put(sign(key)) == 200
      :ok
    end

    test "has its size, and no partial copy left beside it", %{key: key} do
      assert Uploads.fetch_size(key) == {:ok, byte_size(@content)}
      assert key |> Uploads.File.path() |> Path.dirname() |> File.ls!() == [Path.basename(key)]
    end

    test "downloads as an attachment, kept by no cache", %{key: key} do
      response =
        key
        |> Uploads.sign_download(filename: "på \"1\".html", content_type: "text/html", expires_in: 60)
        |> Req.get!(decode_body: false)

      assert response.status == 200
      assert response.body == @content

      assert Req.Response.get_header(response, "content-disposition") == [
               ~s(attachment; filename="p_ _1_.html"; filename*=UTF-8''p%C3%A5%20%221%22.html)
             ]

      assert Req.Response.get_header(response, "x-content-type-options") == ["nosniff"]
      assert Req.Response.get_header(response, "cache-control") == ["private, no-store"]
    end

    test "isn't at either address local files are served from", %{key: key, base: base} do
      # Both folders are the same one in production.
      for backend <- [NervesHub.Firmwares.Upload.File, Uploads.File] do
        config = Application.get_env(:nerves_hub, backend, [])
        mount = if backend == Uploads.File, do: "/uploads", else: "/firmware"

        Application.put_env(:nerves_hub, backend,
          enabled: true,
          public_path: mount,
          local_path: Uploads.File.local_path()
        )

        on_exit(fn -> Application.put_env(:nerves_hub, backend, config) end)
      end

      "device_files/" <> rest = key

      # Another name for the same folder, as a disk that ignores case has for
      # one with a long s in it.
      alias_for_folder = "folder-#{System.unique_integer([:positive])}"
      File.ln_s!(Uploads.File.path("device_files"), Uploads.File.path(alias_for_folder))
      on_exit(fn -> File.rm(Uploads.File.path(alias_for_folder)) end)

      folders = ["device_files", "Device_Files", "%64evice_files", "device_file%C5%BF", alias_for_folder]

      for mount <- ["/uploads", "/firmware"], folder <- folders do
        assert Req.get!("#{base}#{mount}/#{folder}/#{rest}", retry: false).status == 404
      end

      # While a file beside them is served as before.
      public = "public-#{System.unique_integer([:positive])}.txt"
      File.write!(Uploads.File.path(public), "public")
      on_exit(fn -> File.rm(Uploads.File.path(public)) end)
      assert Req.get!("#{base}/uploads/#{public}").body == "public"
    end

    test "is deleted, and deleting it again is fine", %{key: key} do
      assert Uploads.delete(key) == :ok
      assert Uploads.fetch_size(key) == {:error, :not_found}
      assert Uploads.delete(key) == :ok
    end
  end

  describe "what one URL can write" do
    test "is one upload at a time", %{key: key} do
      signed = sign(key)
      {first, second} = String.split_at(@content, 4)
      socket = start_upload(signed, first)
      assert_eventually length(partial_files(key)) == 1

      assert put(signed) == 409
      assert length(partial_files(key)) == 1

      :ok = :gen_tcp.send(socket, second)
      assert answer(socket) =~ "HTTP/1.1 200"
      assert Uploads.fetch_size(key) == {:ok, byte_size(@content)}
      assert partial_files(key) == []
    end

    test "can be sent again once an upload that stopped has gone", %{key: key} do
      signed = sign(key)
      socket = start_upload(signed, "a de")
      assert_eventually length(partial_files(key)) == 1
      :ok = :gen_tcp.close(socket)

      assert_eventually partial_files(key) == []
      assert put(signed) == 200
    end

    test "is nothing once the file is there", %{key: key} do
      signed = sign(key)
      assert put(signed) == 200

      # Answered without waiting for the file, none of which is sent.
      socket = start_upload(signed, "")
      assert answer(socket) =~ "HTTP/1.1 412"
      assert partial_files(key) == []
    end

    test "is no more than it was signed for, over HTTP/2 too", %{key: key} do
      %{url: url, headers: headers} = sign(key)
      headers = Map.put(headers, "content-length", to_string(byte_size(@content)))
      body = String.duplicate("x", 200_000)
      options = [headers: headers, body: body, retry: false, connect_options: [protocols: [:http2]]]

      assert Req.put!(url, options).status == 403
      assert Uploads.fetch_size(key) == {:error, :not_found}
      assert partial_files(key) == []
    end

    test "starts by deleting what an upload left when its node stopped", %{key: key} do
      other = "#{key}0"
      for left <- [key, other], do: leave_partial(left)

      assert put(sign(key)) == 200
      assert partial_files(key) == []

      assert [_kept] = partial_files(other)
      assert Uploads.delete(other) == :ok
      assert partial_files(other) == []
    end

    defp start_upload(%{url: url, headers: headers}, body) do
      %{host: host, port: port, path: path, query: query} = URI.parse(url)
      {:ok, socket} = :gen_tcp.connect(to_charlist(host), port, [:binary, active: false])
      headers = Map.merge(headers, %{"host" => host, "content-length" => byte_size(@content)})
      lines = Enum.map(headers, fn {name, value} -> "#{name}: #{value}\r\n" end)
      :ok = :gen_tcp.send(socket, ["PUT #{path}?#{query} HTTP/1.1\r\n", lines, "\r\n", body])
      socket
    end

    defp answer(socket) do
      {:ok, answer} = :gen_tcp.recv(socket, 0, 5_000)
      answer
    end

    defp partial_files(key), do: Path.wildcard(Uploads.File.path(key) <> ".*.part")

    defp leave_partial(key) do
      path = Uploads.File.partial_path(key)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "a de")
    end
  end

  describe "a signed URL" do
    test "is good for one file and one direction", %{key: key, base: base} do
      %{url: url} = signed = sign(key)
      %{query: query, path: path} = URI.parse(url)

      assert put(%{signed | url: "#{base}#{path}x?#{query}"}) == 403
      assert put(%{signed | url: "#{base}#{path}"}) == 403
      assert put(%{signed | url: "#{base}#{path}?token=made-up"}) == 403
      assert Req.get!(url, retry: false).status == 403
      assert Req.delete!(url, retry: false).status == 403

      download = Uploads.sign_download(key, filename: "a.txt", expires_in: 60)
      assert put(%{signed | url: download}) == 403
      assert Req.get!(download, retry: false).status == 404
      assert Uploads.fetch_size(key) == {:error, :not_found}
    end

    test "is refused with any other content type", %{key: key} do
      signed = sign(key)
      assert put(put_in(signed.headers["content-type"], "text/html")) == 403
    end

    test "isn't answered when files are in a bucket", %{key: key} do
      signed = sign(key)
      config = Application.get_env(:nerves_hub, Uploads)
      Application.put_env(:nerves_hub, Uploads, Keyword.put(config, :backend, S3))
      on_exit(fn -> Application.put_env(:nerves_hub, Uploads, config) end)

      assert put(signed) == 404
    end
  end

  describe "on a bucket" do
    setup do
      Application.put_env(:ex_aws, :s3,
        access_key_id: "AKIAEXAMPLE",
        secret_access_key: "s3cret",
        region: "auto",
        host: "storage.example.com"
      )

      Application.put_env(:nerves_hub, S3, bucket: "mybucket")
      # Device files don't go through it.
      Application.put_env(:nerves_hub, :s3_download_host, "cdn.example.com")

      on_exit(fn ->
        Application.delete_env(:ex_aws, :s3)
        Application.delete_env(:nerves_hub, S3)
        Application.delete_env(:nerves_hub, :s3_download_host)
      end)
    end

    test "every header that limits an upload is signed", %{key: key} do
      %{url: url, headers: headers} =
        S3.sign_put(key, size: 15, sha256: @sha256, content_type: "text/plain", expires_in: 3600)

      uri = URI.parse(url)
      query = URI.decode_query(uri.query)

      assert uri.host == "storage.example.com"
      assert uri.path == "/mybucket/#{key}"
      assert query["X-Amz-Expires"] == "3600"

      assert query["X-Amz-SignedHeaders"] ==
               "content-length;content-type;host;if-none-match;x-amz-checksum-sha256"

      assert headers == %{
               "content-type" => "text/plain",
               "if-none-match" => "*",
               "x-amz-checksum-sha256" => Base.encode64(:crypto.hash(:sha256, @content))
             }
    end

    test "a download asks for an attachment", %{key: key} do
      uri = key |> S3.sign_download(filename: "app.log", expires_in: 300) |> URI.parse()

      assert uri.host == "storage.example.com"
      assert URI.decode_query(uri.query)["response-content-disposition"] == ~s(attachment; filename="app.log")
    end
  end
end
