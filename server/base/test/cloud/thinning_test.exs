defmodule PerimetrCloud.ThinningTest do
  # What is removed here never comes back, so every case runs on a real private PostgreSQL.
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  alias PerimetrBase.DriveReaders
  alias PerimetrCloud.{Backup, Files, Postgres, Thinning}

  @moduletag timeout: 300_000
  @database "perimetr_base_qa"
  @mb 1_048_576
  @now ~U[2026-12-20 12:30:00.000000Z]
  @limit ~U[2026-12-19 11:30:00.000000Z]

  setup_all do
    package = "PERIMETR_TEST_PACKAGE" |> System.fetch_env!() |> Path.expand()
    top = System.tmp_dir!() |> Path.join("thin-" <> Files.random(4)) |> Path.expand()
    Files.mkdir!(top)
    on_exit(fn -> File.rm_rf!(top) end)
    state = Path.join(top, "state")
    Postgres.create!(state, package)
    Files.mkdir!(Path.join(state, "pending-docs"))
    Files.atomic!(Path.join(state, "docs-recovery.key"), String.duplicate("k", 32))
    for name <- ~w(ca.crt server.crt server.key), do: Files.atomic!(Path.join(state, name), name)
    ident = Files.read!(Path.join(state, "cluster"))

    meta = %{
      root: state,
      cluster: ident,
      target: PerimetrCloud.System.target(),
      host: "192.168.1.9",
      clients: "192.168.1.9/32",
      port: 8443,
      fixed: true,
      revision: String.duplicate("a", 40)
    }

    Files.atomic!(Path.join(state, "installation.json"), Jason.encode!(meta))
    {:ok, port} = Postgres.start(state, ident)
    on_exit(fn -> Postgres.stop(state, port, ident) end)
    {:ok, conn} = Postgres.connect(state, port, ident, @database)
    Process.unlink(conn)
    # Before the database stops, or it would try to come back during all other tests.
    on_exit(fn -> GenServer.stop(conn) end)

    q!(conn, "CREATE SCHEMA base_pilot")

    q!(conn, """
    CREATE TABLE base_pilot.audit (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      utc text NOT NULL, actor bigint, event text NOT NULL, target bigint)
    """)

    %{top: top, state: state, ident: ident, port: port, conn: conn, package: package}
  end

  setup c do
    File.rm(Path.join(c.state, "data/setup.code"))
    q!(c.conn, "TRUNCATE base_pilot.audit, perimetr_drive.nodes CASCADE")
    q!(c.conn, "DROP SCHEMA IF EXISTS perimetr_thinning CASCADE")
    start_supervised!(DriveReaders)
    root = Files.random(16)

    q!(
      c.conn,
      "INSERT INTO perimetr_drive.nodes(workspace_id,id,root_id,owner_id,name,name_key,content_key) VALUES ('w',$1,$1,'o','Общая','общая','k')",
      [root]
    )

    %{root: root}
  end

  defp q!(conn, sql, params \\ []), do: Postgrex.query!(conn, sql, params, timeout: 60_000).rows

  # `versions` are `{time, content}`, where the content is a text, or the upload that has it.
  defp file(c, name, versions) do
    id = Files.random(16)

    q!(
      c.conn,
      "INSERT INTO perimetr_drive.nodes(workspace_id,id,root_id,parent_id,name,name_key,content_key,head) VALUES ('w',$1,$2,$2,$3,$3,'k',$4)",
      [id, c.root, name, length(versions)]
    )

    for {{time, content}, n} <- Enum.with_index(versions, 1) do
      {payload, upload, size} =
        case content do
          {:upload, upload, size} -> {nil, upload, size}
          text -> {text, nil, nil}
        end

      q!(
        c.conn,
        "INSERT INTO perimetr_drive.versions(workspace_id,file_id,version,payload,upload_id,object_size,created) VALUES ('w',$1,$2,$3,$4,$5,$6)",
        [id, n, payload, upload, size, time]
      )
    end

    id
  end

  defp upload(c, published \\ true) do
    id = Files.random(16)
    parts = for n <- 1..2, do: :binary.copy(<<n>>, if(n == 1, do: @mb, else: 1000))
    size = @mb + 1000

    q!(
      c.conn,
      "INSERT INTO perimetr_drive.uploads(workspace_id,id,account_id,anchor,target,total,received,published) VALUES ('w',$1,'o',$2,'t',$3,$3,$4)",
      [id, c.root, size, published]
    )

    for {part, n} <- Enum.with_index(parts),
        do:
          q!(
            c.conn,
            "INSERT INTO perimetr_drive.chunks(workspace_id,upload_id,start_byte,payload,digest) VALUES ('w',$1,$2,$3,$4)",
            [id, n * @mb, part, :crypto.hash(:sha256, part)]
          )

    {:upload, id, size}
  end

  # Every version with the digest of all of its bytes.
  defp contents(c) do
    for [file, version, digest] <-
          q!(c.conn, """
          SELECT file_id, version, encode(sha256(coalesce(payload, (
            SELECT string_agg(c.payload, '' ORDER BY start_byte) FROM perimetr_drive.chunks c
            WHERE c.workspace_id = v.workspace_id AND c.upload_id = v.upload_id))), 'hex')
          FROM perimetr_drive.versions v
          """),
        into: %{},
        do: {{file, version}, digest}
  end

  defp left(c, file), do: for({{^file, version}, _} <- contents(c), do: version) |> Enum.sort()
  defp uploads(c), do: q!(c.conn, "SELECT id FROM perimetr_drive.uploads") |> List.flatten()

  defp thin(c, busy? \\ fn _ -> false end),
    do: Thinning.thin(c.conn, "base_pilot", DateTime.utc_now(), busy?)

  # A pass over what was there a night ago.
  defp night(c) do
    assert thin(c) == {0, 0}
    later(c)
  end

  defp later(c),
    do: q!(c.conn, "UPDATE perimetr_thinning.night SET at = at - interval '1 day' RETURNING 1")

  # So many days ago, at this minute of an hour in the morning.
  defp at(days, hour, minute) do
    date = Date.add(Date.utc_today(), -days)
    DateTime.new!(date, Time.new!(hour, minute, 0, {0, 6}))
  end

  defp hour(time), do: %{time | minute: 0, second: 0, microsecond: {0, 6}}

  defp surplus(times, head \\ nil) do
    rows = for {time, n} <- Enum.with_index(times, 1), do: [n, time, time && hour(time), 10, true]
    rows = if head, do: rows ++ [[head, @now, hour(@now), 10, true]], else: rows
    for {version, 10} <- Thinning.surplus(rows, @limit, @now), do: version
  end

  defp t(day, hour, minute),
    do: DateTime.new!(Date.new!(2026, 12, day), Time.new!(hour, minute, 0))

  ## Which ones

  test "the last one of every hour stays, and the first and the current one" do
    times = [t(10, 9, 0), t(10, 9, 10), t(10, 9, 50), t(10, 10, 0), t(10, 10, 1), t(11, 10, 0)]
    assert surplus(times) == [2, 4]
    # The last one is the current one.
    assert surplus([t(10, 9, 0), t(10, 9, 1), t(10, 9, 2)]) == [2]
    assert surplus([t(10, 9, 0), t(10, 9, 1)]) == []
    assert surplus([t(10, 9, 0)]) == []
    assert surplus([]) == []
  end

  test "nothing that is younger than a day goes, nor of an hour that reaches into it" do
    assert surplus([t(1, 1, 0), t(19, 12, 31), t(19, 12, 32), t(20, 9, 0), t(20, 9, 1)]) == []
    # The last one of this hour is not old enough.
    assert surplus([t(1, 1, 0), t(19, 11, 0), t(19, 11, 29), t(19, 11, 31)], 5) == []
    assert surplus([t(1, 1, 0), t(19, 11, 0), t(19, 11, 28), t(19, 11, 29)], 5) == [2, 3]
  end

  test "without a time, or with a clock that was moved, everything stays" do
    assert surplus([nil, nil, nil, nil]) == []
    # Of these only those with a time count.
    assert surplus([nil, t(10, 9, 0), nil, t(10, 9, 5), t(10, 9, 6)], 6) == [2, 4]
    assert surplus([t(10, 9, 0), t(10, 9, 5), t(10, 9, 3), t(10, 9, 7)], 5) == []
    assert surplus([t(10, 9, 0), t(10, 9, 5), t(10, 9, 6), t(21, 9, 0)]) == []
  end

  test "of an hour with something that was not there a night ago nothing goes" do
    rows = fn known ->
      for {k, n} <- Enum.with_index(known, 1), do: [n, t(10, 9, n), hour(t(10, 9, n)), 10, k]
    end

    now = [[9, @now, hour(@now), 10, false]]

    assert Thinning.surplus(rows.([true, true, true, true]) ++ now, @limit, @now) == [
             {2, 10},
             {3, 10}
           ]

    assert Thinning.surplus(rows.([true, true, true, false]) ++ now, @limit, @now) == []
    assert Thinning.surplus(rows.([true, false, true, true]) ++ now, @limit, @now) == []
  end

  ## In the database

  test "only these go, with their bytes, and everything else is the same to the byte", c do
    [one, two, three, shared, elsewhere, open] = for _ <- 1..6, do: upload(c)
    waiting = upload(c, false)

    small =
      file(c, "small", [
        {at(9, 8, 0), "first"},
        {at(9, 8, 5), "gone"},
        {at(9, 8, 6), "gone too"},
        {at(9, 8, 7), "last of the hour"},
        {at(9, 9, 0), "alone"},
        {nil, "unknown"},
        {DateTime.add(DateTime.utc_now(), -120), "today"},
        {DateTime.add(DateTime.utc_now(), -60), "today"}
      ])

    large =
      file(c, "large", [
        {at(8, 7, 0), one},
        {at(8, 7, 1), two},
        {at(8, 7, 2), shared},
        {at(8, 7, 3), elsewhere},
        {at(8, 7, 4), three},
        {at(3, 7, 0), shared}
      ])

    copy = file(c, "copy", [{at(7, 7, 0), elsewhere}])
    busy = file(c, "open", for(n <- 1..4, do: {at(7, 7, n), if(n == 2, do: open, else: "#{n}")}))
    before = contents(c)
    assert map_size(before) == 19

    night(c)
    size = @mb + 1000
    bytes = byte_size("gone" <> "gone too") + size
    # Two uploads are still in use, and their versions took nothing of their own.
    assert thin(c, &(&1 == busy)) == {5, bytes}

    assert left(c, small) == [1, 4, 5, 6, 7, 8]
    assert left(c, large) == [1, 5, 6]
    assert left(c, copy) == [1]
    assert left(c, busy) == [1, 2, 3, 4]
    rest = contents(c)
    assert rest == Map.take(before, Map.keys(rest))

    {:upload, gone, _} = two
    kept = for {:upload, id, _} <- [one, three, shared, elsewhere, open, waiting], do: id
    assert Enum.sort(uploads(c)) == Enum.sort(kept)
    assert q!(c.conn, "SELECT 1 FROM perimetr_drive.chunks WHERE upload_id=$1", [gone]) == []

    assert [[2]] =
             q!(c.conn, "SELECT count(*) FROM perimetr_drive.chunks WHERE upload_id=$1", [
               hd(kept)
             ])

    # The next night there is nothing left to do, and the closed document has its turn.
    later(c)
    assert thin(c, &(&1 == busy)) == {0, 0}
    later(c)
    assert {2, _} = thin(c)
    assert left(c, busy) == [1, 4]
    {:upload, open, _} = open
    refute open in uploads(c)
  end

  test "what somebody reads stays, and who comes while it goes is told", c do
    versions = for n <- 1..5, do: {at(4, 10, n), "#{n}"}
    id = file(c, "read", versions)
    night(c)
    test = self()

    reader =
      spawn_link(fn ->
        DriveReaders.read(id, 3, fn ->
          send(test, :reading)
          receive do: (:done -> :ok)
        end)

        send(test, :over)
      end)

    assert_receive :reading
    assert {2, _} = thin(c)
    assert left(c, id) == [1, 3, 5]
    send(reader, :done)
    assert_receive :over
    later(c)
    assert {1, _} = thin(c)
    assert left(c, id) == [1, 5]

    assert DriveReaders.close(id, [7, 8]) == [7, 8]
    assert Task.await(Task.async(fn -> DriveReaders.read(id, 7, fn -> :read end) end)) == :gone
    assert Task.await(Task.async(fn -> DriveReaders.read(id, 9, fn -> :read end) end)) == :read
    DriveReaders.open(id)
    assert Task.await(Task.async(fn -> DriveReaders.read(id, 7, fn -> :read end) end)) == :read
  end

  test "a file that is being saved is left alone, and the others are not", c do
    versions = for n <- 1..4, do: {at(4, 10, n), "#{n}"}
    [one, two] = for name <- ~w(one two), do: file(c, name, versions)
    night(c)
    {:ok, other} = Postgres.connect(c.state, c.port, c.ident, @database)
    q!(other, "BEGIN")
    q!(other, "UPDATE perimetr_drive.nodes SET modified=modified WHERE id=$1", [one])
    assert {2, _} = thin(c)
    assert {left(c, one), left(c, two)} == {[1, 2, 3, 4], [1, 4]}
    q!(other, "ROLLBACK")
    GenServer.stop(other)
    later(c)
    assert {2, _} = thin(c)
    assert left(c, one) == [1, 4]
  end

  test "a file that is deleted for good meanwhile does not end the pass", c do
    versions = for n <- 1..4, do: {at(3, 10, n), "#{n}"}
    [one, two] = for name <- ~w(one two), do: file(c, name, versions)
    night(c)

    # The second question comes right before the work.
    meanwhile = fn id ->
      if id == one and Process.put(:asked, true) do
        for {table, key} <- [{"versions", "file_id"}, {"nodes", "id"}],
            do: q!(c.conn, "DELETE FROM perimetr_drive.#{table} WHERE #{key}=$1", [id])
      end

      false
    end

    assert {2, _} = thin(c, meanwhile)
    assert {left(c, one), left(c, two)} == {[], [1, 4]}
  end

  test "a pass that is cut off has removed whole versions, and the next one goes on", c do
    files =
      for name <- 1..30 do
        file(
          c,
          "f#{name}",
          for(n <- 1..6, do: {at(5, 9, n), if(n in [2, 4], do: upload(c), else: "#{n}")})
        )
      end

    before = contents(c)
    night(c)

    {pid, ref} =
      spawn_monitor(fn ->
        {:ok, conn} = Postgres.connect(c.state, c.port, c.ident, @database)
        Thinning.thin(conn, "base_pilot", DateTime.utc_now(), fn _ -> false end)
      end)

    wait(fn -> map_size(contents(c)) < 150 end)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}

    # Nothing of it goes on without the process, and no half of a version is there.
    wait(fn ->
      [[n]] =
        q!(c.conn, "SELECT count(*) FROM pg_stat_activity WHERE datname=$1 AND state<>'idle'", [
          @database
        ])

      n == 1
    end)

    middle = contents(c)
    assert map_size(middle) > 60
    assert middle == Map.take(before, Map.keys(middle))

    used =
      q!(
        c.conn,
        "SELECT DISTINCT upload_id FROM perimetr_drive.versions WHERE upload_id IS NOT NULL"
      )

    assert Enum.sort(uploads(c)) == used |> List.flatten() |> Enum.sort()

    later(c)
    {n, _} = thin(c)
    assert n == map_size(middle) - 60
    for id <- files, do: assert(left(c, id) == [1, 6])
    assert uploads(c) == []
  end

  test "versions from before the update get their time from the log of the editor", c do
    id = file(c, "old", for(n <- 1..7, do: {nil, "#{n}"}))

    note = fn event, version, time ->
      q!(
        c.conn,
        "INSERT INTO base_pilot.audit(utc,actor,event,target) VALUES ($1,7,$2,$3)",
        [DateTime.to_iso8601(time), event, version]
      )
    end

    for n <- 2..5, do: note.("drive.edit.w.#{id}", n, at(6, 9, n))
    # Written twice, so nobody knows which one it was. And the log of another file.
    for m <- 1..2, do: note.("drive.edit.w.#{id}", 6, at(6, 9, 10 + m))
    note.("drive.edit.w.#{Files.random(16)}", 7, at(6, 9, 20))
    # A person has opened version 3 in the editor, and may still go back to it.
    note.("drive.docs.opened.w.#{id}", 2, at(6, 9, 2))
    note.("drive.docs.opened.w.#{id}", 3, at(6, 9, 3))

    night(c)
    assert {2, _} = thin(c)
    assert left(c, id) == [1, 3, 5, 6, 7]
    sql = "SELECT version FROM perimetr_drive.versions WHERE created IS NULL ORDER BY 1"
    assert q!(c.conn, sql) == [[1], [6], [7]]
  end

  test "the first night removes nothing, and no clock makes something old that is new", c do
    # As with a clock that was behind when somebody wrote a new file.
    wrong = for n <- 1..4, do: {at(900, 10, n), "#{n}"}
    one = file(c, "one", wrong)
    assert thin(c) == {0, 0}
    # Once more on the same day.
    assert thin(c) == {0, 0}
    later(c)
    two = file(c, "two", wrong)
    assert {2, _} = thin(c)
    assert {left(c, one), left(c, two)} == {[1, 4], [1, 2, 3, 4]}
    later(c)
    assert {2, _} = thin(c)
    assert left(c, two) == [1, 4]

    # The count of another computer says nothing here.
    three = file(c, "three", wrong)
    later(c)
    q!(c.conn, "UPDATE perimetr_thinning.night SET cluster=cluster+1, last='4000000000'")
    assert thin(c) == {0, 0}
    assert left(c, three) == [1, 2, 3, 4]
  end

  test "a server from a copy begins anew: its first night removes nothing either", c do
    cfg = settings(c)
    id = file(c, "a", for(n <- 1..4, do: {at(4, 10, n), "#{n}"}))
    night(c)
    capture_io(fn -> Backup.scheduled(Map.put(cfg, :asked, true)) end)
    [copy] = Backup.list(cfg.copies)
    # Here the night goes on as before.
    assert {2, _} = thin(c)

    home = Path.join(c.top, "home-" <> Files.random(4))
    Files.mkdir!(home)
    on_exit(fn -> File.rm_rf!(home) end)
    state = Path.join(home, "state")
    :ok = Backup.restore(Path.join(cfg.copies, copy), state, c.package)
    {:ok, port} = Postgres.start(state, c.ident)

    try do
      {:ok, conn} = Postgres.connect(state, port, c.ident, @database)
      restored = %{c | conn: conn}
      # Maybe it was restored for these very versions.
      assert thin(restored) == {0, 0}
      assert left(restored, id) == [1, 2, 3, 4]
      assert thin(restored) == {0, 0}
      later(restored)
      assert {2, _} = thin(restored)
      assert left(restored, id) == [1, 4]
      GenServer.stop(conn)
    after
      Postgres.stop(state, port, c.ident)
    end
  end

  ## When

  # The installation itself, with copies of its own for every test.
  defp settings(c) do
    copies = Path.join(c.top, "copies-" <> Files.random(4))
    Files.mkdir!(copies)
    on_exit(fn -> File.rm_rf!(copies) end)
    cfg = %{home: c.top, copies: copies, keep: 3}
    Files.atomic!(Path.join(c.top, "config.json"), Jason.encode!(cfg))
    cfg
  end

  defp service(c) do
    opts = [home: c.top, meta: %{"cluster" => c.ident}, thin_look: 50]
    start_supervised!({Thinning, opts})
  end

  test "it begins only after the copy of the night, and says in one line what it did", c do
    cfg = settings(c)
    id = file(c, "Тайна.txt", for(n <- 1..4, do: {at(4, 10, n), "#{n}"}))

    log =
      capture_log(fn ->
        service(c)
        # Without a copy.
        Process.sleep(300)
        assert left(c, id) == [1, 2, 3, 4]
        night(c)
        # One that somebody asks for in between is none of the night.
        capture_io(fn -> assert Backup.scheduled(Map.put(cfg, :asked, true)) == :ok end)
        Process.sleep(300)
        assert left(c, id) == [1, 2, 3, 4]
        capture_io(fn -> assert Backup.scheduled(cfg) == :ok end)
        wait(fn -> left(c, id) == [1, 4] end)
        Process.sleep(200)
      end)

    assert [_] = Regex.scan(~r/Old versions: 2 removed, 2 bytes/, log)
    assert [_] = Regex.scan(~r/Old versions/, log)
    for secret <- ["Тайна", id], do: refute(log =~ secret)
    refute File.exists?(Path.join(c.top, "copied.json"))
  end

  test "a copy that fails removes nothing", c do
    cfg = settings(c)
    id = file(c, "a", for(n <- 1..4, do: {at(4, 10, n), "#{n}"}))
    night(c)
    service(c)
    blocked = %{cfg | copies: Path.join(c.top, "missing")}
    capture_io(fn -> catch_error(Backup.scheduled(blocked)) end)
    Process.sleep(300)
    assert left(c, id) == [1, 2, 3, 4]
  end

  test "an old word, one without its copy, and a restored server remove nothing", c do
    cfg = settings(c)
    id = file(c, "a", for(n <- 1..4, do: {at(4, 10, n), "#{n}"}))

    tag = fn hours ->
      DateTime.utc_now()
      |> DateTime.add(-hours, :hour)
      |> Calendar.strftime("%Y%m%dT%H%M%SZ-#{Files.random(4)}")
    end

    tell = fn name, there ->
      if there, do: Files.mkdir!(Path.join(cfg.copies, name))
      Thinning.copied(c.top, name)
      wait(fn -> not File.exists?(Path.join(c.top, "copied.json")) end)
      Process.sleep(200)
    end

    night(c)

    log =
      capture_log(fn ->
        service(c)
        tell.(tag.(13), true)
        # From a clock that was ahead.
        tell.(tag.(-2), true)
        tell.(tag.(1), false)
        tell.("../" <> tag.(1), false)

        for name <- ~w(setup.code RESTORE) do
          path = Path.join(c.state, "data/" <> name)
          File.write!(path, "x")
          tell.(tag.(1), true)
          File.rm!(path)
        end

        # A record of unpublished edits that cannot be read may belong to any file.
        path = Path.join(c.state, "pending-docs/#{String.duplicate("c", 32)}.pending")
        File.write!(path, "damaged")
        tell.(tag.(1), true)
        File.rm!(path)
      end)

    assert left(c, id) == [1, 2, 3, 4]
    assert length(Regex.scan(~r/nothing removed/, log)) == 7
  end

  defp wait(done, left \\ 1_000) do
    cond do
      done.() -> :ok
      left == 0 -> flunk("nothing happened in time")
      true -> Process.sleep(10) && wait(done, left - 1)
    end
  end
end
