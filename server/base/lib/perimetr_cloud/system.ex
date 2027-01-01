defmodule PerimetrCloud.System do
  @moduledoc "Programs and resources of the server itself. Children never inherit our environment."
  import Bitwise, only: [band: 2, bnot: 1]
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrBase.RuntimeConfig
  alias PerimetrCloud.{Files, Mac, Refused}

  @reserved [5432, 47631]
  @keep ~w(HOME USER LOGNAME XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS SSH_AUTH_SOCK)
  @keep_windows ~w(SYSTEMROOT SYSTEMDRIVE WINDIR COMSPEC PATHEXT TEMP TMP USERPROFILE USERNAME
    USERDOMAIN COMPUTERNAME LOCALAPPDATA APPDATA PROGRAMDATA NUMBER_OF_PROCESSORS)

  @doc "The module that does a part of the work; tests put their own in its place."
  def part(name), do: :perimetr_base |> Application.fetch_env!(:cloud) |> Keyword.fetch!(name)

  def part(name, default),
    do: :perimetr_base |> Application.fetch_env!(:cloud) |> Keyword.get(name, default)

  @doc """
  Runs a program without a terminal and returns `{output, status}`.

  Options: `:cd`, `:env` (added to the clean environment), `:timeout` in ms,
  `:log` (append all output to this file), `:merge` (stderr into the output).
  The status is `:timeout` after a program had to be killed.
  """
  def run(program, args, opts \\ []) do
    mode = if opts[:log], do: :log, else: if(opts[:merge], do: :merge, else: :quiet)
    port = start(:os.type(), mode, program, args, opts)
    pid = with {:os_pid, pid} <- Port.info(port, :os_pid), do: pid
    timer = Process.send_after(self(), {port, :timeout}, opts[:timeout] || 60_000)

    try do
      collect(port, pid, [])
    after
      Process.cancel_timer(timer)

      receive do
        {^port, :timeout} -> :ok
      after
        0 -> :ok
      end
    end
  end

  @doc """
  Starts a program and returns its port, which tells all output and then the status.

  Options: `:cd` and `:env` as in `run/3`; `false` as a value removes a name.
  """
  def open(program, args, opts \\ []), do: start(:os.type(), :merge, program, args, opts)

  @doc "Starts the Windows helper itself and returns its port. It reads its input, unlike a program."
  def assist(args), do: spawn_program(helper(), args, [])

  @doc "The system that data and packages of this server belong to."
  def target do
    cond do
      Files.windows?() -> "windows"
      Files.mac?() -> "macos"
      true -> "ubuntu"
    end
  end

  @doc "The system and processor that a package is made for."
  def platform, do: target() <> if(Files.mac?(), do: "-arm64", else: "-amd64")

  @doc "Free bytes for this user on the disk of a folder."
  def free!(folder), do: if(Files.mac?(), do: Mac.free!(folder), else: free(folder))

  defp free(folder) do
    {program, args} =
      if Files.windows?(),
        do: {helper(), ["space", "x" <> Base.encode64(folder)]},
        else: {"df", ["-B1", "--output=avail", "--", folder]}

    output = run!(program, args, merge: false, timeout: 5_000)
    output |> String.split() |> List.last() |> String.to_integer()
  end

  @doc "The Windows helper, see native/perimetr-run.cs."
  def helper, do: Application.app_dir(:perimetr_base, "priv/perimetr-run.exe")

  # Windows has no shell that passes arguments unchanged.
  defp start({:win32, _}, mode, program, args, opts) do
    values = for value <- [opts[:log] || "", program | args], do: "x" <> Base.encode64(value)
    spawn_program(helper(), [to_string(mode) | values], opts)
  end

  defp start(_, mode, program, args, opts) do
    script =
      case mode do
        :log -> ~S(log=$1; shift; exec "$@" </dev/null >>"$log" 2>&1)
        :merge -> ~S(shift; exec "$@" </dev/null 2>&1)
        :quiet -> ~S(shift; exec "$@" </dev/null 2>/dev/null)
      end

    spawn_program("/bin/sh", ["-c", script, "sh", opts[:log] || "", program | args], opts)
  end

  defp spawn_program(program, args, opts) do
    Port.open(
      {:spawn_executable, program},
      [:binary, :exit_status, :hide, args: args, env: environment(opts[:env] || [])] ++
        if(opts[:cd], do: [cd: opts[:cd]], else: [])
    )
  end

  @doc "As `run/3`, but a failure stops the operation with the last lines of the output."
  def run!(program, args, opts \\ []) do
    case run(program, args, Keyword.put_new(opts, :merge, true)) do
      {output, 0} ->
        output

      {output, status} ->
        detail = output |> String.trim() |> String.slice(-300..-1//1)

        raise Refused,
              "#{Path.basename(program)} #{List.first(args)} failed (#{status})" <>
                if(detail == "", do: "", else: ": " <> detail)
    end
  end

  def memory do
    if Files.mac?() do
      Mac.memory()
    else
      [_, kib] = Regex.run(~r/^MemAvailable:\s+(\d+)/m, File.read!("/proc/meminfo"))
      String.to_integer(kib) * 1024
    end
  end

  ## Package

  @doc "Checks every file of an unpacked package and returns its revision."
  def package!(root) do
    raw = Files.read!(Path.join(root, "manifest.json"), 4 * 1024 * 1024)
    manifest = Jason.decode!(raw)

    need!(
      manifest["format"] == 1 and manifest["target"] == platform(),
      "this package is for another system"
    )

    for {name, digest} <- manifest["files"] do
      path = Path.join(root, Files.relative!(name))

      need!(
        match?({:ok, %{type: :regular}}, File.lstat(path)) and Files.sha256_file!(path) == digest,
        "the package was changed: " <> name
      )
    end

    raw |> Files.sha256() |> String.slice(0, 40)
  end

  def version(root) do
    manifest =
      root |> Path.join("manifest.json") |> Files.read!(4 * 1024 * 1024) |> Jason.decode!()

    manifest["version"]
  end

  ## Address

  @doc "The checked server address and allowed networks, as the site itself requires them."
  def network!(address, clients) do
    RuntimeConfig.load!(fn
      "BASE_HTTP_PORT" -> "8443"
      "BASE_MANAGED_QA" -> "1"
      "BASE_DRIVE_QA" -> "1"
      "BASE_PG_SYSTEM_ID" -> "1"
      "BASE_BUILD_SHA" -> String.duplicate("0", 40)
      "CLOUD_LAN" -> address
      "CLOUD_CLIENTS" -> clients
      name when name in ["CLOUD_CERT", "CLOUD_KEY"] -> "unused"
      _ -> nil
    end)

    need!(length(String.split(clients, ",")) <= 16, "at most 16 client networks")
    {address, clients}
  rescue
    ArgumentError ->
      reraise Refused,
              [
                message:
                  "use a private IPv4 address and private networks, for example " <>
                    "--ip 192.168.1.10 --clients 192.168.1.0/24"
              ],
              __STACKTRACE__
  end

  @doc "The address this server uses towards its network, `nil` when it is not private."
  def suggest do
    {:ok, socket} = :gen_udp.open(0)

    # A route lookup only; connecting a datagram socket sends nothing.
    with :ok <- :gen_udp.connect(socket, {192, 0, 2, 1}, 9),
         {:ok, {ip, _}} <- :inet.sockname(socket) do
      address = to_string(:inet.ntoa(ip))
      _ = RuntimeConfig.private!(address)
      address
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "The network of one of our addresses, as set on its card."
  def network_of(address, cards \\ elem(:inet.getifaddrs(), 1)) do
    {:ok, wanted} = :inet.parse_ipv4strict_address(to_charlist(address))

    Enum.find_value(cards, fn {_, card} ->
      with [mask | _] <- masks(card, wanted) do
        <<mask::32>> = mask |> Tuple.to_list() |> :binary.list_to_bin()
        <<ip::32>> = wanted |> Tuple.to_list() |> :binary.list_to_bin()
        <<a, b, c, d>> = <<band(ip, mask)::32>>
        bits = 32 - length(Integer.digits(band(bnot(mask), 0xFFFFFFFF), 2))
        bits = if mask == 0xFFFFFFFF, do: 32, else: bits
        "#{a}.#{b}.#{c}.#{d}/#{bits}"
      else
        _ -> nil
      end
    end)
  end

  @doc "Whether an address belongs to one of the listed networks."
  def inside?(address, networks) do
    <<ip::32>> = octets(address)

    networks
    |> String.split(",")
    |> Enum.any?(fn network ->
      [base, bits] = String.split(network, "/")
      <<first::32>> = octets(base)
      size = Integer.pow(2, 32 - String.to_integer(bits))
      div(ip, size) == div(first, size)
    end)
  end

  defp octets(address) do
    {:ok, ip} = :inet.parse_ipv4strict_address(to_charlist(address))
    ip |> Tuple.to_list() |> :binary.list_to_bin()
  end

  # getifaddrs lists every address directly before its own mask.
  defp masks(card, wanted) do
    for [{:addr, ^wanted}, {:netmask, mask}] <- Enum.chunk_every(card, 2, 1, :discard), do: mask
  end

  @doc "Whether this server can both listen on the address and reach itself there."
  def usable?(address) do
    {:ok, ip} = :inet.parse_ipv4strict_address(to_charlist(address))

    with {:ok, listener} <- :gen_tcp.listen(0, ip: ip, active: false) do
      try do
        {:ok, port} = :inet.port(listener)

        with {:ok, peer} <- :gen_tcp.connect(ip, port, [ip: ip, active: false], 1000),
             {:ok, incoming} <- :gen_tcp.accept(listener, 1000) do
          same = :inet.peername(incoming) == :inet.sockname(peer)
          :gen_tcp.close(peer)
          :gen_tcp.close(incoming)
          same
        else
          _ -> false
        end
      after
        :gen_tcp.close(listener)
      end
    else
      _ -> false
    end
  end

  @doc "The document editor takes the next port."
  def check_port!(port) do
    need!(
      port in 1024..65534 and port not in @reserved and (port + 1) not in @reserved,
      "choose a port from 1024 to 65534, except 5431, 5432, 47630 and 47631"
    )

    port
  end

  @doc "Employees keep one address, so a permanent port is used or refused."
  def free_port!(address, port) do
    {:ok, ip} = :inet.parse_ipv4strict_address(to_charlist(address))

    # On Windows a reused address could be one that another program serves.
    own = if Files.windows?(), do: [exclusiveaddruse: true], else: [reuseaddr: true]

    case :gen_tcp.listen(port, [ip: ip] ++ own) do
      {:ok, socket} ->
        :gen_tcp.close(socket)

      {:error, :eaddrnotavail} ->
        raise Refused,
              "this server no longer has the address #{address}; " <>
                "to move it to the new address, run: " <> address_tool()

      {:error, reason} ->
        raise Refused,
              "port #{port} on #{address} is not available (#{:inet.format_error(reason)}); " <>
                "see: " <> port_tool()
    end
  end

  defp address_tool do
    if Files.windows?(),
      do: "perimetr-control.exe address <new IP>",
      else: "perimetr address <new IP>"
  end

  defp port_tool do
    cond do
      Files.windows?() -> "netstat -ano"
      Files.mac?() -> "lsof -nP -iTCP -sTCP:LISTEN"
      true -> "ss -ltnp"
    end
  end

  defp collect(port, pid, output) do
    receive do
      {^port, {:data, data}} ->
        collect(port, pid, [output, data])

      {^port, {:exit_status, status}} ->
        {IO.iodata_to_binary(output), status}

      {^port, :timeout} ->
        # On Windows closing the port ends the program and all that it started.
        if is_integer(pid) and match?({:unix, _}, :os.type()),
          do: :os.cmd(~c"/bin/kill -KILL #{pid}")

        if Port.info(port), do: Port.close(port)
        {IO.iodata_to_binary(output), :timeout}
    end
  end

  defp environment(extra) do
    {keep, base} = basic(:os.type())
    set = Map.new(base ++ extra)
    # Windows does not distinguish `Path` from `PATH`, and hides names like `=C:`.
    given = MapSet.new(Map.keys(set), &String.upcase/1)

    inherited =
      for {name, _} <- System.get_env(),
          upper = String.upcase(name),
          upper not in keep and upper not in given and not String.starts_with?(name, "="),
          do: {name, false}

    for {name, value} <- inherited ++ Map.to_list(set),
        do: {to_charlist(name), value && to_charlist(value)}
  end

  defp basic({:win32, _}) do
    root = System.fetch_env!("SystemRoot")
    {@keep_windows, [{"PATH", root <> "\\System32;" <> root}]}
  end

  defp basic(_), do: {@keep, [{"PATH", "/usr/local/bin:/usr/bin:/bin"}, {"LANG", "C.UTF-8"}]}
end

defmodule PerimetrCloud.Host do
  @moduledoc "The user services of this server and the running installation, for the installer."
  alias PerimetrCloud.{Files, Install, Runtime, System}

  defdelegate suggest, to: System
  defdelegate network_of(address), to: System
  defdelegate usable?(address), to: System
  defdelegate free_port!(address, port), to: System

  def units do
    if Files.mac?(),
      do: Path.join(Elixir.System.user_home!(), "Library/LaunchAgents"),
      else: Path.join(Elixir.System.user_home!(), ".config/systemd/user")
  end

  def domain, do: "gui/#{Files.uid()}"

  def systemctl(args),
    do: System.run("systemctl", ["--user" | args], merge: true, timeout: 300_000)

  def launchctl(args),
    do: System.run("/bin/launchctl", args, merge: true, timeout: 300_000)

  @doc "Whether our services run without a login. Turned on when policy allows it to us."
  def linger? do
    if Files.mac?() do
      true
    else
      on? = fn ->
        user = to_string(Files.uid())
        System.run("loginctl", ["show-user", user, "-p", "Linger", "--value"]) == {"yes\n", 0}
      end

      on?.() or
        (
          System.run("loginctl", ["--no-ask-password", "enable-linger"])
          on?.()
        )
    end
  end

  @doc """
  Waits for a started service: `:site` for the site alone, `:all` also for the
  document engine.
  """
  def wait_ready(cfg, need, seconds \\ 900) do
    wait(cfg, need, Elixir.System.monotonic_time(:second) + seconds)
  end

  defp wait(cfg, need, until) do
    state = Path.join(cfg["home"], "state")
    site = Runtime.ready?(cfg["ip"], cfg["port"], state, cfg["revision"])
    office = if need == :all, do: Runtime.status(cfg["home"]), else: %{"office" => "ready"}

    cond do
      site and office["office"] == "ready" ->
        :ok

      Install.restarts(cfg) >= 2 ->
        {:error, "it stopped again and again"}

      Elixir.System.monotonic_time(:second) > until ->
        {:error, if(site, do: engine(office), else: "it did not answer in time")}

      true ->
        Process.sleep(2000)
        wait(cfg, need, until)
    end
  end

  defp engine(%{"reason" => reason}) when is_binary(reason), do: "document engine: " <> reason
  defp engine(_), do: "the document engine did not become ready in time"
end
