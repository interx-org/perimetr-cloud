defmodule PerimetrCloud.FirstStartTest do
  # On Windows only the account of the service may own the data, so the installer
  # leaves the settings and the service makes the data at its first start.
  use ExUnit.Case, async: false
  alias PerimetrCloud.{Files, Refused, Runtime}

  @moduletag timeout: 400_000
  @moduletag capture_log: true
  @revision String.duplicate("a", 40)

  defmodule Engine do
    use GenServer

    def child_spec(opts),
      do: %{id: __MODULE__, start: {GenServer, :start_link, [__MODULE__, opts]}, shutdown: 5000}

    def status, do: :ready
    def unlimited, do: []
    def init(opts), do: {:ok, opts}
  end

  setup do
    Process.flag(:trap_exit, true)
    old = Application.get_env(:perimetr_base, :cloud)
    env = for {"BASE_" <> _, _} = pair <- System.get_env(), do: pair
    Application.put_env(:perimetr_base, :cloud, office: Engine)
    Application.put_env(:perimetr_base, :serve, true)
    home = System.tmp_dir!() |> Path.join("first-" <> Files.random(4)) |> Path.expand()
    Files.mkdir!(home)
    File.mkdir!(Path.join(home, "service"))

    on_exit(fn ->
      Application.put_env(:perimetr_base, :serve, false)
      Application.put_env(:perimetr_base, :cloud, old)
      System.put_env(env)
      File.rm_rf!(home)
    end)

    host = PerimetrCloud.System.suggest() || flunk("this test needs a private network address")
    package = "PERIMETR_TEST_PACKAGE" |> System.fetch_env!() |> Path.expand()
    %{home: home, host: host, port: pair(host), package: package}
  end

  test "the first start makes the data once, a later start keeps it", c do
    settings(c, %{ip: c.host, clients: c.host <> "/32", port: c.port})
    {:ok, pid} = start(c)
    state = Path.join(c.home, "state")
    assert Runtime.ready?(c.host, c.port, state, @revision)
    assert File.exists?(Path.join(state, "data/setup.code"))
    refute File.exists?(new(c))
    cluster = File.read!(Path.join(state, "cluster"))
    Supervisor.stop(pid, :shutdown, 200_000)

    # Settings that appear later never replace data.
    settings(c, %{ip: c.host, clients: c.host <> "/32", port: c.port + 2})
    {:ok, pid} = start(c)
    assert Runtime.ready?(c.host, c.port, state, @revision)
    assert File.read!(Path.join(state, "cluster")) == cluster
    Supervisor.stop(pid, :shutdown, 200_000)
  end

  test "an address and networks that were not given are found", c do
    settings(c, %{port: c.port})
    {:ok, pid} = start(c)
    state = Path.join(c.home, "state")
    assert Runtime.ready?(c.host, c.port, state, @revision)
    meta = state |> Path.join("installation.json") |> File.read!() |> Jason.decode!()
    assert meta["host"] == c.host
    assert meta["clients"] == PerimetrCloud.System.network_of(c.host)

    # No systemd timer exists here, so the service makes the copies.
    assert is_pid(Process.whereis(PerimetrCloud.Nightly))

    # The clients need this file, and no installer writes it on Windows.
    profile = c.home |> Path.join("connect.json") |> File.read!() |> Jason.decode!()
    assert profile["ip"] == c.host
    assert profile["port"] == c.port
    assert profile["officePort"] == c.port + 1
    assert profile["ca"] == File.read!(Path.join(state, "ca.crt"))
    Supervisor.stop(pid, :shutdown, 200_000)
  end

  test "wrong settings are refused before anything is made", c do
    for wrong <- [
          %{ip: "8.8.8.8", clients: "8.8.8.8/32", port: c.port},
          %{ip: c.host, clients: c.host <> "/32", port: 80},
          %{ip: c.host, clients: c.host <> "/32"}
        ] do
      settings(c, wrong)
      assert {:error, %Refused{}} = start(c)
      refute File.exists?(Path.join(c.home, "state"))
      assert File.exists?(new(c))
    end
  end

  defp new(c), do: Path.join(c.home, "service/new.json")
  defp settings(c, map), do: File.write!(new(c), Jason.encode!(map))
  defp start(c), do: Runtime.start_link(home: c.home, package: c.package, revision: @revision)

  defp pair(host) do
    port = Enum.random(20_000..29_000)

    try do
      for p <- [port, port + 1], do: PerimetrCloud.System.free_port!(host, p)
      port
    rescue
      Refused -> pair(host)
    end
  end
end
