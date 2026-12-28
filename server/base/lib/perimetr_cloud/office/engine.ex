defmodule PerimetrCloud.Office.Engine do
  @moduledoc """
  Runs the editor and says whether it can be used.

  It runs in a sandbox without a network, see `Sandbox`. Two unix sockets in
  `<home>/run` connect it with this process: `engine.sock` leads to it,
  `gateway.sock` leads back to us. Everything it writes is below `<home>/work`
  and is new for every start, like its signing key. An editor that ends is
  replaced; the documents that were open in it are told through `:lost`.
  """
  use GenServer, shutdown: 60_000
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Refused}
  alias PerimetrCloud.Office.{Http, Sandbox, Vendor}
  require Logger

  @table __MODULE__
  @ready 600_000
  @retry [2, 10, 30, 60, 300]
  # For the last exports of a stop.
  @grace 8_000

  @start Path.join(__DIR__, "start.sh")
  @external_resource @start
  @script File.read!(@start)
  # Where the editor keeps the files of open documents and of conversions.
  @cache "documentserver/App_Data/cache/files"

  @doc """
  Options: `:home`, the functions `:ready`, `:lost` and `:saved` (is
  everything on the Drive, so that the engine may end at once), and for tests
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
  def prepare!(home) do
    dir = run_dir(home)
    longest = gateway_socket(home)

    need!(
      byte_size(longest) <= 107,
      "the installation path is too long: #{byte_size(longest) - 107} characters less are needed"
    )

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
    case Sandbox.stop(home, programs) do
      :ok -> File.rm_rf(work(home))
      {:error, reason} -> Logger.warning("Office: the editor was not stopped: #{reason}")
    end

    :ok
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

  # Starts the editor, tells the owner when it is ready and returns when it ended.
  defp run!(%{home: home} = opts, owner) do
    programs = opts[:programs] || %{}
    dir = prepare!(home)
    need!(Vendor.ready?(home), "the editor is not installed; run install.sh again")

    with {:error, reason} <- Sandbox.stop(home, programs),
         do: raise(Refused, "the last editor could not be stopped: #{reason}")

    socket = Path.join(dir, "engine.sock")
    File.rm(socket)
    work = work(home)
    File.rm_rf!(work)
    lib = Path.join(work, "lib")

    for path <- [work, lib, Path.join(work, "log"), Path.join(work, "tmp")],
        do: Files.mkdir!(path)

    for name <- [@cache, "documentserver/App_Data/docbuilder"],
        do: File.mkdir_p!(Path.join(lib, name))

    [key, links] = [Files.random(32), Files.random(32)]
    settings = Path.join(work, "local.json")
    Files.atomic!(settings, Jason.encode!(settings(key, links)))

    binds =
      Vendor.binds(home, settings) ++
        ["--bind", lib, "/var/lib/onlyoffice"] ++
        ["--bind", Path.join(work, "log"), "/var/log/onlyoffice"] ++
        ["--bind", Path.join(work, "tmp"), "/tmp", "--bind", dir, "/run/perimetr"]

    port = Sandbox.open(home, binds, ["/bin/bash", "-c", @script], programs)

    try do
      ready!(port, socket, {key, links}, "", now() + @ready)
    after
      # It was read or is useless now. The key does not stay on the disk.
      File.rm(settings)
    end

    files = Path.join([lib, @cache, "data"])
    engine = %{socket: socket, key: key, prefix: prefix(socket), files: files}
    send(owner, {:up, self(), engine, Sandbox.unlimited(home, programs)})
    ended(port)
  end

  defp work(home), do: Path.join(home, "work")

  defp settings(key, links) do
    # The names contain the build, see `prefix/1`.
    forever = %{options: %{maxAge: "365d", immutable: true}}
    fonts = "/var/www/onlyoffice/documentserver/core-fonts"

    %{
      services: %{
        CoAuthoring: %{
          server: %{
            static_content: Map.new(~w(/fonts /sdkjs /web-apps /dictionaries), &{&1, forever})
          },
          token: %{enable: %{browser: true, request: %{inbox: true, outbox: true}}},
          secret: Map.new(~w(inbox outbox session browser), &{&1, %{string: key}}),
          # It reaches us at its own loopback address, a private one.
          "request-filtering-agent": %{allowPrivateIPAddress: true},
          utils: %{utils_common_fontdir: fonts}
        }
      },
      storage: %{fs: %{secretString: links}},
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
  defp ended(port) do
    receive do
      {^port, {:exit_status, _}} -> :ok
      {^port, {:data, _}} -> ended(port)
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
