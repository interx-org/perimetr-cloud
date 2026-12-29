defmodule PerimetrCloud.Office.Engine do
  @moduledoc """
  Runs the editor and says whether it can be used.

  It runs in a sandbox without a network, see `Sandbox`. Two unix sockets in
  `<home>/run` connect it with this process: `engine.sock` leads to it,
  `gateway.sock` leads back to us. Everything it writes is below `<home>/work`
  and is new for every start, like its signing key. An editor that ends is
  replaced; the documents that were open in it are told through `:lost`.

  On Windows it runs in a container, see `Container`, and loopback ports with
  secrets take the place of the two sockets. On macOS it is the sandbox of the
  system, see `SandboxMac`.
  """
  use GenServer, shutdown: 60_000
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Refused}
  alias PerimetrCloud.Office.{Container, Http, Sandbox, SandboxMac, Vendor}
  require Logger

  @table __MODULE__
  @ready 600_000
  @retry [2, 10, 30, 60, 300]
  # For the last exports of a stop.
  @grace 8_000
  @mac_memory 4096 * 1_048_576
  @mac_memory_check 5_000

  @start Path.join(__DIR__, "start.sh")
  @external_resource @start
  @script File.read!(@start)
  # Where the editor keeps the files of open documents and of conversions.
  @cache "documentserver/App_Data/cache/files"

  # The same as `@forget` of `Converter`, where there is no other program than node.
  @discard """
  const fs = require('fs'), path = require('path');
  const [files, kind, wanted] = process.argv.slice(1);
  for (const job of fs.readdirSync(files)) {
    if (!job.startsWith('conv_')) continue;
    const folder = path.join(files, job), file = path.join(folder, 'origin.' + kind);
    try {
      if (!fs.lstatSync(folder).isDirectory() || !fs.lstatSync(file).isFile()) continue;
    } catch { continue; }
    const found = require('crypto').createHash('sha256').update(fs.readFileSync(file));
    if (found.digest('hex') === wanted) fs.rmSync(folder, {recursive: true});
  }
  """

  @doc """
  Options: `:home`, the functions `:ready`, `:lost` and `:saved` (is
  everything on the Drive, so that the engine may end at once), on Windows
  `:gateway` (returns the port and the secret where we answer), `:package` (our
  release; a missing editor is prepared from the file beside it), and for tests
  `:programs` (see `Sandbox`) and `:retry`.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def status do
    case lookup(:status) do
      {:ok, status} -> status
      :error -> :starting
    end
  end

  @doc "The socket, the key and the build prefix of the running engine."
  def current do
    if status() == :ready, do: lookup(:engine), else: :error
  end

  @doc "The key of the engine, also while it stops: its last exports still count."
  def key, do: with({:ok, engine} <- lookup(:engine), do: {:ok, engine.key, engine.socket})

  @doc "The limits that this server does not keep for the running engine."
  def unlimited do
    case lookup(:unlimited) do
      {:ok, names} -> names
      :error -> []
    end
  end

  defp lookup(key) do
    [{^key, value}] = :ets.lookup(@table, key)
    {:ok, value}
  rescue
    _ in [ArgumentError, MatchError] -> :error
  end

  def run_dir(home), do: Path.join(home, "run")
  def gateway_socket(home), do: Path.join(run_dir(home), "gateway.sock")

  @doc "The folder of the sockets, the only one that both sides see."
  def prepare!(home), do: prepare!(:os.type(), home)

  # There are no sockets, and the container must not get rights in a folder of ours.
  defp prepare!({:win32, _}, home), do: Files.private!(home)

  defp prepare!(_, home) do
    dir = run_dir(home)
    # What the address of a socket holds.
    limit = if Files.mac?(), do: 103, else: 107
    over = byte_size(gateway_socket(home)) - limit
    need!(over <= 0, "the installation path is too long: #{over} characters less are needed")

    Files.private!(home)
    unless File.exists?(dir), do: File.mkdir!(dir)
    Files.plain!(dir)
    need!(File.stat!(dir).uid == Files.uid(), "foreign socket folder")
    File.chmod!(dir, 0o700)
    dir
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    :ets.insert(@table, {:status, :starting})
    # After a failure of this process the old engine is replaced too.
    if lost = opts[:lost], do: lost.()
    {:ok, boot(%{opts: opts, task: nil, fails: 0, since: nil})}
  end

  @impl true
  def handle_info({:up, pid, engine, unlimited}, %{task: %{pid: pid}} = state) do
    :ets.insert(@table, [{:unlimited, unlimited}, {:engine, engine}, {:status, :ready}])
    if ready = state.opts[:ready], do: ready.(engine)
    Logger.notice("Office: editor is ready")

    if unlimited != [],
      do: Logger.warning("Office: this server keeps no limit for #{Enum.join(unlimited, ", ")}")

    {:noreply, %{state | since: now()}}
  end

  def handle_info({ref, result}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finished(result, state)}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{task: %{ref: ref}} = state),
    do: {:noreply, finished({:error, "the start was interrupted"}, state)}

  def handle_info(:boot, state), do: {:noreply, boot(state)}
  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    :ets.insert(@table, {:status, :starting})
    if state.since, do: settle(state.opts[:saved])
    if state.task, do: Task.shutdown(state.task, :brutal_kill)
    cleanup(state.opts.home, state.opts[:programs] || %{})
  end

  @impl true
  def format_status(status), do: Map.replace(status, :state, :redacted)

  @doc "Ends the editor of this installation and removes its files. Also after a crash."
  def cleanup(home, programs \\ %{}) do
    with :ok <- stop(home, programs), :ok <- erase(work(home)) do
      :ok
    else
      {:error, reason} -> Logger.warning("Office: the editor was not stopped: #{reason}")
    end

    :ok
  end

  defp stop(home, programs) do
    cond do
      windows?() -> Container.stop(home)
      Files.mac?() -> stop_all(Path.wildcard(Path.join(home, "engine/*/app")))
      true -> Sandbox.stop(home, programs)
    end
  end

  # After an update the last editor ran from another folder.
  defp stop_all(apps) do
    Enum.find_value(apps, :ok, fn app ->
      with :ok <- SandboxMac.stop(app), do: nil
    end)
  end

  # The editor could have left links in its folder.
  defp erase(folder) do
    if windows?() do
      Container.erase(folder)
    else
      File.rm_rf(folder)
      :ok
    end
  end

  defp unlimited(home, programs) do
    cond do
      windows?() -> Container.unlimited(home)
      Files.mac?() -> SandboxMac.unlimited()
      true -> Sandbox.unlimited(home, programs)
    end
  end

  defp windows?, do: match?({:win32, _}, :os.type())

  @doc """
  Deletes the conversions of a file on Windows and macOS, by its type and SHA-256. The
  editor could have put links into its folders, so this runs as confined as itself.
  """
  def discard(engine, kind, sha256), do: discard(:os.type(), engine, kind, sha256)

  defp discard({:unix, :darwin}, %{home: home, files: files}, kind, sha256) do
    places = [app: app(home), work: work(home)]
    SandboxMac.once(places, ["-e", @discard, files, kind, sha256], merge: true)
  end

  defp discard({:win32, _}, %{home: home, files: files}, kind, sha256) do
    args = for text <- [files, kind, sha256], do: "x" <> Base.encode64(text)
    # The copy that `Container` made for the bridge.
    program = Path.join(work(home), "perimetr-bridge.exe")
    Container.once(home, [work: work(home)], [program, "discard" | args], merge: true)
  end

  # Told to stop, the editor exports what is open at once. It answers only half a
  # minute later, so the answer is not awaited but the exports are.
  defp settle(nil), do: :ok

  defp settle(saved) do
    with false <- saved.(), {:ok, engine} <- lookup(:engine) do
      until = now() + @grace

      ask =
        spawn(fn -> Http.request(engine.socket, "PUT", "/internal/cluster/inactive", [], nil) end)

      wait(saved, until)
      Process.exit(ask, :kill)
    end
  end

  defp wait(saved, until) do
    if now() < until and not saved.() do
      Process.sleep(100)
      wait(saved, until)
    end
  end

  defp boot(state) do
    opts = state.opts
    owner = self()
    %{state | task: Task.async(fn -> guarded(fn -> run!(opts, owner) end) end)}
  end

  defp finished(result, %{since: nil} = state) do
    {:error, reason} = result
    Logger.error("Office: editor did not start: #{reason}")
    :ets.insert(@table, {:status, {:failed, reason}})
    again(state)
  end

  defp finished(_, state) do
    Logger.error("Office: editor stopped")
    :ets.insert(@table, {:status, :starting})
    :ets.delete(@table, :engine)
    if lost = state.opts[:lost], do: lost.()
    state = if now() - state.since > 300_000, do: %{state | fails: 0}, else: state
    again(%{state | since: nil})
  end

  defp again(state) do
    retry = state.opts[:retry] || @retry
    Process.send_after(self(), :boot, Enum.at(retry, state.fails, List.last(retry)) * 1000)
    %{state | task: nil, fails: state.fails + 1}
  end

  defp guarded(work) do
    {:ok, work.()}
  rescue
    error in Refused -> {:error, error.message}
    error -> {:error, inspect(error.__struct__)}
  end

  # Takes minutes, once. The site works meanwhile.
  defp supply!(_, nil), do: :ok

  defp supply!(home, package) do
    file = Vendor.supplied(package)

    if not Vendor.ready?(home) and File.regular?(file) do
      Logger.notice("Office: the editor is being prepared")
      Vendor.prepare!(home, package, file)
    end
  end

  # Starts the editor, tells the owner when it is ready and returns when it ended.
  defp run!(%{home: home} = opts, owner) do
    programs = opts[:programs] || %{}
    prepare!(home)
    supply!(home, opts[:package])
    need!(Vendor.ready?(home), "the editor is not installed; run install.sh again")

    with {:error, reason} <- stop(home, programs),
         do: raise(Refused, "the last editor could not be stopped: #{reason}")

    work = work(home)
    with {:error, reason} <- erase(work), do: raise(Refused, "old files stay: #{reason}")
    Files.mkdir!(work)
    lib = Path.join(work, "lib")
    secrets = {Files.random(32), Files.random(32)}

    launch =
      cond do
        windows?() -> &contained!/3
        Files.mac?() -> &boxed!/3
        true -> &sandboxed!/3
      end

    {port, place, settings} = launch.(opts, work, secrets)

    try do
      ready!(port, place.socket, secrets, "", now() + @ready)
    after
      # It was read or is useless now. The key does not stay on the disk.
      File.rm(settings)
    end

    more = %{
      home: home,
      key: elem(secrets, 0),
      prefix: prefix(place.socket),
      files: Path.join([lib, @cache, "data"])
    }

    send(owner, {:up, self(), Map.merge(place, more), unlimited(home, programs)})
    if windows?() and opts[:package], do: tidy(home, Path.dirname(opts[:package]))
    ended(port, opts)
  end

  # On Linux the update does this. Old files are no reason to stop a working editor.
  defp tidy(home, releases) do
    Vendor.prune(home, releases)
  rescue
    error -> Logger.warning("Office: an old editor stays: #{inspect(error.__struct__)}")
  end

  defp sandboxed!(%{home: home} = opts, work, secrets) do
    dir = run_dir(home)
    socket = Path.join(dir, "engine.sock")
    File.rm(socket)
    lib = Path.join(work, "lib")
    for path <- [lib, Path.join(work, "log"), Path.join(work, "tmp")], do: Files.mkdir!(path)

    for name <- [@cache, "documentserver/App_Data/docbuilder"],
        do: File.mkdir_p!(Path.join(lib, name))

    settings = Path.join(work, "local.json")
    fonts = "/var/www/onlyoffice/documentserver/core-fonts"
    Files.atomic!(settings, Jason.encode!(settings(secrets, fonts, %{}, %{})))

    binds =
      Vendor.binds(home, settings) ++
        ["--bind", lib, "/var/lib/onlyoffice"] ++
        ["--bind", Path.join(work, "log"), "/var/log/onlyoffice"] ++
        ["--bind", Path.join(work, "tmp"), "/tmp", "--bind", dir, "/run/perimetr"]

    port = Sandbox.open(home, binds, ["/bin/bash", "-c", @script], opts[:programs] || %{})
    # See start.sh.
    {port, %{socket: socket, inside: "http://127.0.0.1:8099"}, settings}
  end

  # The editor writes only to `work`. The sockets and `bridge.js` are beside it.
  defp boxed!(%{home: home}, work, secrets) do
    app = app(home)
    config = Path.join(work, "config")
    cache = Path.join([work, "lib", @cache])
    temporary = Path.join(work, "tmp")
    for path <- [cache, temporary], do: File.mkdir_p!(path)
    File.cp_r!(Path.join(app, "config"), config)

    settings = Path.join(config, "local.json")
    json = settings(secrets, Path.join(app, "core-fonts"), %{}, %{folderPath: cache})
    Files.atomic!(settings, Jason.encode!(json))

    env = [
      {"NODE_ENV", "production-mac"},
      {"NODE_CONFIG_DIR", config},
      {"NODE_DISABLE_COLORS", "1"},
      {"APPLICATION_NAME", "ONLYOFFICE"},
      {"TMPDIR", temporary}
    ]

    run = run_dir(home)
    places = [app: app, work: work, run: run, cd: Path.join(app, "server/DocService"), env: env]

    try do
      port = SandboxMac.open(places, ["sources/server.js"])
      # See bridge.js.
      {port, %{socket: Path.join(run, "engine.sock"), inside: "http://127.0.0.1:8099"}, settings}
    rescue
      error ->
        File.rm(settings)
        reraise error, __STACKTRACE__
    end
  end

  # Everything in `work` inherits its rights, which the container gets at the start.
  defp contained!(%{home: home} = opts, work, secrets) do
    app = app(home)
    server = Path.join(app, "server")
    config = Path.join(work, "config")
    cache = Path.join([work, "lib", @cache])
    File.mkdir_p!(cache)
    File.cp_r!(Path.join(app, "config"), config)

    [engine, inside] = free_ports()
    settings = Path.join(config, "local.json")
    listen = %{host: "127.0.0.1", port: engine}
    storage = Container.device(home) <> "\\" <> native(Path.join("lib", @cache))

    json =
      settings(secrets, native(Path.join(app, "core-fonts")), listen, %{folderPath: storage})

    # Node.js names the pipes of a child in a way that a container forbids, and then
    # tries again forever. Without pipes the converter cannot end a child that takes
    # too long (300 s), so Node.js does it earlier.
    child = %{stdio: "ignore", timeout: 240_000}
    json = put_in(json, [:FileConverter, :converter, :spawnOptions], child)
    File.write!(settings, Jason.encode!(json))

    root = System.fetch_env!("SystemRoot")
    path = [Path.join(server, "FileConverter/bin"), Path.join(root, "System32"), root]

    env = [
      {"NODE_ENV", "production-windows"},
      {"NODE_CONFIG_DIR", native(config)},
      {"NODE_DISABLE_COLORS", "1"},
      {"APPLICATION_NAME", "ONLYOFFICE"},
      {"PKG_NATIVE_CACHE_PATH", native(Path.join(work, "cache"))},
      {"PATH", Enum.map_join(path, ";", &native/1)}
    ]

    folder = Path.join(server, "DocService")
    places = [work: work, app: app, cd: folder, env: env]
    ways = [engine: engine, inside: inside, gateway: opts.gateway.()]
    {port, address} = Container.open(home, places ++ ways, [Path.join(folder, "docservice.exe")])
    {port, %{socket: address, inside: "http://127.0.0.1:#{inside}"}, settings}
  end

  defp free_ports do
    ports = [Container.free_port(), Container.free_port()]
    if Enum.uniq(ports) == ports, do: ports, else: free_ports()
  end

  defp native(path), do: String.replace(path, "/", "\\")

  defp work(home), do: Path.join(home, "work")

  # On Windows and macOS.
  defp app(home), do: Path.join(Vendor.folder(home), "app")

  defp settings({key, links}, fonts, listen, storage) do
    # The names contain the build, see `prefix/1`.
    forever = %{options: %{maxAge: "365d", immutable: true}}

    %{
      services: %{
        CoAuthoring: %{
          server:
            Map.put(
              listen,
              :static_content,
              Map.new(~w(/fonts /sdkjs /web-apps /dictionaries), &{&1, forever})
            ),
          token: %{enable: %{browser: true, request: %{inbox: true, outbox: true}}},
          secret: Map.new(~w(inbox outbox session browser), &{&1, %{string: key}}),
          # It reaches us at its own loopback address, a private one.
          "request-filtering-agent": %{allowPrivateIPAddress: true},
          utils: %{utils_common_fontdir: fonts}
        }
      },
      storage: %{fs: Map.put(storage, :secretString, links)},
      FileConverter: %{converter: %{fontDir: fonts}}
    }
  end

  defp ready!(port, socket, secrets, said, until) do
    case Http.request(socket, "GET", "/healthcheck", [], nil, limit: 64, timeout: 3000) do
      {:ok, 200, _, "true"} ->
        :ok

      _ ->
        need!(now() < until, "the editor did not become ready")

        receive do
          {^port, {:data, data}} ->
            ready!(port, socket, secrets, String.slice(said <> data, -4000..-1//1), until)

          {^port, {:exit_status, _}} ->
            Logger.error("Office: last words of the editor: #{redacted(said, secrets)}")
            raise Refused, "the editor ended during the start"
        after
          500 -> ready!(port, socket, secrets, said, until)
        end
    end
  end

  defp redacted(said, {key, links}),
    do: said |> String.replace([key, links], "[key]") |> inspect(limit: :infinity)

  # What it says later could name documents, so nobody keeps it.
  defp ended(port, opts) do
    if Files.mac?() do
      limit = opts[:mac_memory_limit] || @mac_memory
      interval = opts[:mac_memory_check] || @mac_memory_check
      ended_mac(port, app(opts.home), limit, interval, now() + interval)
    else
      ended_loop(port)
    end
  end

  defp ended_loop(port) do
    receive do
      {^port, {:exit_status, _}} -> :ok
      {^port, {:data, _}} -> ended_loop(port)
    end
  end

  defp ended_mac(port, app, limit, interval, due) do
    wait = max(due - now(), 0)

    receive do
      {^port, {:exit_status, _}} ->
        :ok

      {^port, {:data, _}} ->
        ended_mac(port, app, limit, interval, due)
    after
      wait ->
        used = app |> SandboxMac.running() |> PerimetrCloud.Mac.rss()

        if used > limit do
          Logger.warning(
            "Office: editor exceeded memory limit (#{div(used, 1_048_576)} MB > #{div(limit, 1_048_576)} MB), restarting"
          )

          _ = SandboxMac.stop(app)
        end

        ended_mac(port, app, limit, interval, now() + interval)
    end
  end

  # Only api.js names the prefix of all other addresses.
  defp prefix(socket) do
    with {:ok, 200, _, script} <-
           Http.request(socket, "GET", "/web-apps/apps/api/documents/api.js"),
         [[_, prefix]] <-
           Regex.scan(
             ~r"const ver = '(/[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}-[0-9a-f]{32})'",
             script
           ) do
      prefix
    else
      _ -> ""
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
