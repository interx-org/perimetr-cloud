defmodule PerimetrCloud.CLI do
  @moduledoc "Commands of the installed `perimetr` program. `update` starts in the shell part."
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Handover, Install, Refused, Runtime, System, Update}
  alias PerimetrCloud.Office.Vendor

  @usage """
  Perimetr Cloud

    perimetr status              address, version, documents, copies
    perimetr address [IP]        move this server to its new IP (--clients CIDR,...)
    perimetr copy                make a copy now
    perimetr outside PLACE       also send every nightly copy, encrypted, to PLACE:
                                 /folder on another disk or user@host:/folder
    perimetr share PLACE         systems or computers use the same data in turn,
                                 through PLACE, a shared folder or drive; shows a code
    perimetr join PLACE          the same on another system; asks for that code
    perimetr accept              take the last data of the other system although it
                                 was not shut down properly
    perimetr update              copy everything, then install the newest version
    perimetr logs [LINES]        the last messages of the service
    perimetr uninstall           remove the service, keep documents and copies
  """

  @install [
    ip: :string,
    clients: :string,
    org: :string,
    port: :integer,
    name: :string,
    copies: :string,
    keep: :integer,
    from_copy: :string,
    terminal: :boolean
  ]

  @doc "Called by `bin/perimetr`; the exit code is the only thing that is left."
  def run do
    # The programs of the package only; the service itself is not started here.
    {:ok, _} = Application.ensure_all_started([:postgrex, :ssl, :jason])
    # Every failure is told once, by the command itself.
    Logger.configure(level: :none)
    package = Elixir.System.fetch_env!("RELEASE_ROOT")

    options = [
      home: package |> Path.expand() |> Path.dirname() |> Path.dirname(),
      package: package
    ]

    Elixir.System.halt(main(Elixir.System.argv(), options))
  end

  @doc "Runs one command and returns its exit code."
  def main(argv, options) do
    case command(argv, options[:home], options) do
      code when is_integer(code) -> code
      _ -> 0
    end
  rescue
    error in Refused ->
      stop(error.message)

    error in OptionParser.ParseError ->
      IO.puts(:stderr, error.message)
      2

    error in [File.Error, File.CopyError, File.RenameError, File.LinkError] ->
      stop(Exception.message(error))

    error ->
      # The kind of failure and its place, never values: they may be secrets.
      place = __STACKTRACE__ |> Enum.take(3) |> Enum.map_join(", ", &place/1)
      stop("unexpected #{inspect(error.__struct__)} in #{place}")
  end

  defp stop(message) do
    IO.puts(:stderr, "Stopped: " <> message)
    1
  end

  defp place({module, function, arity, _}) do
    arity = if is_list(arity), do: length(arity), else: arity
    Exception.format_mfa(module, function, arity)
  end

  defp place(_), do: "?"

  defp command(["install" | args], home, options) do
    {opts, _} = OptionParser.parse!(args, strict: @install)
    install(home, Path.expand(options[:package] || ""), opts)
  end

  # `install.sh` does this before `install` may stop the running version.
  defp command(["prepare", file], home, options) do
    Files.private!(home)
    Vendor.prepare!(home, Path.expand(options[:package] || ""), Path.expand(file))
  end

  defp command(["status"], home, _), do: status(Install.load!(home))

  defp command(["address" | args], home, _) do
    {opts, rest} = OptionParser.parse!(args, strict: [ip: :string, clients: :string])

    opts =
      case {opts[:ip], rest} do
        {_, []} -> opts
        {nil, [ip]} -> Keyword.put(opts, :ip, ip)
        _ -> raise OptionParser.ParseError, reason: :invalid, option: Enum.join(rest, " ")
      end

    Install.readdress!(Install.load!(home), opts)
    status(Install.load!(home))
  end

  # Only the copy of the night may be followed by the removal of old versions.
  defp command(["copy"], home, _),
    do: home |> Install.load!() |> Map.put("asked", true) |> System.part(:backup).scheduled()

  # From the timer, see `PerimetrCloud.Systemd`.
  defp command(["copy", "--nightly"], home, _),
    do: System.part(:backup).scheduled(Install.load!(home))

  defp command(["outside", target], home, _),
    do: System.part(:outside).configure(Install.load!(home), target)

  defp command(["share", place], home, _) do
    code = share!(Install.load!(home), place, nil)

    IO.puts("""
    This system now keeps its data for the other systems in #{Path.expand(place)}
    Code for the other systems, keep it like a password:

      #{code}
    """)
  end

  # The code is asked for, because arguments are visible to every user of the server.
  defp command(["join", place], home, _) do
    cfg = Install.load!(home)
    share!(cfg, place, answer("Code of the first system: "))
    IO.puts("This system now uses the shared data in turn.")
  end

  defp command(["accept"], home, _), do: accept(Install.load!(home))

  defp command(["uninstall"], home, _), do: Install.uninstall(Install.load!(home))
  defp command(["logs"], home, options), do: command(["logs", "200"], home, options)

  defp command(["logs", lines], home, _) do
    need!(lines =~ ~r/\A[0-9]{1,6}\z/, "give the number of lines")
    IO.write(Install.logs(Install.load!(home), lines))
  end

  defp command([help], _, _) when help in ~w(help --help -h), do: IO.puts(@usage)

  defp command(_, _, _) do
    IO.puts(:stderr, @usage)
    2
  end

  ## Install

  # The script has unpacked and checked this package below the home folder.
  defp install(home, package, opts) do
    Files.private!(home)
    need!(Runtime.home!(package) == home, "the package is not in its release folder")
    revision = System.package!(package)
    need!(Path.basename(package) == Install.build(revision), "wrong name of the release folder")

    if File.exists?(Path.join(home, "config.json")),
      do: again(home, revision, opts),
      else: first(home, package, revision, opts)

    status(Install.load!(home))
  end

  defp again(home, revision, opts) do
    need!(!opts[:from_copy], "this folder already has data; choose another --home")
    cfg = Install.load!(home)
    need!(opts[:port] in [nil, cfg["port"]], "this data uses port #{cfg["port"]}")
    readdress? = opts[:ip] != nil or opts[:clients] != nil

    cond do
      cfg["revision"] != revision ->
        Update.run(cfg, revision)
        if readdress?, do: Install.readdress!(Install.load!(home), opts)

      readdress? ->
        Install.readdress!(cfg, opts)

      Install.present?(home) ->
        IO.puts("This version is already installed.")

      true ->
        Install.start!(cfg)
    end
  end

  defp first(home, package, revision, opts) do
    state = Path.join(home, "state")
    copy = opts[:from_copy] && Path.expand(opts[:from_copy])
    need!(!(copy && File.exists?(state)), "this folder already has data; choose another --home")
    opts = if opts[:copies], do: Keyword.update!(opts, :copies, &Path.expand/1), else: opts

    known =
      cond do
        copy -> record(Path.join(copy, "files"), false)
        File.exists?(state) -> record(state, true)
        true -> %{}
      end

    cfg = Install.settings!(home, opts, revision, opts[:terminal] == true, known)
    unless File.exists?(cfg["copies"]), do: Files.mkdir!(cfg["copies"])
    Files.private!(cfg["copies"])
    # Left by a first installation that was cut off.
    for name <- File.ls!(home),
        String.starts_with?(name, [".new-", ".restore-"]),
        do: File.rm_rf!(Path.join(home, name))

    cond do
      copy ->
        IO.puts("Restoring " <> copy)
        :ok = System.part(:backup).restore(copy, state, package)
        Install.adopt!(state, revision, ip: cfg["ip"], clients: cfg["clients"])

      known != %{} ->
        Install.adopt!(state, revision, ip: cfg["ip"], clients: cfg["clients"])

      true ->
        IO.puts("Creating the database")
        Install.create!(cfg, package)
    end

    IO.puts("Starting")
    Install.start!(cfg)

    IO.puts("""

    Open the address below and enter the one-time code from
      #{state}/data/setup.code
    Connection file for the desktop client: #{home}/connect.json
    Certificate for employee computers:     #{state}/ca.crt
    Command for this server:                #{home}/perimetr
    """)
  end

  defp record(folder, own?) do
    path = Path.join(folder, "installation.json")
    need!(File.regular?(path), "there is no installation record in " <> folder)
    meta = path |> Files.read!(4096) |> Jason.decode!()
    # An unfinished start keeps its own address unless another one is given.
    if own?, do: Map.put(meta, "ip", meta["host"]), else: meta
  end

  ## Two systems with the same data

  defp share!(cfg, place, code) do
    changed!(cfg, fn ->
      Handover.share!(cfg["home"], Path.expand(place), code)
    end)
  end

  defp accept(cfg) do
    case Handover.waiting(cfg["home"]) do
      nil ->
        IO.puts("There is nothing to accept.")

      last ->
        IO.puts("""
        The other system was not shut down properly. Its last data is of #{last["created"]}.
        Later changes made there will be missing here.
        """)

        need!(answer("Take this data? Type yes: ") == "yes", "nothing was changed")
        changed!(cfg, fn -> Handover.accept!(cfg["home"], last["digest"]) end)

        IO.puts("""
        The data was taken. Sign-in is closed until the owner sets a new password:
        open https://#{cfg["ip"]}:#{cfg["port"]}/ and enter the code from this file:
          #{Install.state(cfg)}/data/setup.code
        Then give the employees access again.
        """)
    end
  end

  # Settings that are refused, or with which the service does not start, are taken back.
  defp changed!(cfg, change) do
    home = cfg["home"]

    before = Handover.settings(home)
    cluster = File.read(Path.join(home, "state/cluster"))

    result =
      try do
        change.()
      rescue
        error ->
          Handover.settings!(home, before)
          reraise error, __STACKTRACE__
      end

    try do
      Install.stop!(cfg)
      Install.launch!(cfg)

      with {:error, reason} <- Install.host().wait_ready(cfg, :site),
           do: raise(Refused, "the service did not start: #{reason}; see: perimetr logs")
    rescue
      error ->
        # Data that was already taken stays connected to its place.
        if File.read(Path.join(home, "state/cluster")) == cluster do
          Install.stop_quietly(cfg)
          Handover.settings!(home, before)
          Install.launch!(cfg)
        end

        reraise error, __STACKTRACE__
    end

    result
  end

  defp answer(question) do
    case IO.gets(question) do
      text when is_binary(text) -> String.trim(text)
      _ -> ""
    end
  end

  ## Status

  defp status(cfg) do
    copies = System.part(:backup).list(cfg["copies"])
    active = Install.active(cfg)
    missing = not Install.host().usable?(cfg["ip"])
    suggested = Install.host().suggest() || "<new IP>"
    fix = Path.join(cfg["home"], "perimetr") <> " address " <> suggested

    row(
      "Address",
      "https://#{cfg["ip"]}:#{cfg["port"]}/" <>
        if(missing, do: " (this server no longer has #{cfg["ip"]})", else: "")
    )

    row(
      "Service",
      if(missing, do: "#{active}; to use the new address, run: #{fix}", else: active)
    )

    row("Version", Install.build(cfg["revision"]))
    row("Documents", documents(active, Runtime.status(cfg["home"])))

    row(
      "Last copy",
      "#{List.last(copies) || "none yet"} (#{length(copies)} kept in #{cfg["copies"]})"
    )

    row("Outside", outside(cfg))
    if place = shared(cfg["home"]), do: row("Shared", place)
  end

  defp row(name, value), do: IO.puts(String.pad_trailing(name <> ":", 11) <> value)

  defp documents("active", nil), do: "starting"
  defp documents("active", %{"office" => "failed", "reason" => why}), do: "not available: #{why}"

  defp documents("active", %{"office" => office, "unlimited" => [_ | _] = names}),
    do: "#{office}; this server keeps no limit for #{Enum.join(names, ", ")}"

  defp documents("active", %{"office" => office}), do: office
  defp documents(_, _), do: "not running"

  defp shared(home) do
    path = Path.join(home, "handover.json")

    if File.exists?(path) do
      place = path |> Files.read!(4096) |> Jason.decode!() |> Map.fetch!("place")

      note =
        try do
          if Handover.waiting(home),
            do: "; the other system was not shut down properly, see: perimetr accept",
            else: ""
        rescue
          error in Refused -> "; " <> error.message
        end

      place <> note
    end
  end

  defp outside(%{"outside" => target} = cfg) do
    sent = Path.join(cfg["home"], "outside.json")
    last = if File.exists?(sent), do: sent |> Files.read!(4096) |> Jason.decode!(), else: %{}
    name = if last["target"] == target, do: last["name"], else: "none yet"
    "#{name} in #{target}"
  end

  defp outside(_), do: "not set up; a disk failure would lose the copies too"
end
