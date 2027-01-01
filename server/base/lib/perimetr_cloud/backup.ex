defmodule PerimetrCloud.Backup do
  @moduledoc """
  Consistent copy and restore of one installation.

  The database is copied online with PostgreSQL's low-level backup protocol, so
  the service keeps running. A copy holds document contents AND private keys:
  keep it on private storage and encrypt it before it leaves the company network.

  Format 1 is the one of the Python version; copies restore in both directions.
  """
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Outside, Postgres, Refused, Thinning}

  @format 1
  @segment 16 * 1024 * 1024
  @block 1024 * 1024
  @reserve 1024 * 1024 * 1024
  @tag ~r/\A\d{8}T\d{6}Z-[0-9a-f]{8}\z/
  @required ~w(installation.json cluster provisioned credentials.json ca.crt server.crt server.key)
  @optional ~w(docs-recovery.key ca.key)
  # Rebuilt from the package, regenerated on start, or logs.
  @skipped ~w(pg db data pending-docs app.log postgres.log pg-control.log restored.json)
  # Contents PostgreSQL recreates; the folders themselves must exist.
  @empty ~w(pg_wal pg_replslot pg_dynshmem pg_notify pg_serial pg_snapshots pg_stat_tmp pg_subtrans)
  @leave ~w(postmaster.pid postmaster.opts backup_label tablespace_map)

  @doc """
  What the nightly timer does: a copy, the oldest ones removed, one more outside the server.
  Only after all of that the service may remove old versions, and not after a copy that
  somebody has asked for (`asked`).
  """
  def scheduled(cfg) do
    cfg = Map.new(cfg, fn {k, v} -> {to_string(k), v} end)
    state = Path.join(cfg["home"], "state")

    if File.exists?(Path.join(state, "data/setup.code")) do
      IO.puts("Setup is not finished yet; nothing to copy.")
    else
      if Files.windows?() or Files.mac?(), do: clear(cfg["copies"])
      {:ok, done} = create(state, cfg["copies"])
      IO.puts("Copy ready: " <> done)
      prune(cfg["copies"], cfg["keep"])
      if cfg["outside"], do: Outside.send(cfg, Path.basename(done))
      unless cfg["asked"], do: Thinning.copied(cfg["home"], done)
      :ok
    end
  end

  @doc "Keeps the newest copies. Anything that is not a finished copy stays."
  def prune(copies, keep) when is_integer(keep) and keep > 0 do
    done =
      for name <- list(copies), path = Path.join(copies, name), type(path) == :directory, do: path

    for path <- Enum.drop(done, -keep), do: File.rm_rf!(path)
    :ok
  end

  # Windows has no guard: a killed service leaves its partial copy to the next run.
  defp clear(copies) do
    for ".partial-" <> tag = name <- File.ls!(copies),
        tag?(tag),
        do: File.rm_rf!(Path.join(copies, name))
  end

  @doc "Names of the finished copies, oldest first."
  def list(copies), do: copies |> File.ls!() |> Enum.filter(&(&1 =~ @tag)) |> Enum.sort()

  def tag?(name), do: name =~ @tag

  ## Create

  @doc "Makes one finished copy in the private folder `out` and returns `{:ok, its folder}`."
  def create(state, out, segments \\ &segments/2) do
    meta = check_state!(state)
    Files.private!(out)
    need!(not inside?(out, state), "store copies outside the installation")

    need!(
      free(out) > size(Path.join(state, "db")) + @reserve,
      "not enough disk space for the copy"
    )

    {:ok, _} = Application.ensure_all_started(:postgrex)

    tag = Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%SZ") <> "-" <> Files.random(4)
    part = Path.join(out, ".partial-" <> tag)
    port = Postgres.running_port(state)
    Files.mkdir!(part)
    # Also when this program is killed: no partial copy, no database left running.
    guard = guard(part, if(port, do: "", else: state))

    try do
      files = Path.join(part, "files")
      Files.mkdir!(files)

      record =
        for name <- @required ++ @optional,
            name in @required or File.exists?(Path.join(state, name)),
            into: %{},
            do: {name, write(Path.join(files, name), Files.read!(Path.join(state, name)))}

      # Before AND after: a save published in between is then in the database,
      # one still waiting is in the folder, and none falls between the two.
      {record, seen} = copy_pending(state, files, record, %{})

      {dirs, record} =
        with_database(
          state,
          port,
          meta["cluster"],
          &copy_database(state, &1, files, record, segments)
        )

      {record, _} = copy_pending(state, files, record, seen)

      pending = if File.dir?(Path.join(files, "pending-docs")), do: ["pending-docs"], else: []

      manifest = %{
        format: @format,
        created: tag,
        revision: meta["revision"],
        target: PerimetrCloud.System.target(),
        cluster: meta["cluster"],
        dirs: dirs ++ pending,
        files: record
      }

      write(Path.join(part, "manifest.json"), Jason.encode!(manifest))
      verify(part)
      sync_tree(part)
      done = Path.join(out, tag)
      File.rename!(part, done)
      Files.sync_dir!(out)
      {:ok, done}
    after
      release(guard)
      File.rm_rf!(part)
    end
  end

  defp check_state!(state) do
    for path <- [state, Path.join(state, "data"), Path.join(state, "db")],
        do: Files.private!(path)

    meta = state |> Path.join("installation.json") |> Files.read!(4096) |> decode!()

    need!(
      meta["root"] == state and meta["cluster"] == Postgres.dbid(Path.join(state, "db")) and
        meta["target"] == PerimetrCloud.System.target(),
      "installation mismatch"
    )

    need!(!meta["dns"], "named HTTPS profile is stored separately and is not covered")

    need!(
      not Enum.any?(~w(setup.code RESTORE), &File.exists?(Path.join([state, "data", &1]))),
      "finish setup first"
    )

    # A state file added by a later version must never be left out silently.
    for name <- File.ls!(state) do
      need!(
        name in (@required ++ @optional ++ @skipped) or name =~ ~r/\A\.[a-z0-9-]+\z/,
        "unknown installation file: " <> name
      )
    end

    meta
  end

  defp with_database(state, nil, ident, work) do
    {:ok, port} = Postgres.start(state, ident)

    try do
      with_database(state, port, ident, work)
    after
      Postgres.stop(state, port, ident)
    end
  end

  defp with_database(state, port, ident, work) do
    {:ok, conn} = Postgres.connect(state, port, ident)

    try do
      work.(conn)
    after
      GenServer.stop(conn)
    end
  end

  defp copy_database(state, conn, files, record, segments) do
    db = Path.join(state, "db")
    # Checkpoints may otherwise recycle WAL the copy still needs. The slot is
    # temporary: PostgreSQL drops it with this connection, even after a crash.
    # A lost connection also ends the backup, and then its stop below fails.
    slot = "perimetr_copy_" <> Files.random(8)

    query!(
      conn,
      "SELECT slot_name::text FROM pg_create_physical_replication_slot($1, true, true)",
      [slot]
    )

    query!(conn, "SELECT pg_backup_start('perimetr', fast => true)::text")
    {dirs, record} = copy_tree(db, "", files, {[], record})

    [last, spaces, label] =
      query!(conn, """
      SELECT pg_walfile_name(lsn), coalesce(length(spcmapfile), 0), labelfile
      FROM pg_backup_stop(false)
      """)

    need!(spaces == 0, "tablespaces are not supported")

    first =
      case Regex.run(~r/\(file ([0-9A-F]{24})\)/, label) do
        [_, first] -> first
        _ -> raise Refused, "backup label"
      end

    record =
      for name <- segments.(first, last), reduce: record do
        record -> Map.put(record, "db/pg_wal/" <> name, copy_segment(db, name, files))
      end

    label = write(Path.join(files, "db/backup_label"), label)
    {Enum.reverse(dirs), Map.put(record, "db/backup_label", label)}
  end

  defp query!(conn, sql, params \\ []) do
    case Postgrex.query(conn, sql, params, timeout: :infinity) do
      {:ok, %{rows: [row]}} -> row
      _ -> raise Refused, "the database refused the copy"
    end
  end

  # Files and folders of dropped tables may vanish meanwhile; WAL replay repeats the drop.
  defp copy_tree(db, rel, files, {dirs, record}) do
    here = Path.join(db, rel)
    key = Path.join("db", rel)

    case File.ls(Files.plain!(here)) do
      {:error, :enoent} when rel != "" ->
        {dirs, record}

      {:ok, names} ->
        make(Path.join(files, key))
        names = if rel in @empty, do: [], else: Enum.sort(names)

        for name <- names,
            not String.starts_with?(name, "pgsql_tmp"),
            reduce: {[key | dirs], record} do
          {dirs, record} -> copy_entry(db, Path.join(rel, name), files, {dirs, record})
        end
    end
  end

  defp copy_entry(db, rel, files, {dirs, record}) do
    source = Path.join(db, rel)
    name = Path.basename(rel)

    case type(source) do
      nil ->
        {dirs, record}

      :directory ->
        copy_tree(db, rel, files, {dirs, record})

      :regular ->
        key = Path.join("db", rel)

        if name in @leave or String.starts_with?(name, "pg_internal.init") do
          {dirs, record}
        else
          case copy_file(source, Path.join(files, key)) do
            :gone -> {dirs, record}
            sum -> {dirs, Map.put(record, key, sum)}
          end
        end

      _ ->
        raise Refused, "unexpected file in the database folder: " <> rel
    end
  end

  defp copy_segment(db, name, files) do
    source = Path.join([db, "pg_wal", name])
    before = inode(source)
    sum = copy_file(source, Path.join([files, "db/pg_wal", name]))

    # Windows has no inodes; there the address inside the file tells a reused one.
    need!(
      before != nil and before == inode(source) and match?([@segment, _], sum) and
        segment?(source, name),
      "WAL recycled during the copy; repeat it"
    )

    sum
  end

  # Every WAL file starts with its own address. A recycled one keeps that of its old name.
  defp segment?(path, <<_::binary-8, log::binary-8, part::binary-8>>) do
    address = String.to_integer(log, 16) * 0x100000000 + String.to_integer(part, 16) * @segment

    case File.open(path, [:read, :raw, :binary], &:file.read(&1, 16)) do
      {:ok, {:ok, <<_::binary-8, ^address::little-64>>}} -> true
      _ -> false
    end
  end

  @doc "All WAL files from the first to the last one."
  def segments(first, last) do
    need!(
      Enum.all?([first, last], &(&1 =~ ~r/\A[0-9A-F]{24}\z/)) and
        binary_part(first, 0, 8) == binary_part(last, 0, 8),
      "WAL range"
    )

    [a, b] =
      for <<_::binary-8, log::binary-8, part::binary-8>> <- [first, last],
          do: String.to_integer(log, 16) * 256 + String.to_integer(part, 16)

    need!(a <= b and b < a + 65_536, "WAL range")
    for i <- a..b, do: binary_part(first, 0, 8) <> hex(div(i, 256)) <> hex(rem(i, 256))
  end

  defp hex(n), do: n |> Integer.to_string(16) |> String.pad_leading(8, "0")

  # `seen` tells which records were replaced since the first pass.
  defp copy_pending(state, files, record, seen) do
    source = Path.join(state, "pending-docs")

    if type(source) == nil do
      {record, seen}
    else
      Files.private!(source)
      target = Path.join(files, "pending-docs")
      make(target)

      for name <- Enum.sort(File.ls!(source)),
          Path.extname(name) != ".tmp",
          reduce: {record, seen} do
        {record, seen} ->
          path = Path.join(source, name)
          mark = mark(path)
          next = Path.join(files, ".next")

          with false <- mark == nil or seen[name] == mark,
               :regular <- type(path),
               [_, _] = sum <- copy_file(path, next) do
            File.rename!(next, Path.join(target, name))
            {Map.put(record, "pending-docs/" <> name, sum), Map.put(seen, name, mark)}
          else
            # Known already, or published meanwhile.
            skip when skip in [true, nil, :gone] -> {record, seen}
            _ -> raise Refused, "unexpected file among unpublished edits: " <> name
          end
      end
    end
  end

  # A helper program. Its input closes together with this one, whatever ends it.
  # On Windows the job of the service ends the database, see `clear/1` for the rest.
  defp guard(part, state), do: if(Files.windows?(), do: nil, else: shell_guard(part, state))

  defp shell_guard(part, state) do
    script = """
    read -r word
    [ "$word" = done ] && exit 0
    rm -rf -- "$1"
    [ -n "$2" ] || exit 0
    # The database may be just starting.
    sleep 1
    [ -e "$2/db/postmaster.pid" ] && exec "$2/pg/bin/pg_ctl" -D "$2/db" -m fast -w -t 45 stop
    """

    Port.open({:spawn_executable, "/bin/sh"}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      args: ["-c", script, "-", part, state]
    ])
  end

  defp release(nil), do: :ok

  defp release(port) do
    if Port.info(port), do: Port.command(port, "done\n")

    receive do
      {^port, {:exit_status, _}} -> :ok
    after
      5_000 -> :ok
    end
  end

  ## Verify

  @doc "Compares every byte with the manifest. Returns `{:ok, manifest, sha256 of the manifest}`."
  def verify(copy) do
    Files.private!(copy)
    files = Path.join(copy, "files")
    Files.private!(files)
    raw = Files.read!(Path.join(copy, "manifest.json"))
    manifest = decode!(raw)
    %{"files" => record, "dirs" => dirs} = shape!(manifest)

    need!(
      Enum.all?(
        ["db/backup_label", "db/global/pg_control" | @required],
        &Map.has_key?(record, &1)
      ),
      "incomplete copy"
    )

    for name <- Map.keys(record) ++ dirs, do: Files.relative!(name)
    {found, folders} = walk(files, "", {[], []})

    for name <- folders,
        do: need!(name in dirs, "unexpected folder in the copy: " <> name)

    need!(
      MapSet.new(found) == MapSet.new(Map.keys(record)),
      "missing or unexpected file in the copy"
    )

    for {name, sum} <- record,
        do: need!(sum(Path.join(files, name)) == sum, "damaged file in the copy: " <> name)

    {:ok, manifest, Files.sha256(raw)}
  end

  defp shape!(manifest) do
    good =
      match?(
        %{"format" => @format, "files" => %{}, "dirs" => [_ | _], "cluster" => c, "target" => t}
        when is_binary(c) and is_binary(t),
        manifest
      ) and Enum.all?(manifest["dirs"], &is_binary/1) and
        Enum.all?(manifest["files"], fn {_, sum} ->
          match?([n, digest] when is_integer(n) and is_binary(digest), sum)
        end)

    need!(good, "incomplete copy")
    manifest
  end

  defp walk(top, rel, found) do
    for name <- File.ls!(Path.join(top, rel)), reduce: found do
      {files, folders} ->
        name = Path.join(rel, name)

        case type(Path.join(top, name)) do
          :directory -> walk(top, name, {files, [name | folders]})
          :regular -> {[name | files], folders}
          _ -> raise Refused, "unexpected link in the copy: " <> name
        end
    end
  end

  ## Restore

  @doc """
  Restores a copy into the new folder `state` with the programs of `package`.

  The record of the installation keeps its old version; the caller moves it on.
  Base then drops sessions, file grants and devices and blocks employees until
  the owner sets a new password: a copy never revives old access.
  """
  def restore(copy, state, package) do
    parent = Path.dirname(state)

    need!(
      type(state) == nil and Files.real?(state) and type(parent) == :directory,
      "choose a new data directory"
    )

    {:ok, manifest, digest} = verify(copy)

    need!(
      manifest["target"] == PerimetrCloud.System.target(),
      "copy belongs to another system"
    )

    record = manifest["files"]
    total = Enum.sum_by(record, fn {_, [size, _]} -> size end)
    need!(free(parent) > total + @reserve, "not enough disk space to restore this copy")
    part = Path.join(parent, ".restore-" <> Files.random(8))
    Files.mkdir!(part)

    try do
      for name <- Enum.sort(manifest["dirs"]), do: make(Path.join(part, name))

      for {name, sum} <- record do
        need!(
          copy_file(Path.join([copy, "files", name]), Path.join(part, name)) == sum,
          "copy changed during restore: " <> name
        )
      end

      for name <- ~w(installation.json provisioned) do
        path = Path.join(part, name)
        data = path |> Files.read!(4096) |> decode!() |> Map.put("root", state)
        Files.atomic!(path, Jason.encode!(data))
      end

      ident = manifest["cluster"]

      need!(
        Postgres.dbid(Path.join(part, "db")) == ident and
          Files.read!(Path.join(part, "cluster"), 40) == ident,
        "database mismatch"
      )

      Postgres.install!(package, part)
      Files.mkdir!(Path.join(part, "data"))
      Files.atomic!(Path.join(part, "data/setup.code"), Files.random(32) <> "\n")
      Files.atomic!(Path.join(part, "data/RESTORE"), "")
      receipt = %{root: state, cluster: ident, manifest: digest}
      Files.atomic!(Path.join(part, "restored.json"), Jason.encode!(receipt))
      sync_tree(part)
      File.rename!(part, state)
      Files.sync_dir!(parent)
      :ok
    after
      File.rm_rf!(part)
    end
  end

  ## Files

  # [size, sha256] of what was really written, or :gone.
  defp copy_file(source, target) do
    case :file.open(source, [:read, :raw, :binary]) do
      {:ok, input} ->
        try do
          File.open!(target, [:write, :exclusive, :raw], fn output ->
            File.chmod!(target, 0o600)

            sum =
              digest(input, fn data ->
                with {:error, e} <- :file.write(output, data),
                     do: raise(Refused, "cannot write the copy: #{:file.format_error(e)}")
              end)

            :ok = :file.sync(output)
            sum
          end)
        after
          :file.close(input)
        end

      {:error, :enoent} ->
        :gone

      {:error, e} ->
        raise Refused, "cannot read #{Path.basename(source)}: #{:file.format_error(e)}"
    end
  end

  defp sum(path), do: File.open!(path, [:read, :raw, :binary], &digest(&1, fn _ -> :ok end))

  defp digest(input, each, size \\ 0, hash \\ :crypto.hash_init(:sha256)) do
    case :file.read(input, @block) do
      {:ok, data} ->
        each.(data)
        digest(input, each, size + byte_size(data), :crypto.hash_update(hash, data))

      :eof ->
        [size, Base.encode16(:crypto.hash_final(hash), case: :lower)]

      {:error, e} ->
        raise Refused, "cannot read a file: #{:file.format_error(e)}"
    end
  end

  defp write(path, data) do
    Files.atomic!(path, data)
    [byte_size(data), Files.sha256(data)]
  end

  defp make(path), do: if(type(path) == nil, do: Files.mkdir!(path), else: Files.private!(path))

  defp sync_tree(folder) do
    for name <- File.ls!(folder),
        path = Path.join(folder, name),
        type(path) == :directory,
        do: sync_tree(path)

    Files.sync_dir!(folder)
  end

  defp decode!(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = data} -> data
      _ -> raise Refused, "unreadable record"
    end
  end

  defp type(path) do
    case File.lstat(path) do
      {:ok, info} -> info.type
      _ -> nil
    end
  end

  defp inode(path), do: with({:ok, info} <- File.stat(path), do: info.inode, else: (_ -> nil))

  # Without inodes a replaced file can look the same, so Windows copies it again.
  defp mark(path) do
    case File.lstat(path) do
      {:ok, i} -> if Files.windows?(), do: make_ref(), else: {i.inode, i.size, i.mtime}
      _ -> nil
    end
  end

  defp inside?(path, folder), do: path == folder or String.starts_with?(path, folder <> "/")

  defp size(folder) do
    for name <- list!(folder), reduce: 0 do
      total ->
        path = Path.join(folder, name)

        case File.lstat(path) do
          {:ok, %{type: :directory}} -> total + size(path)
          {:ok, %{size: size}} -> total + size
          _ -> total
        end
    end
  end

  defp list!(folder), do: with({:ok, names} <- File.ls(folder), do: names, else: (_ -> []))

  @doc "Free bytes on the disk of this folder."
  defdelegate free(folder), to: PerimetrCloud.System, as: :free!
end
