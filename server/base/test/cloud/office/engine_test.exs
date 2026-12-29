Code.require_file("../office_fixtures.exs", __DIR__)
Code.require_file("../office_programs.exs", __DIR__)

defmodule PerimetrCloud.Office.EngineTest do
  use ExUnit.Case, async: false
  alias PerimetrCloud.Files
  alias PerimetrCloud.Office.{Engine, Http, Jwt, Result, Sandbox, Vendor}
  import Bitwise
  import ExUnit.CaptureLog

  @key String.duplicate("k", 64)

  setup do
    {:ok, PerimetrCloud.OfficePrograms.setup()}
  end

  defp calls(ctx),
    do: ctx.bin |> Path.join("calls") |> File.read!() |> String.split("\n", trim: true)

  defmodule Healthy do
    import Plug.Conn
    def init(opts), do: opts
    def call(%{path_info: ["healthcheck"]} = conn, _), do: send_resp(conn, 200, "true")

    def call(%{path_info: ["web-apps" | _]} = conn, _),
      do: send_resp(conn, 200, "x;const ver = '/10.0.0-#{String.duplicate("f", 32)}';y")
  end

  defp serve(socket, plug) do
    File.rm(socket)

    start_supervised!({Bandit, plug: plug, ip: {:local, socket}, port: 0, startup_log: false},
      id: socket
    )
  end

  defp wait_for(check, left \\ 200) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("timeout")
      true -> Process.sleep(25) && wait_for(check, left - 1)
    end
  end

  @tag :unix
  test "the socket folder is private, long paths are refused", ctx do
    dir = Engine.prepare!(ctx.home)
    assert band(File.stat!(dir).mode, 0o777) == 0o700
    # An older version left it open to a stranger.
    File.chmod!(dir, 0o711)
    assert Engine.prepare!(ctx.home) == dir
    assert band(File.stat!(dir).mode, 0o777) == 0o700

    # What the address of a socket holds.
    limit = if Files.mac?(), do: 103, else: 107

    long =
      Path.join(
        ctx.home,
        String.duplicate("x", limit - byte_size(ctx.home) - byte_size("/run/gateway.sock") - 1)
      )

    File.mkdir!(long)
    File.chmod!(long, 0o700)
    assert byte_size(Engine.gateway_socket(long)) == limit
    assert Engine.prepare!(long)
    File.mkdir!(long <> "y")
    File.chmod!(long <> "y", 0o700)
    assert_raise PerimetrCloud.Refused, ~r/too long/, fn -> Engine.prepare!(long <> "y") end

    File.chmod!(ctx.home, 0o755)
    assert_raise PerimetrCloud.Refused, fn -> Engine.prepare!(ctx.home) end
  end

  defp engine(ctx, more \\ %{}),
    do: {Engine, Map.merge(%{home: ctx.home, programs: ctx.programs, retry: [0]}, more)}

  defp starts(ctx), do: Enum.count(calls(ctx), &String.starts_with?(&1, "--user --scope"))

  @tag :linux
  test "start, readiness, a key that never reaches a command line, loss and restart", ctx do
    test = self()
    socket = Path.join([ctx.home, "run", "engine.sock"])
    work = Path.join(ctx.home, "work")
    File.mkdir_p!(Path.join(work, "lib/old"))

    log =
      capture_log(fn ->
        start_supervised!(engine(ctx, %{lost: fn -> send(test, :lost) end}))
        assert Engine.status() == :starting
        assert Engine.current() == :error
        wait_for(fn -> File.exists?(Path.join(ctx.bin, "running")) end)
        serve(socket, Healthy)
        wait_for(fn -> Engine.status() == :ready end)

        {:ok, engine} = Engine.current()
        assert engine.socket == socket
        assert engine.prefix == "/10.0.0-" <> String.duplicate("f", 32)
        assert engine.key =~ ~r/\A[0-9a-f]{64}\z/
        assert Engine.unlimited() == []

        config = ctx.bin |> Path.join("config") |> File.read!() |> Jason.decode!()
        settings = config["services"]["CoAuthoring"]

        assert settings["token"]["enable"] == %{
                 "browser" => true,
                 "request" => %{"inbox" => true, "outbox" => true}
               }

        for name <- ~w(browser inbox outbox session),
            do: assert(settings["secret"][name]["string"] == engine.key)

        assert settings["request-filtering-agent"] == %{"allowPrivateIPAddress" => true}
        links = config["storage"]["fs"]["secretString"]
        assert links =~ ~r/\A[0-9a-f]{64}\z/ and links != engine.key
        assert File.read!(Path.join(ctx.bin, "config-mode")) == "600\n"
        refute File.exists?(Path.join(work, "local.json"))
        refute File.read!(Path.join(ctx.bin, "calls")) =~ engine.key
        refute inspect(:sys.get_status(Engine), limit: :infinity) =~ engine.key
        # Nothing of the last run is left for this one.
        refute File.exists?(Path.join(work, "lib/old"))

        run = Enum.find(calls(ctx), &String.starts_with?(&1, "--user --scope"))
        folder = Vendor.folder(ctx.home)

        for part <- [
              "--unit=" <> Sandbox.scope(ctx.home),
              "--property=MemoryMax=4294967296 ",
              "--property=MemorySwapMax=0 ",
              "--property=CPUQuota=200% ",
              "--property=TasksMax=512 ",
              "/usr/bin/bwrap --unshare-user ",
              "--unshare-net ",
              "--disable-userns ",
              "--die-with-parent ",
              "--ro-bind #{folder}/var/www/onlyoffice /var/www/onlyoffice ",
              "--ro-bind #{folder}/etc/onlyoffice /etc/onlyoffice ",
              "--bind #{work}/lib /var/lib/onlyoffice ",
              "--bind #{ctx.home}/run /run/perimetr "
            ],
            do: assert(run =~ part)

        # The installation itself is not among the folders.
        refute run =~ ~r"bind(-try)? #{ctx.home}/? "
        refute run =~ "state"

        # The engine dies.
        stop_supervised!(socket)
        File.rm!(Path.join(ctx.bin, "running"))
        assert_receive :lost, 5000
        wait_for(fn -> starts(ctx) == 2 end)
        assert Engine.current() == :error
        serve(socket, Healthy)
        wait_for(fn -> Engine.status() == :ready end)
        {:ok, next} = Engine.current()
        refute next.key == engine.key

        stop_supervised!(Engine)
        refute File.exists?(Path.join(ctx.bin, "running"))
        # Documents were in there.
        refute File.exists?(work)
        assert Engine.status() == :starting
        send(test, {:key, engine.key})
      end)

    assert_received {:key, key}
    refute log =~ key
  end

  @tag :linux
  test "a start that fails has a reason, and its last words are kept without the key", ctx do
    File.touch!(Path.join(ctx.bin, "broken"))

    log =
      capture_log(fn ->
        start_supervised!(engine(ctx, %{retry: [60]}))
        wait_for(fn -> Engine.status() != :starting end)
      end)

    assert {:failed, "the editor ended during the start"} = Engine.status()
    config = ctx.bin |> Path.join("config") |> File.read!() |> Jason.decode!()
    assert log =~ "outbox"
    refute log =~ config["services"]["CoAuthoring"]["secret"]["inbox"]["string"]
    refute log =~ config["storage"]["fs"]["secretString"]
    refute File.exists?(Path.join(ctx.home, "work/local.json"))
    stop_supervised!(Engine)
  end

  @tag :capture_log
  @tag :linux
  test "without a prepared editor, or beside one that does not stop, nothing starts", ctx do
    File.touch!(Path.join(ctx.bin, "stuck"))
    start_supervised!(engine(ctx, %{retry: [60]}))
    wait_for(fn -> Engine.status() != :starting end)
    assert {:failed, "the last editor could not be stopped: busy"} = Engine.status()
    stop_supervised!(Engine)
    File.rm!(Path.join(ctx.bin, "stuck"))
    File.rm_rf!(Vendor.folder(ctx.home))
    start_supervised!(engine(ctx, %{retry: [60]}))
    wait_for(fn -> Engine.status() != :starting end)
    assert {:failed, "the editor is not installed; run install.sh again"} = Engine.status()
    assert starts(ctx) == 0
    stop_supervised!(Engine)
  end

  @tag :capture_log
  @tag :unix
  test "a missing editor is prepared from the file beside the releases", ctx do
    File.rm_rf!(Vendor.folder(ctx.home))

    programs =
      System.tmp_dir!() |> Path.join("p" <> PerimetrCloud.Files.random(4)) |> Path.expand()

    on_exit(fn -> File.rm_rf!(programs) end)
    package = Path.join(programs, "releases/0123456789ab")
    file = Vendor.supplied(package)
    assert Path.dirname(file) == Path.join(programs, "editor")
    File.mkdir_p!(package)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "short")

    # The check of the file is the first step of the preparation.
    start_supervised!(engine(ctx, %{retry: [60], package: package}))
    wait_for(fn -> Engine.status() != :starting end)
    assert {:failed, "the package of the editor has 5 of " <> _} = Engine.status()
    refute Vendor.ready?(ctx.home)
    stop_supervised!(Engine)
  end

  @tag :linux
  test "a limit that this server does not keep is named", ctx do
    File.rm!(Path.join(ctx.bin, "group/cpu.max"))

    log =
      capture_log(fn ->
        start_supervised!(engine(ctx))
        wait_for(fn -> File.exists?(Path.join(ctx.bin, "running")) end)
        serve(Path.join([ctx.home, "run", "engine.sock"]), Healthy)
        wait_for(fn -> Engine.status() == :ready end)
        assert Engine.unlimited() == ["processor"]
        stop_supervised!(Engine)
      end)

    assert log =~ "no limit for processor"
  end

  @tag :linux
  test "the engine may send its last exports before it is stopped, but not forever", ctx do
    test = self()
    socket = Path.join([ctx.home, "run", "engine.sock"])
    running = Path.join(ctx.bin, "running")
    {:ok, saved} = Agent.start_link(fn -> false end)
    :persistent_term.put(__MODULE__, {test, saved, running})
    start_supervised!(engine(ctx, %{saved: fn -> Agent.get(saved, & &1) end}))
    wait_for(fn -> File.exists?(running) end)
    serve(socket, __MODULE__.Last)
    wait_for(fn -> Engine.status() == :ready end)
    {:ok, engine} = Engine.current()
    {time, _} = :timer.tc(fn -> stop_supervised!(Engine) end)
    # It was asked while it still ran, and its key counted until the end.
    assert_received {:last, true, key}
    assert key == {:ok, engine.key, socket}
    assert time < 5_000_000
    refute File.exists?(running)
  end

  defmodule Last do
    import Plug.Conn
    def init(opts), do: opts

    def call(%{method: "PUT", path_info: ["internal", "cluster", "inactive"]} = conn, _) do
      {test, saved, running} = :persistent_term.get(PerimetrCloud.Office.EngineTest)
      send(test, {:last, File.exists?(running), PerimetrCloud.Office.Engine.key()})
      Agent.update(saved, fn _ -> true end)
      # The real one answers only after half a minute.
      Process.sleep(20_000)
      send_resp(conn, 200, "")
    end

    def call(conn, opts), do: PerimetrCloud.Office.EngineTest.Healthy.call(conn, opts)
  end

  describe "tokens" do
    test "only ours, only HS256, only until they expire" do
      soon = System.os_time(:second) + 60
      token = Jwt.sign(%{payload: %{key: "k"}, exp: soon}, @key)
      assert Jwt.verify(token, @key) == {:ok, %{"key" => "k"}}
      assert Jwt.verify(token, "other") == :error
      assert Jwt.verify(token <> "x", @key) == :error
      assert Jwt.verify("a.b", @key) == :error
      assert Jwt.verify(Jwt.sign(%{payload: %{}, exp: soon - 61}, @key), @key) == :error
      assert Jwt.verify(Jwt.sign(%{payload: %{}}, @key), @key) == :error
      assert Jwt.verify(Jwt.sign(%{payload: "x", exp: soon}, @key), @key) == :error

      [_, body, _] = String.split(token, ".")
      head = Base.url_encode64(~s({"alg":"none"}), padding: false)

      signature =
        :crypto.mac(:hmac, :sha256, @key, head <> "." <> body)
        |> Base.url_encode64(padding: false)

      assert Jwt.verify(Enum.join([head, body, signature], "."), @key) == :error
    end
  end

  describe "results" do
    # Sends raw answers, one per connection.
    defp raw(ctx, answers) do
      socket = Path.join(ctx.home, "s")
      File.rm(socket)
      {:ok, listen} = :gen_tcp.listen(0, [:binary, ip: {:local, socket}, active: false])
      test = self()

      spawn_link(fn ->
        for answer <- answers do
          {:ok, client} = :gen_tcp.accept(listen)
          {:ok, request} = :gen_tcp.recv(client, 0)
          send(test, {:request, request})

          for part <- List.wrap(answer),
              do: if(is_integer(part), do: Process.sleep(part), else: :gen_tcp.send(client, part))

          :gen_tcp.close(client)
        end

        Process.sleep(:infinity)
      end)

      socket
    end

    defp ok(length, body), do: "HTTP/1.1 200 OK\r\nContent-Length: #{length}\r\n\r\n" <> body

    @tag :unix
    test "a whole answer", ctx do
      socket = raw(ctx, [ok(4, "data")])
      assert Result.read(socket, "/x?a=b") == {:ok, "data"}
      assert_received {:request, "GET /x?a=b HTTP/1.1\r\n" <> _}
    end

    @tag :unix
    test "an interrupted read is repeated twice, then given up", ctx do
      socket = raw(ctx, [ok(4, "da"), "", ok(4, "data")])
      assert Result.read(socket, "/x") == {:ok, "data"}
      socket = raw(ctx, [ok(4, "da"), ok(4, "da"), ok(4, "da"), ok(4, "data")])
      assert Result.read(socket, "/x") == {:error, :interrupted}
    end

    @tag :unix
    test "silence and the end of the window interrupt", ctx do
      socket = raw(ctx, [[ok(4, "da"), 1200, "ta"], ok(4, "data")])
      assert Result.read(socket, "/x", read: 1000) == {:ok, "data"}
      socket = raw(ctx, [ok(4, "da"), [ok(4, "d"), 400, "a", 400, "ta"]])
      assert Result.read(socket, "/x", read: 5000, window: 200) == {:error, :interrupted}
      assert Result.read(Path.join(ctx.home, "none"), "/x") == {:error, :interrupted}
      # Never silent, but never ready either.
      socket = raw(ctx, [[ok(4, "d"), 60, "a", 60, "t", 60, "a"], ok(4, "data")])
      assert Result.read(socket, "/x", read: 5000, whole: 100) == {:ok, "data"}
    end

    @tag :unix
    test "refusals and odd answers are final", ctx do
      for answer <- [
            "HTTP/1.1 404 Not Found\r\nContent-Length: 1\r\n\r\nx",
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nx\r\n0\r\n\r\n",
            "HTTP/1.1 200 OK\r\n\r\ndata",
            ok(0, ""),
            ok("4\r\nContent-Length: 5", "data")
          ] do
        socket = raw(ctx, [answer, ok(4, "data")])

        assert {answer, Result.read(socket, "/x")} == {answer, {:error, :refused}}
      end
    end

    test "only links to this document and our engine" do
      origin = "https://10.0.0.1:8444"
      good = "/cache/files/data/k1/output.docx/output.docx?md5=a&expires=1"

      for base <- [origin, "http://127.0.0.1", "http://localhost"],
          do: assert(Result.path(base <> good, origin, "k1") == {:ok, good})

      assert {:ok, _} = Result.path(origin <> "/cache/files/data/k1_12/a?b", origin, "k1")

      for bad <- [
            "https://10.0.0.2:8444" <> good,
            "http://localhost:81" <> good,
            origin <> "/cache/files/data/k2/output.docx?a",
            origin <> "/cache/files/data/k1x/output.docx?a",
            origin <> "/cache/files/data/k1/../k2/a?b",
            origin <> "/cache/files/data/k1/%2e%2e/a?b",
            origin <> "/cache/files/data/k1/%25/a?b",
            origin <> good <> "#x",
            origin <> "/other/k1/",
            ""
          ],
          do: assert({bad, Result.path(bad, origin, "k1")} == {bad, :error})
    end
  end

  @tag :unix
  test "answers over the limit are refused", ctx do
    Engine.prepare!(ctx.home)
    socket = Path.join([ctx.home, "run", "engine.sock"])
    serve(socket, Healthy)
    assert {:ok, 200, _, "true"} = Http.request(socket, "GET", "/healthcheck")
    assert {:error, :too_large} = Http.request(socket, "GET", "/healthcheck", [], nil, limit: 3)
  end
end
