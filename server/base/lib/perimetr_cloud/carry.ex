defmodule PerimetrCloud.Carry do
  @moduledoc """
  Hands one installation over between systems or computers, for example Windows,
  Ubuntu and macOS. They work in turn, never at the same time.

  Database files differ between systems, so the database travels as a pg_dump.
  Document contents never change once stored; every export adds only the new ones,
  as a pack, and says which old versions are gone, see `PerimetrCloud.Thinning`. Both come from one snapshot. Everything in `place` is encrypted.

  The newest `carry-N` names all files that belong to state N. An export continues
  only the state this installation itself wrote or took over; otherwise the other
  system has worked meanwhile, and its data must not be replaced.

  After `import!/5` the caller exports at once: that claims the place.
  """
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Postgres, Refused}
  alias PerimetrCloud.Carry.Sealed

  # 1: up to 0.2.3, which cannot read the packs of 2 and says so when it sees the number.
  @format 2
  @formats [1, 2]
  @database "perimetr_base_qa"
  @part 1024 * 1024
  @reserve 1024 * 1024 * 1024
  @kept 2
  @files ~w(ca.crt ca.key server.crt server.key docs-recovery.key)
  @state ~r/\Acarry-\d{10}\z/
  @own ~r/\A(carry-\d{10}|(base|pack|files)-\d{10}-[0-9a-f]{16})(\.part)?\z/
  @day 24 * 60 * 60 * 1000
  @tables [
    """
    CREATE TABLE IF NOT EXISTS perimetr_carry.mark (
      one boolean PRIMARY KEY DEFAULT true CHECK (one),
      series text NOT NULL, number bigint NOT NULL, digest text NOT NULL)
    """,
    """
    CREATE TABLE IF NOT EXISTS perimetr_carry.sent (
      kind "char" NOT NULL, workspace_id text COLLATE "C" NOT NULL, id text COLLATE "C" NOT NULL,
      part integer NOT NULL, number bigint NOT NULL,
      PRIMARY KEY (kind, workspace_id, id, part))
    """
  ]

  @doc "The newest state in the place, `nil` when there is none."
  def latest(place, key) do
    case states(place) do
      [] -> nil
      [name | _] -> state!(place, name, key)
    end
  end

  @doc "The certificate authority of `last`, read from its encrypted files."
  def ca(place, last, key) do
    parts =
      Sealed.read!(place, last["files"], key, [], fn frame, acc ->
        case :erlang.binary_to_term(frame, [:safe]) do
          {"ca.crt", _, data} -> [acc, data]
          _ -> acc
        end
      end)

    IO.iodata_to_binary(parts)
  end

  @doc "The state this installation wrote or took over last, `nil` when there is none."
  def mark(state) do
    postgrex!()
    ident = Files.read!(Path.join(state, "cluster"), 40)

    with_database(state, ident, fn _, conn ->
      with [[true]] <- query!(conn, "SELECT to_regclass('perimetr_carry.mark') IS NOT NULL"),
           [[series, number, digest, finished]] <-
             query!(conn, "SELECT series, number, digest, finished FROM perimetr_carry.mark") do
        %{series: series, number: number, digest: digest, finished: finished}
      else
        _ -> nil
      end
    end)
  end

  @doc """
  Notes here that people go on working while the place still tells of a clean stop. Should
  another computer continue from there, this data stays aside as unfinished, for good.
  """
  def unfinished(state) do
    with_database(state, Files.read!(Path.join(state, "cluster"), 40), fn _, conn ->
      if query!(conn, "SELECT to_regclass('perimetr_carry.mark') IS NOT NULL") == [[true]],
        do: query!(conn, "UPDATE perimetr_carry.mark SET finished = false")

      :ok
    end)
  end

  ## Export

  @doc "Writes the present state. `finished: true` only after the service has stopped its work."
  def export(state, package, place, key, opts \\ []) do
    meta = installation!(state)
    need!(File.dir?(place), "the place for the data of both systems is missing")
    postgrex!()
    for name <- File.ls!(state), name =~ ~r/\A\.carry-/, do: File.rm_rf!(Path.join(state, name))
    work = Path.join(state, ".carry-" <> Files.random(8))
    Files.mkdir!(work)

    try do
      with_database(state, meta["cluster"], fn port, conn ->
        tables!(conn)
        last = latest(place, key)

        result =
          Postgrex.transaction(
            conn,
            fn conn ->
              query!(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
              # Before and after the snapshot: an edit published in between is in one of both.
              pending(state, work)
              [[snapshot]] = query!(conn, "SELECT pg_export_snapshot()")
              pending(state, work)
              base = base!(conn, last, place, meta["cluster"])
              dump = Path.join(work, "base")
              dump!(state, package, port, snapshot, dump)
              write(conn, base, meta, state, place, key, work, opts[:finished] == true)
            end,
            timeout: :infinity
          )

        case result do
          {:ok, manifest} ->
            clean(place, key)
            {:ok, manifest}

          _ ->
            raise Refused, "the data could not be written for the other system"
        end
      end)
    after
      File.rm_rf!(work)
    end
  end

  # Every export does this while people work, so nothing here may wait for a table.
  defp tables!(conn) do
    created!(conn)
    query!(conn, "CREATE SCHEMA IF NOT EXISTS perimetr_carry")
    for sql <- @tables, do: query!(conn, sql)
    # Whether everything of this installation has been handed over.
    run = &query!(conn, &1)
    Postgres.column!(run, "perimetr_carry.mark", "finished", "boolean NOT NULL DEFAULT false")

    if query!(conn, "SELECT to_regclass('perimetr_carry.sent_number') IS NULL") == [[true]],
      do: query!(conn, "CREATE INDEX sent_number ON perimetr_carry.sent (number)")
  end

  # For a database that no release with this column has started yet.
  defp created!(conn),
    do: Postgres.column!(&query!(conn, &1), "perimetr_drive.versions", "created", "timestamptz")

  # What this export continues: its number, the state before and the packs it keeps.
  defp base!(conn, last, place, cluster) do
    mark =
      case query!(conn, "SELECT digest FROM perimetr_carry.mark") do
        [[digest]] -> digest
        [] -> nil
      end

    cond do
      last == nil ->
        # A new or emptied place gets every document again.
        query!(conn, "DELETE FROM perimetr_carry.sent")
        %{series: Files.random(16), number: 1, previous: nil, packs: []}

      last["digest"] == mark ->
        continue(last, last["packs"], mark, place)

      last["cluster"] == cluster and last["previous"] == mark ->
        # Our own last export was cut off before the database learned of it.
        if mark == nil, do: query!(conn, "DELETE FROM perimetr_carry.sent")
        continue(last, Enum.reject(last["packs"], &(&1["number"] == last["number"])), mark, place)

      true ->
        raise Refused, "the place holds newer data of the other system or of another installation"
    end
  end

  defp continue(last, packs, previous, place) do
    for pack <- packs, do: Sealed.present!(place, pack)
    %{series: last["series"], number: last["number"] + 1, previous: previous, packs: packs}
  end

  defp write(conn, base, meta, state, place, key, work, finished) do
    n = base.number

    gone =
      query!(conn, """
      DELETE FROM perimetr_carry.sent s WHERE kind = 'v' AND NOT EXISTS (
        SELECT 1 FROM perimetr_drive.versions v WHERE v.workspace_id = s.workspace_id
          AND v.file_id = s.id AND v.version = s.part)
      RETURNING workspace_id, id, part
      """)

    query!(conn, """
    DELETE FROM perimetr_carry.sent s WHERE kind = 'u' AND NOT EXISTS (
      SELECT 1 FROM perimetr_drive.uploads u WHERE u.workspace_id = s.workspace_id AND u.id = s.id)
    """)

    query!(
      conn,
      """
      INSERT INTO perimetr_carry.sent
      SELECT 'v', workspace_id, file_id, version, $1::bigint FROM perimetr_drive.versions
      UNION ALL
      SELECT 'u', workspace_id, id, 0, $1::bigint FROM perimetr_drive.uploads WHERE published
      ON CONFLICT DO NOTHING
      """,
      [n]
    )

    new =
      query!(
        conn,
        "SELECT kind::text, workspace_id, id, part FROM perimetr_carry.sent WHERE number = $1 ORDER BY 1, 2, 3, 4",
        [n]
      )

    packs =
      if new == [] and gone == [],
        do: [],
        else: [
          place
          |> Sealed.write!(name("pack", n), key, rows(conn, new, gone))
          |> Map.put(:number, n)
        ]

    [[versions, pieces]] = query!(conn, count())

    manifest = %{
      format: @format,
      series: base.series,
      number: n,
      previous: base.previous,
      created: DateTime.to_iso8601(DateTime.utc_now(:second)),
      finished: finished,
      system: meta["target"],
      cluster: meta["cluster"],
      installation: Map.drop(meta, ~w(root cluster target revision)),
      base:
        Sealed.write!(place, name("base", n), key, File.stream!(Path.join(work, "base"), @part)),
      files: Sealed.write!(place, name("files", n), key, files(state, work)),
      packs: base.packs ++ packs,
      versions: versions,
      pieces: pieces
    }

    # Read back before the older state loses its meaning.
    for entry <- [manifest.base, manifest.files | packs],
        do: Sealed.read!(place, entry, key, :ok, fn _, :ok -> :ok end)

    data = Jason.encode!(manifest)
    %{sha256: digest} = Sealed.write!(place, name(n), key, split(data))

    query!(conn, "DELETE FROM perimetr_carry.mark")

    query!(
      conn,
      "INSERT INTO perimetr_carry.mark(series, number, digest, finished) VALUES ($1, $2, $3, $4)",
      [base.series, n, digest, finished]
    )

    data |> Jason.decode!() |> Map.put("digest", digest)
  end

  defp count do
    """
    SELECT (SELECT count(*) FROM perimetr_drive.versions),
      (SELECT count(*) FROM perimetr_drive.chunks c JOIN perimetr_drive.uploads u
        ON u.workspace_id = c.workspace_id AND u.id = c.upload_id WHERE u.published)
    """
  end

  # One row in memory at a time; the largest has 1 MB of contents.
  defp rows(conn, new, gone) do
    Stream.flat_map(new ++ gone, fn
      ["v", workspace, file, version] ->
        [[payload, upload, size, created]] =
          query!(
            conn,
            "SELECT payload, upload_id, object_size, created FROM perimetr_drive.versions WHERE workspace_id = $1 AND file_id = $2 AND version = $3",
            [workspace, file, version]
          )

        row = [workspace, file, version, payload, upload, size, created]
        [:erlang.term_to_binary({"v", row})]

      [_, _, _] = version ->
        [:erlang.term_to_binary({"g", version})]

      ["u", workspace, upload, 0] ->
        starts =
          query!(
            conn,
            "SELECT start_byte FROM perimetr_drive.chunks WHERE workspace_id = $1 AND upload_id = $2 ORDER BY 1",
            [workspace, upload]
          )

        Stream.map(starts, fn [start] ->
          [[payload, digest]] =
            query!(
              conn,
              "SELECT payload, digest FROM perimetr_drive.chunks WHERE workspace_id = $1 AND upload_id = $2 AND start_byte = $3",
              [workspace, upload, start]
            )

          :erlang.term_to_binary({"c", [workspace, upload, start, payload, digest]})
        end)
    end)
  end

  defp files(state, work) do
    kept = for name <- @files, path = Path.join(state, name), File.exists?(path), do: {name, path}
    folder = Path.join(work, "pending-docs")

    edits =
      if File.dir?(folder),
        do: for(name <- File.ls!(folder), do: {"pending-docs/" <> name, Path.join(folder, name)}),
        else: []

    Stream.flat_map(kept ++ edits, fn {name, path} ->
      Files.read!(path)
      |> split()
      |> Stream.with_index()
      |> Stream.map(fn {data, i} -> :erlang.term_to_binary({name, i, data}) end)
    end)
  end

  defp pending(state, work) do
    source = Path.join(state, "pending-docs")

    if File.exists?(source) do
      Files.private!(source)
      target = Path.join(work, "pending-docs")
      unless File.exists?(target), do: Files.mkdir!(target)

      for name <- File.ls!(source), Path.extname(name) != ".tmp" do
        path = Path.join(source, name)

        case File.lstat(path) do
          {:ok, %{type: :regular}} ->
            # It may be published, and so removed, at this moment.
            with {:ok, data} <- File.read(path), do: Files.atomic!(Path.join(target, name), data)

          {:error, :enoent} ->
            :ok

          _ ->
            raise Refused, "unexpected file among unpublished edits: " <> name
        end
      end
    end
  end

  # Only files of states that are no longer kept, and unfinished ones.
  defp clean(place, key) do
    kept = Enum.take(states(place), @kept)

    used =
      for name <- kept, state = state!(place, name, key), reduce: MapSet.new(kept) do
        used ->
          entries = [state["base"], state["files"] | state["packs"]]
          MapSet.union(used, MapSet.new(entries, & &1["name"]))
      end

    for name <- File.ls!(place),
        name =~ @own,
        name not in used,
        do: File.rm(Path.join(place, name))

    :ok
  end

  ## Import

  @doc """
  Makes the new installation `state` from the newest data in the place.

  Options: `:revision` of the package that will run it, `:own` for the `host` and
  `clients` of this system, and `:unfinished` to accept data without the mark of a
  clean stop. Work done after that export is then missing, also withdrawn rights, so
  employees stay blocked as after any restored copy.
  """
  def import!(place, key, state, package, opts) do
    last = latest(place, key)
    need!(last != nil, "there is no data of the other system")

    need!(
      last["finished"] or opts[:unfinished] == true,
      "the other system has not finished its work; its last data is of " <> last["created"]
    )

    entries = [last["base"], last["files"] | last["packs"]]
    for entry <- entries, do: Sealed.present!(place, entry)
    size = Enum.sum_by(entries, & &1["size"])
    parent = Path.dirname(state)

    need!(
      PerimetrCloud.System.free!(parent) > 2 * size + @reserve,
      "not enough disk space for the data of the other system"
    )

    postgrex!()

    Postgres.create!(state, package, fn part, ident ->
      restore_files(place, last["files"], key, part)
      dump = Path.join(part, ".base")

      File.open!(dump, [:write, :exclusive, :raw], fn file ->
        Sealed.read!(place, last["base"], key, :ok, fn data, :ok ->
          :ok = :file.write(file, data)
        end)
      end)

      {:ok, port} = Postgres.start(part, ident)

      try do
        restore_base(part, package, port, ident, dump)
        {:ok, conn} = Postgres.connect(part, port, ident, @database)

        try do
          {:ok, :ok} =
            Postgrex.transaction(conn, &restore_rows(&1, place, last, key), timeout: :infinity)
        after
          GenServer.stop(conn)
        end
      after
        Postgres.stop(part, port, ident)
        File.rm!(dump)
      end

      meta =
        last["installation"]
        |> Map.merge(opts[:own] || %{})
        |> addresses(last["installation"])
        |> Map.merge(%{
          "root" => state,
          "cluster" => ident,
          "target" => PerimetrCloud.System.target(),
          "revision" => opts[:revision]
        })

      Files.atomic!(Path.join(part, "installation.json"), Jason.encode!(meta))
      entrance(part, state, ident, last)
    end)

    last
  end

  # Employees reach the data at the address of the system that works now, so they
  # know them all; the own one comes first.
  defp addresses(meta, first) do
    all = Enum.uniq([meta["host"] | first["addresses"] || [first["host"]]])
    if length(all) > 1, do: Map.put(meta, "addresses", all), else: Map.delete(meta, "addresses")
  end

  defp entrance(part, _state, _ident, %{"finished" => true}),
    do: File.rm!(Path.join(part, "data/setup.code"))

  defp entrance(part, state, ident, last) do
    Files.atomic!(Path.join(part, "data/RESTORE"), "")
    receipt = %{root: state, cluster: ident, manifest: last["digest"]}
    Files.atomic!(Path.join(part, "restored.json"), Jason.encode!(receipt))
  end

  defp restore_files(place, entry, key, part) do
    Sealed.read!(place, entry, key, :ok, fn frame, :ok ->
      {name, i, data} = :erlang.binary_to_term(frame, [:safe])
      path = Path.join(part, Files.relative!(name))

      unless name in @files do
        need!(match?(["pending-docs", _], Path.split(name)), "unexpected file: " <> name)
        folder = Path.dirname(path)
        unless File.exists?(folder), do: Files.mkdir!(folder)
      end

      if i == 0, do: Files.atomic!(path, data), else: File.write!(path, data, [:append, :sync])
      :ok
    end)
  end

  defp restore_base(part, package, port, ident, dump) do
    {:ok, conn} = Postgres.connect(part, port, ident)

    try do
      query!(conn, "DROP DATABASE #{@database}")
      query!(conn, "CREATE DATABASE #{@database} OWNER #{@database}")
    after
      GenServer.stop(conn)
    end

    args = ["--exit-on-error", "--single-transaction", "-d", @database, dump]
    tool!(part, package, port, "pg_restore", args)
  end

  defp restore_rows(conn, place, last, key) do
    # Pieces of an incomplete upload were not carried; the program sends it again.
    query!(conn, "DELETE FROM perimetr_drive.uploads WHERE NOT published")
    created!(conn)

    for pack <- last["packs"] do
      Sealed.read!(place, pack, key, :ok, fn frame, :ok ->
        case :erlang.binary_to_term(frame, [:safe]) do
          # Without a time if an earlier release has written it. Without its upload it is
          # one of those that a later pack takes away.
          {"v", row} ->
            query!(
              conn,
              """
              INSERT INTO perimetr_drive.versions
                (workspace_id, file_id, version, payload, upload_id, object_size, created)
              SELECT $1, $2, $3::integer, $4::bytea, $5::text, $6::bigint, $7::timestamptz
              WHERE $5::text IS NULL OR EXISTS (
                SELECT 1 FROM perimetr_drive.uploads WHERE workspace_id = $1 AND id = $5)
              """,
              if(length(row) == 6, do: row ++ [nil], else: row)
            )

          {"g", version} ->
            query!(
              conn,
              "DELETE FROM perimetr_drive.versions WHERE workspace_id = $1 AND file_id = $2 AND version = $3",
              version
            )

          {"c", row} ->
            query!(
              conn,
              """
              INSERT INTO perimetr_drive.chunks(workspace_id, upload_id, start_byte, payload, digest)
              SELECT $1, $2, $3::bigint, $4::bytea, $5::bytea WHERE EXISTS (
                SELECT 1 FROM perimetr_drive.uploads WHERE workspace_id = $1 AND id = $2)
              """,
              row
            )
        end

        :ok
      end)
    end

    need!(
      query!(conn, count()) == [[last["versions"], last["pieces"]]],
      "documents are missing in the data of the other system"
    )

    [[broken]] =
      query!(conn, """
      SELECT count(*) FROM perimetr_drive.uploads u WHERE total <> (
        SELECT coalesce(sum(octet_length(payload)), 0) FROM perimetr_drive.chunks c
        WHERE c.workspace_id = u.workspace_id AND c.upload_id = u.id)
      """)

    need!(broken == 0, "a document is incomplete in the data of the other system")

    query!(
      conn,
      """
      INSERT INTO perimetr_carry.sent
      SELECT 'v', workspace_id, file_id, version, $1::bigint FROM perimetr_drive.versions
      UNION ALL SELECT 'u', workspace_id, id, 0, $1::bigint FROM perimetr_drive.uploads
      """,
      [last["number"]]
    )

    query!(conn, "DELETE FROM perimetr_carry.mark")

    query!(
      conn,
      "INSERT INTO perimetr_carry.mark(series, number, digest, finished) VALUES ($1, $2, $3, true)",
      [last["series"], last["number"], last["digest"]]
    )

    :ok
  end

  ## Common

  defp installation!(state) do
    Files.private!(state)
    meta = state |> Path.join("installation.json") |> Files.read!(4096) |> Jason.decode!()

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

    meta
  end

  # The last export runs while the whole system stops. Nothing can be started then,
  # not even asked about, but what already runs still works.
  defp postgrex! do
    unless Process.whereis(Postgrex.Supervisor),
      do: {:ok, _} = Application.ensure_all_started(:postgrex)
  end

  defp with_database(state, ident, work) do
    running = Postgres.running_port(state)
    port = running || elem(Postgres.start(state, ident), 1)

    try do
      {:ok, conn} = Postgres.connect(state, port, ident, @database)

      try do
        work.(port, conn)
      after
        GenServer.stop(conn)
      end
    after
      unless running, do: Postgres.stop(state, port, ident)
    end
  end

  # The words of documents, see PerimetrBase.DriveSearch, are made again from the
  # documents on the other computer.
  defp dump!(state, package, port, snapshot, target) do
    without =
      for table <- ~w(perimetr_drive.chunks perimetr_drive.versions perimetr_carry.* *_search.*),
          do: "--exclude-table-data=" <> table

    args = ["-Fc", "-Z", "zstd:3", "--snapshot=" <> snapshot, "-f", target] ++ without
    tool!(state, package, port, "pg_dump", args ++ [@database])
  end

  defp tool!(state, package, port, name, args) do
    windows = Files.windows?()
    program = Path.join([package, "dump/bin", if(windows, do: name <> ".exe", else: name)])

    need!(
      match?({:ok, %{type: :regular}}, File.lstat(program)),
      name <> " is missing from the package"
    )

    nothing = if windows, do: "NUL", else: "/dev/null"

    env =
      [
        {"PGPASSWORD", Postgres.credentials(state)["admin"]},
        {"PGPASSFILE", nothing},
        {"PGSERVICEFILE", nothing}
      ] ++
        if(windows, do: [], else: [{"LD_LIBRARY_PATH", Path.join(package, "postgres/lib")}])

    where = ["-h", "127.0.0.1", "-p", "#{port}", "-U", "perimetr_owner", "-w"]
    PerimetrCloud.System.run!(program, where ++ args, env: env, timeout: @day)
    :ok
  end

  defp query!(conn, sql, params \\ []) do
    case Postgrex.query(conn, sql, params, timeout: :infinity) do
      {:ok, %{rows: rows}} ->
        rows

      # The code only: the message could carry contents of a row.
      {:error, %Postgrex.Error{postgres: %{code: code}}} ->
        raise Refused, "the database refused a step of the handover: #{code}"

      {:error, _} ->
        raise Refused, "the database refused a step of the handover"
    end
  end

  defp states(place), do: place |> File.ls!() |> Enum.filter(&(&1 =~ @state)) |> Enum.sort(:desc)

  defp state!(place, name, key) do
    {parts, digest} = Sealed.read!(place, name, key, [], &[&2, &1])

    case Jason.decode(IO.iodata_to_binary(parts)) do
      {:ok, %{"format" => format} = state} when format in @formats ->
        Map.put(state, "digest", digest)

      _ ->
        raise Refused, "the data of the other system needs another version of the server"
    end
  end

  defp split(<<part::binary-size(@part), rest::binary>>) when rest != "", do: [part | split(rest)]
  defp split(data), do: [data]

  defp name(n), do: "carry-" <> String.pad_leading("#{n}", 10, "0")

  defp name(kind, n),
    do: "#{kind}-" <> String.pad_leading("#{n}", 10, "0") <> "-" <> Files.random(8)
end

defmodule PerimetrCloud.Carry.Sealed do
  @moduledoc """
  An encrypted file of frames, AES-256-GCM. Every frame is bound to the name of its
  file, its position and whether it is the last, so nothing can be changed, moved,
  swapped or cut off unnoticed.
  """
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Refused}

  @longest 4 * 1024 * 1024

  @doc "Writes the frames and returns the name, size and SHA-256 of the file."
  def write!(folder, name, key, frames) do
    path = Path.join(folder, name)
    part = path <> ".part"
    File.rm(part)

    try do
      {size, hash} =
        File.open!(part, [:write, :exclusive, :raw], fn file ->
          start = {0, 0, :crypto.hash_init(:sha256)}
          done = Enum.reduce(frames, start, &put(file, name, key, &1, 0, &2))
          {_, size, hash} = put(file, name, key, "", 1, done)
          written!(:file.sync(file))
          {size, hash}
        end)

      File.rename!(part, path)
      Files.sync_dir!(folder)
      %{name: name, size: size, sha256: hex(hash)}
    after
      File.rm(part)
    end
  end

  defp put(file, name, key, data, last, {i, size, hash}) do
    need!(byte_size(data) <= @longest, "a part of the data is too large")
    nonce = :crypto.strong_rand_bytes(12)
    about = about(name, i, last)
    {text, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, data, about, true)
    frame = <<byte_size(text)::32, last, nonce::binary, tag::binary, text::binary>>
    written!(:file.write(file, frame))
    {i + 1, size + byte_size(frame), :crypto.hash_update(hash, frame)}
  end

  @doc """
  Reads all frames with `each.(data, acc)`. With an entry of a state also its size
  and SHA-256 must fit; with a name alone the result is `{acc, sha256}`.
  """
  def read!(folder, %{} = entry, key, acc, each) do
    present!(folder, entry)
    {acc, digest} = read!(folder, field(entry, :name), key, acc, each)
    need!(digest == field(entry, :sha256), "a file of the other system was changed")
    acc
  end

  def read!(folder, name, key, acc, each) do
    case :file.open(Path.join(folder, name), [:read, :raw, :binary]) do
      {:ok, file} ->
        try do
          next(file, name, key, 0, :crypto.hash_init(:sha256), acc, each)
        after
          :file.close(file)
        end

      {:error, reason} ->
        raise Refused, "cannot read #{name}: #{:file.format_error(reason)}"
    end
  end

  defp next(file, name, key, i, hash, acc, each) do
    with {:ok, <<size::32, last, nonce::binary-12, tag::binary-16>> = head}
         when size <= @longest and last in [0, 1] <- :file.read(file, 33),
         {:ok, text} when byte_size(text) == size <- body(file, size),
         about = about(name, i, last),
         data when is_binary(data) <-
           :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, text, about, tag, false) do
      hash = hash |> :crypto.hash_update(head) |> :crypto.hash_update(text)

      if last == 1 do
        need!(data == "" and :file.read(file, 1) == :eof, "a damaged file: " <> name)
        {acc, hex(hash)}
      else
        next(file, name, key, i + 1, hash, each.(data, acc), each)
      end
    else
      _ -> raise Refused, "a damaged file or another key: " <> name
    end
  end

  defp body(_, 0), do: {:ok, ""}
  defp body(file, size), do: :file.read(file, size)

  @doc "The file is there with its full size."
  def present!(folder, entry) do
    name = field(entry, :name)
    size = field(entry, :size)

    need!(
      Path.basename(name) == name and
        match?({:ok, %{type: :regular, size: ^size}}, File.lstat(Path.join(folder, name))),
      "a file of the other system is missing or damaged: " <> name
    )
  end

  defp field(entry, name), do: entry[name] || entry[to_string(name)]
  defp about(name, i, last), do: "perimetr-carry-1:#{name}:#{i}:#{last}"
  defp hex(hash), do: hash |> :crypto.hash_final() |> Base.encode16(case: :lower)

  defp written!(:ok), do: :ok

  defp written!({:error, reason}),
    do: raise(Refused, "cannot write for the other system: #{:file.format_error(reason)}")
end
