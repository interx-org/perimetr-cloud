defmodule PerimetrCloud.Office.SandboxMac do
  @moduledoc """
  The sandbox of the document editor on macOS, made by `sandbox-exec`.

  The editor reads the system and its own programs, writes to one folder and
  starts nothing but its own programs. It has no network: two unix sockets in a
  private folder take the place of its loopback ports, see `bridge.js`.

  macOS has no group of processes that could be ended or limited as a whole. The
  editor cannot start other programs, so its processes are found by these files.
  Every installation has its own copy of them.

  Places: `:app` (the programs), `:work` (the folder to write to), `:run` (the
  sockets, only for `open/2`), `:cd` and `:env`.
  """
  import Bitwise, only: [band: 2]
  alias PerimetrCloud.{Mac, Refused, System}

  @bridge_source Path.join(__DIR__, "bridge.js")
  @external_resource @bridge_source
  @bridge File.read!(@bridge_source)
  # The first word of bridge.js: from now on the process has the file of the editor.
  @started "perimetr-editor\n"

  @server "server/DocService/docservice"
  @tools "server/FileConverter/bin"

  # The last matching rule decides. Names of files stay visible, contents do not.
  @profile """
  (version 1)
  (allow default)
  (deny network*)
  (deny mach-lookup)
  (allow mach-lookup (global-name "com.apple.FSEvents"))
  (deny appleevent-send)
  (deny signal)
  (allow signal (target same-sandbox))
  (deny process-exec*)
  (allow process-exec* (literal (param "SERVER")) (subpath (param "TOOLS")))
  (deny file-read-data)
  (allow file-read-data
    (literal "/") (subpath "/System") (subpath "/usr/lib") (subpath "/usr/share")
    (subpath "/Library/Apple") (subpath "/private/var/db/timezone")
    (literal "/private/etc/ssl/openssl.cnf")
    (literal "/dev/null") (literal "/dev/urandom") (literal "/dev/random")
    (subpath (param "APP")) (subpath (param "WORK")))
  (deny file-write*)
  (allow file-write* (subpath (param "WORK")) (literal "/dev/null"))
  """

  @sockets """
  (allow file-read-data (literal (param "BRIDGE")))
  (allow file-write* (literal (param "ENGINE")))
  (allow network-bind network-inbound (literal (param "ENGINE")))
  (allow network-outbound (literal (param "GATEWAY")))
  """

  @doc """
  Starts the editor server with these arguments and returns its port.

  It runs until it ends, `stop/1` is called or we are gone.
  """
  def open(places, args) do
    run = real!(places[:run])

    [bridge, engine, gateway] =
      for n <- ~w(bridge.js engine.sock gateway.sock), do: Path.join(run, n)

    File.write!(bridge, @bridge)
    File.chmod!(bridge, 0o600)
    # A socket of an ended editor would keep the new one from listening.
    _ = File.rm(engine)

    more = [{"PERIMETR_ENGINE", engine}, {"PERIMETR_GATEWAY", gateway}]
    names = [BRIDGE: bridge, ENGINE: engine, GATEWAY: gateway]
    {command, opts} = command(places, @profile <> @sockets, names, ["--require", bridge | args])

    port =
      System.open("/usr/bin/sandbox-exec", command, Keyword.update!(opts, :env, &(&1 ++ more)))

    await(port, "")
  end

  @doc "Runs a short program of the editor without sockets until it ends, see `System.run/3`."
  def once(places, args, run \\ []) do
    {command, opts} = command(places, @profile, [], args)
    System.run("/usr/bin/sandbox-exec", command, run ++ opts)
  end

  @doc "Ends every process of the editor in the folder `app`, also after a crash."
  def stop(app, left \\ 100) do
    case running(app) do
      [] ->
        :ok

      pids when left > 0 ->
        # One of them may have ended by itself meanwhile, the next look tells.
        System.run("/bin/kill", ["-KILL" | pids])
        Process.sleep(20)
        stop(app, left - 1)

      pids ->
        {:error, "the document editor could not be ended: " <> Enum.join(pids, " ")}
    end
  end

  @doc "The numbers of all processes of the editor in the folder `app`."
  def running(app) do
    case Enum.filter([Path.join(app, @server) | tools(app)], &program?/1) do
      [] -> []
      programs -> Mac.running(programs)
    end
  end

  @doc "The limits that macOS does not keep for the editor."
  def unlimited, do: ["memory", "processor", "processes"]

  defp tools(app), do: app |> Path.join(@tools <> "/**") |> Path.wildcard(match_dot: true)

  defp program?(path),
    do: match?({:ok, %{type: :regular, mode: mode}} when band(mode, 0o111) != 0, File.lstat(path))

  defp command(places, profile, names, args) do
    app = real!(places[:app])
    work = real!(places[:work])
    server = Path.join(app, @server)
    names = [APP: app, WORK: work, SERVER: server, TOOLS: Path.join(app, @tools)] ++ names
    params = Enum.flat_map(names, fn {name, value} -> ["-D", "#{name}=#{value}"] end)

    # Nothing about the user: neither the name nor the way to the keys.
    hidden = for name <- ~w(USER LOGNAME SSH_AUTH_SOCK), do: {name, false}
    env = hidden ++ [{"HOME", work}, {"TMPDIR", work}] ++ (places[:env] || [])
    {params ++ ["-p", profile, server | args], [cd: places[:cd] || work, env: env]}
  end

  # The sandbox compares real paths, a link in them would close our own folders.
  defp real!(path),
    do: "/bin/realpath" |> System.run!([path], merge: false) |> String.trim_trailing("\n")

  # Before its first word the process is not yet a program of the editor, and a
  # stop would not see it.
  defp await(port, text) do
    receive do
      {^port, {:data, data}} ->
        case String.split(text <> data, @started, parts: 2) do
          [before, rest] ->
            if before <> rest != "", do: send(self(), {port, {:data, before <> rest}})
            port

          [text] ->
            await(port, text)
        end

      {^port, {:exit_status, _}} = ended ->
        send(self(), {port, {:data, text}})
        send(self(), ended)
        port
    after
      30_000 ->
        with {:os_pid, pid} <- Port.info(port, :os_pid),
             do: System.run("/bin/kill", ["-KILL", "#{pid}"])

        Port.close(port)
        raise Refused, "the document editor did not start in 30 seconds"
    end
  end
end
