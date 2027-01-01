defmodule PerimetrCloud.RuntimeTest do
  use ExUnit.Case, async: false
  alias PerimetrCloud.{Files, Postgres, Refused, Runtime, TLS}

  @moduletag :tmp_dir
  @moduletag timeout: 180_000
  # The lost database and the crash are reported in full by their owners.
  @moduletag capture_log: true
  @revision String.duplicate("a", 40)

  defmodule Engine do
    @moduledoc "Stands in for PerimetrCloud.Office and records what it was given."
    use GenServer

    def child_spec(opts),
      do: %{id: __MODULE__, start: {GenServer, :start_link, [__MODULE__, opts]}, shutdown: 5000}

    def status do
      with :broken <- :persistent_term.get({__MODULE__, :status}, :starting), do: raise("broken")
    end

    def unlimited, do: ["processor"]
    def status(value), do: :persistent_term.put({__MODULE__, :status}, value)

    def init(opts) do
      Process.flag(:trap_exit, true)
      send(:runtime_test, {:engine, self(), opts})
      {:ok, opts}
    end

    def handle_cast(:crash, state), do: {:stop, :crash, state}

    # Documents are settled while the site and the database still work.
    def terminate(:shutdown, opts) do
      {:ok, site} =
        PerimetrBase.DB.read(fn conn, _ -> PerimetrBase.DB.one(conn, "SELECT 1 AS one") end)

      send(:runtime_test, {:settled, site, Postgres.running_port(opts.state) != nil})
    end

    def terminate(_, _), do: :ok
  end

  setup %{tmp_dir: dir} do
    Process.flag(:trap_exit, true)
    Process.register(self(), :runtime_test)
    old = Application.get_env(:perimetr_base, :cloud)
    # The service clears these names; the other suites still need them.
    env = for {"BASE_" <> _, _} = pair <- System.get_env(), do: pair
    Application.put_env(:perimetr_base, :cloud, office: Engine)
    Application.put_env(:perimetr_base, :serve, true)
    Engine.status(:starting)

    on_exit(fn ->
      Application.put_env(:perimetr_base, :serve, false)
      Application.put_env(:perimetr_base, :cloud, old)
      System.put_env(env)
    end)

    home = Path.join(Path.expand(dir), "home")
    Files.mkdir!(home)
    host = PerimetrCloud.System.suggest() || flunk("this test needs a private network address")
    port = pair()
    state = Path.join(home, "state")

    Postgres.create!(state, package!(), fn part, ident ->
      TLS.create!(part, host)

      Files.atomic!(
        Path.join(part, "installation.json"),
        Jason.encode!(%{
          root: state,
          cluster: ident,
          target: PerimetrCloud.System.target(),
          host: host,
          clients: host <> "/32",
          port: port,
          revision: @revision,
          fixed: true
        })
      )
    end)

    %{home: home, state: state, host: host, port: port}
  end

  test "database, site and engine start in order, serve, and stop in reverse", ctx do
    {:ok, pid} = start(ctx)
    assert_receive {:engine, engine, opts}, 5000

    assert Map.take(opts, [:home, :state, :host, :port, :clients]) ==
             %{
               home: ctx.home,
               state: ctx.state,
               host: ctx.host,
               port: ctx.port + 1,
               clients: ctx.host <> "/32"
             }

    assert opts.cert == Path.join(ctx.state, "server.crt")

    # The site answers while the engine is still starting.
    assert Runtime.ready?(ctx.host, ctx.port, ctx.state, @revision)
    refute Runtime.ready?(ctx.host, ctx.port, ctx.state, String.duplicate("b", 40))
    assert eventually(fn -> Runtime.status(ctx.home)["office"] == "starting" end)
    Engine.status(:ready)
    assert eventually(fn -> Runtime.status(ctx.home)["office"] == "ready" end)
    assert Runtime.status(ctx.home)["revision"] == @revision
    assert Runtime.status(ctx.home)["unlimited"] == ["processor"]
    Engine.status({:failed, "no editor"})
    assert eventually(fn -> Runtime.status(ctx.home)["reason"] == "no editor" end)

    # A question that fails is an answer about the engine, not the end of the service.
    Engine.status(:broken)
    assert eventually(fn -> Runtime.status(ctx.home)["reason"] == "no answer" end)
    assert Runtime.ready?(ctx.host, ctx.port, ctx.state, @revision)

    # Nothing secret is left for the programs we start.
    for {name, _} <- System.get_env(), do: refute(name =~ ~r/\A(BASE_|CLOUD_)/)

    # A crash of the engine part does not take the site down.
    GenServer.cast(engine, :crash)
    assert_receive {:engine, again, _}, 5000
    assert again != engine
    assert Runtime.ready?(ctx.host, ctx.port, ctx.state, @revision)

    Supervisor.stop(pid, :shutdown)
    assert_receive {:settled, %{"one" => 1}, true}
    assert Postgres.running_port(ctx.state) == nil
    assert Runtime.status(ctx.home) == nil
  end

  test "a lost database ends the service, so that systemd starts it again", ctx do
    Process.flag(:trap_exit, true)
    {:ok, pid} = start(ctx)
    assert_receive {:engine, _, _}, 5000

    [master | _] =
      ctx.state |> Path.join("db/postmaster.pid") |> File.read!() |> String.split("\n")

    kill(master)
    assert_receive {:EXIT, ^pid, _}, 20_000
    # The next start gets over the lock that was left.
    {:ok, pid} = start(ctx)
    assert Runtime.ready?(ctx.host, ctx.port, ctx.state, @revision)
    Supervisor.stop(pid, :shutdown)
  end

  test "foreign, moved or unvalidated data is refused and not changed", ctx do
    path = Path.join(ctx.state, "installation.json")
    meta = path |> File.read!() |> Jason.decode!()

    for change <- [
          %{revision: String.duplicate("b", 40)},
          %{root: "/other"},
          %{cluster: "123"},
          %{target: if(PerimetrCloud.System.target() == "ubuntu", do: "windows", else: "ubuntu")}
        ] do
      File.write!(
        path,
        Jason.encode!(Map.merge(meta, Map.new(change, fn {k, v} -> {"#{k}", v} end)))
      )

      assert {:error, %Refused{}} = start(ctx)
    end

    File.write!(path, Jason.encode!(meta))
    File.write!(Path.join(ctx.state, "data/RESTORE"), "")
    assert {:error, %Refused{}} = start(ctx)
    receipt = Path.join(ctx.state, "restored.json")
    good = %{root: ctx.state, cluster: meta["cluster"], manifest: String.duplicate("0", 64)}
    File.write!(receipt, Jason.encode!(%{good | root: "/other"}))
    assert {:error, %Refused{}} = start(ctx)
    File.write!(receipt, Jason.encode!(good))
    assert Runtime.existing!(ctx.state, @revision)["port"] == ctx.port
    assert Postgres.running_port(ctx.state) == nil
  end

  test "a busy port is named and the database is not left running", ctx do
    {:ok, ip} = :inet.parse_address(to_charlist(ctx.host))
    {:ok, socket} = :gen_tcp.listen(ctx.port + 1, ip: ip)
    assert {:error, %Refused{message: message}} = start(ctx)
    assert message =~ "#{ctx.port + 1}"
    assert Postgres.running_port(ctx.state) == nil
    :gen_tcp.close(socket)
  end

  test "service/address.json moves the server from a lost IP to the new IP under the same CA",
       ctx do
    ca_before = TLS.fingerprint(ctx.state)
    inst_path = Path.join(ctx.state, "installation.json")
    meta = inst_path |> File.read!() |> Jason.decode!()

    # Simulate DHCP changing the computer's IP away from 192.168.253.253: without address.json it cannot start.
    File.write!(
      inst_path,
      Jason.encode!(%{meta | "host" => "192.168.253.253", "clients" => "192.168.253.0/24"})
    )

    service_dir = Path.join(ctx.home, "service")
    File.mkdir_p!(service_dir)

    # The power went during a copy. Its mark must not hold up the change of the address.
    mark = Path.join(service_dir, "copying.txt")
    File.write!(mark, "copy")
    assert {:error, %Refused{message: msg}} = start(ctx)
    assert msg =~ "no longer has the address 192.168.253.253"
    refute File.exists?(mark)

    # Refused address request records address-failed.txt and removes address.json.
    File.write!(Path.join(service_dir, "address.json"), Jason.encode!(%{ip: "192.168.253.254"}))
    assert {:error, %Refused{}} = start(ctx)
    refute File.exists?(Path.join(service_dir, "address.json"))
    assert File.read!(Path.join(service_dir, "address-failed.txt")) =~ "192.168.253.254"

    # Valid address request switches to ctx.host, renews leaf cert under same CA, updates connect.json, and boots.
    File.write!(
      Path.join(service_dir, "address.json"),
      Jason.encode!(%{ip: ctx.host, clients: ctx.host <> "/32"})
    )

    {:ok, pid} = start(ctx)
    assert_receive {:engine, _, opts}, 5000
    assert opts.host == ctx.host
    refute File.exists?(Path.join(service_dir, "address.json"))
    refute File.exists?(Path.join(service_dir, "address-failed.txt"))
    assert Runtime.ready?(ctx.host, ctx.port, ctx.state, @revision)
    assert TLS.fingerprint(ctx.state) == ca_before
    refute TLS.renew!(ctx.state, ctx.host)
    assert Jason.decode!(File.read!(Path.join(ctx.home, "connect.json")))["ip"] == ctx.host
    Supervisor.stop(pid, :shutdown)
  end

  defp start(ctx),
    do: Runtime.start_link(home: ctx.home, package: package!(), revision: @revision)

  defp package! do
    path = System.get_env("PERIMETR_TEST_PACKAGE") || flunk("PERIMETR_TEST_PACKAGE")
    Path.expand(path)
  end

  defp kill(pid) do
    {_, 0} =
      if Files.windows?(),
        do: System.cmd("taskkill", ["/F", "/PID", pid], stderr_to_stdout: true),
        else: System.cmd("/bin/kill", ["-9", pid])
  end

  # Two neighbouring free ports outside the ranges other stands use.
  defp pair do
    port = Enum.random(20_000..29_000)
    host = PerimetrCloud.System.suggest()

    try do
      for p <- [port, port + 1], do: PerimetrCloud.System.free_port!(host, p)
      port
    rescue
      Refused -> pair()
    end
  end

  defp eventually(fun, left \\ 100) do
    cond do
      fun.() -> true
      left == 0 -> false
      true -> Process.sleep(100) && eventually(fun, left - 1)
    end
  end
end
