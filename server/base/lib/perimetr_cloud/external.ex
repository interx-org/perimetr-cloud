defmodule PerimetrCloud.External do
  @moduledoc """
  The way in for people outside, through a server in the internet that we connect to.

  Runs only when `<home>/external/settings.json` exists; the folder also holds our
  key and the certificate of that server. A failure here ends neither the site nor
  the editor, it is tried again.
  """
  use GenServer
  alias PerimetrCloud.External.{Attempts, Link, Places, Router}
  require Logger

  @retry 5_000
  # Connections of one acceptor, so 640 in all. Nothing limits the memory of the whole
  # service, so everything here has its own limit: a connection holds less than half a
  # megabyte, see `Link`. What needs more has a place, see `Places`, and keeps it until the
  # browser has read all of it.
  @connections 40

  def child_spec(config) do
    %{
      id: __MODULE__,
      type: :supervisor,
      start: {__MODULE__, :start_link, [config]},
      shutdown: 15_000
    }
  end

  @doc "Takes the settings, or the options of the service, which may have none."
  def start_link(%{} = config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  def start_link(opts) do
    case config(Path.join(opts[:home], "external")) do
      nil -> :ignore
      config -> start_link(config)
    end
  end

  @doc "The settings of an installation, `nil` without them or when they are damaged."
  def config(dir) do
    path = Path.join(dir, "settings.json")

    if File.exists?(path) do
      given = path |> File.read!() |> Jason.decode!()
      name = ~r/\A[a-z0-9-]+(\.[a-z0-9-]+)+\z/
      %{"server" => server, "site" => site, "docs" => docs} = given
      true = site =~ name and docs =~ name and site != docs and is_binary(server)

      %{
        server: server,
        port: given["port"] || 443,
        site: site,
        docs: docs,
        cert: Path.join(dir, "link.crt"),
        key: Path.join(dir, "link.key"),
        server_cert: Path.join(dir, "server.crt"),
        spare: given["spare"] || 16,
        rate: given["rate"],
        pages: nil
      }
    end
  rescue
    error ->
      Logger.error("Outside: the settings are damaged: #{inspect(error.__struct__)}")
      nil
  end

  @doc "The address of the editor for browsers outside, `nil` without the way in."
  def editor, do: :persistent_term.get(__MODULE__, nil)

  @impl true
  def init(config) do
    Process.flag(:trap_exit, true)
    :persistent_term.put(__MODULE__, "https://" <> config.docs)
    {:ok, %{config: config, pid: nil}, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, s), do: {:noreply, start(s)}

  @impl true
  def handle_info(:start, s), do: {:noreply, start(s)}
  def handle_info({:EXIT, pid, _}, %{pid: pid} = s) when is_pid(pid), do: {:noreply, retry(s)}
  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, %{pid: pid}) do
    :persistent_term.erase(__MODULE__)
    if pid, do: Supervisor.stop(pid, :shutdown, 12_000)
  catch
    :exit, _ -> :ok
  end

  defp start(s) do
    children = [{Attempts, []}, {Places, []}, {Bandit, server(s.config)}]

    case Supervisor.start_link(children, strategy: :one_for_one) do
      {:ok, pid} -> %{s | pid: pid}
      _ -> retry(s)
    end
  end

  defp retry(s) do
    Logger.error("Outside: stopped, starting again")
    Process.send_after(self(), :start, @retry)
    %{s | pid: nil}
  end

  defp server(config) do
    [
      plug: {Router, config},
      scheme: :http,
      port: 0,
      startup_log: false,
      http_options: [compress: false, log_protocol_errors: false],
      http_2_options: [enabled: false],
      thousand_island_options: [
        transport_module: Link,
        transport_options: [link: config],
        # Each acceptor holds one connection in reserve.
        num_acceptors: config.spare,
        num_connections: @connections,
        read_timeout: 18_000,
        shutdown_timeout: 3_000
      ]
    ]
  end
end
