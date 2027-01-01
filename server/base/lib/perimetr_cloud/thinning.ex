defmodule PerimetrCloud.Thinning do
  @moduledoc """
  Old versions of files, once a night: of those that are older than a day the last one of
  every hour stays, the others go with their bytes.

  Nothing brings them back. So a pass begins only with the word of a finished copy, which has
  everything that goes here, and whatever is in doubt stays:

    * the current version, the first one, and every version whose time is not known: an earlier
      release did not note it
    * an hour that is not over for more than a day. Whoever began to read a file before it was
      replaced, a day ago at most, so finds it still there
    * a file in which the times do not rise with the versions, or lie in the future: somebody
      has moved the clock
    * what was not in the database a night ago, whatever its time says: the clock may have been
      wrong when it was written. So the first night after an update removes nothing, and
      neither does the first one of a server from a copy: maybe these versions are the very
      reason why it was restored
    * the version to which a person could still go back from the editor
    * a file that is open in the editor, or has unpublished edits
    * what somebody reads at this moment, see `PerimetrBase.DriveReaders`

  The versions of a file go in small groups, each in one transaction. A pass that is cut off
  has removed only whole versions, and the one of the next night goes on.
  """
  use GenServer, shutdown: 15_000
  alias PerimetrBase.{DatabaseConfig, DriveReaders}
  alias PerimetrCloud.{Backup, Files, Postgres}
  alias PerimetrCloud.Office.{Pending, Rooms}
  require Logger

  @database "perimetr_base_qa"
  @word "copied.json"
  @look 10_000
  # A copy is only good for a pass right after it.
  @fresh 12 * 3_600
  # A version and its successor have to be older than this. The hour above a day is for clocks
  # and for readers who had just begun.
  @age 25 * 3_600
  # The receipt of the restore, which lies beside the database and is in no copy.
  @restored "pg_read_file('../restored.json', true)"
  # The pass before this one is a night ago if it is at least so old.
  @night 20 * 3_600
  # One transaction: so many versions, and so many bytes unless one alone has more.
  @group 50
  @bytes 64 * 1_048_576
  @files 200

  @doc "After a finished copy: the service may begin. `home` is the folder of the installation."
  def copied(home, copy),
    do: Files.atomic!(Path.join(home, @word), Jason.encode!(%{copy: Path.basename(copy)}))

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    look = opts[:thin_look] || @look
    Process.send_after(self(), :look, look)
    {:ok, %{home: opts[:home], ident: opts[:meta]["cluster"], look: look, task: nil}}
  end

  @impl true
  def handle_info(:look, %{task: nil} = s) do
    Process.send_after(self(), :look, s.look)
    word = Path.join(s.home, @word)

    with true <- File.exists?(word),
         {:ok, raw} <- File.read(word),
         # Before the work: what is cut off waits for the next copy.
         :ok <- File.rm(word) do
      {:ok, task} = Task.start_link(fn -> pass(s, raw) end)
      {:noreply, %{s | task: task}}
    else
      _ -> {:noreply, s}
    end
  end

  def handle_info(:look, s) do
    Process.send_after(self(), :look, s.look)
    {:noreply, s}
  end

  def handle_info({:EXIT, task, _}, %{task: task} = s) when is_pid(task),
    do: {:noreply, %{s | task: nil}}

  def handle_info(_, s), do: {:noreply, s}

  # The database takes an open transaction back by itself.
  @impl true
  def terminate(_, %{task: task}) do
    if task, do: Process.exit(task, :kill)
    :ok
  end

  defp pass(s, raw) do
    state = Path.join(s.home, "state")

    with {:ok, %{"copy" => copy}} <- Jason.decode(raw),
         {:ok, made} <- made(s.home, copy),
         true <- DateTime.diff(DateTime.utc_now(), made) in 0..@fresh,
         # Nobody has checked a restored server yet.
         false <- Enum.any?(~w(setup.code RESTORE), &File.exists?(Path.join([state, "data", &1]))),
         {:ok, pending} <- unpublished(state) do
      {:ok, conn} = Postgres.connect(state, Postgres.running_port(state), s.ident, @database)
      busy? = &(&1 in pending or Rooms.open?(&1))

      try do
        {micro, {versions, bytes}} =
          :timer.tc(fn -> thin(conn, DatabaseConfig.schema!(true, nil), made, busy?) end)

        Logger.warning(
          "Old versions: #{versions} removed, #{bytes} bytes, in #{div(micro, 1_000_000)} s"
        )
      after
        GenServer.stop(conn)
      end
    else
      {:error, :unread} ->
        Logger.warning("Old versions: nothing removed, an unpublished edit cannot be read")

      _ ->
        Logger.warning("Old versions: nothing removed, there is no fresh copy")
    end
  rescue
    # Never the message: it could carry a name.
    error -> Logger.error("Old versions: stopped, #{inspect(error.__struct__)}")
  catch
    :exit, _ -> Logger.error("Old versions: stopped, the database did not answer")
  end

  # When this copy began, if it is there.
  defp made(home, copy) do
    with true <- is_binary(copy) and Backup.tag?(copy),
         true <- File.dir?(Path.join(copies(home), copy)),
         <<y::binary-4, m::binary-2, d::binary-2, "T", hh::binary-2, mm::binary-2, ss::binary-2,
           "Z", _::binary>> <- copy,
         {:ok, time, _} <- DateTime.from_iso8601("#{y}-#{m}-#{d}T#{hh}:#{mm}:#{ss}Z"),
         do: {:ok, time},
         else: (_ -> :error)
  end

  defp copies(home) do
    with {:ok, raw} <- File.read(Path.join(home, "config.json")),
         {:ok, %{"copies" => copies}} when is_binary(copies) <- Jason.decode(raw),
         do: copies,
         else: (_ -> Path.join(home, "copies"))
  end

  # The files with edits that are not on the Drive yet. A record that cannot be read may be
  # about any file.
  defp unpublished(state) do
    paths = Pending.inventory(state)
    heads = Pending.heads(state)
    unread = paths -- Enum.map(heads, & &1.path)

    # Some may have been settled meanwhile.
    if Enum.any?(unread, &File.exists?/1),
      do: {:error, :unread},
      else: {:ok, MapSet.new(heads, & &1.meta["file"])}
  end

  @doc """
  One pass over all files. `schema` is the one of Base, `made` the time when the copy began,
  and `busy?` says of a file that nothing of it may go. Returns how many versions and bytes
  are gone.
  """
  def thin(conn, schema, made, busy?) do
    [[now]] = query!(conn, "SELECT clock_timestamp()")
    {night, due} = night(conn, now)
    note(conn, schema)
    # After that, or the versions that have just got their time would be new once more.
    if due, do: tonight(conn, now)
    limit = Enum.min([now, made], DateTime) |> DateTime.add(-@age)
    gone = files(conn, {"", ""}, {limit, now, night}, busy?, {0, 0})

    # So that the space is used again. It takes no lock that anybody would wait for.
    if gone != {0, 0},
      do:
        for(
          table <- ~w(versions uploads chunks),
          do: query!(conn, "VACUUM perimetr_drive.#{table}")
        )

    gone
  end

  # The last transaction of the night before, or nil, and whether this night is the next one.
  # Transactions are counted, not timed, so this tells what is old without any clock. Another
  # cluster counts anew, and so does one from a copy, which brought the night before along.
  defp night(conn, now) do
    query!(conn, "CREATE SCHEMA IF NOT EXISTS perimetr_thinning")

    query!(conn, """
    CREATE TABLE IF NOT EXISTS perimetr_thinning.night (
      cluster bigint NOT NULL, at timestamptz NOT NULL, last text NOT NULL, restored text)
    """)

    Postgres.column!(&query!(conn, &1), "perimetr_thinning.night", "restored", "text")

    found =
      query!(conn, """
      SELECT at, last FROM perimetr_thinning.night
      WHERE cluster = (SELECT system_identifier FROM pg_control_system())
        AND restored IS NOT DISTINCT FROM #{@restored}
      """)

    case found do
      [[at, last]] ->
        age = DateTime.diff(now, at)
        {if(age >= @night, do: last), age < 0 or age >= @night}

      _ ->
        {nil, true}
    end
  end

  defp tonight(conn, now) do
    {:ok, _} =
      Postgrex.transaction(conn, fn conn ->
        query!(conn, "DELETE FROM perimetr_thinning.night")

        query!(
          conn,
          """
          INSERT INTO perimetr_thinning.night
          SELECT system_identifier, $1, pg_current_xact_id()::xid::text, #{@restored}
          FROM pg_control_system()
          """,
          [now]
        )
      end)
  end

  # The times of the versions that were saved in the editor before versions had a time of their
  # own, and the versions to which people can go back from there.
  defp note(conn, schema) do
    query!(conn, """
    UPDATE perimetr_drive.versions v SET created = a.at
    FROM (SELECT event, target, min(utc)::timestamptz AS at FROM #{schema}.audit
      WHERE starts_with(event, 'drive.edit.') GROUP BY event, target HAVING count(*) = 1) a
    WHERE v.created IS NULL AND a.target = v.version
      AND a.event = 'drive.edit.' || v.workspace_id || '.' || v.file_id
    """)

    query!(conn, "DROP TABLE IF EXISTS pg_temp.points")

    query!(conn, """
    CREATE TEMP TABLE points AS SELECT DISTINCT ON (event, actor) event, target
    FROM #{schema}.audit WHERE starts_with(event, 'drive.docs.opened.')
    ORDER BY event, actor, id DESC
    """)

    query!(conn, "CREATE INDEX ON pg_temp.points (event)")
  end

  defp files(conn, {workspace, file}, {limit, _, _} = times, busy?, gone) do
    found =
      query!(
        conn,
        """
        SELECT workspace_id, file_id FROM perimetr_drive.versions
        WHERE (workspace_id, file_id) > ($1, $2) AND created < $3
        GROUP BY workspace_id, file_id HAVING count(*) > 1
        ORDER BY workspace_id, file_id LIMIT #{@files}
        """,
        [workspace, file, limit]
      )

    gone =
      for [workspace, file] <- found, reduce: gone do
        gone -> if busy?.(file), do: gone, else: file(conn, workspace, file, times, busy?, gone)
      end

    if length(found) < @files,
      do: gone,
      else: files(conn, List.to_tuple(List.last(found)), times, busy?, gone)
  end

  defp file(conn, workspace, file, {limit, now, night}, busy?, gone) do
    rows =
      query!(
        conn,
        """
        SELECT version, created, date_trunc('hour', created), size,
          coalesce(age(xmin) >= age($3::text::xid), false)
        FROM perimetr_drive.versions WHERE workspace_id = $1 AND file_id = $2 ORDER BY version
        """,
        [workspace, file, night]
      )

    points =
      query!(conn, "SELECT target FROM pg_temp.points WHERE event = $1", [
        "drive.docs.opened." <> workspace <> "." <> file
      ])

    rows
    |> surplus(limit, now)
    |> Enum.reject(fn {version, _} -> [version] in points end)
    |> groups()
    |> Enum.reduce(gone, fn group, {versions, bytes} = gone ->
      # Somebody may have opened it meanwhile.
      if busy?.(file) do
        gone
      else
        started = System.monotonic_time(:millisecond)
        {n, freed} = remove(conn, workspace, file, group)
        # Half of the time belongs to the others.
        Process.sleep(System.monotonic_time(:millisecond) - started)
        {versions + n, bytes + freed}
      end
    end)
  end

  @doc """
  Which of these versions of a file are not needed, each with its size. A row is `[version,
  time, hour, size, known]`, in the order of the versions. Of an hour something goes only if its
  last version is older than `limit`, and all of it is `known` since the night before.
  """
  def surplus([], _, _), do: []

  def surplus([[first | _] | _] = rows, limit, now) do
    [head | _] = List.last(rows)
    known = for [_, %DateTime{} | _] = row <- rows, do: row
    times = for([_, time | _] <- known, do: time) ++ [now]

    if times == Enum.sort(times, DateTime) do
      for {_, hour} <- Enum.group_by(known, &Enum.at(&1, 2)),
          [last, time | _] = List.last(hour),
          DateTime.compare(time, limit) == :lt and Enum.all?(hour, &List.last/1),
          [version, _, _, size, _] <- hour,
          version not in [1, first, last, head],
          do: {version, size}
    else
      []
    end
    |> Enum.sort()
  end

  defp groups(versions) do
    Enum.chunk_while(
      versions,
      {[], 0},
      fn {version, size}, {group, sum} ->
        if group != [] and (length(group) == @group or sum + size > @bytes),
          do: {:cont, group, {[version], size}},
          else: {:cont, {[version | group], sum + size}}
      end,
      fn
        {[], _} -> {:cont, nil}
        {group, _} -> {:cont, group, nil}
      end
    )
  end

  # Whole versions or nothing. An upload can belong to several of them, here or in another
  # file, and goes with the last one.
  defp remove(conn, workspace, file, group) do
    group = DriveReaders.close(file, group)

    Postgrex.transaction(
      conn,
      fn conn ->
        # Whoever saves or restores a version of this file now waits, or we do.
        query!(conn, "SET LOCAL lock_timeout = '5s'")
        node = "SELECT head FROM perimetr_drive.nodes WHERE workspace_id = $1 AND id = $2"
        # Without the file, which has just been deleted for good, nothing is older than that.
        head = conn |> query!(node <> " FOR UPDATE", [workspace, file]) |> List.flatten()

        rows =
          query!(
            conn,
            """
            DELETE FROM perimetr_drive.versions
            WHERE workspace_id = $1 AND file_id = $2 AND version = ANY($3) AND version < $4
            RETURNING upload_id, size
            """,
            [workspace, file, group, List.first(head)]
          )

        uploads = for [id, _] when id != nil <- rows, uniq: true, do: id

        freed =
          query!(
            conn,
            """
            DELETE FROM perimetr_drive.uploads u
            WHERE workspace_id = $1 AND id = ANY($2) AND published AND NOT EXISTS (
              SELECT 1 FROM perimetr_drive.versions v
              WHERE v.workspace_id = u.workspace_id AND v.upload_id = u.id)
            RETURNING received
            """,
            [workspace, uploads]
          )

        inline = for [nil, size] <- rows, do: size
        {length(rows), Enum.sum(inline) + Enum.sum(List.flatten(freed))}
      end,
      timeout: :infinity
    )
    |> elem(1)
  rescue
    # Somebody works with this file, or has just taken one of the uploads. The next night.
    Postgrex.Error -> {0, 0}
  after
    DriveReaders.open(file)
  end

  defp query!(conn, sql, params \\ []),
    do: Postgrex.query!(conn, sql, params, timeout: :infinity).rows
end
