defmodule PerimetrCloud.InstallTest do
  use ExUnit.Case, async: false
  @moduletag :unix
  import ExUnit.CaptureIO
  alias PerimetrCloud.{Files, Install, Refused, Update}

  @old String.duplicate("a", 40)
  @new String.duplicate("b", 40)

  defmodule Host do
    @moduledoc "The server around the installer: systemd, the running service, the copies."
    def get(key), do: Agent.get(__MODULE__, & &1[key])
    def set(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))

    def log(entry),
      do: Agent.update(__MODULE__, &Map.update!(&1, :log, fn log -> log ++ [entry] end))

    def units, do: get(:units)
    def linger?, do: get(:linger)
    def usable?(address), do: address not in ["172.17.0.1", "10.9.9.9"]
    def suggest, do: get(:suggest)
    def network_of("192.168.50." <> _), do: "192.168.48.0/22"
    def network_of("10.20.30." <> _), do: "10.20.30.0/24"
    def network_of(_), do: nil

    def free_port!(_, port),
      do: if(port == 9443, do: raise(Refused, "port 9443 is busy"), else: :ok)

    def systemctl(args) do
      log(args)
      {"", 0}
    end

    # The service answers when its unit, its data and a healthy build agree.
    def wait_ready(cfg, _need) do
      unit = File.read!(Path.join(units(), cfg["name"] <> ".service"))
      state = Jason.decode!(File.read!(Path.join(cfg["home"], "state/installation.json")))
      revision = state["revision"]

      if revision == cfg["revision"] and unit =~ String.slice(revision, 0, 12) and
           revision in get(:healthy),
         do: :ok,
         else: {:error, "it did not answer"}
    end

    def create(state, copies) do
      if get(:copy_fails), do: raise(Refused, "no space")
      meta = Jason.decode!(File.read!(Path.join(state, "installation.json")))
      log({:copy, meta["revision"]})
      {:ok, Path.join(copies, "20261201T020000Z-00000001")}
    end

    def list(copies), do: File.ls!(copies)

    def restore(copy, state, _package) do
      log({:restore, copy})
      PerimetrCloud.InstallTest.data(state, copy_revision())
      File.write!(Path.join(state, "data/setup.code"), "code")
    end

    defp copy_revision, do: String.duplicate("c", 40)
  end

  setup do
    # Short and plain, as a real home has to be.
    dir = Path.join(System.tmp_dir!(), "cloud-" <> Files.random(6))
    Files.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    home = Path.join(dir, "cloud")
    units = Path.join(dir, "units")
    start = %{units: units, linger: true, healthy: [@new], log: [], suggest: "192.168.50.4"}
    start_supervised!(%{id: Host, start: {Agent, :start_link, [fn -> start end, [name: Host]]}})
    old = Application.get_env(:perimetr_base, :cloud)
    Application.put_env(:perimetr_base, :cloud, host: Host, backup: Host, office: Host)
    on_exit(fn -> Application.put_env(:perimetr_base, :cloud, old) end)
    %{home: home, units: units}
  end

  describe "the service" do
    test "starts by itself, cleans up after itself and copies every night", ctx do
      installed(ctx, @new)
      service = File.read!(Path.join(ctx.units, "perimetr-cloud.service"))

      for part <- [
            "Restart=on-failure",
            "WantedBy=default.target",
            "KillMode=mixed",
            "UMask=0077",
            "ExecStart=#{ctx.home}/releases/#{String.slice(@new, 0, 12)}/bin/perimetr_base start",
            "ExecStopPost=-/usr/bin/systemctl --user kill --signal=KILL perimetr-office-" <>
              String.slice(Files.sha256("perimetr-office:" <> ctx.home), 0, 32) <> ".scope\n"
          ],
          do: assert(service =~ part)

      refute service =~ ~r/docker/i
      timer = File.read!(Path.join(ctx.units, "perimetr-cloud-copy.timer"))
      assert timer =~ "Persistent=true" and timer =~ "02:00:00 UTC"
      assert ["enable", "--now", "perimetr-cloud-copy.timer"] in Host.get(:log)

      assert File.read!(Path.join(ctx.units, "perimetr-cloud-copy.service")) =~
               ~r{/bin/perimetr copy --nightly$}m

      assert Install.load!(ctx.home)["revision"] == @new
    end

    test "is not reported as installed after a failed first start, and can be repeated", ctx do
      Host.set(:healthy, [])
      assert_raise Refused, ~r/journalctl/, fn -> installed(ctx, @new) end
      assert ["disable", "--now", "perimetr-cloud.service"] in Host.get(:log)
      assert File.ls!(ctx.units) == []
      refute File.exists?(Path.join(ctx.home, "config.json"))
      Host.set(:healthy, [@new])
      Install.start!(config(ctx, @new))
      assert Install.present?(ctx.home)
    end

    test "needs autostart and names the command for the administrator", ctx do
      Host.set(:linger, false)
      assert_raise Refused, ~r/sudo loginctl enable-linger/, fn -> installed(ctx, @new) end
      refute File.exists?(ctx.units)
    end

    test "paths and names that systemd could misread are refused", ctx do
      for bad <- ["/srv/my cloud", "/srv/%h", ~s(/srv/a"b), "/srv/a\nb", "/srv/a'b", "relative"],
          do:
            assert_raise(Refused, fn ->
              Install.write_units!(%{config(ctx, @old) | "home" => bad})
            end)

      for bad <- ["", "Cloud", "a b", "../a", "a\n"],
          do:
            assert_raise(Refused, fn ->
              Install.write_units!(%{config(ctx, @old) | "name" => bad})
            end)

      # The engine socket has to fit into a socket address.
      long = "/srv/" <> String.duplicate("a", 100)

      assert_raise Refused, ~r/shorter/, fn ->
        Install.write_units!(%{config(ctx, @old) | "home" => long})
      end

      refute File.exists?(ctx.units)
    end

    test "removal keeps documents and copies, and the service can come back", ctx do
      installed(ctx, @new)
      capture_io(fn -> Install.uninstall(Install.load!(ctx.home)) end)
      assert File.ls!(ctx.units) == []
      assert File.exists?(Path.join(ctx.home, "state/installation.json"))
      assert File.exists?(Path.join(ctx.home, "copies"))
      refute Install.present?(ctx.home)
      Install.start!(Install.load!(ctx.home))
      assert Install.present?(ctx.home)
    end
  end

  describe "settings" do
    test "the address and the network are found when not given", ctx do
      text = capture_io(fn -> send(self(), Install.settings!(ctx.home, [], @new, false)) end)

      assert_received %{"ip" => "192.168.50.4", "clients" => "192.168.48.0/22", "port" => 8443} =
                        cfg

      assert cfg["name"] == "perimetr-cloud" and cfg["keep"] == 14
      assert cfg["copies"] == Path.join(ctx.home, "copies")
      assert text =~ "192.168.50.4" and text =~ "192.168.48.0/22"
    end

    test "a person at the terminal may correct the suggestion", ctx do
      capture_io("192.168.50.7\n192.168.50.0/24\n", fn ->
        send(self(), Install.settings!(ctx.home, [], @new, true))
      end)

      assert_received %{"ip" => "192.168.50.7", "clients" => "192.168.50.0/24"}

      capture_io("\n\n", fn -> send(self(), Install.settings!(ctx.home, [], @new, true)) end)
      assert_received %{"ip" => "192.168.50.4", "clients" => "192.168.48.0/22"}
    end

    test "nothing usable is refused with the option to give", ctx do
      Host.set(:suggest, nil)
      assert_raise Refused, ~r/--ip/, fn -> Install.settings!(ctx.home, [], @new, false) end
      ask = &Install.settings!(ctx.home, Keyword.merge([ip: "192.168.50.4"], &1), @new, false)
      assert_raise Refused, ~r/172.17.0.1/, fn -> ask.(ip: "172.17.0.1") end

      for bad <- [
            [port: 80],
            [port: 9443],
            [port: 5431],
            [clients: "0.0.0.0/0"],
            [org: " "],
            [org: String.duplicate("a", 121)],
            [org: "a\nb"],
            [keep: 1],
            [name: "Bad Name"]
          ],
          do: assert_raise(Refused, fn -> capture_io(fn -> ask.(bad) end) end)

      refute File.exists?(ctx.home)
    end

    test "a service that already exists is never taken over", ctx do
      File.mkdir_p!(ctx.units)
      File.write!(Path.join(ctx.units, "perimetr-cloud.service"), "foreign")

      assert_raise Refused, ~r/already exists/, fn ->
        Install.settings!(ctx.home, [ip: "192.168.50.4", clients: "192.168.50.0/24"], @new, false)
      end
    end
  end

  test "the connection file has everything the desktop client needs", ctx do
    installed(ctx, @old, healthy: [@old])
    File.write!(Path.join(ctx.home, "state/ca.crt"), "PEM")
    Install.write_profile!(config(ctx, @old))

    assert Jason.decode!(File.read!(Path.join(ctx.home, "connect.json"))) == %{
             "ip" => "192.168.50.4",
             "host" => "192.168.50.4",
             "port" => 8443,
             "officePort" => 8444,
             "ca" => "PEM",
             "org" => "ООО Пример"
           }
  end

  test "the command in the home folder runs the current build", ctx do
    installed(ctx, @new)
    wrapper = Path.join(ctx.home, "perimetr")
    assert Bitwise.band(File.stat!(wrapper).mode, 0o777) == 0o700
    program = Path.join([ctx.home, "releases", String.slice(@new, 0, 12), "bin/perimetr"])
    File.mkdir_p!(Path.dirname(program))
    File.write!(program, "#!/bin/sh\nprintf '[%s]' \"$@\"\n")
    File.chmod!(program, 0o700)
    assert {"[status][a b]", 0} = System.cmd(wrapper, ["status", "a b"])
  end

  describe "update" do
    setup ctx do
      installed(ctx, @old, healthy: [@old])
      Host.set(:healthy, [@old, @new])
      Host.set(:log, [])
      :ok
    end

    test "copies the stopped installation first", ctx do
      update(ctx)
      log = Host.get(:log)
      stop = Enum.find_index(log, &(&1 == ["stop", "perimetr-cloud.service"]))
      assert stop < Enum.find_index(log, &(&1 == {:copy, @old}))
      assert revisions(ctx) == {@new, @new, @new}
    end

    test "returns to the previous build when the new one does not start", ctx do
      before = File.read!(Path.join(ctx.units, "perimetr-cloud.service"))
      Host.set(:healthy, [@old])
      assert_raise Refused, ~r/previous version is running/, fn -> update(ctx) end
      assert revisions(ctx) == {@old, @old, @old}
      assert File.read!(Path.join(ctx.units, "perimetr-cloud.service")) == before
      assert File.read!(Path.join(ctx.home, "perimetr")) =~ String.slice(@old, 0, 12)
    end

    test "says so when neither build starts", ctx do
      Host.set(:healthy, [])
      assert_raise Refused, ~r/did NOT start.*copies/s, fn -> update(ctx) end
      assert revisions(ctx) == {@old, @old, @old}
    end

    test "changes nothing without a copy and starts the old build again", ctx do
      Host.set(:copy_fails, true)
      assert_raise Refused, ~r/no space/, fn -> update(ctx) end
      assert revisions(ctx) == {@old, @old, @old}
      assert List.last(Host.get(:log)) == ["start", "perimetr-cloud.service"]
    end

    test "waits until the first setup is finished", ctx do
      File.write!(Path.join(ctx.home, "state/data/setup.code"), "x")
      assert_raise Refused, ~r/setup/, fn -> update(ctx) end
      assert Host.get(:log) == []
    end

    test "cut in the middle can be repeated", ctx do
      # The data was already moved on, the settings were not.
      Update.set_revision!(Path.join(ctx.home, "state"), [@old, @new], @new)
      update(ctx)
      assert revisions(ctx) == {@new, @new, @new}
    end

    test "never takes data of a third build", ctx do
      Update.set_revision!(Path.join(ctx.home, "state"), [@old], String.duplicate("c", 40))
      assert_raise Refused, fn -> update(ctx) end
      assert Host.get(:log) == []
    end

    test "after a removal the kept data moves to the new build", ctx do
      capture_io(fn -> Install.uninstall(Install.load!(ctx.home)) end)
      update(ctx)
      assert Install.present?(ctx.home)
      assert revisions(ctx) == {@new, @new, @new}
      # When that fails the removed service stays removed and the data stays usable.
      capture_io(fn -> Install.uninstall(Install.load!(ctx.home)) end)
      Host.set(:healthy, [])

      assert_raise Refused, fn ->
        capture_io(fn -> Update.run(Install.load!(ctx.home), @old) end)
      end

      assert File.ls!(ctx.units) == []
      state = File.read!(Path.join(ctx.home, "state/installation.json"))
      assert Jason.decode!(state)["revision"] == @new
    end

    test "removes an editor that neither build uses", ctx do
      for {build, engine} <- [{@old, "1.0.0-aaaaaaaaaaaa"}, {@new, "2.0.0-bbbbbbbbbbbb"}] do
        release = Path.join([ctx.home, "releases", String.slice(build, 0, 12)])
        File.mkdir_p!(release)
        File.write!(Path.join(release, "office-engine"), engine)
      end

      engines = Path.join(ctx.home, "engine")

      for name <- ["0.9.0-cccccccccccc", "1.0.0-aaaaaaaaaaaa", "2.0.0-bbbbbbbbbbbb"],
          do: File.mkdir_p!(Path.join(engines, name))

      # After a failure everything is still there.
      Host.set(:healthy, [@old])
      assert_raise Refused, fn -> update(ctx) end
      assert length(File.ls!(engines)) == 3
      Host.set(:healthy, [@old, @new])
      update(ctx)
      assert Enum.sort(File.ls!(engines)) == ["1.0.0-aaaaaaaaaaaa", "2.0.0-bbbbbbbbbbbb"]
    end

    test "keeps only the running and the previous build", ctx do
      for name <- [String.duplicate("1", 12), String.duplicate("2", 12), "abc", "notes"],
          do: File.mkdir_p!(Path.join([ctx.home, "releases", name]))

      for revision <- [@old, @new],
          do: File.mkdir_p!(Path.join([ctx.home, "releases", String.slice(revision, 0, 12)]))

      update(ctx)

      assert Enum.sort(File.ls!(Path.join(ctx.home, "releases"))) ==
               Enum.sort([String.slice(@old, 0, 12), String.slice(@new, 0, 12), "abc", "notes"])
    end
  end

  describe "data without a service" do
    test "a restored copy moves to this build and address", ctx do
      Files.mkdir!(ctx.home)
      state = Path.join(ctx.home, "state")
      data(state, @old)
      File.write!(Path.join(state, "data/setup.code"), "x")
      PerimetrCloud.TLS.create!(state, "192.168.50.4")
      ca = File.read!(Path.join(state, "ca.crt"))
      meta = Install.adopt!(state, @new, ip: "192.168.50.9")
      assert {meta["revision"], meta["host"], meta["port"]} == {@new, "192.168.50.9", 8443}
      assert Jason.decode!(File.read!(Path.join(state, "installation.json"))) == meta
      assert File.read!(Path.join(state, "ca.crt")) == ca
      refute PerimetrCloud.TLS.renew!(state, "192.168.50.9")
      assert_raise Refused, ~r/8443/, fn -> Install.adopt!(state, @new, port: 9000) end
    end

    test "evaluation data and data somebody uses are not adopted", ctx do
      Files.mkdir!(ctx.home)
      state = Path.join(ctx.home, "state")
      data(state, @old)
      assert_raise Refused, fn -> Install.adopt!(state, @new, []) end
      # The same build: the setup was finished while the first start was still waiting.
      assert Install.adopt!(state, @old, [])["revision"] == @old
      File.write!(Path.join(state, "data/setup.code"), "x")
      path = Path.join(state, "installation.json")

      File.write!(
        path,
        path |> File.read!() |> Jason.decode!() |> Map.delete("fixed") |> Jason.encode!()
      )

      assert_raise Refused, fn -> Install.adopt!(state, @new, []) end
      assert Jason.decode!(File.read!(path))["revision"] == @old
    end
  end

  describe "changing the server address" do
    test "reissues the server certificate under the same CA without touching accounts or setup",
         ctx do
      installed(ctx, @new)
      state = Path.join(ctx.home, "state")
      PerimetrCloud.TLS.create!(state, "192.168.50.4")
      ca_before = File.read!(Path.join(state, "ca.crt"))
      fp_before = PerimetrCloud.TLS.fingerprint(state)

      # Active installation: setup.code was already consumed and custom VPN network added.
      refute File.exists?(Path.join(state, "data/setup.code"))
      cfg = %{Install.load!(ctx.home) | "clients" => "192.168.50.0/24,10.66.0.0/24"}
      Install.save!(cfg)
      Host.set(:log, [])

      Install.readdress!(Install.load!(ctx.home), ip: "192.168.50.9")

      assert File.read!(Path.join(state, "ca.crt")) == ca_before
      assert PerimetrCloud.TLS.fingerprint(state) == fp_before
      refute PerimetrCloud.TLS.renew!(state, "192.168.50.9")
      refute File.exists?(Path.join(state, "data/setup.code"))

      meta = Jason.decode!(File.read!(Path.join(state, "installation.json")))
      assert meta["host"] == "192.168.50.9"
      assert meta["clients"] == "192.168.50.0/24,10.66.0.0/24"

      loaded = Install.load!(ctx.home)
      assert loaded["ip"] == "192.168.50.9"
      assert loaded["clients"] == "192.168.50.0/24,10.66.0.0/24"

      profile = Jason.decode!(File.read!(Path.join(ctx.home, "connect.json")))
      assert profile["ip"] == "192.168.50.9"
      assert profile["host"] == "192.168.50.9"
      assert profile["ca"] == ca_before

      assert ["stop", "perimetr-cloud.service"] in Host.get(:log)
      assert ["start", "perimetr-cloud.service"] in Host.get(:log)

      # Switching to another subnet updates clients automatically from the network card.
      Install.readdress!(Install.load!(ctx.home), ip: "10.20.30.5")
      assert Install.load!(ctx.home)["clients"] == "10.20.30.0/24"
    end

    test "refuses an unusable address before stopping and rolls back if start fails", ctx do
      installed(ctx, @new)
      state = Path.join(ctx.home, "state")
      PerimetrCloud.TLS.create!(state, "192.168.50.4")
      Host.set(:log, [])

      assert_raise Refused, ~r/172\.17\.0\.1/, fn ->
        Install.readdress!(Install.load!(ctx.home), ip: "172.17.0.1")
      end

      assert Host.get(:log) == []
      assert Install.load!(ctx.home)["ip"] == "192.168.50.4"

      # If the service does not start on the new address, settings and cert roll back.
      Host.set(:healthy, [])

      assert_raise Refused, fn ->
        Install.readdress!(Install.load!(ctx.home), ip: "192.168.50.9")
      end

      assert Install.load!(ctx.home)["ip"] == "192.168.50.4"

      assert Jason.decode!(File.read!(Path.join(state, "installation.json")))["host"] ==
               "192.168.50.4"

      refute PerimetrCloud.TLS.renew!(state, "192.168.50.4")
    end
  end

  def data(state, revision) do
    File.mkdir_p!(Path.join(state, "data"))
    for path <- [state, Path.join(state, "data")], do: File.chmod!(path, 0o700)

    File.write!(
      Path.join(state, "installation.json"),
      Jason.encode!(%{
        revision: revision,
        root: state,
        host: "192.168.50.4",
        port: 8443,
        clients: "192.168.50.0/24",
        fixed: true
      })
    )
  end

  defp config(ctx, revision) do
    %{
      "home" => ctx.home,
      "name" => "perimetr-cloud",
      "ip" => "192.168.50.4",
      "port" => 8443,
      "clients" => "192.168.50.0/24",
      "copies" => Path.join(ctx.home, "copies"),
      "keep" => 3,
      "org" => "ООО Пример",
      "revision" => revision
    }
  end

  defp installed(ctx, revision, opts \\ []) do
    if healthy = opts[:healthy], do: Host.set(:healthy, healthy)
    unless File.exists?(ctx.home), do: Files.mkdir!(ctx.home)
    data(Path.join(ctx.home, "state"), revision)
    File.mkdir_p!(Path.join(ctx.home, "copies"))
    File.write!(Path.join(ctx.home, "state/ca.crt"), "PEM")
    Install.start!(config(ctx, revision))
  end

  defp update(ctx), do: capture_io(fn -> Update.run(Install.load!(ctx.home), @new) end)

  # Data, settings and unit always name the same build.
  defp revisions(ctx) do
    state = Jason.decode!(File.read!(Path.join(ctx.home, "state/installation.json")))["revision"]
    unit = File.read!(Path.join(ctx.units, "perimetr-cloud.service"))

    {state, Install.load!(ctx.home)["revision"],
     Enum.find([@old, @new], &(unit =~ String.slice(&1, 0, 12)))}
  end
end
