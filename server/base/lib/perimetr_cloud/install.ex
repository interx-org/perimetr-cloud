defmodule PerimetrCloud.Install do
  @moduledoc """
  One user service, one private folder. No root and no changes to other services.

      <home>/releases/<build>   programs, replaced by updates
      <home>/engine             the document editor, see PerimetrCloud.Office.Vendor
      <home>/state              database, documents, keys
      <home>/copies             nightly copies
      <home>/perimetr           the command for the person who runs this server
  """
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Postgres, Refused, System, TLS}
  alias PerimetrCloud.Office.Sandbox

  @org "Периметр Облако"
  @suffixes [".service", "-copy.service", "-copy.timer"]
  # A socket address holds 107 bytes; this is the longest one below the home.
  @socket "/run/gateway.sock"

  def org, do: @org
  def state(cfg), do: Path.join(cfg["home"], "state")
  def service(cfg), do: cfg["name"] <> ".service"
  def release(cfg), do: Path.join([cfg["home"], "releases", build(cfg["revision"])])
  def build(revision), do: String.slice(revision, 0, 12)

  ## Settings

  def load!(home) do
    path = Path.join(home, "config.json")
    need!(File.regular?(path), "Perimetr Cloud is not installed in " <> home)
    path |> Files.read!(8192) |> Jason.decode!()
  end

  @doc "The settings and the command that belongs to them always name the same build."
  def save!(cfg) do
    program = Path.join(release(cfg), "bin/perimetr")

    Files.atomic!(
      Path.join(cfg["home"], "perimetr"),
      "#!/bin/sh\nexec #{program} \"$@\"\n",
      0o700
    )

    Files.atomic!(Path.join(cfg["home"], "config.json"), Jason.encode!(cfg, pretty: true))
  end

  def present?(home) do
    File.exists?(Path.join(home, "config.json")) and
      File.exists?(Path.join(host().units(), service(load!(home))))
  end

  @doc """
  Checked settings of a new service. Refuses before anything is created.

  `known` are the settings of data that already exists. An address or network
  that was not given is suggested; at a terminal the person may correct it.
  """
  def settings!(home, opts, revision, terminal?, known \\ %{}) do
    ip =
      address!(opts[:ip] || known["ip"] || ask(terminal?, "Address of this server", suggested!()))

    clients =
      opts[:clients] || kept_clients(known["clients"], ip) ||
        ask(terminal?, "Networks that may connect", network!(ip))

    {ip, clients} = System.network!(ip, clients)

    need!(
      known["port"] == nil or opts[:port] in [nil, known["port"]],
      "this data uses port #{known["port"]}"
    )

    port = System.check_port!(known["port"] || opts[:port] || 8443)
    for p <- [port, port + 1], do: host().free_port!(ip, p)
    org = opts[:org] || @org

    need!(
      String.trim(org) != "" and String.length(org) <= 120 and String.printable?(org) and
        not (org =~ ~r/[\x00-\x1f\x7f]/),
      "invalid organization name"
    )

    keep = opts[:keep] || 14
    need!(keep >= 2, "keep at least two copies")

    cfg = %{
      "home" => home,
      "name" => opts[:name] || "perimetr-cloud",
      "ip" => ip,
      "port" => port,
      "clients" => clients,
      "copies" => opts[:copies] || Path.join(home, "copies"),
      "keep" => keep,
      "org" => org,
      "revision" => revision
    }

    check!(cfg)

    need!(
      not File.exists?(Path.join(host().units(), service(cfg))),
      "a service with this name already exists: " <> service(cfg)
    )

    cfg
  end

  defp suggested! do
    host().suggest() ||
      raise Refused, "give the address of this server in its network: --ip 192.168.1.10"
  end

  defp network!(ip) do
    host().network_of(ip) ||
      raise Refused, "give the networks that may connect: --clients 192.168.1.0/24"
  end

  # Restored data may come from another network; then its old list lets nobody in.
  defp kept_clients(nil, _), do: nil
  defp kept_clients(clients, ip), do: if(System.inside?(ip, clients), do: clients)

  defp ask(false, title, value) do
    IO.puts("#{title}: #{value}")
    value
  end

  defp ask(true, title, value) do
    case IO.gets("#{title} [#{value}]: ") do
      text when is_binary(text) -> if String.trim(text) == "", do: value, else: String.trim(text)
      _ -> value
    end
  end

  # The server's own address, checked before anything is created or restored.
  defp address!(ip) do
    {ip, _} = System.network!(ip, ip <> "/32")

    need!(
      host().usable?(ip),
      "this server cannot use the address #{ip}; give the address of its network card"
    )

    ip
  end

  # systemd reads its own language in unit files, so only plain values go in.
  defp check!(cfg) do
    for path <- [cfg["home"], cfg["copies"]],
        do:
          need!(
            path =~ ~r{\A/[A-Za-z0-9_./+-]+\z},
            "use a folder path of plain Latin letters, digits and . _ + -"
          )

    need!(
      byte_size(cfg["home"] <> @socket) <= 107,
      "the folder path is too long for a local socket; choose a shorter --home"
    )

    need!(
      cfg["name"] =~ ~r/\A[a-z0-9][a-z0-9-]{0,40}\z/ and cfg["clients"] =~ ~r{\A[0-9./,]+\z},
      "invalid service settings"
    )
  end

  ## Data

  @doc "A new empty installation. Nothing appears in `state` before it is complete."
  def create!(cfg, package) do
    Postgres.create!(state(cfg), package, fn part, ident ->
      TLS.create!(part, cfg["ip"])

      record = %{
        root: state(cfg),
        cluster: ident,
        target: "ubuntu",
        host: cfg["ip"],
        clients: cfg["clients"],
        port: cfg["port"],
        revision: cfg["revision"],
        fixed: true
      }

      Files.atomic!(Path.join(part, "installation.json"), Jason.encode!(record))
    end)
  end

  @doc """
  Moves data nobody uses yet to this build and address: a restored copy, or a
  first start that did not finish.
  """
  def adopt!(state, revision, opts) do
    path = Path.join(state, "installation.json")
    need!(File.exists?(path), "data without an installation record; do not install over it")
    meta = path |> Files.read!(4096) |> Jason.decode!()
    # Somebody may finish the setup while the first start still waits for the engine.
    same = meta["root"] == state and meta["revision"] == revision

    need!(
      File.exists?(Path.join(state, "data/setup.code")) or same,
      "this data is in use by another build; do not install over it"
    )

    need!(meta["fixed"] == true, "this is evaluation data, not a permanent installation")
    need!(opts[:port] in [nil, meta["port"]], "this data uses port #{meta["port"]}")

    {ip, clients} =
      System.network!(opts[:ip] || meta["host"], opts[:clients] || meta["clients"])

    if ip != meta["host"], do: TLS.renew!(state, ip, force: true)
    meta = Map.merge(meta, %{"revision" => revision, "host" => ip, "clients" => clients})
    Files.atomic!(path, Jason.encode!(meta))
    meta
  end

  @doc "Public connection data for the desktop client; no passwords or private keys."
  def write_profile!(cfg) do
    data = %{
      ip: cfg["ip"],
      host: cfg["ip"],
      port: cfg["port"],
      officePort: cfg["port"] + 1,
      org: cfg["org"] || @org,
      ca: Files.read!(Path.join(state(cfg), "ca.crt"), 16_384)
    }

    Files.atomic!(Path.join(cfg["home"], "connect.json"), Jason.encode!(data))
  end

  ## Service

  def write_units!(cfg) do
    check!(cfg)
    program = Path.join(release(cfg), "bin")

    texts = [
      """
      [Unit]
      Description=Perimetr Cloud
      After=network-online.target
      StartLimitIntervalSec=0

      [Service]
      UMask=0077
      ExecStart=#{program}/perimetr_base start
      ExecStopPost=-/usr/bin/systemctl --user kill --signal=KILL #{Sandbox.scope(cfg["home"])}
      Restart=on-failure
      RestartSec=10
      KillMode=mixed
      TimeoutStopSec=180

      [Install]
      WantedBy=default.target
      """,
      """
      [Unit]
      Description=Perimetr Cloud nightly copy

      [Service]
      Type=oneshot
      UMask=0077
      Nice=10
      ExecStart=#{program}/perimetr copy
      """,
      """
      [Unit]
      Description=Perimetr Cloud nightly copy

      [Timer]
      OnCalendar=*-*-* 02:00:00 UTC
      Persistent=true

      [Install]
      WantedBy=timers.target
      """
    ]

    put_units!(cfg, Enum.zip(@suffixes, texts))
  end

  @doc "The unit files as they are now, for `put_units!/2`."
  def units(cfg) do
    for suffix <- @suffixes,
        {:ok, text} <- [File.read(Path.join(host().units(), cfg["name"] <> suffix))],
        do: {suffix, text}
  end

  @doc "Makes exactly these unit files exist."
  def put_units!(cfg, texts) do
    File.mkdir_p!(host().units())

    for suffix <- @suffixes do
      path = Path.join(host().units(), cfg["name"] <> suffix)

      case List.keyfind(texts, suffix, 0) do
        {_, text} -> Files.atomic!(path, text)
        nil -> File.rm(path)
      end
    end

    systemctl!(["daemon-reload"])
  end

  @doc "Starts the service for good. Reports success only after it answered."
  def start!(cfg) do
    check!(cfg)

    need!(
      host().linger?(),
      "autostart needs one command of the administrator: " <>
        "sudo loginctl enable-linger #{Elixir.System.get_env("USER", "$USER")}"
    )

    try do
      write_units!(cfg)
      systemctl!(["enable", service(cfg)])
      launch!(cfg)

      with {:error, reason} <- host().wait_ready(cfg, :all) do
        raise Refused,
              "the service did not start: #{reason}; see: journalctl --user -u #{service(cfg)}"
      end

      write_profile!(cfg)
      save!(cfg)
      systemctl!(["enable", "--now", cfg["name"] <> "-copy.timer"])
    rescue
      error ->
        host().systemctl(["disable", "--now", service(cfg)])
        put_units!(cfg, [])
        reraise error, __STACKTRACE__
    end
  end

  def launch!(cfg) do
    host().systemctl(["reset-failed", service(cfg)])
    systemctl!(["start", service(cfg)])
  end

  def uninstall(cfg) do
    for unit <- [cfg["name"] <> "-copy.timer", service(cfg)],
        do: systemctl!(["disable", "--now", unit])

    put_units!(cfg, [])
    IO.puts("Service removed. Documents and copies were kept in " <> cfg["home"])
  end

  def systemctl!(args) do
    case host().systemctl(args) do
      {output, 0} ->
        String.trim(output)

      {output, _} ->
        detail = output |> String.trim() |> String.slice(-300..-1//1)
        raise Refused, "systemctl #{Enum.join(args, " ")}: #{detail}"
    end
  end

  def host, do: System.part(:host)
end
