defmodule PerimetrCloud.CLITest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  alias PerimetrCloud.{CLI, Files}

  defmodule Parts do
    @moduledoc "Records what the command line hands to the other parts."
    def scheduled(cfg), do: tell({:scheduled, cfg["name"], cfg["asked"]})
    def list(copies), do: copies |> File.ls!() |> Enum.sort()
    def configure(cfg, target), do: tell({:configure, cfg["name"], target})

    def systemctl(args) do
      tell({:systemctl, args})
      {"active\n", 0}
    end

    def domain, do: "gui/501"

    def launchctl(["print" | _] = args) do
      tell({:launchctl, args})

      if Application.get_env(:perimetr_base, :cli_loaded, true),
        do: {"\tstate = running\n\truns = 1\n", 0},
        else: {"Could not find service\n", 113}
    end

    def launchctl(["bootout" | _] = args) do
      tell({:launchctl, args})
      Application.put_env(:perimetr_base, :cli_loaded, false)
      {"", 0}
    end

    def launchctl(["bootstrap" | _] = args) do
      tell({:launchctl, args})
      Application.put_env(:perimetr_base, :cli_loaded, true)
      {"", 0}
    end

    def launchctl(args) do
      tell({:launchctl, args})
      {"", 0}
    end

    def units, do: Application.fetch_env!(:perimetr_base, :cli_units)
    def wait_ready(_, _), do: Application.get_env(:perimetr_base, :cli_ready, :ok)
    def linger?, do: true
    def usable?(ip), do: ip in Application.get_env(:perimetr_base, :cli_usable, [ip])
    def suggest, do: Application.get_env(:perimetr_base, :cli_suggest, "192.168.50.9")
    def network_of("192.168.50." <> _), do: "192.168.50.0/24"
    def network_of("10.20.30." <> _), do: "10.20.30.0/24"
    def network_of(_), do: nil
    def free_port!(_, _), do: :ok

    defp tell(message) do
      send(:cli_test, message)
      :ok
    end
  end

  setup do
    Process.register(self(), :cli_test)
    home = System.tmp_dir!() |> Path.join("cli-" <> Files.random(6)) |> Path.expand()
    Files.mkdir!(home)
    for name <- ~w(copies units), do: File.mkdir!(Path.join(home, name))
    old = Application.get_env(:perimetr_base, :cloud)
    parts = [host: Parts, backup: Parts, outside: Parts]
    Application.put_env(:perimetr_base, :cloud, parts)
    Application.put_env(:perimetr_base, :cli_units, Path.join(home, "units"))

    on_exit(fn ->
      Application.put_env(:perimetr_base, :cloud, old)
      Application.delete_env(:perimetr_base, :cli_ready)
      Application.delete_env(:perimetr_base, :cli_loaded)
      Application.delete_env(:perimetr_base, :cli_usable)
      Application.delete_env(:perimetr_base, :cli_suggest)
      File.rm_rf!(home)
    end)

    cfg = %{
      name: "test-cloud",
      home: home,
      ip: "192.168.50.4",
      port: 8443,
      clients: "192.168.50.0/24",
      copies: Path.join(home, "copies"),
      keep: 3,
      revision: String.duplicate("a", 40)
    }

    File.write!(Path.join(home, "config.json"), Jason.encode!(cfg))
    %{home: home}
  end

  defp run(ctx, argv) do
    text = capture_io(fn -> send(self(), {:code, CLI.main(argv, home: ctx.home)}) end)
    assert_received {:code, code}
    {code, text}
  end

  test "status tells the address, the engine, the last copy and the place outside", ctx do
    {0, text} = run(ctx, ["status"])
    assert text =~ "https://192.168.50.4:8443/"
    assert text =~ "aaaaaaaaaaaa"
    assert text =~ "none yet"
    assert text =~ "not set up"
    # The service runs, but has not published anything about the engine yet.
    assert text =~ ~r/Documents: +starting/

    File.mkdir!(Path.join(ctx.home, "copies/20261201T020000Z-00000001"))
    status = %{revision: "x", office: "failed", reason: "no memory"}
    File.write!(Path.join(ctx.home, "status.json"), Jason.encode!(status))
    config = Path.join(ctx.home, "config.json")
    cfg = config |> File.read!() |> Jason.decode!() |> Map.put("outside", "nas:/copies")
    File.write!(config, Jason.encode!(cfg))
    {0, text} = run(ctx, ["status"])
    assert text =~ "20261201T020000Z-00000001" and text =~ "no memory" and text =~ "nas:/copies"

    # Limits that this server does not keep are no secret.
    File.write!(
      Path.join(ctx.home, "status.json"),
      Jason.encode!(%{revision: "x", office: "ready", unlimited: ["swap", "processor"]})
    )

    assert elem(run(ctx, ["status"]), 1) =~
             "ready; this server keeps no limit for swap, processor"

    # A copy sent to another place does not count for this one.
    sent = Path.join(ctx.home, "outside.json")
    File.write!(sent, Jason.encode!(%{target: "/old", name: "cloud-1.tar.gpg"}))
    refute elem(run(ctx, ["status"]), 1) =~ "cloud-1.tar.gpg"
    File.write!(sent, Jason.encode!(%{target: "nas:/copies", name: "cloud-1.tar.gpg"}))
    assert elem(run(ctx, ["status"]), 1) =~ "cloud-1.tar.gpg"
  end

  test "commands reach the part that does the work", ctx do
    assert {0, _} = run(ctx, ["copy"])
    # A copy that a person asks for removes no old versions, the one of the timer does.
    assert_received {:scheduled, "test-cloud", true}
    assert {0, _} = run(ctx, ["copy", "--nightly"])
    assert_received {:scheduled, "test-cloud", nil}
    assert {0, _} = run(ctx, ["outside", "nas:/copies"])
    assert_received {:configure, "test-cloud", "nas:/copies"}
    assert {0, _} = run(ctx, ["uninstall"])
    assert_received {:systemctl, ["disable", "--now", "test-cloud.service"]}
  end

  test "a file that is not the editor is refused before the service is touched", ctx do
    File.chmod!(ctx.home, 0o700)
    file = Path.join(ctx.home, "other.deb")
    File.write!(file, "other")
    message = capture_io(:stderr, fn -> send(self(), elem(run(ctx, ["prepare", file]), 0)) end)
    assert message =~ "5 of #{PerimetrCloud.Office.Vendor.source().size} bytes"
    assert_received 1
    refute_received {:systemctl, _}
    # Prepared already: the file is not even looked at.
    File.mkdir_p!(PerimetrCloud.Office.Vendor.folder(ctx.home))
    assert {0, _} = run(ctx, ["prepare", "/nowhere"])
  end

  test "a shared place is checked before the service restarts", ctx do
    place = Path.join(ctx.home, "place")
    settings = Path.join(ctx.home, "handover.json")

    failed = fn argv, input ->
      capture_io(:stderr, fn ->
        capture_io([input: input], fn ->
          send(self(), {:code, CLI.main(argv, home: ctx.home)})
        end)
      end)
    end

    assert failed.(["share", place], "") =~ "missing"
    assert_received {:code, 1}
    refute_received {:systemctl, _}

    File.mkdir!(place)
    # A service that does not start gets its earlier settings back.
    Application.put_env(:perimetr_base, :cli_ready, {:error, "it stopped again and again"})
    assert failed.(["share", place], "") =~ "again and again"
    assert_received {:code, 1}
    refute File.exists?(settings)
    refute File.exists?(Path.join(ctx.home, "handover.key"))
    Application.delete_env(:perimetr_base, :cli_ready)
    flush()

    assert {0, text} = run(ctx, ["share", place])
    assert [code] = Regex.run(~r/[A-Z2-7]{4}(?:-[A-Z2-7]{4}){12}/, text)
    assert_received {:systemctl, ["stop", "test-cloud.service"]}
    assert_received {:systemctl, ["start", "test-cloud.service"]}
    assert settings |> File.read!() |> Jason.decode!() == %{"place" => place}
    {0, status} = run(ctx, ["status"])
    assert status =~ place
    refute status =~ code
    flush()

    # The other system has written nothing yet, or the code is not whole.
    assert failed.(["join", place], code <> "\n") =~ "has not written"
    assert_received {:code, 1}
    assert failed.(["join", place], "abc\n") =~ "not the whole code"
    assert_received {:code, 1}
    assert {0, text} = run(ctx, ["accept"])
    assert text =~ "nothing to accept"
    refute_received {:systemctl, _}
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  test "mistakes give a plain message and an exit code", ctx do
    message = fn argv -> capture_io(:stderr, fn -> send(self(), elem(run(ctx, argv), 0)) end) end
    assert message.(["fly"]) =~ "status"
    assert_received 2
    assert message.(["import", "--check"]) =~ "status"
    assert_received 2
    assert message.(["outside"]) =~ "outside"
    assert_received 2
    assert message.(["install", "--unknown"]) =~ "--unknown"
    assert_received 2
    File.rm!(Path.join(ctx.home, "config.json"))
    text = message.(["status"])
    assert text =~ "not installed"
    refute text =~ "Elixir"
    assert_received 1
  end

  test "help lists every command", ctx do
    {0, text} = run(ctx, ["help"])

    for word <- ~w(status address copy outside share join accept update uninstall logs),
        do: assert(text =~ word)

    refute text =~ "import"
  end

  test "status diagnoses a changed IP and address / install --ip switch to the new one", ctx do
    File.chmod!(ctx.home, 0o700)
    state = Path.join(ctx.home, "state")
    File.mkdir_p!(Path.join(state, "data"))
    for p <- [state, Path.join(state, "data")], do: File.chmod!(p, 0o700)
    rev = String.duplicate("a", 40)
    PerimetrCloud.TLS.create!(state, "192.168.50.4")
    ca_fp = PerimetrCloud.TLS.fingerprint(state)

    File.write!(
      Path.join(state, "installation.json"),
      Jason.encode!(%{
        root: state,
        host: "192.168.50.4",
        clients: "192.168.50.0/24",
        port: 8443,
        revision: rev,
        fixed: true
      })
    )

    File.write!(Path.join([ctx.home, "units", "test-cloud.service"]), "[Service]\n")

    # Machine's IP changed from .4 to .38
    Application.put_env(:perimetr_base, :cli_usable, ["192.168.50.9", "10.20.30.7"])
    Application.put_env(:perimetr_base, :cli_suggest, "192.168.50.9")

    {0, status_before} = run(ctx, ["status"])
    assert status_before =~ "no longer has 192.168.50.4"
    assert status_before =~ "address 192.168.50.9"

    # Switching using suggested IP (`perimetr address` with no argument)
    assert {0, after_addr} = run(ctx, ["address"])
    assert after_addr =~ "https://192.168.50.9:8443/"
    refute after_addr =~ "no longer has"
    assert PerimetrCloud.TLS.fingerprint(state) == ca_fp
    refute PerimetrCloud.TLS.renew!(state, "192.168.50.9")

    # Also works via `install --ip` on an already-installed release
    pkg = Path.join([ctx.home, "releases", String.slice(rev, 0, 12)])
    File.mkdir_p!(Path.join(pkg, "bin"))
    File.write!(Path.join(pkg, "bin/run"), "one")

    raw_manifest =
      Jason.encode!(%{
        format: 1,
        version: "0.2.3",
        target: PerimetrCloud.System.platform(),
        files: %{"bin/run" => Files.sha256("one")}
      })

    pkg_rev = String.slice(Files.sha256(raw_manifest), 0, 40)
    pkg = Path.join([ctx.home, "releases", String.slice(pkg_rev, 0, 12)])
    File.mkdir_p!(Path.join(pkg, "bin"))
    File.write!(Path.join(pkg, "bin/run"), "one")
    File.write!(Path.join(pkg, "manifest.json"), raw_manifest)

    for file <- ["config.json", "state/installation.json"] do
      p = Path.join(ctx.home, file)
      m = p |> File.read!() |> Jason.decode!() |> Map.put("revision", pkg_rev)
      File.write!(p, Jason.encode!(m))
    end

    out_same =
      capture_io(fn ->
        assert 0 == CLI.main(["install"], home: ctx.home, package: pkg)
      end)

    assert out_same =~ "This version is already installed."

    out_reip =
      capture_io(fn ->
        assert 0 ==
                 CLI.main(["install", "--ip", "10.20.30.7"],
                   home: ctx.home,
                   package: pkg
                 )
      end)

    refute out_reip =~ "This version is already installed."
    assert out_reip =~ "https://10.20.30.7:8443/"
    assert PerimetrCloud.Install.load!(ctx.home)["clients"] == "10.20.30.0/24"
    assert PerimetrCloud.TLS.fingerprint(state) == ca_fp
    refute PerimetrCloud.TLS.renew!(state, "10.20.30.7")
  end

  test "status, logs, share and uninstall work through launchd without journalctl", ctx do
    cloud = Application.get_env(:perimetr_base, :cloud)

    Application.put_env(
      :perimetr_base,
      :cloud,
      Keyword.put(cloud, :services, PerimetrCloud.Launchd)
    )

    plist = Path.join([ctx.home, "units", "ru.perimetr.test-cloud.plist"])
    File.write!(plist, "<plist/>")
    File.write!(Path.join(ctx.home, "service.log"), "first\nsecond\nthird\n")

    assert {0, text} = run(ctx, ["status"])
    assert text =~ ~r/Service:\s+active/
    assert {0, "second\nthird\n"} = run(ctx, ["logs", "2"])

    place = Path.join(ctx.home, "place")
    File.mkdir!(place)
    assert {0, _} = run(ctx, ["share", place])
    assert_received {:launchctl, ["bootout", "gui/501/ru.perimetr.test-cloud"]}
    assert_received {:launchctl, ["bootstrap", "gui/501", ^plist]}

    assert {0, _} = run(ctx, ["uninstall"])
    refute File.exists?(plist)
    refute_received {:systemctl, _}
  end
end
