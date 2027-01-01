# The program for the VPS is a project of its own. Here both ends run together.
for name <- ~w(journal links browser listener) do
  Code.require_file("../../../edge/lib/perimetr_edge/#{name}.ex", __DIR__)
end

Code.require_file("../../../edge/lib/perimetr_edge.ex", __DIR__)

defmodule PerimetrCloud.ExternalTest do
  @moduledoc "The way in from outside with real sockets: browser, VPS, link, our router."
  use ExUnit.Case, async: false
  alias PerimetrCloud.External
  @moduletag :capture_log
  # The keys come from openssl.
  @moduletag :unix

  @site "site.test"
  @docs "docs.test"

  defmodule Pages do
    @moduledoc "Stands for the pages of the site."
    import Plug.Conn
    def init(opts), do: opts

    def call(%{path_info: ["size"]} = conn, _) do
      {size, conn} = count(conn, 0)
      send_resp(conn, 200, to_string(size))
    end

    def call(%{path_info: ["slow"]} = conn, test) do
      send(test, {:slow, self()})
      receive do: (:go -> :ok)
      call(%{conn | path_info: ["size"]}, test)
    end

    def call(%{path_info: ["many", size]} = conn, _),
      do: send_resp(conn, 200, :binary.copy("x", String.to_integer(size)))

    # One large file for everybody, like those of the editor.
    def call(%{path_info: ["shared"]} = conn, _),
      do: send_resp(conn, 200, :persistent_term.get(__MODULE__))

    def call(%{path_info: ["socket"]} = conn, _),
      do: WebSockAdapter.upgrade(conn, __MODULE__.Echo, nil, [])

    def call(conn, _) do
      ip = conn.remote_ip |> :inet.ntoa() |> to_string()
      send_resp(conn, 200, "#{conn.scheme} #{conn.host} #{conn.request_path} #{ip}")
    end

    defp count(conn, size) do
      case read_body(conn, length: 1_048_576, read_length: 65_536) do
        {:ok, data, conn} -> {size + byte_size(data), conn}
        {:more, data, conn} -> count(conn, size + byte_size(data))
      end
    end

    defmodule Echo do
      def init(_), do: {:ok, nil}
      def handle_in({text, _}, s), do: {:push, {:text, "echo " <> text}, s}
      def handle_info(_, s), do: {:ok, s}
    end
  end

  setup_all do
    dir = Path.join(System.tmp_dir!(), "external-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    for name <- ~w(home edge other), do: identity(dir, name)
    # What Let's Encrypt gives on the real server.
    identity(dir, "web", "subjectAltName=DNS:#{@site},DNS:#{@docs}")
    %{dir: dir}
  end

  defp identity(dir, name, more \\ "subjectAltName=DNS:link.perimetr.internal") do
    {_, 0} =
      System.cmd(
        "openssl",
        ~w(req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30) ++
          ["-subj", "/CN=" <> name, "-addext", more] ++
          ["-keyout", Path.join(dir, name <> ".key"), "-out", Path.join(dir, name <> ".crt")],
        stderr_to_stdout: true
      )
  end

  defp edge(dir, more \\ %{}) do
    config =
      Map.merge(
        %{
          ip: {127, 0, 0, 1},
          port: 0,
          plain_port: nil,
          site: @site,
          docs: @docs,
          cert: Path.join(dir, "web.crt"),
          key: Path.join(dir, "web.key"),
          link_cert: Path.join(dir, "edge.crt"),
          link_key: Path.join(dir, "edge.key"),
          perimetr: Path.join(dir, "home.crt"),
          challenges: nil,
          patience: 300
        },
        more
      )

    start_supervised!({PerimetrEdge, config})
    PerimetrEdge.Listener.port(:https)
  end

  defp home(dir, port, more \\ %{}) do
    config =
      Map.merge(
        %{
          server: "127.0.0.1",
          port: port,
          site: @site,
          docs: @docs,
          cert: Path.join(dir, "home.crt"),
          key: Path.join(dir, "home.key"),
          server_cert: Path.join(dir, "edge.crt"),
          spare: 4,
          rate: nil,
          pages: {Pages, self()}
        },
        more
      )

    start_supervised!({External, config})
  end

  defp browser(port, name \\ @site) do
    :ssl.connect(
      ~c"127.0.0.1",
      port,
      [
        :binary,
        active: false,
        verify: :verify_none,
        server_name_indication: to_charlist(name),
        log_level: :none
      ],
      5_000
    )
  end

  defp request(port, method, path, opts \\ []) do
    name = opts[:name] || @site

    with {:ok, socket} <- browser(port, name) do
      body = opts[:body] || ""

      head =
        "#{method} #{path} HTTP/1.1\r\nhost: #{opts[:host] || name}\r\n" <>
          "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n"

      :ok = :ssl.send(socket, [head, body])
      answer(socket)
    end
  end

  defp answer(socket) do
    text = all(socket, "")
    [head, body] = String.split(text, "\r\n\r\n", parts: 2)
    "HTTP/1.1 " <> <<status::binary-3>> <> _ = head
    {String.to_integer(status), body, head}
  end

  defp all(socket, data) do
    case :ssl.recv(socket, 0, 10_000) do
      {:ok, more} -> all(socket, data <> more)
      _ -> data
    end
  end

  defp until(fun, tries \\ 100) do
    cond do
      value = fun.() -> value
      tries == 0 -> flunk("it did not happen in time")
      true -> Process.sleep(50) && until(fun, tries - 1)
    end
  end

  defp linked(count \\ 4), do: until(fn -> PerimetrEdge.Links.count() >= count end)

  test "a request goes through with its name and the address of the browser", %{dir: dir} do
    port = edge(dir)
    home(dir, port)
    linked()
    assert {200, "https site.test /hello 127.0.0.1", _} = request(port, "GET", "/hello")
    body = :crypto.strong_rand_bytes(20_000_000)
    assert {200, "20000000", _} = request(port, "POST", "/size", body: body)
    {200, many, _} = request(port, "GET", "/many/20000000")
    assert byte_size(many) == 20_000_000
    # More browsers than spare connections.
    all = for _ <- 1..30, do: Task.async(fn -> request(port, "GET", "/many/100000") end)
    for task <- all, do: assert({200, <<"x", _::binary>>, _} = Task.await(task, 20_000))
  end

  test "a visitor waits for a busy Perimetr, but not for one that is gone", %{dir: dir} do
    port = edge(dir, %{patience: 0})
    assert {503, _, _} = request(port, "GET", "/hello")
    home(dir, port, %{spare: 1})
    linked(1)
    all = for _ <- 1..20, do: Task.async(fn -> request(port, "GET", "/many/1000") end)
    for task <- all, do: assert({200, _, _} = Task.await(task, 20_000))
    linked(1)
    stop_supervised!(External)
    until(fn -> PerimetrEdge.Links.count() == 0 end)
    assert {503, _, _} = request(port, "GET", "/hello")
  end

  # Every address of 127.0.0.0/8 is there without a setting only on Linux.
  @tag :linux
  test "a few addresses cannot take all the places on the VPS", %{dir: dir} do
    port = edge(dir)
    home(dir, port)
    linked()

    # They connect and say nothing.
    held =
      for n <- 2..4, _ <- 1..200 do
        {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, ip: {127, 0, 0, n}, active: false)
        socket
      end

    until(fn -> length(Registry.lookup(PerimetrEdge.Addresses, {127, 0, 0, 4})) >= 100 end)
    # Ten colleagues behind another one.
    all = for _ <- 1..60, do: Task.async(fn -> request(port, "GET", "/hello") end)
    for task <- all, do: assert({200, _, _} = Task.await(task, 20_000))
    for socket <- held, do: :gen_tcp.close(socket)
  end

  test "a WebSocket works through the link", %{dir: dir} do
    port = edge(dir)
    home(dir, port)
    linked()
    {:ok, socket} = browser(port)

    :ok =
      :ssl.send(
        socket,
        "GET /socket HTTP/1.1\r\nhost: #{@site}\r\nconnection: Upgrade\r\nupgrade: websocket\r\n" <>
          "sec-websocket-version: 13\r\nsec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
      )

    {:ok, "HTTP/1.1 101" <> _} = :ssl.recv(socket, 0, 5_000)
    # "hi" with a mask of zeros.
    :ok = :ssl.send(socket, <<0x81, 0x82, 0::32, "hi">>)
    assert {:ok, <<0x81, 7, "echo hi">>} = :ssl.recv(socket, 9, 5_000)
  end

  test "names that are not ours get no certificate", %{dir: dir} do
    port = edge(dir)
    assert {:error, _} = browser(port, "other.test")
    assert {:error, _} = :ssl.connect(~c"127.0.0.1", port, [verify: :verify_none], 5_000)
  end

  describe "both sides prove who they are" do
    test "the VPS takes no other Perimetr", %{dir: dir} do
      port = edge(dir)
      for name <- ~w(other web), do: refute_link(dir, port, name)
      # And nobody without a certificate.
      options = [
        :binary,
        active: false,
        verify: :verify_none,
        versions: [:"tlsv1.3"],
        server_name_indication: ~c"link.perimetr.internal",
        log_level: :none
      ]

      with {:ok, socket} <- :ssl.connect(~c"127.0.0.1", port, options, 5_000),
           do: assert({:error, _} = :ssl.recv(socket, 0, 2_000))

      assert PerimetrEdge.Links.count() == 0
    end

    defp refute_link(dir, port, name) do
      more = %{cert: Path.join(dir, name <> ".crt"), key: Path.join(dir, name <> ".key")}
      home(dir, port, more)
      Process.sleep(500)
      assert PerimetrEdge.Links.count() == 0
      stop_supervised!(External)
    end

    test "Perimetr gives nothing to another VPS", %{dir: dir} do
      more = %{link_cert: Path.join(dir, "other.crt"), link_key: Path.join(dir, "other.key")}
      port = edge(dir, more)
      home(dir, port)
      Process.sleep(700)
      assert PerimetrEdge.Links.count() == 0
    end
  end

  # Whoever broke into the VPS holds its key and writes into the link itself.
  describe "from a broken VPS" do
    defp broken(dir, pages) do
      {:ok, listener} =
        :ssl.listen(0,
          mode: :binary,
          active: false,
          certfile: Path.join(dir, "edge.crt"),
          keyfile: Path.join(dir, "edge.key"),
          alpn_preferred_protocols: ["perimetr-link/1"]
        )

      {:ok, {_, port}} = :ssl.sockname(listener)
      home(dir, port, %{pages: pages, spare: 1})
      listener
    end

    defp inject(listener, text) do
      {:ok, raw} = :ssl.transport_accept(listener, 5_000)
      {:ok, socket} = :ssl.handshake(raw, 5_000)
      :ok = :ssl.send(socket, [<<1, 9>>, "127.0.0.1", text])
      {:ok, <<1>>} = :ssl.recv(socket, 1, 5_000)
      answer(socket)
    end

    test "nothing internal can be reached", %{dir: dir} do
      # The real pages, but nobody may sign in.
      listener = broken(dir, nil)

      paths =
        ~w(/drive /drive/ /drive/download?id=1 /drive/open /app /app/login /app/list /dav /dav/x
           /manage /employees/1 /employees/new /audit /computers /password /setup /recover
           /language /live/websocket /health /qa/revision /office-assets /start /session-state
           /command /web-apps/apps/api/documents/api.js //drive /./drive /%64rive /x/../drive)

      for host <- [@site, "192.168.50.135:8443", "127.0.0.1", "localhost:47631", "", "x"],
          method <- ~w(GET POST PROPFIND PUT HEAD),
          path <- paths do
        text = "#{method} #{path} HTTP/1.1\r\nhost: #{host}\r\nconnection: close\r\n\r\n"
        {status, body, _} = inject(listener, text)

        assert status in [400, 403, 404, 405],
               "#{method} #{path} for #{host} answered #{status} #{body}"
      end
    end

    test "the address of the editor answers only to its own name and without a session never",
         %{dir: dir} do
      listener = broken(dir, nil)

      for path <-
            ~w(/ /drive /doc/1/c /cache/files/data/1/x /meta/formats /command /session-state) do
        text = "GET #{path} HTTP/1.1\r\nhost: #{@docs}\r\nconnection: close\r\n\r\n"
        assert {403, _, _} = inject(listener, text)
      end
    end
  end

  test "without Perimetr there is a short page, and later everything works again", %{dir: dir} do
    port = edge(dir)
    assert {503, page, head} = request(port, "GET", "/")
    assert page =~ "временно недоступ"
    refute page =~ ~r/link|tls|error|127\.0/i
    assert head =~ "no-store"

    home(dir, port)
    linked()
    assert {200, _, _} = request(port, "GET", "/")
    stop_supervised!(External)
    until(fn -> PerimetrEdge.Links.count() == 0 end)
    assert {503, _, _} = request(port, "GET", "/")
    home(dir, port)
    linked()
    assert {200, _, _} = request(port, "GET", "/")

    # The VPS starts again on its old port.
    stop_supervised!(PerimetrEdge)
    ^port = edge(dir, %{port: port})
    linked()
    assert {200, _, _} = request(port, "GET", "/")
  end

  test "a stream that nobody reads holds little memory and stops no other", %{dir: dir} do
    port = edge(dir)
    home(dir, port)
    linked()
    before = memory()
    {:ok, socket} = browser(port)
    size = 200_000_000

    :ok =
      :ssl.send(
        socket,
        "POST /slow HTTP/1.1\r\nhost: #{@site}\r\ncontent-length: #{size}\r\n\r\n"
      )

    block = :binary.copy("x", 1_000_000)

    sender =
      Task.async(fn -> for _ <- 1..200, do: :ok = :ssl.send(socket, block) end)

    assert_receive {:slow, page}, 5_000
    Process.sleep(1_500)
    # The sender is held up long before the end, and both ends keep only a part.
    assert Task.yield(sender, 0) == nil
    assert memory() - before < 30_000_000
    # Every browser may do this, so our own part of it counts.
    assert ours() < 500_000
    {time, {200, _, _}} = :timer.tc(fn -> request(port, "GET", "/other") end)
    assert time < 1_000_000
    send(page, :go)
    Task.await(sender, 60_000)
    assert {:ok, "HTTP/1.1 200" <> _} = :ssl.recv(socket, 0, 10_000)
  end

  test "slow readers of one large file hold little memory each", %{dir: dir} do
    :persistent_term.put(Pages, :binary.copy("x", 40_000_000))
    on_exit(fn -> :persistent_term.erase(Pages) end)
    port = edge(dir)
    home(dir, port, %{spare: 8})
    linked(8)
    before = memory()

    slow =
      for _ <- 1..6 do
        {:ok, socket} = browser(port)
        :ok = :ssl.send(socket, "GET /shared HTTP/1.1\r\nhost: #{@site}\r\n\r\n")
        socket
      end

    Process.sleep(1_500)
    # Together with what the other end keeps, which runs here too.
    held = memory() - before
    assert held < 60_000_000
    for socket <- slow, do: :ssl.close(socket)
    assert {200, body, _} = request(port, "GET", "/shared")
    assert body == :persistent_term.get(Pages)
  end

  # What the connections to the VPS hold on our side.
  defp ours do
    for pid <- Process.list(),
        {:tls, :client, "link" <> _} <- [:proc_lib.get_label(pid)],
        {:binary, all} <- [Process.info(pid, :binary)],
        {id, size, _} <- all,
        uniq: true do
      {id, size}
    end
    |> Enum.reduce(0, fn {_, size}, sum -> sum + size end)
  end

  defp memory do
    for pid <- Process.list(), do: :erlang.garbage_collect(pid)
    :erlang.memory(:total)
  end

  test "one stream keeps to its speed", %{dir: dir} do
    port = edge(dir)
    home(dir, port, %{rate: 2_000_000})
    linked()
    # The first second is free, so that a page opens at once.
    {time, {200, "8000000", _}} =
      :timer.tc(fn -> request(port, "POST", "/size", body: :binary.copy("x", 8_000_000)) end)

    assert time in 2_500_000..5_000_000

    {time, {200, _, _}} = :timer.tc(fn -> request(port, "GET", "/many/8000000") end)
    assert time in 2_500_000..5_000_000
  end
end
