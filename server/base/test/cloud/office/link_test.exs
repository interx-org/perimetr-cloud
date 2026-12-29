defmodule PerimetrCloud.Office.LinkTest do
  # The way with a port and a secret works on every system, so it is tested on every one.
  use ExUnit.Case, async: true
  alias PerimetrCloud.Office.{Http, Link}

  @secret String.duplicate("s", 64)

  defmodule Site do
    import Plug.Conn
    def init(opts), do: opts

    def call(%{path_info: ["socket"]} = conn, test) do
      send(test, :asked)
      WebSockAdapter.upgrade(conn, PerimetrCloud.Office.LinkTest.Echo, nil, [])
    end

    def call(conn, test) do
      send(test, :asked)
      {:ok, body, conn} = read_body(conn, length: 10_000_000)
      send_resp(conn, 200, body <> body)
    end
  end

  defmodule Echo do
    @behaviour WebSock
    def init(state), do: {:ok, state}
    def handle_in({data, opcode: kind}, state), do: {:push, {kind, "echo " <> data}, state}
    def handle_info(_, state), do: {:ok, state}
  end

  defp serve(more \\ []) do
    pid =
      start_supervised!(
        {Bandit,
         plug: {Site, self()},
         scheme: :http,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         http_options: [log_protocol_errors: false],
         thousand_island_options:
           [
             transport_module: Link,
             transport_options: [secret: fn -> @secret end]
           ] ++ more}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    {pid, port}
  end

  test "requests pass with the secret" do
    {_, port} = serve()
    data = :crypto.strong_rand_bytes(3_000_000)

    {:ok, 200, _, answer} = Http.request({port, @secret}, "POST", "/", [], data)
    assert answer == data <> data
    assert {:error, :too_large} = Http.request({port, @secret}, "POST", "/", [], data, limit: 9)
  end

  test "nobody gets an answer without it" do
    {_, port} = serve()
    wrong = String.duplicate("s", 63) <> "x"
    assert Http.request({port, wrong}, "GET", "/") == {:error, :interrupted}

    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(socket, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n" <> wrong)
    assert {:error, _} = :gen_tcp.recv(socket, 0, 5000)
    refute_received :asked
    # The others are still served.
    assert {:ok, 200, _, ""} = Http.request({port, @secret}, "GET", "/")
  end

  test "somebody silent does not stay" do
    {_, port} = serve(handshake_timeout: 200)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    assert {:error, reason} = :gen_tcp.recv(socket, 0, 5000)
    assert reason != :timeout
  end

  test "nobody there is an interruption" do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    assert Http.request({port, @secret}, "GET", "/") == {:error, :interrupted}
  end

  test "a WebSocket passes" do
    {_, port} = serve()
    {:ok, conn} = Link.connect({port, @secret}, mode: :passive)
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, "/socket", [])
    {conn, status, headers} = upgraded(conn, ref, nil, [])
    {:ok, conn, ws} = Mint.WebSocket.new(conn, ref, status, headers)
    {:ok, conn} = Mint.HTTP.set_mode(conn, :active)
    {:ok, ws, data} = Mint.WebSocket.encode(ws, {:text, "hello"})
    {:ok, conn} = Mint.WebSocket.stream_request_body(conn, ref, data)
    assert_receive {:tcp, _, _} = message, 5000
    {:ok, conn, [{:data, ^ref, data}]} = Mint.WebSocket.stream(conn, message)
    assert {:ok, _, [text: "echo hello"]} = Mint.WebSocket.decode(ws, data)
    Mint.HTTP.close(conn)
  end

  defp upgraded(conn, ref, status, headers) do
    {:ok, conn, parts} = Mint.HTTP.recv(conn, 0, 5000)
    status = Enum.find_value(parts, status, &if(match?({:status, _, _}, &1), do: elem(&1, 2)))
    headers = Enum.find_value(parts, headers, &if(match?({:headers, _, _}, &1), do: elem(&1, 2)))

    if List.keymember?(parts, :done, 0),
      do: {conn, status, headers},
      else: upgraded(conn, ref, status, headers)
  end

  test "the secret is in no report about the server" do
    {pid, _} = serve()

    for {_, child, _, _} <- Supervisor.which_children(pid), is_pid(child) do
      refute inspect(:sys.get_status(child), limit: :infinity, printable_limit: :infinity) =~
               @secret
    end

    refute inspect(:sys.get_status(pid), limit: :infinity, printable_limit: :infinity) =~ @secret
  end
end
