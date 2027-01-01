defmodule PerimetrCloud.Runtime do
  @moduledoc """
  The whole service in one process: private PostgreSQL, the site, the document engine.

  They start in this order and stop in reverse, so open documents are settled
  while the site and the database still work. Losing the database or the site
  ends the service and systemd starts it again. Losing the engine does not.
  """
  use Supervisor
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Postgres, Refused, TLS}

  @status "status.json"
  @new "service/new.json"
  @address "service/address.json"
  @address_failed "service/address-failed.txt"

  @doc """
  Entry point of the release. `<home>/releases/<revision>` is where it runs from.
  The Windows service names another home, see native/perimetr-service.cs.
  """
  def boot do
    package = Path.expand(System.fetch_env!("RELEASE_ROOT"))

    result =
      try do
        home = home!(package, System.get_env("PERIMETR_HOME"))
        revision = PerimetrCloud.System.package!(package)
        start_link(home: home, package: package, revision: revision)
      rescue
        error in Refused -> {:error, error}
      end

    with {:error, reason} <- result do
      IO.puts(:stderr, "Cannot start: " <> explain(reason))
      System.halt(1)
    end
  end

  def home!(package) do
    releases = Path.dirname(package)
    need!(Path.basename(releases) == "releases", "the package is not in its release folder")
    Path.dirname(releases)
  end

  @doc "The folder of the data: beside the releases, or `given`, apart from the programs."
  def home!(package, nil), do: home!(package)

  def home!(package, given) do
    programs = home!(package)
    home = Path.expand(given)

    need!(
      Path.type(given) == :absolute and File.dir?(home) and
        not within?(home, programs) and not within?(programs, home),
      "the folder of the data is missing or not apart from the programs"
    )

    home
  end

  defp within?(path, folder), do: List.starts_with?(Path.split(path), Path.split(folder))

  def start_link(opts) do
    {:ok, meta} = prepare(opts)

    case Supervisor.start_link(__MODULE__, Keyword.put(opts, :meta, meta)) do
      {:error, reason} -> {:error, refusal(reason) || reason}
      other -> other
    end
  rescue
    error in Refused -> {:error, error}
  end

  # Everything that can be refused without starting anything.
  defp prepare(opts) do
    state = Path.join(opts[:home], "state")
    new = new(opts[:home], state)
    if new, do: Files.close!(opts[:home]), else: Files.private!(opts[:home])
    File.rm(Path.join(opts[:home], @status))
    PerimetrCloud.Nightly.unmark(opts[:home])
    Postgres.stop_orphan(opts[:home])
    PerimetrCloud.Handover.take!(opts[:home], opts[:package], opts[:revision])
    if new, do: first!(new, state, opts)
    PerimetrCloud.Update.take!(opts[:home], opts[:revision])
    PerimetrCloud.Restore.take!(opts[:home], opts[:package], opts[:revision])
    take_address!(opts[:home], state, opts[:revision])
    meta = existing!(state, opts[:revision])
    PerimetrCloud.System.network!(meta["host"], meta["clients"])
    port = PerimetrCloud.System.check_port!(meta["port"])
    for p <- [port, port + 1], do: PerimetrCloud.System.free_port!(meta["host"], p)
    Postgres.install!(opts[:package], state)
    if TLS.renew!(state, meta["host"]), do: IO.puts("HTTPS certificate renewed under the same CA")
    profile!(opts[:home], meta)
    {:ok, meta}
  end

  # On Windows the control program leaves `service/address.json` and restarts the service.
  defp take_address!(home, state, revision) do
    path = Path.join(home, @address)

    if File.exists?(path) do
      File.rm(Path.join(home, @address_failed))

      try do
        asked = path |> Files.read!(4096) |> Jason.decode!()
        need!(is_map(asked), "the address request is damaged")
        meta = existing!(state, revision)

        given_ip =
          if is_binary(asked["ip"]) and String.trim(asked["ip"]) != "",
            do: String.trim(asked["ip"])

        ip = given_ip || PerimetrCloud.System.suggest()
        need!(is_binary(ip), "this computer has no address in a private network yet")
        {ip, _} = PerimetrCloud.System.network!(ip, ip <> "/32")

        need!(
          PerimetrCloud.System.usable?(ip),
          "this server cannot use the address #{ip}; give the address of its network card"
        )

        given_clients =
          if is_binary(asked["clients"]) and String.trim(asked["clients"]) != "",
            do: String.trim(asked["clients"])

        clients =
          given_clients ||
            if(PerimetrCloud.System.inside?(ip, meta["clients"]), do: meta["clients"]) ||
            PerimetrCloud.System.network_of(ip)

        need!(is_binary(clients), "the network of the address #{ip} is unknown")
        {ip, clients} = PerimetrCloud.System.network!(ip, clients)
        port = PerimetrCloud.System.check_port!(meta["port"])
        for p <- [port, port + 1], do: PerimetrCloud.System.free_port!(ip, p)

        updated = PerimetrCloud.Install.set_address!(state, ip, clients)
        cfg_path = Path.join(home, "config.json")

        if File.exists?(cfg_path) do
          cfg =
            cfg_path
            |> Files.read!(8192)
            |> Jason.decode!()
            |> Map.merge(%{"ip" => ip, "clients" => clients})

          Files.atomic!(cfg_path, Jason.encode!(cfg, pretty: true))
        end

        profile!(home, updated)
        IO.puts("Server address changed to " <> ip)
      rescue
        error in Refused ->
          File.write!(Path.join(home, @address_failed), error.message)

        error ->
          File.write!(Path.join(home, @address_failed), "failed: #{inspect(error.__struct__)}")
      after
        File.rm(path)
      end
    end
  end

  # Data taken from the other system brings its own authority, so the file is
  # written at every start. Only the name of the organization is a setting.
  defp profile!(home, meta) do
    path = Path.join(home, "config.json")
    known = if File.exists?(path), do: path |> Files.read!(8192) |> Jason.decode!(), else: %{}

    PerimetrCloud.Install.write_profile!(%{
      "home" => home,
      "ip" => meta["host"],
      "port" => meta["port"],
      "addresses" => meta["addresses"],
      "org" => known["org"]
    })
  end

  # The installer on Windows runs as another user and only leaves the settings.
  defp new(home, state) do
    path = Path.join(home, @new)
    if File.exists?(path) and not File.exists?(state), do: path
  end

  # The data of the other system, if there is any, was taken before this.
  defp first!(path, state, opts) do
    unless File.exists?(state) do
      given = path |> Files.read!(4096) |> Jason.decode!()
      need!(is_integer(given["port"]), "the settings of the installer are damaged")
      ip = given["ip"] || PerimetrCloud.System.suggest()
      need!(is_binary(ip), "this computer has no address in a private network yet")
      clients = given["clients"] || PerimetrCloud.System.network_of(ip)
      need!(is_binary(clients), "the network of the address #{ip} is unknown")
      {ip, clients} = PerimetrCloud.System.network!(ip, clients)
      port = PerimetrCloud.System.check_port!(given["port"])
      for p <- [port, port + 1], do: PerimetrCloud.System.free_port!(ip, p)
      cfg = %{"home" => opts[:home], "ip" => ip, "clients" => clients, "port" => port}
      cfg = Map.put(cfg, "revision", opts[:revision])
      PerimetrCloud.Install.create!(cfg, opts[:package])
    end

    File.rm!(path)
  end

  @doc "The record of an installation that belongs to exactly this folder and build."
  def existing!(state, revision) do
    Files.private!(state)
    meta = json!(state, "installation.json")
    cluster = state |> Path.join("cluster") |> Files.read!(40)

    need!(
      meta["root"] == state and meta["target"] == PerimetrCloud.System.target() and
        is_integer(meta["port"]),
      "the data belongs to another installation"
    )

    need!(meta["revision"] == revision, "the data belongs to another build; use update")

    need!(
      cluster == meta["cluster"] and cluster == Postgres.dbid(Path.join(state, "db")),
      "the database belongs to another installation"
    )

    Files.private!(Path.join(state, "data"))

    if File.exists?(Path.join(state, "data/RESTORE")) do
      # Only a restore that checked every file leaves this receipt.
      receipt =
        if File.exists?(Path.join(state, "restored.json")), do: json!(state, "restored.json")

      need!(
        is_map(receipt) and receipt["root"] == state and receipt["cluster"] == cluster and
          to_string(receipt["manifest"]) =~ ~r/\A[0-9a-f]{64}\z/,
        "this copy was not restored completely"
      )
    end

    meta
  end

  @impl true
  def init(opts) do
    Supervisor.init(
      [
        {__MODULE__.Database, opts},
        # Stops after the site and before the database.
        {PerimetrCloud.Handover, opts},
        %{id: PerimetrBase, type: :supervisor, start: {__MODULE__, :start_base, [opts]}},
        # Stops after the editor, so what people outside typed is still saved.
        {PerimetrCloud.External, opts},
        {__MODULE__.Engine, opts},
        {PerimetrCloud.Nightly, opts},
        {PerimetrCloud.Thinning, opts}
      ],
      strategy: :one_for_all,
      max_restarts: 0
    )
  end

  @doc false
  def start_base(opts) do
    state = Path.join(opts[:home], "state")
    meta = opts[:meta]

    env = %{
      "BASE_PG_HOST" => "127.0.0.1",
      "BASE_PG_PORT" => to_string(__MODULE__.Database.port()),
      "BASE_PG_DATABASE" => "perimetr_base_qa",
      "BASE_PG_USER" => "perimetr_base_qa",
      "BASE_PG_PASSWORD" => Postgres.credentials(state)["app"],
      "BASE_PG_SYSTEM_ID" => meta["cluster"],
      "BASE_MANAGED_QA" => "1",
      "BASE_DRIVE_QA" => "1",
      "BASE_BUILD_SHA" => opts[:revision],
      "BASE_HTTP_PORT" => to_string(meta["port"]),
      "CLOUD_LAN" => meta["host"],
      "CLOUD_CLIENTS" => meta["clients"],
      "CLOUD_CERT" => Path.join(state, "server.crt"),
      "CLOUD_KEY" => Path.join(state, "server.key"),
      "CLOUD_DOCS_ORIGIN" => "https://#{meta["host"]}:#{meta["port"] + 1}"
    }

    # The site reads its settings once, here. Programs started later must not
    # inherit them, and nothing set from outside may take part.
    clear_env()
    System.put_env(env)

    try do
      PerimetrBase.start_link(dir: Path.join(state, "data"), http: true)
    after
      clear_env()
    end
  end

  defp clear_env do
    for {name, _} <- System.get_env(),
        String.starts_with?(name, ["BASE_", "CLOUD_", "PG"]),
        do: System.delete_env(name)
  end

  ## Seen from the command line

  @doc "What the running service wrote about itself, `nil` when it is stopped."
  def status(home) do
    path = Path.join(home, @status)
    if File.exists?(path), do: json!(home, @status)
  end

  @doc false
  def publish(home, status),
    do: Files.atomic!(Path.join(home, @status), Jason.encode!(status))

  @doc "Two answers of our own site over HTTPS, checked against our own authority."
  def ready?(host, port, state, revision) do
    get(host, port, state, "/qa/revision") == revision and
      get(host, port, state, "/health") == "ok"
  end

  defp get(host, port, state, path) do
    {:ok, ip} = :inet.parse_ipv4strict_address(to_charlist(host))

    options = [
      mode: :binary,
      active: false,
      verify: :verify_peer,
      cacertfile: Path.join(state, "ca.crt"),
      versions: [:"tlsv1.3", :"tlsv1.2"],
      log_level: :none
    ]

    with {:ok, socket} <- :ssl.connect(ip, port, options, 3000) do
      request = "GET #{path} HTTP/1.1\r\nHost: #{host}:#{port}\r\nConnection: close\r\n\r\n"
      :ssl.send(socket, request)
      reply = receive_all(socket, "")
      :ssl.close(socket)

      with ["HTTP/1.1 200" <> _, body] <- String.split(reply, "\r\n\r\n", parts: 2),
           do: String.trim(body)
    end
  end

  defp receive_all(socket, data) when byte_size(data) < 65_536 do
    case :ssl.recv(socket, 0, 3000) do
      {:ok, more} -> receive_all(socket, data <> more)
      _ -> data
    end
  end

  defp receive_all(_, data), do: data

  defp json!(dir, name), do: dir |> Path.join(name) |> Files.read!(4096) |> Jason.decode!()

  defp explain(%Refused{message: message}), do: message
  defp explain(_), do: "a part of the service failed; see the messages above"

  defp refusal(%Refused{} = error), do: error
  defp refusal(reason) when is_tuple(reason), do: reason |> Tuple.to_list() |> refusal()
  defp refusal([head | tail]), do: refusal(head) || refusal(tail)
  defp refusal(_), do: nil
end

defmodule PerimetrCloud.Runtime.Database do
  @moduledoc false
  use GenServer, shutdown: 90_000
  alias PerimetrCloud.Postgres

  @watch 5000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def port, do: GenServer.call(__MODULE__, :port)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    state = Path.join(opts[:home], "state")
    ident = opts[:meta]["cluster"]
    {:ok, port} = Postgres.start(state, ident)
    :ok = Postgres.permit!(state, port, ident)
    Process.send_after(self(), :watch, @watch)
    {:ok, %{state: state, ident: ident, port: port}}
  end

  @impl true
  def handle_call(:port, _from, db), do: {:reply, db.port, db}

  @impl true
  def handle_info(:watch, db) do
    if Postgres.running_port(db.state) == db.port do
      Process.send_after(self(), :watch, @watch)
      {:noreply, db}
    else
      {:stop, :database_lost, db}
    end
  end

  def handle_info(_, db), do: {:noreply, db}

  @impl true
  def terminate(:database_lost, _), do: :ok
  def terminate(_, db), do: Postgres.stop(db.state, db.port, db.ident)
end

defmodule PerimetrCloud.Runtime.Engine do
  @moduledoc false
  # Keeps the document engine part alive apart from the site, and publishes its
  # state for `perimetr status` and for the installer.
  use GenServer, shutdown: 150_000
  alias PerimetrCloud.Runtime

  @poll 1000
  @longest 300_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    send(self(), :poll)
    {:ok, %{opts: opts, pid: nil, delay: 1000, shown: nil}, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, data), do: {:noreply, start(data)}

  @impl true
  def handle_info(:start, data), do: {:noreply, start(data)}

  def handle_info(:poll, data) do
    Process.send_after(self(), :poll, @poll)
    {:noreply, show(data, if(data.pid, do: ask(), else: {:failed, "stopped"}))}
  end

  def handle_info({:EXIT, pid, _reason}, %{pid: pid} = data) when is_pid(pid),
    do: {:noreply, retry(%{data | pid: nil})}

  def handle_info(_, data), do: {:noreply, data}

  @impl true
  def terminate(_, data) do
    if data.pid do
      wait = Map.get(spec(data.opts), :shutdown, 120_000)
      Process.exit(data.pid, :shutdown)

      receive do
        {:EXIT, pid, _} when pid == data.pid -> :ok
      after
        if(is_integer(wait), do: wait, else: 120_000) -> Process.exit(data.pid, :kill)
      end
    end

    File.rm(Path.join(data.opts[:home], "status.json"))
  end

  defp start(data) do
    {module, function, args} = spec(data.opts).start

    case apply(module, function, args) do
      {:ok, pid} -> %{data | pid: pid}
      _ -> retry(data)
    end
  end

  # The part may be starting again at this moment.
  defp ask do
    office().status()
  rescue
    _ -> {:failed, "no answer"}
  catch
    :exit, _ -> {:failed, "no answer"}
  end

  defp retry(data) do
    Process.send_after(self(), :start, data.delay)
    %{data | delay: min(data.delay * 2, @longest)}
  end

  defp show(data, status) do
    # A long quiet run forgives earlier failures.
    data = if status == :ready, do: %{data | delay: 1000}, else: data

    if status != data.shown do
      {office, reason} =
        case status do
          {:failed, reason} -> {"failed", text(reason)}
          other -> {to_string(other), nil}
        end

      Runtime.publish(data.opts[:home], %{
        revision: data.opts[:revision],
        office: office,
        reason: reason,
        unlimited: if(status == :ready, do: office().unlimited(), else: [])
      })
    end

    %{data | shown: status}
  end

  defp text(reason) when is_binary(reason), do: reason
  defp text(%{__exception__: true} = error), do: Exception.message(error)
  defp text(reason), do: inspect(reason)

  defp spec(opts) do
    state = Path.join(opts[:home], "state")
    meta = opts[:meta]

    office().child_spec(%{
      home: opts[:home],
      package: opts[:package],
      state: state,
      host: meta["host"],
      port: meta["port"] + 1,
      clients: meta["clients"],
      cert: Path.join(state, "server.crt"),
      key: Path.join(state, "server.key")
    })
  end

  defp office, do: PerimetrCloud.System.part(:office)
end
