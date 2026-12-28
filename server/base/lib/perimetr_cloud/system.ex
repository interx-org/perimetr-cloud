defmodule PerimetrCloud.System do
  @moduledoc "Programs and resources of the server itself. Children never inherit our environment."
  import Bitwise, only: [band: 2, bnot: 1]
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrBase.RuntimeConfig
  alias PerimetrCloud.{Files, Refused}

  @target "ubuntu-amd64"
  @reserved [5432, 47631]
  @keep ~w(HOME USER LOGNAME XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS SSH_AUTH_SOCK)

  @doc "The module that does a part of the work; tests put their own in its place."
  def part(name), do: :perimetr_base |> Application.fetch_env!(:cloud) |> Keyword.fetch!(name)

  @doc """
  Runs a program without a terminal and returns `{output, status}`.

  Options: `:cd`, `:env` (added to the clean environment), `:timeout` in ms,
  `:log` (append all output to this file), `:merge` (stderr into the output).
  The status is `:timeout` after a program had to be killed.
  """
  def run(program, args, opts \\ []) do
    log = opts[:log]

    script =
      cond do
        log -> ~S(log=$1; shift; exec "$@" </dev/null >>"$log" 2>&1)
        opts[:merge] -> ~S(shift; exec "$@" </dev/null 2>&1)
        true -> ~S(shift; exec "$@" </dev/null 2>/dev/null)
      end

    port = spawn_shell(["-c", script, "sh", log || "", program | args], opts)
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

  @doc "Starts a program and returns its port, which tells all output and then the status."
  def open(program, args) do
    spawn_shell(["-c", ~S(exec "$@" </dev/null 2>&1), "sh", program | args], [])
  end

  defp spawn_shell(shell, opts) do
    Port.open(
      {:spawn_executable, "/bin/sh"},
      [:binary, :exit_status, :hide, args: shell, env: environment(opts[:env] || [])] ++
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
    [_, kib] = Regex.run(~r/^MemAvailable:\s+(\d+)/m, File.read!("/proc/meminfo"))
    String.to_integer(kib) * 1024
  end

  ## Package

  @doc "Checks every file of an unpacked package and returns its revision."
  def package!(root) do
    raw = Files.read!(Path.join(root, "manifest.json"), 4 * 1024 * 1024)
    manifest = Jason.decode!(raw)

    need!(
      manifest["format"] == 1 and manifest["target"] == @target,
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

    case :gen_tcp.listen(port, ip: ip, reuseaddr: true) do
      {:ok, socket} ->
        :gen_tcp.close(socket)

      {:error, reason} ->
        raise Refused,
              "port #{port} on #{address} is not available (#{:inet.format_error(reason)}); " <>
                "see: ss -ltnp"
    end
  end

  defp collect(port, pid, output) do
    receive do
      {^port, {:data, data}} ->
        collect(port, pid, [output, data])

      {^port, {:exit_status, status}} ->
        {IO.iodata_to_binary(output), status}

      {^port, :timeout} ->
        if is_integer(pid), do: :os.cmd(~c"/bin/kill -KILL #{pid}")
        if Port.info(port), do: Port.close(port)
        {IO.iodata_to_binary(output), :timeout}
    end
  end

  defp environment(extra) do
    inherited = for {name, _} <- System.get_env(), name not in @keep, do: {name, false}
    base = [{"PATH", "/usr/local/bin:/usr/bin:/bin"}, {"LANG", "C.UTF-8"}]
    set = Map.new(base ++ extra)

    for {name, value} <- Map.merge(Map.new(inherited), set),
        do: {to_charlist(name), value && to_charlist(value)}
  end
end

defmodule PerimetrCloud.Host do
  @moduledoc "The user services of this server and the running installation, for the installer."
  alias PerimetrCloud.{Runtime, System}

  defdelegate suggest, to: System
  defdelegate network_of(address), to: System
  defdelegate usable?(address), to: System
  defdelegate free_port!(address, port), to: System

  def units, do: Path.join(Elixir.System.user_home!(), ".config/systemd/user")

  def systemctl(args),
    do: System.run("systemctl", ["--user" | args], merge: true, timeout: 300_000)

  @doc "Whether our services run without a login. Turned on when policy allows it to us."
  def linger? do
    on? = fn ->
      user = to_string(PerimetrCloud.Files.uid())
      System.run("loginctl", ["show-user", user, "-p", "Linger", "--value"]) == {"yes\n", 0}
    end

    on?.() or
      (
        System.run("loginctl", ["--no-ask-password", "enable-linger"])
        on?.()
      )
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

      restarts(cfg) >= 2 ->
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

  defp restarts(cfg) do
    {text, _} = systemctl(["show", cfg["name"] <> ".service", "-p", "NRestarts", "--value"])

    case Integer.parse(text) do
      {count, _} -> count
      :error -> 0
    end
  end
end
