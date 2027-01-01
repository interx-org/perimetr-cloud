defmodule PerimetrCloud.LaunchdTest do
  # The service of a Mac. launchctl is a stand-in here: nothing is loaded for real.
  use ExUnit.Case, async: false
  @moduletag :unix
  import ExUnit.CaptureIO
  alias PerimetrCloud.{Files, Install, Refused, Update}

  @old String.duplicate("a", 40)
  @new String.duplicate("b", 40)
  @label "ru.perimetr.perimetr-cloud"

  defmodule Host do
    def get(key), do: Agent.get(__MODULE__, & &1[key])
    def set(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))
    def log(entry), do: set(:log, get(:log) ++ [entry])

    def units, do: get(:units)
    def linger?, do: true
    def domain, do: "gui/501"

    def launchctl(args) do
      log(args)
      answer(args, get(:loaded))
    end

    defp answer(["print", _], nil), do: {"Could not find service\n", 113}

    # A service that is being stopped is still told for a while.
    defp answer(["print", _], {:ending, 0}) do
      set(:loaded, nil)
      {"Could not find service\n", 113}
    end

    defp answer(["print", _], {:ending, left}) do
      set(:loaded, {:ending, left - 1})
      {"\tstate = running\n", 0}
    end

    defp answer(["print", _], text) when is_binary(text),
      do: {"\tstate = #{get(:state)}\n\truns = #{get(:runs)}\n\tspawn type = interactive\n", 0}

    defp answer(["bootstrap", "gui/501", file], nil) do
      set(:loaded, File.read!(file))
      {"", 0}
    end

    defp answer(["bootstrap" | _], _), do: {"Bootstrap failed: 5: Input/output error\n", 5}
    defp answer(["bootout", _], nil), do: {"Boot-out failed: 3: No such process\n", 3}

    defp answer(["bootout", _], _) do
      set(:loaded, {:ending, get(:ending)})
      {"Boot-out failed: 36: Operation now in progress\n", 36}
    end

    defp answer(["enable", _], _), do: {"", 0}
    defp answer(["kickstart", _], text) when is_binary(text), do: {"", 0}

    def wait_ready(cfg, _need) do
      state = Jason.decode!(File.read!(Path.join(cfg["home"], "state/installation.json")))
      build = String.slice(state["revision"], 0, 12)
      loaded = get(:loaded)

      if is_binary(loaded) and loaded =~ build and state["revision"] in get(:healthy),
        do: :ok,
        else: {:error, "it did not answer"}
    end

    def create(state, copies) do
      meta = Jason.decode!(File.read!(Path.join(state, "installation.json")))
      log({:copy, meta["revision"], get(:loaded)})
      {:ok, Path.join(copies, "20261201T020000Z-00000001")}
    end

    def stop_orphan(home), do: log({:stop_orphan, home})
  end

  setup do
    dir = System.tmp_dir!() |> Path.join("mac-" <> Files.random(6)) |> Path.expand()
    Files.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    home = Path.join(dir, "cloud")

    start = %{
      units: Path.join(dir, "LaunchAgents"),
      healthy: [@old, @new],
      log: [],
      loaded: nil,
      ending: 1,
      state: "running",
      runs: 1
    }

    start_supervised!(%{id: Host, start: {Agent, :start_link, [fn -> start end, [name: Host]]}})
    before = Application.get_env(:perimetr_base, :cloud)

    Application.put_env(:perimetr_base, :cloud,
      host: Host,
      backup: Host,
      services: PerimetrCloud.Launchd
    )

    on_exit(fn -> Application.put_env(:perimetr_base, :cloud, before) end)
    Files.mkdir!(home)
    File.mkdir_p!(Path.join(home, "state/data"))
    File.mkdir_p!(Path.join(home, "copies"))
    File.write!(Path.join(home, "state/ca.crt"), "PEM")
    record(home, @old)
    %{home: home, plist: Path.join([dir, "LaunchAgents", @label <> ".plist"]), cfg: cfg(home)}
  end

  test "the agent starts at login, returns after a failure and may take its time to stop", c do
    Install.start!(c.cfg)
    assert File.ls!(Path.dirname(c.plist)) == [Path.basename(c.plist)]
    assert Bitwise.band(File.stat!(c.plist).mode, 0o777) == 0o600
    text = File.read!(c.plist)

    for {key, value} <- [
          {"Label", "<string>#{@label}</string>"},
          {"RunAtLoad", "<true/>"},
          {"KeepAlive", "<dict><key>SuccessfulExit</key><false/></dict>"},
          {"ThrottleInterval", "<integer>10</integer>"},
          {"ExitTimeOut", "<integer>180</integer>"},
          {"Umask", "<integer>63</integer>"},
          {"ProcessType", "<string>Interactive</string>"},
          {"StandardOutPath", "<string>#{c.home}/service.log</string>"},
          {"StandardErrorPath", "<string>#{c.home}/service.log</string>"}
        ],
        do: assert(text =~ ~r/<key>#{key}<\/key>\s*#{Regex.escape(value)}/, key)

    program = "#{c.home}/releases/#{String.slice(@old, 0, 12)}/bin/perimetr_base"
    assert text =~ ~r/<array>\s*<string>#{Regex.escape(program)}<\/string>\s*<string>start</
    # The file is well formed for a real parser too.
    assert {_, _} =
             text |> to_charlist() |> :xmerl_scan.string(fetch_fun: fn _, s -> {:ok, s} end)

    assert ["bootstrap", "gui/501", c.plist] in Host.get(:log)
    assert Install.present?(c.home)
  end

  test "a failed first start leaves no agent behind", c do
    Host.set(:healthy, [])
    assert_raise Refused, ~r/service\.log/, fn -> Install.start!(c.cfg) end
    assert Host.get(:loaded) == nil
    assert File.ls!(Path.dirname(c.plist)) == []
    refute File.exists?(Path.join(c.home, "config.json"))
  end

  test "a stop ends only when the service is gone", c do
    Install.start!(c.cfg)
    Host.set(:log, [])
    Host.set(:ending, 3)
    Install.stop!(c.cfg)
    assert Host.get(:loaded) == nil
    assert List.last(Host.get(:log)) == {:stop_orphan, c.home}
    # Stopping what does not run is no failure.
    Install.stop!(c.cfg)
  end

  test "a stop waits for the nightly copy that the running service makes", c do
    Install.start!(c.cfg)
    Host.set(:log, [])
    Process.register(self(), :launchd_test)

    defmodule SlowCopies do
      def scheduled(_) do
        send(:launchd_test, {:copying, self()})
        receive do: (:finish -> :ok)
      end
    end

    cloud = Application.get_env(:perimetr_base, :cloud)
    Application.put_env(:perimetr_base, :cloud, Keyword.put(cloud, :backup, SlowCopies))
    {:ok, service} = PerimetrCloud.Nightly.start_link(home: c.home, copy_first: 1)
    assert_receive {:copying, copy}, 5000

    stop =
      Task.async(fn ->
        text = capture_io(fn -> Install.stop!(c.cfg) end)
        send(:launchd_test, :stopped)
        text
      end)

    refute_receive :stopped, 1500
    refute Enum.any?(Host.get(:log), &match?(["bootout" | _], &1))
    send(copy, :finish)
    assert Task.await(stop) == "A copy is being made; the server stops after it\n"
    assert Host.get(:loaded) == nil
    GenServer.stop(service)
  end

  test "a mark that a broken service left stops nothing", c do
    Install.start!(c.cfg)
    File.write!(Path.join(c.home, "copying.txt"), "copy")
    assert PerimetrCloud.Nightly.copying?(c.home)
    Host.set(:state, "spawn scheduled")
    assert capture_io(fn -> Install.stop!(c.cfg) end) == ""
    assert Host.get(:loaded) == nil
    # Not loaded at all: the same.
    assert capture_io(fn -> Install.stop!(c.cfg) end) == ""
  end

  test "removal keeps the documents, and the service can come back", c do
    Install.start!(c.cfg)
    capture_io(fn -> Install.uninstall(Install.load!(c.home)) end)
    assert Host.get(:loaded) == nil and File.ls!(Path.dirname(c.plist)) == []
    assert File.exists?(Path.join(c.home, "state/installation.json"))
    Install.start!(Install.load!(c.home))
    assert Install.present?(c.home)
  end

  test "an update copies the stopped data and loads the new agent", c do
    Install.start!(c.cfg)
    capture_io(fn -> Update.run(Install.load!(c.home), @new) end)
    assert {:copy, @old, nil} in Host.get(:log)
    assert Host.get(:loaded) =~ String.slice(@new, 0, 12)
    assert Install.load!(c.home)["revision"] == @new
  end

  test "an update that does not start returns the previous agent", c do
    Install.start!(c.cfg)
    before = File.read!(c.plist)
    Host.set(:healthy, [@old])

    assert_raise Refused, ~r/previous version is running/, fn ->
      capture_io(fn -> Update.run(Install.load!(c.home), @new) end)
    end

    assert File.read!(c.plist) == before and Host.get(:loaded) == before
    assert Install.load!(c.home)["revision"] == @old
  end

  test "tells whether it runs and how often it had to start again", c do
    alias PerimetrCloud.Launchd
    assert {Launchd.active(c.cfg), Launchd.restarts(c.cfg)} == {"inactive", 0}
    Install.start!(c.cfg)
    assert {Launchd.active(c.cfg), Launchd.restarts(c.cfg)} == {"active", 0}
    Host.set(:state, "spawn scheduled")
    Host.set(:runs, 3)
    assert {Launchd.active(c.cfg), Launchd.restarts(c.cfg)} == {"inactive", 2}
  end

  test "a long log is put aside before a start", c do
    log = Path.join(c.home, "service.log")
    File.write!(log, String.duplicate("x", 11 * 1024 * 1024))
    Install.start!(c.cfg)
    refute File.exists?(log)
    assert File.stat!(log <> ".old").size == 11 * 1024 * 1024
  end

  test "the service itself makes the nightly copy, with the settings of this server", c do
    copies = Path.join(Path.dirname(c.home), "elsewhere")
    Files.mkdir!(copies)
    Install.save!(%{c.cfg | "copies" => copies, "keep" => 3})
    test = self()

    defmodule Copies do
      def scheduled(cfg), do: send(:launchd_test, {:copy, cfg}) && :ok
    end

    Process.register(test, :launchd_test)
    cloud = Application.get_env(:perimetr_base, :cloud)
    Application.put_env(:perimetr_base, :cloud, Keyword.put(cloud, :backup, Copies))
    {:ok, pid} = PerimetrCloud.Nightly.start_link(home: c.home, copy_first: 1, copy_check: 60_000)
    assert_receive {:copy, %{"copies" => ^copies, "keep" => 3}}, 5000
    GenServer.stop(pid)
  end

  defp record(home, revision) do
    File.write!(
      Path.join(home, "state/installation.json"),
      Jason.encode!(%{revision: revision, host: "192.168.50.4", port: 8443, fixed: true})
    )
  end

  defp cfg(home) do
    %{
      "home" => home,
      "name" => "perimetr-cloud",
      "ip" => "192.168.50.4",
      "port" => 8443,
      "clients" => "192.168.50.0/24",
      "copies" => Path.join(home, "copies"),
      "keep" => 14,
      "org" => "ООО Пример",
      "revision" => @old
    }
  end
end
