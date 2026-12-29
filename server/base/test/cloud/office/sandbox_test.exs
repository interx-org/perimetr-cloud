defmodule PerimetrCloud.Office.SandboxTest do
  # With the real bwrap and the real user manager of this computer.
  use ExUnit.Case, async: false
  @moduletag :unix
  alias PerimetrCloud.Files
  alias PerimetrCloud.Office.Sandbox

  setup do
    home = Path.join(System.tmp_dir!(), "s" <> Files.random(4))
    for name <- ["", "state", "own"], do: Files.mkdir!(Path.join(home, name))
    File.write!(Path.join(home, "state/secret"), "secret")

    on_exit(fn ->
      Sandbox.stop(home)
      File.rm_rf!(home)
    end)

    %{home: home, own: Path.join(home, "own")}
  end

  defp open(ctx, script, args \\ []) do
    binds = ["--bind", ctx.own, "/run/perimetr"]
    Sandbox.open(ctx.home, binds, ["/bin/sh", "-c", script, "sh" | args])
  end

  defp all(port, text \\ "") do
    receive do
      {^port, {:data, data}} -> all(port, text <> data)
      {^port, {:exit_status, status}} -> {text, status}
    after
      20_000 -> flunk("no end: " <> text)
    end
  end

  defp active?(home) do
    match?({_, 0}, System.cmd("systemctl", ["--user", "is-active", Sandbox.scope(home)]))
  end

  defp wait_for(check, left \\ 400) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("timeout")
      true -> Process.sleep(25) && wait_for(check, left - 1)
    end
  end

  test "only the system, read-only, and the given folders are visible", ctx do
    System.put_env("P81_SECRET", "x")
    user = System.user_home!()

    {text, 0} =
      all(
        open(
          ctx,
          ~S"""
          for path in "$@"; do [ -e "$path" ] && echo "visible $path"; done
          echo "root:" $(ls /)
          echo "etc:" $(ls /etc 2>/dev/null)
          echo "run:" $(ls -A /run /run/perimetr)
          echo "net:" $(tail -n +3 /proc/net/dev | cut -d: -f1)
          echo "processes:" $(ls /proc | grep -c '^[0-9]')
          echo "env:" $(env | cut -d= -f1 | sort)
          grep -E 'Cap(Eff|Prm|Bnd|Amb)|NoNewPrivs' /proc/self/status
          for path in /usr/p81 /usr/bin/p81 /etc/p81; do touch $path 2>/dev/null && echo "written $path"; done
          unshare -Ur true 2>/dev/null && echo "new namespace"
          echo own >/run/perimetr/own
          """,
          [
            user,
            ctx.home,
            Path.join(ctx.home, "state/secret"),
            "/home",
            "/root",
            "/srv",
            "/mnt",
            "/media",
            "/sys",
            "/run/user",
            "/run/dbus",
            "/run/systemd",
            "/var/run/docker.sock",
            "/etc/passwd",
            "/etc/ssl",
            "/tmp/" <> Path.basename(ctx.home)
          ]
        )
      )

    refute text =~ "visible"
    refute text =~ "written"
    refute text =~ "new namespace"
    assert text =~ ~r/^root: bin dev lib lib64 proc run tmp usr$/m
    assert text =~ ~r/^net: lo$/m
    assert text =~ ~r/^env: HOME LANG PATH PWD( SHLVL)?( _)?$/m
    for set <- ~w(Prm Eff Bnd Amb), do: assert(text =~ ~r/^Cap#{set}:\s+0+$/m)
    assert text =~ ~r/^NoNewPrivs:\s+1$/m
    [_, processes] = Regex.run(~r/^processes: (\d+)$/m, text)
    assert String.to_integer(processes) < 10
    assert File.read!(Path.join(ctx.own, "own")) == "own\n"
  end

  test "the limits are really set, a missing one is named", ctx do
    port = open(ctx, "echo up; sleep 60")
    assert_receive {^port, {:data, "up\n"}}, 20_000
    assert Sandbox.unlimited(ctx.home) == []
    # A user manager without the processor controller has no such file.
    group = Path.join(ctx.home, "group")
    File.mkdir!(group)
    systemctl = Path.join(ctx.home, "systemctl")
    File.write!(systemctl, "#!/bin/sh\necho /group\n")
    File.chmod!(systemctl, 0o700)

    for {name, value} <- [
          {"memory.max", "4294967296"},
          {"memory.swap.max", "max"},
          {"pids.max", "512"}
        ],
        do: File.write!(Path.join(group, name), value <> "\n")

    programs = %{systemctl: systemctl, cgroup: ctx.home}
    assert Sandbox.unlimited(ctx.home, programs) == ["swap", "processor"]
    File.write!(systemctl, "#!/bin/sh\necho\n")

    assert Sandbox.unlimited(ctx.home, programs) == ["memory", "swap", "processor", "processes"]
  end

  test "a stop ends every process, also a stubborn one, and only ours", ctx do
    other = Path.join(ctx.home, "other")
    Files.mkdir!(other)
    port = open(ctx, "trap '' TERM; (trap '' TERM; setsid sleep 300) & echo up; sleep 300")
    foreign = Sandbox.open(other, [], ["/bin/sh", "-c", "echo up; sleep 300"])
    for p <- [port, foreign], do: assert_receive({^p, {:data, "up\n"}}, 20_000)
    assert Sandbox.scope(ctx.home) != Sandbox.scope(other)
    assert Sandbox.stop(ctx.home) == :ok
    assert_receive {^port, {:exit_status, _}}, 1000
    refute active?(ctx.home)
    assert active?(other)
    # Nothing to stop is no error.
    assert Sandbox.stop(ctx.home) == :ok
    assert Sandbox.stop(other) == :ok
  end

  test "a stop of the server ends our service first, then the editor", ctx do
    # systemd stops both at once when the server goes down. The editor must live
    # until the service has its last exports, also when the service itself ends it.
    service = "p81-order-#{System.unique_integer([:positive])}.service"
    log = Path.join(ctx.home, "order")

    code = """
    port = PerimetrCloud.Office.Sandbox.open(#{inspect(ctx.home)}, [], ["/bin/sh", "-c", "sleep 300"])
    receive do: ({^port, _} -> :ok)
    """

    paths = for path <- :code.get_path(), path = to_string(path), path =~ "_build", do: path
    elixir = Enum.map_join(paths, " ", &"-pa #{&1}")
    scope = Sandbox.scope(ctx.home)

    script = """
    #{System.find_executable("elixir")} #{elixir} -e '#{code}' &
    trap 'sleep 2; systemctl --user show -p ActiveState --value #{scope} >#{log}
      systemctl --user kill --signal=KILL #{scope}; exit 0' TERM
    wait
    """

    env = "--setenv=PATH=" <> System.get_env("PATH")

    {_, 0} =
      System.cmd("systemd-run", [
        "--user",
        "--quiet",
        "--collect",
        "--property=KillMode=mixed",
        env,
        "--unit=" <> service,
        "/bin/bash",
        "-c",
        script
      ])

    on_exit(fn ->
      System.cmd("systemctl", ["--user", "stop", service], stderr_to_stdout: true)
    end)

    wait_for(fn -> active?(ctx.home) end, 2000)

    # Both are asked to stop at the same moment, as in a shutdown.
    {_, 0} = System.cmd("systemctl", ["--user", "--no-block", "stop", service])
    {time, {_, 0}} = :timer.tc(fn -> System.cmd("systemctl", ["--user", "stop", scope]) end)
    assert File.read!(log) == "active\n"
    # The service needs two seconds, and the stop of the editor waits for it.
    assert time in 1_000_000..15_000_000
    refute active?(ctx.home)
  end

  test "nothing stays alive when the service is killed", ctx do
    code = """
    port = PerimetrCloud.Office.Sandbox.open(#{inspect(ctx.home)}, [], ["/bin/sh", "-c", "setsid sleep 300 & sleep 300"])
    IO.puts(System.pid())
    receive do: ({^port, {:exit_status, _}} -> :ok)
    """

    paths = for path <- :code.get_path(), path = to_string(path), path =~ "_build", do: path
    args = Enum.flat_map(paths, &["-pa", &1]) ++ ["-e", code]
    elixir = System.find_executable("elixir")
    service = Port.open({:spawn_executable, elixir}, [:binary, :exit_status, args: args])
    assert_receive {^service, {:data, pid}}, 60_000
    wait_for(fn -> active?(ctx.home) end)
    {_, 0} = System.cmd("kill", ["-KILL", String.trim(pid)])
    wait_for(fn -> not active?(ctx.home) end)
  end

  test "links in a folder of the editor lead nowhere", ctx do
    File.ln_s!(Path.join(ctx.home, "state"), Path.join(ctx.own, "link"))
    assert {"", status} = Sandbox.inside(ctx.own, ["/bin/cat", "/data/link/secret"])
    assert status != 0
    assert {"", 0} = Sandbox.inside(ctx.own, ["/bin/rm", "-rf", "/data/link"])
    assert File.exists?(Path.join(ctx.home, "state/secret"))
  end
end
