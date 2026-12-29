defmodule PerimetrCloud.Office.EngineMacTest do
  # A small server in the place of the editor, in the real sandbox of this Mac.
  use ExUnit.Case, async: false
  alias PerimetrCloud.Files
  alias PerimetrCloud.Office.{Engine, Http, SandboxMac, Vendor}
  import ExUnit.CaptureLog

  @moduletag :mac
  @moduletag timeout: 180_000

  @editor ~S"""
  const fs = require('fs'), http = require('http'), path = require('path');
  const config = fs.readFileSync(path.join(process.env.NODE_CONFIG_DIR, 'local.json'), 'utf8');
  if (fs.existsSync('broken')) { console.log(config); process.exit(3); }
  const attempt = act => { try { return act(); } catch (e) { return 'refused ' + e.code; } };
  const write = file => attempt(() => { fs.writeFileSync(file, 'x'); return 'written'; });
  http.createServer((request, response) => {
    const at = decodeURIComponent(request.url);
    if (at === '/healthcheck') return response.end('true');
    if (at.startsWith('/web-apps/'))
      return response.end("x;const ver = '/10.0.0-ffffffffffffffffffffffffffffffff';y");
    if (at === '/config') return response.end(config);
    if (at === '/mode') return response.end(process.env.NODE_ENV);
    if (at === '/leak') {
      global.leak = Buffer.alloc(96 * 1024 * 1024, 7);
      return response.end('leaked');
    }
    if (at === '/die') process.exit(3);
    if (at === '/store') return response.end(write(JSON.parse(config).storage.fs.folderPath + '/stored'));
    if (at === '/temp') return response.end(write(require('os').tmpdir() + '/temporary'));
    if (at.startsWith('/write/')) return response.end(write(at.slice(6)));
    if (at.startsWith('/read/'))
      return response.end(attempt(() => fs.readFileSync(at.slice(5), 'utf8')));
    if (at.startsWith('/get/'))
      return http.get(at.slice(5), answer => answer.pipe(response))
        .on('error', e => response.end('refused ' + e.code));
    response.end('?');
  }).listen(8000, '');
  """

  defmodule Ours do
    import Plug.Conn
    def init(opts), do: opts
    def call(conn, _), do: send_resp(conn, 200, "ours " <> conn.request_path)
  end

  setup do
    home = Path.join(System.tmp_dir!(), "e" <> Files.random(4))
    for name <- ["", "state"], do: Files.mkdir!(Path.join(home, name))
    File.write!(Path.join(home, "state/secret"), "secret")
    app = editor(home, Vendor.name())

    on_exit(fn ->
      Engine.cleanup(home)
      File.rm_rf!(home)
    end)

    Engine.prepare!(home)

    start_supervised!(
      {Bandit, plug: Ours, ip: {:local, Engine.gateway_socket(home)}, port: 0, startup_log: false}
    )

    %{home: home, app: app}
  end

  defp editor(home, name) do
    app = Path.join([home, "engine", name, "app"])
    place = Path.join(app, "server/DocService")
    for dir <- ["sources", "../../config"], do: File.mkdir_p!(Path.expand(dir, place))
    File.mkdir_p!(Path.join(app, "server/FileConverter/bin"))
    for file <- ~w(default production-mac), do: File.write!("#{app}/config/#{file}.json", "{}")
    File.write!(Path.join(place, "sources/server.js"), @editor)
    node = Path.join(System.fetch_env!("PERIMETR_TEST_PACKAGE"), "office-tools/node")
    {_, 0} = System.cmd("/bin/cp", ["-c", node, Path.join(place, "docservice")])
    app
  end

  defp engine(ctx, more), do: {Engine, Map.merge(%{home: ctx.home, retry: [0]}, more)}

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
        assert engine.socket == Path.join(ctx.home, "run/engine.sock")
        assert engine.prefix == "/10.0.0-" <> String.duplicate("f", 32)
        assert engine.key =~ ~r/\A[0-9a-f]{64}\z/
        assert Engine.unlimited() == ["memory", "processor", "processes"]
        assert get(engine, "/mode") == "production-mac"

        # The editor reaches us at the address that documents will name.
        assert get(engine, "/get/" <> engine.inside <> "/in/x") == "ours /in/x"

        config = engine |> get("/config") |> Jason.decode!()
        settings = config["services"]["CoAuthoring"]

        for name <- ~w(browser inbox outbox session),
            do: assert(settings["secret"][name]["string"] == engine.key)

        assert settings["token"]["enable"]["browser"]
        assert settings["utils"]["utils_common_fontdir"] == Path.join(ctx.app, "core-fonts")
        assert config["storage"]["fs"]["secretString"] != engine.key

        # The key is not on the disk, not in a command, not in the state of the process.
        for file <- Path.wildcard(Path.join(work, "**")),
            File.regular?(file),
            do: refute(File.read!(file) =~ engine.key, file)

        {processes, 0} = System.cmd("/bin/ps", ["-axww", "-o", "command="])
        assert processes =~ Path.join(ctx.app, "server/DocService/docservice")
        refute processes =~ engine.key
        refute inspect(:sys.get_status(Engine), limit: :infinity) =~ engine.key
        refute File.exists?(Path.join(work, "lib/old"))

        # Its own programs and our data are closed, its files are not.
        for path <- [Path.join(ctx.app, "x"), Path.join(ctx.home, "x"), engine.socket <> "x"],
            do: assert("refused EPERM" == get(engine, "/write" <> path), path)

        assert get(engine, "/read" <> Path.join(ctx.home, "state/secret")) == "refused EPERM"
        assert get(engine, "/temp") == "written"
        assert get(engine, "/store") == "written"
        assert File.exists?(Path.join(Path.dirname(engine.files), "stored"))

        # A conversion is deleted by what it holds, never through a link.
        for {name, text} <- [{"conv_a", "ours"}, {"conv_b", "other"}, {"kept", "ours"}] do
          File.mkdir_p!(Path.join(engine.files, name))
          File.write!(Path.join([engine.files, name, "origin.docx"]), text)
        end

        away = Path.join(ctx.home, "away")
        File.mkdir_p!(away)
        File.write!(Path.join(away, "origin.docx"), "ours")
        File.ln_s!(away, Path.join(engine.files, "conv_c"))
        File.mkdir_p!(Path.join(engine.files, "conv_d"))

        File.ln_s!(
          Path.join(away, "origin.docx"),
          Path.join(engine.files, "conv_d/origin.docx")
        )

        assert Engine.discard(engine, "docx", Files.sha256("ours")) == {"", 0}
        refute File.exists?(Path.join(engine.files, "conv_a"))
        assert File.exists?(Path.join(engine.files, "conv_b/origin.docx"))
        assert File.exists?(Path.join(engine.files, "kept/origin.docx"))
        assert File.exists?(Path.join(away, "origin.docx"))

        Http.request(engine.socket, "GET", "/die")
        assert_receive :lost, 10_000
        wait_for(fn -> match?({:ok, %{key: key}} when key != engine.key, Engine.current()) end)
        {:ok, next} = Engine.current()
        assert get(next, "/healthcheck") == "true"

        stop_supervised!(Engine)
        refute File.exists?(work)
        assert SandboxMac.running(ctx.app) == []
        assert Http.request(next.socket, "GET", "/healthcheck") == {:error, :interrupted}
        send(test, {:key, engine.key})
      end)

    assert_received {:key, key}
    refute log =~ key
  end

  test "a start that fails has a reason, and its last words are kept without the key", ctx do
    File.write!(Path.join(ctx.app, "server/DocService/broken"), "")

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
    File.rm_rf!(Path.join(ctx.home, "engine"))
    start_supervised!(engine(ctx, %{retry: [60]}))
    wait_for(fn -> Engine.status() != :starting end)
    assert {:failed, "the editor is not installed" <> _} = Engine.status()
    stop_supervised!(Engine)
  end

  test "an editor of an earlier release is ended too", ctx do
    old = editor(ctx.home, "1.0.0-aaaaaaaaaaaa")
    work = Path.join(ctx.home, "work")
    Files.mkdir!(work)

    port =
      SandboxMac.open(
        [app: old, work: work, run: Path.join(ctx.home, "run")],
        ["-e", "setInterval(() => {}, 1000)"]
      )

    assert [_] = SandboxMac.running(old)
    assert Engine.cleanup(ctx.home) == :ok
    assert_receive {^port, {:exit_status, _}}, 5000
    assert SandboxMac.running(old) == []
    refute File.exists?(work)
  end

  test "restarts the editor on macOS when its processes exceed the memory limit", ctx do
    test = self()

    log =
      capture_log(fn ->
        start_supervised!(
          engine(ctx, %{
            lost: fn -> send(test, :lost) end,
            mac_memory_limit: 80 * 1_048_576,
            mac_memory_check: 100
          })
        )

        wait_for(fn -> Engine.status() == :ready end)
        assert_received :lost
        {:ok, first} = Engine.current()
        assert get(first, "/leak") == "leaked"

        assert_receive :lost, 10_000
        wait_for(fn -> match?({:ok, %{key: key}} when key != first.key, Engine.current()) end)
        {:ok, second} = Engine.current()
        assert get(second, "/healthcheck") == "true"
        stop_supervised!(Engine)
      end)

    assert log =~ "exceeded memory limit"
  end
end
