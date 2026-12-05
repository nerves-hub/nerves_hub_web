defmodule NervesHub.Webhooks.Delivery.AdapterTest do
  # A real server on a real socket: the point of the adapter is the connection
  # it makes, which a stubbed plug would skip.
  use ExUnit.Case, async: true

  alias NervesHub.Webhooks.Delivery.Adapter

  defmodule Receiver do
    @moduledoc false
    import Plug.Conn

    def init(test_pid), do: test_pid

    def call(conn, test_pid) do
      {:ok, body, conn} = read_body(conn)

      send(test_pid, {:received, conn.method, conn.request_path, conn.query_string, conn.req_headers, body})

      conn
      |> put_resp_header("x-receiver", "yes")
      |> send_resp(202, String.duplicate("a body nobody reads ", 1000))
    end
  end

  setup do
    server =
      start_supervised!(
        Supervisor.child_spec({Bandit, plug: {Receiver, self()}, ip: :loopback, port: 0, startup_log: false},
          id: :receiver
        )
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    %{port: port}
  end

  defp post(url, address) do
    [method: :post, url: url, headers: [{"webhook-id", "msg_1"}], body: "{}", adapter: Adapter, retry: false]
    |> Req.new()
    |> Req.Request.put_private(:webhook_address, address)
    |> Req.request()
  end

  test "connects to the checked address, naming the host it was given", %{port: port} do
    assert {:ok, %Req.Response{status: 202} = response} =
             post("http://localhost:#{port}/hooks?source=nh", {127, 0, 0, 1})

    assert Req.Response.get_header(response, "x-receiver") == ["yes"]

    assert_receive {:received, "POST", "/hooks", "source=nh", headers, "{}"}
    assert {"host", "localhost:#{port}"} in headers
    assert {"webhook-id", "msg_1"} in headers
  end

  defmodule EarlyHints do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    # Long enough apart that the interim response arrives on its own, which
    # is when it was taken for the answer.
    def call(conn, _opts) do
      {:ok, _body, conn} = read_body(conn)
      conn = inform(conn, 103, [{"link", "</app.css>; rel=preload"}])
      Process.sleep(100)
      send_resp(conn, 202, "")
    end
  end

  test "waits past an interim 1xx response for the real one" do
    server =
      start_supervised!(
        Supervisor.child_spec({Bandit, plug: EarlyHints, ip: :loopback, port: 0, startup_log: false},
          id: :early_hints
        )
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    assert {:ok, %Req.Response{status: 202} = response} = post("http://localhost:#{port}/", {127, 0, 0, 1})
    assert Req.Response.get_header(response, "link") == []
  end

  defp get(url, max_body) do
    [method: :get, url: url, adapter: Adapter, retry: false, raw: true]
    |> Req.new()
    |> Req.Request.put_private(:webhook_address, {127, 0, 0, 1})
    |> Req.Request.put_private(:max_body, max_body)
    |> Req.request()
  end

  test "reads a body only when asked to, and no more of it than asked", %{port: port} do
    assert {:ok, %Req.Response{body: ""}} = post("http://localhost:#{port}/", {127, 0, 0, 1})

    assert {:ok, %Req.Response{status: 202, body: body}} = get("http://localhost:#{port}/", 20_000)
    assert body == String.duplicate("a body nobody reads ", 1000)

    assert {:error, %RuntimeError{message: "the response is over 19999 bytes"}} =
             get("http://localhost:#{port}/", 19_999)
  end

  # Answers one request with `response`, written as it is.
  defp raw_server(response) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: :loopback])
    {:ok, port} = :inet.port(listener)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listener)
         {:ok, _request} = :gen_tcp.recv(socket, 0)
         :ok = :gen_tcp.send(socket, response)
         # Open until the adapter closes it, so the answer is never cut short.
         :gen_tcp.recv(socket, 0)
       end},
      id: make_ref()
    )

    port
  end

  test "refuses a header section or chunked trailers over 64 KiB, whether or not it reads the body" do
    big = String.duplicate("a", 64 * 1024)
    fits = String.duplicate("a", 60 * 1024)

    port = raw_server("HTTP/1.1 200 OK\r\nx-big: #{fits}\r\ncontent-length: 0\r\n\r\n")
    assert {:ok, %Req.Response{status: 200}} = post("http://localhost:#{port}/", {127, 0, 0, 1})

    port = raw_server("HTTP/1.1 200 OK\r\nx-big: #{big}\r\ncontent-length: 0\r\n\r\n")

    assert {:error, %Mint.HTTPError{reason: {:max_header_list_size_exceeded, _size, 65_536}}} =
             post("http://localhost:#{port}/", {127, 0, 0, 1})

    port = raw_server("HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n2\r\nok\r\n0\r\nx-big: #{big}\r\n\r\n")

    assert {:error, %Mint.HTTPError{reason: {:max_header_list_size_exceeded, _size, 65_536}}} =
             get("http://localhost:#{port}/", 1_000)
  end

  test "connects by name when no address was checked", %{port: port} do
    assert {:ok, %Req.Response{status: 202}} = post("http://localhost:#{port}/", nil)
    assert_receive {:received, "POST", "/", "", _headers, "{}"}
  end

  test "reports a refused connection", %{port: port} do
    :ok = stop_supervised(:receiver)

    assert {:error, %Mint.TransportError{reason: :econnrefused}} = post("http://localhost:#{port}/", {127, 0, 0, 1})
  end
end
