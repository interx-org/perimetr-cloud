defmodule PerimetrEdge do
  @moduledoc """
  The program on the server in the internet. It holds HTTPS and passes bytes.

  Perimetr in the office connects to it and keeps some connections in reserve.
  Each connection of a browser takes one of them, so the kernel does what a
  protocol of our own would have to: a large upload holds up no other stream, and
  whoever does not read stops the sender.

  Nothing about people, files or requests is kept or logged here.
  """
  use Supervisor
  alias PerimetrEdge.{Links, Listener}

  # A browser takes six connections for each of the two names and one WebSocket.
  @connections 600

  def start_link(config), do: Supervisor.start_link(__MODULE__, config, name: __MODULE__)

  @doc "The settings of the installed program, a JSON file."
  def config!(path) do
    given = path |> File.read!() |> JSON.decode!()
    dir = Path.dirname(path)
    name = ~r/\A[a-z0-9-]+(\.[a-z0-9-]+)+\z/
    [site, docs] = for key <- ~w(site docs), do: given[key]
    true = site =~ name and docs =~ name and site != docs

    %{
      ip: {0, 0, 0, 0},
      port: given["port"] || 443,
      plain_port: given["plain_port"] || 80,
      site: site,
      docs: docs,
      cert: Path.join(dir, "web.crt"),
      key: Path.join(dir, "web.key"),
      link_cert: Path.join(dir, "link.crt"),
      link_key: Path.join(dir, "link.key"),
      perimetr: Path.join(dir, "perimetr.crt"),
      challenges: given["challenges"],
      patience: 3_000
    }
  end

  @impl true
  def init(config) do
    children = [
      Links,
      {Registry, keys: :duplicate, name: PerimetrEdge.Addresses},
      {Task.Supervisor, name: PerimetrEdge.Connections, max_children: @connections},
      Supervisor.child_spec({Listener, {:https, config}}, id: :https)
    ]

    plain =
      if config.plain_port,
        do: [Supervisor.child_spec({Listener, {:plain, config}}, id: :plain)],
        else: []

    Supervisor.init(children ++ plain, strategy: :one_for_one, max_restarts: 20)
  end
end

defmodule PerimetrEdge.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_, _) do
    :ok = PerimetrEdge.Journal.start()

    if path = System.get_env("PERIMETR_EDGE"),
      do: PerimetrEdge.start_link(PerimetrEdge.config!(path)),
      else: Supervisor.start_link([], strategy: :one_for_one)
  end
end
