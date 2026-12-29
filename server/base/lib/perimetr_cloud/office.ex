defmodule PerimetrCloud.Office do
  @moduledoc """
  The editor of Word and Excel files: the engine in its sandbox, the rooms
  of open documents and the HTTPS address for browsers.

  The site works without it. While the engine starts or is gone, opening a
  document is refused with a text for the person.
  """
  use Supervisor

  alias PerimetrCloud.Office.{
    Assets,
    Callback,
    Container,
    Engine,
    Gateway,
    Link,
    Pending,
    Rooms,
    Serial
  }

  require Logger

  @doc """
  Needs `:home`, `:state`, `:host`, `:port` (the one of the site plus
  one), `:clients`, `:cert` and `:key`. Must stop before the site does.
  """
  def child_spec(opts) do
    %{
      id: __MODULE__,
      type: :supervisor,
      start: {__MODULE__, :start_link, [opts]},
      # Saves what is open (25 s) and then stops the engine.
      shutdown: 120_000
    }
  end

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "`:starting`, `:ready` or `{:failed, reason}`."
  defdelegate status, to: Engine

  @doc "The limits that this server does not keep for the engine."
  defdelegate unlimited, to: Engine

  @doc "The state folder of the installation."
  def state, do: get().state

  @doc "The address of the editor for browsers."
  def origin, do: get().origin

  @doc "The Drive side of open documents."
  def drive, do: get().drive

  defp get, do: :persistent_term.get(__MODULE__)

  @impl true
  def init(opts) do
    origin = "https://#{opts.host}:#{opts.port}"
    # Tests bring their own Drive, programs and pinned files.
    drive = opts[:drive] || (&PerimetrBase.DriveDocs.call/3)
    :persistent_term.put(__MODULE__, %{state: opts.state, origin: origin, drive: drive})
    pending(opts.state)

    engine = %{
      home: opts.home,
      package: opts[:package],
      programs: opts[:programs],
      gateway: fn -> :persistent_term.get({__MODULE__, :gateway}) end,
      lost: &Rooms.engine_lost/0,
      ready: &Assets.reset/1,
      saved: &Rooms.saved?/0
    }

    children = [
      {Registry, keys: :unique, name: __MODULE__.Registry},
      {DynamicSupervisor, name: __MODULE__.RoomSupervisor},
      {Serial, __MODULE__.Exports},
      {Serial, __MODULE__.Previews},
      {Serial, __MODULE__.Conversions},
      {Assets, opts[:pins]},
      %{id: :inside, type: :supervisor, start: {__MODULE__, :start_inside, [opts.home]}},
      {Engine, engine},
      Supervisor.child_spec({Bandit, outside(opts)}, id: :outside),
      {__MODULE__.Drainer, opts[:drain] || 20_000}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  # Unconfirmed exports of the last run. A problem here must not stop new work.
  defp pending(state) do
    Pending.prepare!(state)
    found = {length(Pending.inventory(state)), Pending.prefixes(state)}

    if found != {0, 0},
      do: Logger.warning("Docs: unresolved exports, cut exports: #{inspect(found)}")
  rescue
    error ->
      Logger.error("Docs: unresolved exports are not readable: #{inspect(error.__struct__)}")
  end

  @doc false
  # Only the engine and this user can reach the folder of this socket.
  def start_inside(home), do: start_inside(:os.type(), home)

  # A port has no owner, so whoever connects has to know the secret, see `Link`.
  defp start_inside({:win32, _}, _) do
    secret = Container.secret()
    ways = [transport_module: Link, transport_options: [secret: fn -> secret end]]

    with {:ok, pid} <- Bandit.start_link(inside({127, 0, 0, 1}, ways)) do
      {:ok, {_, number}} = ThousandIsland.listener_info(pid)
      :persistent_term.put({__MODULE__, :gateway}, {number, secret})
      {:ok, pid}
    end
  end

  defp start_inside(_, home) do
    Engine.prepare!(home)
    socket = Engine.gateway_socket(home)
    File.rm(socket)

    Bandit.start_link(inside({:local, socket}, []))
  end

  defp inside(ip, more) do
    [
      plug: Callback,
      scheme: :http,
      ip: ip,
      port: 0,
      startup_log: false,
      http_options: [compress: false, log_protocol_errors: false],
      http_2_options: [enabled: false],
      thousand_island_options: [shutdown_timeout: 2_000] ++ more
    ]
  end

  defp outside(opts) do
    {:ok, ip} = :inet.parse_ipv4strict_address(to_charlist(opts.host))

    plug = %{
      host: opts.host,
      port: opts.port,
      home: "https://#{opts.host}:#{opts.port - 1}",
      clients: Gateway.networks(opts.clients)
    }

    [
      plug: {Gateway, plug},
      scheme: :https,
      ip: ip,
      port: opts.port,
      certfile: opts.cert,
      keyfile: opts.key,
      # TLS 1.2 with forward secrecy too, which `:strong` leaves without a cipher.
      cipher_suite: :compatible,
      startup_log: false,
      # `Assets` compresses what is worth it, once.
      http_options: [compress: false, log_protocol_errors: false],
      http_2_options: [enabled: false],
      thousand_island_options: [
        read_timeout: 18_000,
        # Connections of one acceptor end together, those of several one by one,
        # and a browser takes seconds to answer the end of TLS.
        num_acceptors: 1,
        shutdown_timeout: 3_000,
        transport_options: [versions: [:"tlsv1.3", :"tlsv1.2"]]
      ]
    ]
  end
end

defmodule PerimetrCloud.Office.Drainer do
  @moduledoc false
  # The last to start and so the first to stop: while everything still works, it
  # asks the engine for the edits that are not on the Drive yet.
  use GenServer, shutdown: 45_000

  def start_link(limit), do: GenServer.start_link(__MODULE__, limit)

  @impl true
  def init(limit) do
    Process.flag(:trap_exit, true)
    {:ok, limit}
  end

  @impl true
  def terminate(_, limit), do: PerimetrCloud.Office.Rooms.drain(limit)
end
