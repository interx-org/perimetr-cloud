defmodule PerimetrCloud.Handover do
  @moduledoc """
  Several systems or computers work with the same data in turn, see `Carry`.

  `<home>/handover.json` names the shared `place`, `<home>/handover.key` holds the
  key; all systems need the same key. Without the first file nothing happens.

  At the start newer data of another system is taken, and a start is refused when
  another computer already serves this data or when the drive with the handover
  data is disconnected. While the service runs its state is written every few
  minutes, and if another computer has taken over the place this one stops.
  After the site has stopped, and before the database does, the last state is
  written with the mark of a clean stop.

  A build on trial writes nothing there, neither at its start nor at its stop: the
  one before it may return and has to read the place. See `Update.trial/2`.

  Without a command of the server, on Windows, the window of the owner leaves
  `<home>/service/handover-request.json`: `{place, code}`, the code on every
  system after the first, or `{accept: digest}`. The starting service does it and
  answers beside it: `handover-code.txt`, `handover-failed.txt` and, while a
  decision is needed, `handover-waiting.json`.
  """
  use GenServer, shutdown: 600_000
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Carry, Files, Postgres, Refused, Runtime, System, Update}
  require Logger

  @every 5 * 60 * 1000
  @look 5_000
  @settings ~w(handover.key handover.json)
  @request "service/handover-request.json"
  @code "service/handover-code.txt"
  @failed "service/handover-failed.txt"
  @waiting "service/handover-waiting.json"

  ## Settings of the owner

  @doc """
  Makes `place` the shared place of this system and returns the code for the other one.

  The first system needs no code. The second one gives the code of the first, which
  must open the data that is already there. Takes effect at the next start.
  """
  def share!(home, place, code \\ nil) do
    need!(Path.type(place) == :absolute, "give the full path of the shared place")
    place = Path.expand(place)
    need!(File.dir?(place), "the shared place for both systems is missing")
    path = Path.join(home, "handover.key")
    kept = if File.exists?(path), do: key!(home)
    key = if code, do: decode!(code), else: kept || :crypto.strong_rand_bytes(32)

    # Reading the newest state proves the key.
    last = Carry.latest(place, key)

    need!(
      code == nil or last != nil,
      "the first system has not written its data to this place yet"
    )

    if code, do: same_port!(home, last["installation"])
    no_active_peer!(home, %{place: place, key: key}, last)

    # The key first: settings without a key would stop the service.
    if key != kept, do: Files.atomic!(path, key)
    fresh = code == nil and last == nil and marked?(home)
    save!(home, if(fresh, do: %{place: place, fresh: true}, else: %{place: place}))

    encode(key)
  end

  defp marked?(home) do
    state = Path.join(home, "state")
    File.exists?(Path.join(state, "cluster")) and Carry.mark(state) != nil
  end

  # Another computer has an address of its own, but the port belongs to the data.
  defp same_port!(home, first) do
    path = Path.join(home, "state/installation.json")

    if File.exists?(path) do
      own = path |> Files.read!(4096) |> Jason.decode!()

      need!(
        first["port"] == own["port"],
        "the first system uses port #{first["port"]}; all systems need the same port"
      )
    end
  end

  @doc "The settings as they are now, for `settings!/2`."
  def settings(home), do: for(name <- @settings, do: {name, File.read(Path.join(home, name))})

  @doc "Takes changed settings back."
  def settings!(home, before) do
    for {name, content} <- before, path = Path.join(home, name) do
      case content do
        {:ok, data} -> Files.atomic!(path, data)
        _ -> File.rm(path)
      end
    end

    :ok
  end

  @doc "The newest state in the shared place, `nil` when there is none."
  def latest(home),
    do: with(%{} = config <- config(home), do: Carry.latest(config.place, config.key))

  @doc "The unfinished state of the other system that needs a decision, `nil` when there is none."
  def waiting(home) do
    with %{} = config <- config(home),
         %{"finished" => false, "digest" => digest} = last when digest != config.accept <-
           Carry.latest(config.place, config.key),
         false <- File.read(Path.join(home, "state/cluster")) == {:ok, last["cluster"]} do
      last
    else
      _ -> nil
    end
  end

  @doc "Accepts the unfinished state with this digest, as shown by `waiting/1`, and no later one."
  def accept!(home, digest) do
    last = waiting(home)

    need!(
      last != nil and last["digest"] == digest,
      "the data of the other system has changed since; look at it again"
    )

    cfg = config(home)
    no_active_peer!(home, cfg, last)
    save!(home, %{place: cfg.place, accept: digest})
  end

  @doc "Whether another computer of this installation answers at `host`:`port` under `ca_pem`."
  def peer_alive?(host, port, ca_pem, timeout \\ 1500) do
    with {:ok, ip} <- :inet.parse_ipv4strict_address(to_charlist(host)),
         [{:Certificate, ca_der, :not_encrypted} | _] <- :public_key.pem_decode(ca_pem),
         options = [
           mode: :binary,
           active: false,
           verify: :verify_peer,
           cacerts: [ca_der],
           versions: [:"tlsv1.3", :"tlsv1.2"],
           log_level: :none
         ],
         {:ok, socket} <- :ssl.connect(ip, port, options, timeout) do
      valid =
        with {:ok, cert_der} <- :ssl.peercert(socket),
             do: :public_key.pkix_verify_hostname(cert_der, ip: ip),
             else: (_ -> false)

      :ssl.close(socket)
      valid == true
    else
      _ -> false
    end
  end

  defp save!(home, config),
    do: Files.atomic!(Path.join(home, "handover.json"), Jason.encode!(config))

  defp encode(key) do
    key
    |> Base.encode32(padding: false)
    |> String.graphemes()
    |> Enum.chunk_every(4)
    |> Enum.map_join("-", &Enum.join/1)
  end

  defp decode!(code) do
    case code
         |> String.replace(~r/[\s-]/, "")
         |> String.upcase()
         |> Base.decode32(padding: false) do
      {:ok, <<key::binary-32>>} -> key
      _ -> raise Refused, "this is not the whole code of the first system"
    end
  end

  @doc "Before anything starts: takes the data of the other system if it is newer."
  def take!(home, package, revision) do
    path = Path.join(home, @request)
    if File.exists?(path), do: asked!(path, home, package, revision)
    if File.dir?(Path.join(home, "service")), do: report!(home)
    newest!(home, package, revision)
  end

  # What is refused leaves the earlier settings, and the service goes on with them.
  defp asked!(path, home, package, revision) do
    File.rm(Path.join(home, @failed))
    before = settings(home)

    try do
      case path |> Files.read!(4096) |> Jason.decode!() do
        %{"accept" => digest} ->
          accept!(home, digest)

        %{"place" => place} = asked when is_binary(place) ->
          Files.atomic!(Path.join(home, @code), share!(home, place, asked["code"]))

        _ ->
          raise Refused, "the request is damaged"
      end

      newest!(home, package, revision)
    rescue
      error ->
        settings!(home, before)
        File.write!(Path.join(home, @failed), reason(error))
    end

    File.rm!(path)
  end

  defp reason(%Refused{message: message}), do: message
  defp reason(error), do: "failed: #{inspect(error.__struct__)}"

  defp report!(home) do
    path = Path.join(home, @waiting)

    case waiting(home) do
      nil -> File.rm(path)
      last -> Files.atomic!(path, Jason.encode!(Map.take(last, ~w(created digest))))
    end
  end

  defp newest!(home, package, revision) do
    if config = config(home) do
      last = Carry.latest(config.place, config.key)
      no_active_peer!(home, config, last)
      state = Path.join(home, "state")

      cond do
        last == nil ->
          need!(
            config.fresh or not File.exists?(state) or Carry.mark(state) == nil,
            "the shared place has no data; connect the drive used for the handover"
          )

        not File.exists?(state) ->
          import!(config, last, own(home), state, package, revision)

        File.read(Path.join(state, "cluster")) == {:ok, last["cluster"]} ->
          :ok

        true ->
          replace!(config, last, home, state, package, revision)
      end
    end

    :ok
  end

  defp replace!(config, last, home, state, package, revision) do
    mark = Carry.mark(state)

    cond do
      # Taken over before, but not yet claimed.
      mark != nil and mark.digest == last["digest"] ->
        :ok

      (mark == nil and not settled?(state)) or
          (mark != nil and mark.series == last["series"] and mark.number < last["number"]) ->
        decided!(config, last)
        clean = mark == nil or mark.finished
        kind = if clean, do: "state-before-", else: "state-unfinished-"
        own = own(home)
        aside = Path.join(home, kind <> "#{last["number"]}-" <> Files.random(4))
        File.rename!(state, aside)

        try do
          import!(config, last, own, state, package, revision)
        rescue
          error ->
            unless File.exists?(state), do: File.rename!(aside, state)
            reraise error, __STACKTRACE__
        end

        # Everything in these was handed over. Unfinished ones are never removed.
        for name <- File.ls!(home),
            String.starts_with?(name, "state-before-"),
            path = Path.join(home, name),
            path != aside,
            do: File.rm_rf!(path)

      true ->
        raise Refused, "the shared place belongs to another installation"
    end
  end

  # The address and networks of this system. A takeover that was cut short may
  # have left them only in the former data. A new system has none yet.
  defp own(home), do: Map.take(own_record(home), ~w(host clients))

  defp own_record(home) do
    aside = for name <- File.ls!(home), String.starts_with?(name, "state-"), do: name
    paths = for name <- ["state" | aside], do: Path.join([home, name, "installation.json"])

    case Enum.filter(paths, &File.exists?/1) do
      [] ->
        %{}

      [first | _] = found ->
        path =
          if first == hd(paths),
            do: first,
            else: Enum.max_by(found, &File.stat!(Path.dirname(&1), time: :posix).ctime)

        path |> Files.read!(4096) |> Jason.decode!()
    end
  end

  defp no_active_peer!(home, config, last) do
    local = own_record(home)
    own_host = local["host"]
    remote = (last && last["installation"]) || %{}
    remote_addrs = [remote["host"] | remote["addresses"] || []]
    local_addrs = local["addresses"] || []
    peers = (local_addrs ++ remote_addrs) |> Enum.reject(&(&1 in [nil, own_host])) |> Enum.uniq()

    if peers != [] do
      port = local["port"] || remote["port"]
      ca_path = Path.join(home, "state/ca.crt")

      ca_pem =
        cond do
          File.exists?(ca_path) -> Files.read!(ca_path, 16_384)
          last != nil -> Carry.ca(config.place, last, config.key)
          true -> nil
        end

      if is_integer(port) and is_binary(ca_pem) do
        peer_check = System.part(:peer, __MODULE__)

        for peer <- peers do
          need!(
            not peer_check.peer_alive?(peer, port, ca_pem),
            "another server with this data is running at https://#{peer}:#{port}/; stop it first"
          )
        end
      end
    end
  end

  defp import!(config, last, own, state, package, revision) do
    accepted = decided!(config, last)
    opts = [revision: revision, unfinished: accepted, own: own]
    Carry.import!(config.place, config.key, state, package, opts)
    Logger.notice("Handover: took state #{last["number"]} of the other system")
  end

  # The decision names one state, so it never covers a later one.
  defp decided!(config, last) do
    accepted = config.accept == last["digest"]

    need!(
      last["finished"] or accepted,
      "the other system has not finished its work; its last data is of " <> last["created"]
    )

    accepted
  end

  defp config(home) do
    path = Path.join(home, "handover.json")

    if File.exists?(path) do
      config = path |> Files.read!(4096) |> Jason.decode!()
      place = config["place"]
      need!(is_binary(place) and File.dir?(place), "the shared place for both systems is missing")
      %{place: place, key: key!(home), accept: config["accept"], fresh: config["fresh"] == true}
    end
  end

  defp key!(home) do
    key = home |> Path.join("handover.key") |> Files.read!(32)
    need!(byte_size(key) == 32, "the key of the shared place is damaged")
    key
  end

  # Before the first sign-in of the owner there is nothing to hand over.
  defp settled?(state),
    do: not Enum.any?(~w(setup.code RESTORE), &File.exists?(Path.join([state, "data", &1])))

  ## While the service runs

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    home = opts[:home]

    case config(home) do
      nil ->
        :ignore

      config ->
        state = Path.join(home, "state")
        every = opts[:carry_every] || @every
        on_superseded = opts[:on_superseded] || fn -> Elixir.System.stop(0) end

        data = %{
          home: home,
          config: config,
          state: state,
          package: opts[:package],
          every: every,
          superseded: false,
          on_superseded: on_superseded,
          meta: opts[:meta],
          revision: opts[:revision],
          trial: Update.trial(home, opts[:revision]) != nil
        }

        last = Carry.latest(config.place, config.key)
        cluster = opts[:meta]["cluster"]

        # The mark of a clean stop must go before people work here.
        data =
          cond do
            not settled?(state) ->
              data

            data.trial ->
              :ok = Carry.unfinished(state)
              data

            last != nil and (last["finished"] or last["cluster"] != cluster) ->
              export!(data, false)

            true ->
              data
          end

        send(self(), :export)
        {:ok, data}
    end
  rescue
    error in Refused -> {:stop, error}
  end

  @impl true
  def handle_info(:export, %{superseded: true} = data), do: {:noreply, data}

  def handle_info(:export, %{trial: true} = data) do
    if trial?(data) do
      Process.send_after(self(), :export, min(data.every, @look))
      {:noreply, data}
    else
      handle_info(:export, %{data | trial: false})
    end
  end

  def handle_info(:export, data) do
    case export(data, false) do
      {:ok, data} ->
        Process.send_after(self(), :export, data.every)
        {:noreply, data}

      :superseded ->
        Logger.error("Handover: another computer has taken over the data; stopping")
        data.on_superseded.()
        {:noreply, %{data | superseded: true}}
    end
  end

  def handle_info(_, data), do: {:noreply, data}

  # The site has stopped, the database still runs unless it was lost.
  @impl true
  def terminate(_, %{superseded: true}), do: :ok

  def terminate(_, data) do
    cond do
      data.trial and Update.trial(data.home, data.revision) != nil ->
        Logger.warning("Handover: not written: the update of this server is not finished")

      Postgres.running_port(data.state) ->
        _ = export(data, true)

      true ->
        :ok
    end
  end

  # Without a word from whoever updated it, a build that works has passed.
  defp trial?(data) do
    case Update.trial(data.home, data.revision) do
      nil ->
        false

      :waited ->
        true

      :left ->
        %{"host" => host, "port" => port} = data.meta
        works = Runtime.ready?(host, port, data.state, data.revision)
        not (works and Update.finish(data.home, data.revision))
    end
  rescue
    error ->
      Logger.warning("Handover: the update is not finished: #{inspect(error.__struct__)}")
      true
  end

  # People go on working when the place is away; the next attempt follows.
  # When another computer has moved the data ahead, this one stops without writing.
  defp export(data, finished) do
    data = if settled?(data.state), do: export!(data, finished), else: data
    {:ok, data}
  rescue
    error in Refused ->
      if String.starts_with?(error.message, "the place holds newer data") do
        :superseded
      else
        Logger.warning("Handover: not written: " <> error.message)
        {:ok, data}
      end

    error ->
      Logger.warning("Handover: not written: #{inspect(error.__struct__)}")
      {:ok, data}
  catch
    :exit, _ ->
      Logger.warning("Handover: not written: the database did not answer")
      {:ok, data}
  end

  defp export!(data, finished) do
    %{place: place, key: key} = data.config
    {:ok, _} = Carry.export(data.state, data.package, place, key, finished: finished)

    if data.config.fresh do
      save!(data.home, %{place: place})
      %{data | config: %{data.config | fresh: false}}
    else
      data
    end
  end
end
