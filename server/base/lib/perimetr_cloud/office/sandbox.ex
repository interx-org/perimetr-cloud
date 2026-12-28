defmodule PerimetrCloud.Office.Sandbox do
  @moduledoc """
  Runs the programs of the editor apart from everything else of this user.

  Inside there is no network, no home folder, no socket of the user and no way to
  a new user namespace: only the programs of the system and the editor, read-only,
  and the folders given here. A scope of the user manager holds the limits.
  """
  alias PerimetrCloud.{Files, System}

  # AppArmor of Ubuntu allows user namespaces to the program at exactly this path.
  @bwrap "/usr/bin/bwrap"
  # `install.sh` tries the same options before it changes anything.
  @isolation ~w(--unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup
    --unshare-net --disable-userns --cap-drop ALL --die-with-parent --new-session --clearenv
    --setenv PATH /usr/bin:/bin --setenv LANG C.UTF-8 --setenv HOME /tmp
    --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64
    --proc /proc --dev /dev --tmpfs /tmp)

  @memory 4096 * 1_048_576
  @limits [
    {"memory", "memory.max", to_string(@memory)},
    {"swap", "memory.swap.max", "0"},
    {"processor", "cpu.max", "200000 100000"},
    {"processes", "pids.max", "512"}
  ]
  @properties ~w(MemoryMax=#{@memory} MemorySwapMax=0 CPUQuota=200% CPUQuotaPeriodSec=100ms
    TasksMax=512 OOMPolicy=continue TimeoutStopSec=5)

  def isolation, do: @isolation
  def limits, do: Enum.map(@properties, &("--property=" <> &1))

  @doc "The scope of one installation. Nothing else has this name."
  def scope(home),
    do: "perimetr-office-#{String.slice(Files.sha256("perimetr-office:" <> home), 0, 32)}.scope"

  @doc """
  Starts `command` with the folders of `binds` and returns its port, see `System.open/3`.

  `binds` are options of bwrap. The programs run until the command ends, `stop/2`
  is called or this process of the operating system is gone.
  """
  def open(home, binds, command, programs \\ %{}) do
    args =
      ["--user", "--scope", "--quiet", "--collect", "--unit=" <> scope(home)] ++
        limits() ++
        after_us() ++
        ["--", @bwrap | @isolation] ++ binds ++ ["--" | command]

    System.open(programs[:systemd_run] || "systemd-run", args)
  end

  # When the server goes down, systemd stops our service first and the editor after
  # it, not both at once. The last exports of open documents need that time.
  defp after_us do
    case Regex.run(~r{/([A-Za-z0-9:_.-]+\.service)$}m, File.read!("/proc/self/cgroup")) do
      [_, service] -> ["--property=Before=" <> service]
      _ -> []
    end
  end

  @doc """
  Ends everything in the scope of this installation, also after a crash.

  By signal: a stop job of systemd would wait for the service that asks for it.
  """
  def stop(home, programs \\ %{}) do
    systemctl = programs[:systemctl] || "systemctl"
    args = ["--user", "kill", "--signal=KILL", scope(home)]

    case System.run(systemctl, args, merge: true) do
      {_, 0} -> gone(systemctl, home, 100)
      # The usual case: there is nothing to stop.
      {output, _} -> if output =~ "not loaded", do: :ok, else: {:error, String.trim(output)}
    end
  end

  defp gone(_, _, 0), do: {:error, "its processes do not end"}

  defp gone(systemctl, home, left) do
    args = ["--user", "show", scope(home), "-p", "ActiveState", "--value"]

    case System.run(systemctl, args) do
      {state, 0} when state in ["inactive\n", "failed\n"] ->
        :ok

      _ ->
        Process.sleep(100)
        gone(systemctl, home, left - 1)
    end
  end

  @doc "The limits that this server does not enforce."
  def unlimited(home, programs \\ %{}) do
    args = ["--user", "show", scope(home), "-p", "ControlGroup", "--value"]
    {group, _} = System.run(programs[:systemctl] || "systemctl", args)
    folder = Path.join(programs[:cgroup] || "/sys/fs/cgroup", String.trim(group))

    for {name, file, value} <- @limits,
        String.trim(group) == "" or
          File.read(Path.join(folder, file)) != {:ok, value <> "\n"},
        do: name
  end

  @doc """
  Runs a short program that sees only one folder, as `/data`.

  The editor could have put links into its folders. Inside they lead nowhere.
  """
  def inside(folder, command), do: once(["--bind", folder, "/data"], command)

  @doc "Runs a program with the folders of `binds` until it ends, see `System.run/3`."
  def once(binds, command, opts \\ []),
    do: System.run(@bwrap, @isolation ++ binds ++ ["--" | command], opts)
end
