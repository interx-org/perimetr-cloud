defmodule PerimetrCloud.Office.EngineWindowsTest do
  # A small program in the place of the editor, in the real container.
  use ExUnit.Case, async: false
  alias PerimetrCloud.Files
  alias PerimetrCloud.Office.{Container, Engine, Http, Link, Vendor}
  import ExUnit.CaptureLog

  @moduletag :windows

  @editor ~S"""
  using System; using System.IO; using System.Net; using System.Net.Sockets; using System.Text;
  using System.Text.RegularExpressions;
  [assembly: System.Runtime.Versioning.TargetFramework(".NETFramework,Version=v4.8")]
  static class Editor
  {
      static string config = File.ReadAllText(Path.Combine(Environment.GetEnvironmentVariable("NODE_CONFIG_DIR"), "local.json"));

      static void Main()
      {
          if (File.Exists("broken")) { Console.WriteLine(config); Environment.Exit(3); }
          int port = int.Parse(Regex.Match(config, "\"port\":([0-9]+)").Groups[1].Value);
          var listener = new TcpListener(IPAddress.Loopback, port); listener.Start();
          while (true) using (var client = listener.AcceptTcpClient()) try { Serve(client.GetStream()); } catch (IOException) { }
      }

      static void Serve(Stream stream)
      {
          var head = new StringBuilder(); int c;
          while (!head.ToString().EndsWith("\r\n\r\n")) { if ((c = stream.ReadByte()) < 0) return; head.Append((char)c); }
          string path = Uri.UnescapeDataString(head.ToString().Split(' ')[1]);
          var body = Encoding.UTF8.GetBytes(Answer(path));
          var start = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: " + body.Length + "\r\n\r\n");
          stream.Write(start, 0, start.Length); stream.Write(body, 0, body.Length); stream.Flush();
      }

      // Like Node.js, which looks at every folder above a file before it copies there.
      static string Store()
      {
          string at = Regex.Match(config, "\"folderPath\":\"([^\"]+)\"").Groups[1].Value.Replace(@"\\", @"\");
          try
          {
              File.WriteAllText(at + @"\stored", "x");
              int root = at.IndexOf('\\', at.StartsWith(@"\\?\") ? 4 : 0);
              for (; at.Length > root; at = at.Substring(0, at.LastIndexOf('\\'))) File.GetAttributes(at);
              return "stored";
          }
          catch (Exception error) { return "refused " + error.GetType().Name + " " + at; }
      }

      static string Answer(string path)
      {
          if (path == "/healthcheck") return "true";
          if (path.StartsWith("/web-apps/")) return "x;const ver = '/10.0.0-ffffffffffffffffffffffffffffffff';y";
          if (path == "/config") return config;
          if (path == "/mode") return Environment.GetEnvironmentVariable("NODE_ENV");
          if (path == "/die") Environment.Exit(3);
          if (path == "/store") return Store();
          try
          {
              if (path.StartsWith("/get/")) return new WebClient().DownloadString(path.Substring(5));
              if (path.StartsWith("/write/")) { File.WriteAllText(path.Substring(7), "x"); return "written"; }
          }
          catch (Exception error) { return "refused " + error.GetType().Name; }
          return "?";
      }
  }
  """

  defmodule Ours do
    import Plug.Conn
    def init(opts), do: opts
    def call(conn, _), do: send_resp(conn, 200, "ours " <> conn.request_path)
  end

  setup_all do
    dir = Path.join(System.tmp_dir!(), "editor-" <> Files.random(4))
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "editor.cs"), @editor)

    csc =
      Path.join(System.fetch_env!("SystemRoot"), "Microsoft.NET/Framework64/v4.0.30319/csc.exe")

    {text, status} = System.cmd(csc, ["/nologo", "/out:editor.exe", "editor.cs"], cd: dir)
    assert {text, status} == {text, 0}
    %{editor: Path.join(dir, "editor.exe")}
  end

  setup ctx do
    home = System.tmp_dir!() |> Path.join("e" <> Files.random(4)) |> Path.expand()
    Files.mkdir!(home)
    app = Path.join(Vendor.folder(home), "app")
    place = Path.join(app, "server/DocService")
    for dir <- [place, Path.join(app, "config")], do: File.mkdir_p!(dir)

    for name <- ~w(default production-windows),
        do: File.write!(Path.join(app, "config/#{name}.json"), "{}")

    File.cp!(ctx.editor, Path.join(place, "docservice.exe"))

    secret = Container.secret()

    pid =
      start_supervised!(
        {Bandit,
         plug: Ours,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [
           transport_module: Link,
           transport_options: [secret: fn -> secret end]
         ]}
      )

    {:ok, {_, number}} = ThousandIsland.listener_info(pid)

    on_exit(fn ->
      Container.stop(home)
      Container.forget(home)
      Container.erase(home)
    end)

    %{home: home, app: app, place: place, gateway: fn -> {number, secret} end}
  end

  defp engine(ctx, more),
    do: {Engine, Map.merge(%{home: ctx.home, gateway: ctx.gateway, retry: [0]}, more)}

  defp wait_for(check, left \\ 1200) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("timeout, status " <> inspect(Engine.status()))
      true -> Process.sleep(25) && wait_for(check, left - 1)
    end
  end

  defp get(engine, path) do
    {:ok, 200, _, body} = Http.request(engine.socket, "GET", URI.encode(path))
    body
  end

  test "start, both ways, a key that stays nowhere, loss and restart", ctx do
    test = self()
    work = Path.join(ctx.home, "work")
    File.mkdir_p!(Path.join(work, "lib/old"))

    log =
      capture_log(fn ->
        start_supervised!(engine(ctx, %{lost: fn -> send(test, :lost) end}))
        wait_for(fn -> Engine.status() == :ready end)
        assert_received :lost
        {:ok, engine} = Engine.current()
        assert {number, <<_::binary-size(64)>>} = engine.socket
        assert is_integer(number)
        assert engine.prefix == "/10.0.0-" <> String.duplicate("f", 32)
        assert engine.key =~ ~r/\A[0-9a-f]{64}\z/
        assert Engine.unlimited() == []
        assert get(engine, "/mode") == "production-windows"

        # The editor reaches us at the address that documents will name.
        assert "http://127.0.0.1:" <> _ = engine.inside
        assert get(engine, "/get/" <> engine.inside <> "/in/x") == "ours /in/x"

        config = engine |> get("/config") |> Jason.decode!()
        settings = config["services"]["CoAuthoring"]
        assert settings["server"]["host"] == "127.0.0.1"

        # With pipes the first conversion would hang the whole editor, see Engine.
        assert config["FileConverter"]["converter"]["spawnOptions"] ==
                 %{"stdio" => "ignore", "timeout" => 240_000}

        for name <- ~w(browser inbox outbox session),
            do: assert(settings["secret"][name]["string"] == engine.key)

        assert settings["token"]["enable"]["browser"]
        assert config["storage"]["fs"]["secretString"] != engine.key

        # The key is not on the disk, and the state of the process does not show it.
        for file <- Path.wildcard(Path.join(work, "**")),
            File.regular?(file),
            do: refute(File.read!(file) =~ engine.key, file)

        refute inspect(:sys.get_status(Engine), limit: :infinity) =~ engine.key
        refute File.exists?(Path.join(work, "lib/old"))

        # Its own folder and ours are closed for writing, its files are not.
        assert "refused" <> _ = get(engine, "/write/" <> Path.join(ctx.app, "x"))
        assert "refused" <> _ = get(engine, "/write/" <> Path.join(ctx.home, "x"))
        File.mkdir_p!(engine.files)
        assert get(engine, "/write/" <> Path.join(engine.files, "x")) == "written"

        assert get(engine, "/store") == "stored"
        assert File.exists?(Path.join(Path.dirname(engine.files), "stored"))

        # A conversion is deleted by what it holds, never through a link.
        for {name, text} <- [{"conv_a", "ours"}, {"conv_b", "other"}, {"kept", "ours"}] do
          File.mkdir_p!(Path.join(engine.files, name))
          File.write!(Path.join([engine.files, name, "origin.docx"]), text)
        end

        away = Path.join(ctx.home, "away")
        File.mkdir_p!(away)
        File.write!(Path.join(away, "origin.docx"), "ours")
        link = engine.files |> Path.join("conv_c") |> String.replace("/", "\\")
        target = String.replace(away, "/", "\\")
        {_, 0} = System.cmd("cmd", ["/c", "mklink", "/J", link, target])
        assert Engine.discard(engine, "docx", Files.sha256("ours")) == {"", 0}
        refute File.exists?(Path.join(engine.files, "conv_a"))
        assert File.exists?(Path.join(engine.files, "conv_b/origin.docx"))
        assert File.exists?(Path.join(engine.files, "kept/origin.docx"))
        assert File.exists?(Path.join(away, "origin.docx"))

        Http.request(engine.socket, "GET", "/die")
        assert_receive :lost, 10_000
        wait_for(fn -> match?({:ok, %{key: key}} when key != engine.key, Engine.current()) end)
        {:ok, next} = Engine.current()
        assert Http.request(engine.socket, "GET", "/healthcheck") == {:error, :interrupted}
        assert get(next, "/healthcheck") == "true"

        stop_supervised!(Engine)
        refute File.exists?(work)
        assert Http.request(next.socket, "GET", "/healthcheck") == {:error, :interrupted}
        send(test, {:key, engine.key})
      end)

    assert_received {:key, key}
    refute log =~ key
  end

  test "a start that fails has a reason, and its last words are kept without the key", ctx do
    File.write!(Path.join(ctx.place, "broken"), "")

    log =
      capture_log(fn ->
        start_supervised!(engine(ctx, %{retry: [60]}))
        wait_for(fn -> Engine.status() != :starting end)
      end)

    assert Engine.status() == {:failed, "the editor ended during the start"}
    assert log =~ "outbox" and log =~ "[key]"
    refute log =~ ~r/[0-9a-f]{64}/
    refute File.exists?(Path.join(ctx.home, "work/config/local.json"))
    stop_supervised!(Engine)
  end

  @tag :capture_log
  test "without a prepared editor nothing starts", ctx do
    File.rm_rf!(Vendor.folder(ctx.home))
    start_supervised!(engine(ctx, %{retry: [60]}))
    wait_for(fn -> Engine.status() != :starting end)
    assert {:failed, "the editor is not installed" <> _} = Engine.status()
    stop_supervised!(Engine)
  end

  test "a working editor removes the ones that no release names", ctx do
    programs = System.tmp_dir!() |> Path.join("p" <> Files.random(4)) |> Path.expand()
    on_exit(fn -> File.rm_rf!(programs) end)
    package = Path.join(programs, "releases/0123456789ab")
    File.mkdir_p!(package)
    File.write!(Path.join(package, "office-engine"), Vendor.name())
    old = Path.join(ctx.home, "engine/1.0.0-aaaaaaaaaaaa")
    File.mkdir_p!(Path.join(old, "app"))
    start_supervised!(engine(ctx, %{package: package}))
    wait_for(fn -> Engine.status() == :ready end)
    wait_for(fn -> File.ls!(Path.join(ctx.home, "engine")) == [Vendor.name()] end)
    assert Engine.status() == :ready
    stop_supervised!(Engine)
  end

  @tag :capture_log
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
end
