defmodule PerimetrCloud.Office.SandboxMacTest do
  # With the real sandbox of this Mac and the node of our package.
  use ExUnit.Case, async: false
  alias PerimetrCloud.{Files, Mac}
  alias PerimetrCloud.Office.SandboxMac

  @moduletag :mac
  @moduletag timeout: 180_000
  @size 300_000

  setup do
    home = Path.join(System.tmp_dir!(), "s" <> Files.random(4))
    for name <- ["", "state", "work", "run"], do: Files.mkdir!(Path.join(home, name))
    File.write!(Path.join(home, "state/secret"), "secret")
    app = app(home, "app")

    on_exit(fn ->
      SandboxMac.stop(app)
      File.rm_rf!(home)
    end)

    places = [
      app: app,
      work: Path.join(home, "work"),
      run: Path.join(home, "run"),
      cd: Path.join(app, "server/DocService")
    ]

    %{home: home, app: app, places: places}
  end

  # Two programs, as in the editor: the server and a converter that it starts.
  defp app(home, name) do
    app = Path.join(home, name)
    node = Path.join(System.fetch_env!("PERIMETR_TEST_PACKAGE"), "office-tools/node")

    for file <- ["server/DocService/docservice", "server/FileConverter/bin/x2t"] do
      path = Path.join(app, file)
      File.mkdir_p!(Path.dirname(path))
      {_, 0} = System.cmd("/bin/cp", ["-c", node, path])
    end

    app
  end

  defp script(ctx, name, text) do
    path = Path.join(ctx.places[:work], name)
    File.write!(path, text)
    path
  end

  defp wait_for(check, left \\ 200) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("timeout")
      true -> Process.sleep(50) && wait_for(check, left - 1)
    end
  end

  defp up(port), do: assert_receive({^port, {:data, "up\n"}}, 20_000)

  test "only the system and the given folders are open", ctx do
    System.put_env("PERIMETR_SECRET_138", "x")
    on_exit(fn -> System.delete_env("PERIMETR_SECRET_138") end)
    {:ok, foreign} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false)
    {:ok, number} = :inet.port(foreign)

    file =
      script(ctx, "look.js", """
      const fs = require('fs'), cp = require('child_process'), net = require('net');
      const [home, user, beam, port] = process.argv.slice(2);
      const tell = (name, act) => {
        try { act(); console.log(name, 'open'); } catch (e) { console.log(name, e.code); }
      };
      const start = program => () => {
        const {error} = cp.spawnSync(program, ['-e', '0']);
        if (error) throw error;
      };
      tell('state', () => fs.readFileSync(home + '/state/secret'));
      tell('home', () => fs.readdirSync(home));
      tell('user', () => fs.readdirSync(user));
      tell('volumes', () => fs.readdirSync('/Volumes'));
      tell('passwd', () => fs.readFileSync('/etc/passwd'));
      tell('app', () => fs.readdirSync(home + '/app/server'));
      tell('write-app', () => fs.writeFileSync(home + '/app/new', 'x'));
      tell('write-program', () => fs.writeFileSync(home + '/app/server/DocService/docservice', 'x'));
      tell('write-state', () => fs.writeFileSync(home + '/state/new', 'x'));
      tell('write-work', () => fs.writeFileSync(home + '/work/own', 'own'));
      tell('write-temp', () => fs.writeFileSync(require('os').tmpdir() + '/temporary', 'x'));
      tell('shell', start('/bin/sh'));
      tell('converter', start(home + '/app/server/FileConverter/bin/x2t'));
      tell('signal', () => process.kill(Number(beam), 0));
      console.log('env', Object.keys(process.env).filter(x => !x.startsWith('__')).sort().join(' '));
      net.connect(Number(port), '127.0.0.1').on('connect', () => { console.log('network open'); process.exit(); })
        .on('error', e => console.log('network', e.code));
      """)

    places = ctx.places ++ [env: [{"GIVEN", "a b"}]]
    args = [file, ctx.home, System.user_home!(), System.pid(), "#{number}"]
    {text, 0} = SandboxMac.once(places, args, merge: true)
    told = String.split(text, "\n", trim: true)

    for name <- ~w(app write-work write-temp converter),
        do: assert("#{name} open" in told, name <> ": " <> text)

    for name <-
          ~w(state home user volumes passwd write-app write-program write-state shell signal network),
        do: assert("#{name} EPERM" in told, name <> ": " <> text)

    # The shell that starts it may add its own two names.
    assert text =~ ~r/^env GIVEN HOME LANG PATH PWD( SHLVL)? TMPDIR( _)?$/m

    refute text =~ "PERIMETR_SECRET_138"
    assert File.read!(Path.join(ctx.home, "work/own")) == "own"
  end

  test "the exit code and the time limit arrive", ctx do
    assert {"", 5} = SandboxMac.once(ctx.places, ["-e", "process.exit(5)"])
    wait = ["-e", "setInterval(() => {}, 1000)"]
    assert {_, :timeout} = SandboxMac.once(ctx.places, wait, timeout: 1500)
    wait_for(fn -> SandboxMac.running(ctx.app) == [] end)
  end

  test "the two sockets take the place of the ports", ctx do
    file =
      script(ctx, "serve.js", """
      const http = require('http'), net = require('net');
      const server = http.createServer((request, response) => {
        if (request.url === '/big') return response.end('a'.repeat(#{@size}));
        if (request.url === '/ask')
          return http.get({host: '127.0.0.1', port: 8099, path: '/x'}, answer => answer.pipe(response));
        const port = Number(request.url.slice(1));
        net.connect(port, '127.0.0.1').on('connect', () => response.end('open'))
          .on('error', e => response.end(e.code));
      });
      server.listen(8000, '127.0.0.1', () => console.log('up'));
      """)

    run = ctx.places[:run]
    gateway = Path.join(run, "gateway.sock")
    options = [:binary, active: false, ifaddr: {:local, gateway}]
    {:ok, listener} = :gen_tcp.listen(0, options)
    port = SandboxMac.open(ctx.places, [file])
    up(port)
    engine = Path.join(run, "engine.sock")
    assert byte_size(ask(engine, "/big")) == @size

    task =
      Task.async(fn ->
        {:ok, peer} = :gen_tcp.accept(listener, 20_000)
        {:ok, "GET /x" <> _} = :gen_tcp.recv(peer, 0, 5000)
        head = "HTTP/1.1 200 OK\r\ncontent-length: #{@size}\r\nconnection: close\r\n\r\n"
        :ok = :gen_tcp.send(peer, [head, String.duplicate("b", @size)])
        :gen_tcp.close(peer)
      end)

    assert ask(engine, "/ask") == String.duplicate("b", @size)
    Task.await(task)

    # No port is open to other programs, and none of theirs to the editor.
    assert {:error, :econnrefused} = :gen_tcp.connect({127, 0, 0, 1}, 8000, [], 1000)
    {:ok, foreign} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false)
    {:ok, number} = :inet.port(foreign)
    assert ask(engine, "/#{number}") == "EPERM"

    # A socket that was left by an earlier editor is no obstacle.
    assert SandboxMac.stop(ctx.app) == :ok
    assert_receive {^port, {:exit_status, _}}, 5000
    assert {:ok, _} = File.lstat(engine)
    up(SandboxMac.open(ctx.places, [file]))
  end

  defp ask(socket, path) do
    {:ok, peer} = :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], 5000)
    :ok = :gen_tcp.send(peer, "GET #{path} HTTP/1.0\r\n\r\n")
    [_, body] = peer |> all("") |> String.split("\r\n\r\n", parts: 2)
    body
  end

  defp all(peer, text) do
    case :gen_tcp.recv(peer, 0, 20_000) do
      {:ok, more} -> all(peer, text <> more)
      {:error, :closed} -> text
    end
  end

  @family """
  process.on('SIGTERM', () => {});
  const program = process.cwd() + '/../FileConverter/bin/x2t';
  const child = require('child_process').spawn(program,
    ['-e', "process.on('SIGTERM', () => {}); setInterval(() => {}, 1000)"], {detached: true, stdio: 'ignore'});
  child.on('spawn', () => console.log('up'));
  setInterval(() => {}, 1000);
  """

  test "a stop ends every process, also a detached one, and only ours", ctx do
    other = app(ctx.home, "other")
    on_exit(fn -> SandboxMac.stop(other) end)
    for name <- ["work2", "run2"], do: Files.mkdir!(Path.join(ctx.home, name))

    theirs = [
      app: other,
      work: Path.join(ctx.home, "work2"),
      run: Path.join(ctx.home, "run2"),
      cd: Path.join(other, "server/DocService")
    ]

    port = SandboxMac.open(ctx.places, ["-e", @family])
    foreign = SandboxMac.open(theirs, ["-e", @family])
    for p <- [port, foreign], do: up(p)
    wait_for(fn -> length(SandboxMac.running(ctx.app)) == 2 end)
    wait_for(fn -> length(SandboxMac.running(other)) == 2 end)

    assert SandboxMac.stop(ctx.app) == :ok
    assert_receive {^port, {:exit_status, _}}, 5000
    assert SandboxMac.running(ctx.app) == []
    assert length(SandboxMac.running(other)) == 2
    # Nothing to stop is no error, also before the editor was installed.
    assert SandboxMac.stop(ctx.app) == :ok
    assert SandboxMac.stop(Path.join(ctx.home, "missing")) == :ok
    assert SandboxMac.stop(other) == :ok
  end

  test "the editor ends when the service is killed", ctx do
    code = """
    places = #{inspect(ctx.places)}
    port = PerimetrCloud.Office.SandboxMac.open(places, ["-e", "setInterval(() => {}, 1000)"])
    IO.puts(System.pid())
    receive do: ({^port, {:exit_status, _}} -> :ok)
    """

    paths = for path <- :code.get_path(), path = to_string(path), path =~ "_build", do: path
    args = Enum.flat_map(paths, &["-pa", &1]) ++ ["-e", code]
    elixir = System.find_executable("elixir")
    service = Port.open({:spawn_executable, elixir}, [:binary, :exit_status, args: args])
    assert_receive {^service, {:data, pid}}, 60_000
    assert [_] = SandboxMac.running(ctx.app)
    {_, 0} = System.cmd("/bin/kill", ["-KILL", String.trim(pid)])
    wait_for(fn -> SandboxMac.running(ctx.app) == [] end)
  end

  test "a program that cannot start tells why", ctx do
    File.rm!(Path.join(ctx.app, "server/DocService/docservice"))
    port = SandboxMac.open(ctx.places, ["-e", "0"])
    assert_receive {^port, {:data, text}}, 5000
    assert text =~ "docservice"
    assert_receive {^port, {:exit_status, status}}, 5000
    assert status != 0
  end

  test "what macOS does not limit is named" do
    assert SandboxMac.unlimited() == ["memory", "processor", "processes"]
  end

  test "the processes of this user are told completely" do
    # The runtime itself is found by its own program.
    beam = Path.wildcard(Path.join(to_string(:code.root_dir()), "erts-*/bin/beam.smp"))
    assert System.pid() in Mac.running(beam)
  end
end
