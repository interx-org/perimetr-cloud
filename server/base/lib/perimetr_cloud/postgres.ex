defmodule PerimetrCloud.Postgres do
  @moduledoc """
  The private PostgreSQL of one installation.

  It listens on a loopback port of its own. Nothing is started, stopped or given
  a password before the cluster files, the process and its socket were identified.
  """
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Mac, Refused}

  @owner "perimetr_owner"
  @app "perimetr_base_qa"
  @reserved [5432, 47631]
  @programs ~w(initdb pg_ctl postgres)
  @identity "SELECT system_identifier::text FROM pg_catalog.pg_control_system()"
  @settings """

  listen_addresses = '127.0.0.1'
  unix_socket_directories = ''
  shared_buffers = '64MB'
  max_connections = 30
  jit = off
  log_parameter_max_length = 0
  log_parameter_max_length_on_error = 0
  log_statement = 'none'
  log_min_error_statement = 'panic'
  """

  ## Lifecycle

  @doc """
  Makes a new installation: programs, cluster, roles and the document schema.

  Everything is built next to `state` and appears there only when complete.
  `finish` receives that folder and the cluster identity before the move.
  """
  def create!(state, package, finish \\ fn _part, _ident -> :ok end) do
    need!(not File.exists?(state) and Files.plain!(state) == state, "state already exists")
    part = Path.join(Path.dirname(state), ".new-" <> Files.random(8))
    Files.mkdir!(part)

    try do
      install!(package, part)
      Files.mkdir!(Path.join(part, "data"))
      Files.atomic!(Path.join(part, "data/setup.code"), Files.random(32) <> "\n")
      ident = init!(part)
      Files.atomic!(Path.join(part, "cluster"), ident)
      {:ok, port} = start(part, ident)

      try do
        provision!(part, port, ident)
      after
        stop(part, port, ident)
      end

      Files.atomic!(
        Path.join(part, "provisioned"),
        Jason.encode!(%{ident: ident, pg: digest!(package), root: state})
      )

      finish.(part, ident)
      File.rename!(part, state)
      Files.sync_dir!(Path.dirname(state))
      ident
    after
      File.rm_rf!(part)
    end
  end

  @doc "Puts the programs of this package into the installation, if it has others."
  def install!(package, state) do
    source = Path.join(package, "postgres")
    target = Path.join(state, "pg")
    for name <- @programs, do: program!(source, name)
    digest = digest!(package)

    unless File.read(Path.join(target, ".package")) == {:ok, digest} do
      part = Path.join(state, ".pg-" <> Files.random(8))
      old = Path.join(state, ".pg-" <> Files.random(8))

      try do
        File.cp_r!(source, part)
        File.chmod!(part, 0o700)
        Files.atomic!(Path.join(part, ".package"), digest)
        if File.exists?(Files.plain!(target)), do: File.rename!(target, old)
        File.rename!(part, target)
      after
        File.rm_rf!(part)
        File.rm_rf!(old)
      end
    end

    :ok
  end

  def start(state, ident) do
    data = Path.join(state, "db")
    Files.private!(data)
    need!(dbid(data) == ident, "the database files belong to another installation")
    start(state, ident, data, 5)
  end

  defp start(_, _, _, 0), do: raise(Refused, "no free port for the private database")

  defp start(state, ident, data, attempts) do
    port = free_port()
    check_start_lock!(data)

    args = ~w(-D db -w -t 45 -l postgres.log -o) ++ ["-p #{port}", "start"]

    case control(state, "pg_ctl", args) do
      :ok ->
        # Never signal a process that could not be identified.
        identify!(state, port, ident)
        {:ok, port}

      :error ->
        # Another program may have taken the port in between.
        if File.exists?(Path.join(data, "postmaster.pid")) or free?(port) do
          raise Refused, "the private database did not start; see postgres.log"
        else
          start(state, ident, data, attempts - 1)
        end
    end
  end

  def stop(state, port, ident) do
    identify!(state, port, ident)
    args = ~w(-D db -m fast -t 45 -w stop)
    need!(control(state, "pg_ctl", args) == :ok, "the private database did not stop")
    :ok
  end

  @doc """
  Stops a surviving postmaster of `home` on macOS when no other BEAM of `home` runs.

  launchd has no control group or job object: a killed server (SIGKILL) leaves
  its detached postmaster running, which would refuse the next start or stay
  behind after removal.
  """
  def stop_orphan(home, beams \\ nil) do
    if Files.mac?() do
      beams = beams || Path.wildcard(Path.join(home, "releases/*/erts-*/bin/beam.smp"))
      state = Path.join(home, "state")

      with true <- beams != [] and Mac.running(beams) == [Elixir.System.pid()],
           true <- File.exists?(Path.join(state, "cluster")),
           port when is_integer(port) <- running_port(state) do
        ident = state |> Path.join("cluster") |> Files.read!(40)
        stop(state, port, ident)
      else
        _ -> :ok
      end
    else
      :ok
    end
  end

  @doc """
  One connection of the administrator role to the verified cluster.

  The caller owns the pool of one and closes it with `GenServer.stop/1`.
  """
  def connect(state, port, ident, database \\ "postgres") do
    identify!(state, port, ident)
    password = credentials(state)["admin"]

    {:ok, conn} =
      Postgrex.start_link(
        hostname: "127.0.0.1",
        port: port,
        username: @owner,
        password: password,
        database: database,
        pool_size: 1,
        # Also before every reconnect: the password goes to our own server only.
        configure: fn opts ->
          try do
            identify!(state, port, ident)
            opts
          rescue
            _ -> Keyword.put(opts, :password, "")
          end
        end,
        show_sensitive_data_on_connection_error: false
      )

    case Postgrex.query(conn, @identity, []) do
      {:ok, %{rows: [[^ident]]}} ->
        {:ok, conn}

      _ ->
        GenServer.stop(conn)
        raise Refused, "the private database is not available"
    end
  end

  ## Identity

  def dbid(data) do
    path = Files.plain!(Path.join(data, "global/pg_control"))

    with {:ok, <<ident::little-64>>} <-
           File.open(path, [:read, :raw], &elem(:file.read(&1, 8), 1)),
         true <- ident > 0,
         "18" <- data |> Path.join("PG_VERSION") |> Files.read!(12) |> String.trim() do
      Integer.to_string(ident)
    else
      _ -> raise Refused, "unexpected database files"
    end
  end

  @doc "The port of the running cluster, `nil` when it is stopped."
  def running_port(state) do
    data = Path.join(state, "db")

    if File.exists?(Path.join(data, "postmaster.pid")) do
      {pid, port} = lock!(data)
      if alive?(pid) and not foreign?(data, pid), do: port
    end
  end

  def credentials(state) do
    data = state |> Path.join("credentials.json") |> Files.read!(1024) |> Jason.decode!()

    need!(
      Enum.all?(
        ~w(admin app cookie),
        &(is_binary(data[&1]) and data[&1] =~ ~r/\A[a-f0-9]{64}\z/)
      ),
      "unexpected credentials file"
    )

    data
  end

  @doc """
  After a power cut the lock may name a process that is gone or a foreign one.

  PostgreSQL itself decides about the first. It would refuse the second forever,
  so that lock is removed; its own shared memory check still runs.
  """
  def check_start_lock!(data) do
    path = Files.plain!(Path.join(data, "postmaster.pid"))

    if File.exists?(path) do
      {pid, _port} = lock!(data)

      cond do
        not alive?(pid) -> :ok
        foreign?(data, pid) -> File.rm!(path)
        true -> raise Refused, "the database is already running"
      end
    end

    :ok
  end

  def free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    if port in @reserved or port < 1024, do: free_port(), else: port
  end

  defp free?(port) do
    case :gen_tcp.listen(port, ip: {127, 0, 0, 1}) do
      {:ok, socket} -> :gen_tcp.close(socket) == :ok
      _ -> false
    end
  end

  # The recorded postmaster works in our data folder and owns the listening socket.
  defp identify!(state, port, ident) do
    data = Path.join(state, "db")
    Files.private!(data)
    need!(dbid(data) == ident, "the database files belong to another installation")
    need!(File.exists?(Path.join(data, "postmaster.pid")), "the private database is not running")

    need!(
      match?({_, ^port}, lock!(data)) and owner?(data, elem(lock!(data), 0), port),
      "the private database could not be identified"
    )
  end

  defp owner?(data, pid, port) do
    cond do
      Files.windows?() -> ask?("serves", [own_program(data), "#{pid}", "#{port}"])
      Files.mac?() -> Mac.serves?(data, pid, port)
      true -> socket_owner?(data, pid, port)
    end
  end

  defp socket_owner?(data, pid, port) do
    sockets =
      with {:ok, names} <- File.ls("/proc/#{pid}/fd") do
        for name <- names,
            {:ok, "socket:[" <> rest} <- [File.read_link("/proc/#{pid}/fd/#{name}")],
            do: String.trim_trailing(rest, "]")
      else
        _ -> []
      end

    local = "0100007F:" <> (port |> Integer.to_string(16) |> String.pad_leading(4, "0"))

    listening =
      for line <- String.split(File.read!("/proc/net/tcp"), "\n"),
          [_, ^local, _, "0A" | rest] <- [String.split(line)],
          do: Enum.at(rest, 5)

    File.read_link("/proc/#{pid}/cwd") == {:ok, data} and listening != [] and
      Enum.all?(listening, &(&1 in sockets))
  end

  defp lock!(data) do
    lines =
      data |> Path.join("postmaster.pid") |> Files.read!(8192) |> String.split(["\r\n", "\n"])

    with [pid, folder, started, port, _, "127.0.0.1", _, status | _] <- lines,
         true <- same_folder?(folder, data),
         "ready" <- String.trim(status),
         true <- pid =~ ~r/\A[1-9][0-9]{0,9}\z/ and started =~ ~r/\A[1-9][0-9]*\z/,
         {port, ""} when port in 1024..65535 <- Integer.parse(port),
         pid when pid > 1 and pid < 2_147_483_648 <- String.to_integer(pid) do
      {pid, port}
    else
      _ -> raise Refused, "unrecognized database lock"
    end
  end

  # Windows keeps the case of a name but does not distinguish it.
  defp same_folder?(one, other) do
    if Files.windows?() do
      [one, other] = for path <- [one, other], do: String.replace(path, "\\", "/")
      String.downcase(one) == String.downcase(other)
    else
      one == other
    end
  end

  defp alive?(pid) do
    cond do
      Files.windows?() -> ask?("alive", ["#{pid}"])
      Files.mac?() -> Mac.alive?(pid)
      true -> File.dir?("/proc/#{pid}")
    end
  end

  # Windows does not tell the working folder of a process. Every installation has
  # its own copy of the programs, so the program file identifies it as well.
  defp own_program(data),
    do: "x" <> Base.encode64(Path.join(Path.dirname(data), "pg/bin/postgres.exe"))

  defp ask?(question, args) do
    case System.cmd(PerimetrCloud.System.helper(), [question | args], stderr_to_stdout: true) do
      {_, 0} -> true
      {_, 1} -> false
      _ -> raise Refused, "the processes of the private database could not be examined"
    end
  end

  # Every database process works inside the data folder, so one survivor there
  # keeps the lock in force.
  defp foreign?(data, pid) do
    cond do
      Files.windows?() -> not ask?("holds", [own_program(data), "#{pid}"])
      Files.mac?() -> not Mac.holds?(data, pid)
      true -> no_process_in?(data, pid)
    end
  end

  defp no_process_in?(data, pid) do
    own = Files.uid()

    not Enum.any?(File.ls!("/proc"), fn name ->
      name =~ ~r/\A\d+\z/ and
        case File.read_link("/proc/#{name}/cwd") do
          {:ok, ^data} ->
            true

          {:error, :enoent} ->
            false

          {:error, _} ->
            name == "#{pid}" and match?({:ok, %{uid: ^own}}, File.stat("/proc/" <> name))

          _ ->
            false
        end
    end)
  end

  ## Creation

  defp init!(state) do
    secret = Map.new(~w(admin app cookie), &{&1, Files.random(32)})
    Files.atomic!(Path.join(state, "credentials.json"), Jason.encode!(secret))
    password = Path.join(state, "init-password")
    Files.atomic!(password, secret["admin"] <> "\n")

    args =
      ~w(-D db -U #{@owner} --pwfile=init-password -A scram-sha-256) ++
        ~w(--encoding=UTF8 --locale=C --no-instructions)

    try do
      need!(control(state, "initdb", args) == :ok, "the private database could not be created")
    after
      File.rm!(password)
    end

    # An ordinary fsync of macOS leaves the data in the cache of the disk.
    flush = if Files.mac?(), do: "wal_sync_method = fsync_writethrough\n", else: ""
    File.write!(Path.join(state, "db/postgresql.conf"), [@settings, flush], [:append])
    dbid(Path.join(state, "db"))
  end

  defp provision!(state, port, ident) do
    session(state, port, ident, "postgres", fn run ->
      app = credentials(state)["app"]
      run.("CREATE ROLE #{@app} LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '#{app}'")
      run.("CREATE DATABASE #{@app} OWNER #{@app}")
    end)

    session(state, port, ident, @app, fn run ->
      run.("GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system() TO #{@app}")
      need!(run.("SHOW server_encoding") == [["UTF8"]], "unexpected database encoding")
      run.("CREATE ROLE cloud_storage_owner NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE")
      run.("GRANT CREATE ON DATABASE #{@app} TO cloud_storage_owner")
      run.("SET ROLE cloud_storage_owner")
      run.(File.read!(Application.app_dir(:perimetr_drive, "priv/schema.sql")))
      run.("RESET ROLE")
      run.("REVOKE CREATE ON DATABASE #{@app} FROM cloud_storage_owner")
      for sql <- grants(), do: run.(sql)

      need!(
        run.("""
        SELECT has_table_privilege('#{@app}','perimetr_drive.versions','UPDATE,DELETE')
          OR has_schema_privilege('#{@app}','perimetr_drive','CREATE')
        """) == [["f"]],
        "unexpected rights on the document store"
      )
    end)
  end

  defp grants do
    [
      "GRANT USAGE ON SCHEMA perimetr_drive TO #{@app}",
      "GRANT SELECT, INSERT ON ALL TABLES IN SCHEMA perimetr_drive TO #{@app}",
      "GRANT UPDATE(head,content_key,modified,name,name_key,parent_id,owner_id,removed,removed_by) ON perimetr_drive.nodes TO #{@app}",
      "GRANT UPDATE(access_level) ON perimetr_drive.grants TO #{@app}",
      "GRANT UPDATE(account_id,token,expires) ON perimetr_drive.locks TO #{@app}",
      "GRANT DELETE ON perimetr_drive.grants,perimetr_drive.devices,perimetr_drive.locks TO #{@app}",
      "GRANT UPDATE(received,expires,published), DELETE ON perimetr_drive.uploads TO #{@app}"
    ]
  end

  @doc """
  Gives the application what this release needs and an earlier one did not have. Repeating
  it changes nothing, and the earlier release does not mind if the update is taken back.
  """
  def permit!(state, port, ident) do
    session(state, port, ident, @app, fn run ->
      run.("GRANT UPDATE(owner_id) ON perimetr_drive.nodes TO #{@app}")
      # See `priv/schema.sql`. What is there already stays without a time.
      column!(run, "perimetr_drive.versions", "created", "timestamptz")
    end)

    :ok
  end

  @doc """
  Adds a column that an earlier release did not have. `run` executes one statement and
  returns its rows.

  ALTER TABLE asks for the whole table even when there is nothing to add. It then waits for
  the end of a VACUUM, and everybody who opens a file waits behind it. So this looks first.
  """
  def column!(run, table, column, type) do
    known =
      "SELECT 1 FROM pg_attribute WHERE attrelid='#{table}'::regclass AND attname='#{column}'"

    if run.(known) == [], do: run.("ALTER TABLE #{table} ADD COLUMN #{column} #{type}")
    :ok
  end

  defp session(state, port, ident, database, work) do
    {:ok, conn} = connect(state, port, ident, database)

    try do
      work.(fn sql ->
        case Postgrex.query(conn, sql, [], query_type: :text) do
          {:ok, %{rows: rows}} -> rows
          {:ok, results} when is_list(results) -> :ok
          # The statement may hold a password, so it is never repeated here.
          {:error, _} -> raise Refused, "the private database could not be prepared"
        end
      end)
    after
      GenServer.stop(conn)
    end
  end

  defp control(state, name, args) do
    program = program!(Path.join(state, "pg"), name)

    nothing = if Files.windows?(), do: "NUL", else: "/dev/null"

    env = [
      {"HOME", state},
      {"TMPDIR", state},
      {"PGPASSFILE", nothing},
      {"PGSERVICEFILE", nothing}
    ]

    log = Path.join(state, "pg-control.log")

    case PerimetrCloud.System.run(program, args, cd: state, env: env, log: log, timeout: 80_000) do
      {_, 0} -> :ok
      _ -> :error
    end
  end

  defp program!(folder, name) do
    path = Path.join([folder, "bin", if(Files.windows?(), do: name <> ".exe", else: name)])

    need!(
      Files.real?(path) and match?({:ok, %{type: :regular}}, File.lstat(path)),
      "PostgreSQL is missing from the package"
    )

    path
  end

  defp digest!(package) do
    root = Path.join(package, "postgres")

    root
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.sort()
    |> Enum.map(&[Path.relative_to(&1, root), 0, Files.sha256_file!(&1), 0])
    |> Files.sha256()
  end
end
