defmodule PerimetrCloud.CarryTest do
  # Real private PostgreSQL and real pg_dump, on Linux and on Windows.
  use ExUnit.Case, async: true
  alias PerimetrCloud.{Carry, Files, Postgres, Refused}

  @moduletag timeout: 400_000
  @database "perimetr_base_qa"
  @root String.duplicate("a", 32)
  @small String.duplicate("b", 32)
  @large String.duplicate("c", 32)
  @mb 1_048_576

  setup do
    package = "PERIMETR_TEST_PACKAGE" |> System.fetch_env!() |> Path.expand()
    top = System.tmp_dir!() |> Path.join("carry-" <> Files.random(4)) |> Path.expand()
    Files.mkdir!(top)
    on_exit(fn -> File.rm_rf!(top) end)
    place = Path.join(top, "place")
    File.mkdir!(place)
    c = %{top: top, package: package, place: place, key: :crypto.strong_rand_bytes(32)}
    Map.put(c, :state, installation(c, "one"))
  end

  defp installation(c, name) do
    state = Path.join(c.top, name)

    Postgres.create!(state, c.package, fn part, ident ->
      for name <- ~w(ca.crt ca.key server.crt server.key docs-recovery.key),
          do: Files.atomic!(Path.join(part, name), "synthetic " <> name)

      Files.mkdir!(Path.join(part, "pending-docs"))
      Files.atomic!(Path.join(part, "pending-docs/edit.pending"), "unpublished edit")
      File.rm!(Path.join(part, "data/setup.code"))

      meta = %{
        root: state,
        cluster: ident,
        target: PerimetrCloud.System.target(),
        host: "192.168.1.9",
        clients: "192.168.1.0/24",
        port: 8443,
        fixed: true,
        revision: String.duplicate("a", 40)
      }

      Files.atomic!(Path.join(part, "installation.json"), Jason.encode!(meta))
    end)

    sql(state, fn q ->
      q.(
        "INSERT INTO perimetr_drive.nodes(workspace_id,id,root_id,owner_id,name,name_key,content_key) VALUES ('w',$1,$1,'o','Общая','общая','k')",
        [@root]
      )

      for {id, name} <- [{@small, "Договор.docx"}, {@large, "План.pdf"}],
          do:
            q.(
              "INSERT INTO perimetr_drive.nodes(workspace_id,id,root_id,parent_id,name,name_key,content_key,head) VALUES ('w',$1,$2,$2,$3,$3,'k',1)",
              [id, @root, name]
            )

      version(q, 1, "first secret text")
      upload(q, "sealed", [String.duplicate("x", @mb), "tail"], true)
      upload(q, "waiting", [String.duplicate("y", @mb)], false)

      q.(
        "INSERT INTO perimetr_drive.versions(workspace_id,file_id,version,upload_id,object_size) VALUES ('w',$1,1,'sealed',$2)",
        [@large, @mb + 4]
      )
    end)

    state
  end

  defp version(q, n, text) do
    q.(
      "INSERT INTO perimetr_drive.versions(workspace_id,file_id,version,payload) VALUES ('w',$1,$2,$3)",
      [@small, n, text]
    )
  end

  defp upload(q, id, parts, published) do
    size = parts |> Enum.map(&byte_size/1) |> Enum.sum()

    q.(
      "INSERT INTO perimetr_drive.uploads(workspace_id,id,account_id,anchor,target,total,received,published) VALUES ('w',$1,'o',$2,'t',$3,$4,$5)",
      [id, @root, if(published, do: size, else: size + 9), size, published]
    )

    for {part, i} <- Enum.with_index(parts),
        do:
          q.(
            "INSERT INTO perimetr_drive.chunks(workspace_id,upload_id,start_byte,payload,digest) VALUES ('w',$1,$2,$3,$4)",
            [id, i * @mb, part, :crypto.hash(:sha256, part)]
          )
  end

  defp sql(state, work) do
    ident = Files.read!(Path.join(state, "cluster"))
    {:ok, port} = Postgres.start(state, ident)

    try do
      {:ok, conn} = Postgres.connect(state, port, ident, @database)
      result = work.(fn text, params -> Postgrex.query!(conn, text, params).rows end)
      GenServer.stop(conn)
      result
    after
      Postgres.stop(state, port, ident)
    end
  end

  defp documents(state) do
    sql(state, fn q ->
      {q.(
         "SELECT file_id,version,md5(payload),upload_id,object_size,size,created FROM perimetr_drive.versions ORDER BY 1,2",
         []
       ),
       q.(
         "SELECT c.upload_id,start_byte,md5(payload),digest FROM perimetr_drive.chunks c JOIN perimetr_drive.uploads u ON u.id=c.upload_id WHERE published ORDER BY 1,2",
         []
       ), q.("SELECT id,name,head,modified FROM perimetr_drive.nodes ORDER BY 1", [])}
    end)
  end

  defp packs(c), do: c.place |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "pack-"))
  defp export(c, state, opts \\ []), do: Carry.export(state, c.package, c.place, c.key, opts)

  defp import!(c, name, opts \\ []) do
    state = Path.join(c.top, name)
    opts = Keyword.put_new(opts, :revision, String.duplicate("b", 40))
    Carry.import!(c.place, c.key, state, c.package, opts)
    state
  end

  test "all data moves to the other system, and only new documents are written again", c do
    assert Carry.latest(c.place, c.key) == nil
    assert {:ok, %{"number" => 1, "finished" => false}} = export(c, c.state)
    [first] = packs(c)

    # Nothing new: no document is written a second time.
    assert {:ok, %{"number" => 2}} = export(c, c.state)
    assert packs(c) == [first]

    sql(c.state, &version(&1, 2, "second secret text"))
    assert {:ok, %{"number" => 3, "finished" => true}} = export(c, c.state, finished: true)
    assert [second] = packs(c) -- [first]
    assert File.stat!(Path.join(c.place, second)).size < 1000

    for name <- File.ls!(c.place), data = File.read!(Path.join(c.place, name)) do
      for text <- ["secret text", "synthetic", "unpublished edit", "PGDMP"],
          do: refute(data =~ text)
    end

    # Two states are kept, the older one with its database goes.
    assert length(Enum.filter(File.ls!(c.place), &String.starts_with?(&1, "carry-"))) == 2
    assert length(Enum.filter(File.ls!(c.place), &String.starts_with?(&1, "base-"))) == 2

    two = import!(c, "two")
    assert documents(two) == documents(c.state)

    for name <-
          ~w(ca.crt ca.key server.crt server.key docs-recovery.key pending-docs/edit.pending),
        do: assert(File.read!(Path.join(two, name)) == File.read!(Path.join(c.state, name)))

    meta = two |> Path.join("installation.json") |> File.read!() |> Jason.decode!()
    ident = File.read!(Path.join(two, "cluster"))
    revision = String.duplicate("b", 40)

    assert %{
             "root" => ^two,
             "cluster" => ^ident,
             "host" => "192.168.1.9",
             "port" => 8443,
             "revision" => ^revision
           } = meta

    refute ident == File.read!(Path.join(c.state, "cluster"))
    refute File.exists?(Path.join(two, "data/setup.code"))
    refute File.exists?(Path.join(two, "data/RESTORE"))
    # An upload that was not complete starts again; its pieces were not carried.
    assert sql(two, & &1.("SELECT id FROM perimetr_drive.uploads", [])) == [["sealed"]]
    assert Enum.sort(File.ls!(c.top)) == ["one", "place", "two"]

    # The other system continues, and from then on the first one is behind.
    sql(two, &version(&1, 3, "third secret text"))
    before = packs(c)
    assert {:ok, %{"number" => 4}} = export(c, two)
    assert length(packs(c) -- before) == 1
    assert_raise Refused, ~r/newer data/, fn -> export(c, c.state) end
  end

  test "old versions that are removed after an export do not come back with it", c do
    sql(c.state, fn q ->
      for n <- 2..4, do: version(q, n, "text #{n}")
      q.("UPDATE perimetr_drive.versions SET created=clock_timestamp() WHERE version=3", [])

      for id <- ~w(second third),
          do: upload(q, id, [String.duplicate("z", @mb), "nine more"], true)

      for {id, n} <- [{"second", 2}, {"third", 3}, {"third", 4}],
          do:
            q.(
              "INSERT INTO perimetr_drive.versions(workspace_id,file_id,version,upload_id,object_size) VALUES ('w',$1,$2,$3,$4)",
              [@large, n, id, @mb + 9]
            )
    end)

    {:ok, _} = export(c, c.state)
    [first] = packs(c)

    # As `PerimetrCloud.Thinning` does it.
    sql(c.state, fn q ->
      q.("CREATE SCHEMA perimetr_thinning", [])
      q.("CREATE TABLE perimetr_thinning.night (cluster bigint, at timestamptz, last text)", [])
      q.("DELETE FROM perimetr_drive.versions WHERE version IN (2,3)", [])
      q.("DELETE FROM perimetr_drive.uploads WHERE id='second'", [])
    end)

    {:ok, _} = export(c, c.state)
    assert [second] = packs(c) -- [first]
    assert File.stat!(Path.join(c.place, second)).size < 1000
    {:ok, _} = export(c, c.state, finished: true)
    assert Enum.sort(packs(c)) == Enum.sort([first, second])

    two = import!(c, "two")
    assert documents(two) == documents(c.state)
    assert {[_, _, _, _], _, _} = documents(two)

    # And the other way round.
    sql(two, fn q ->
      version(q, 5, "text 5")
      q.("DELETE FROM perimetr_drive.versions WHERE version=4 AND file_id=$1", [@small])
    end)

    {:ok, _} = export(c, two, finished: true)
    assert documents(import!(c, "three")) == documents(two)
  end

  test "an export and a start wait for no clean-up of a table, so nobody waits for them", c do
    # A database that was made before versions had a time still gets it.
    sql(c.state, & &1.("ALTER TABLE perimetr_drive.versions DROP COLUMN created", []))
    {:ok, _} = export(c, c.state)
    assert {[[_, _, _, _, _, _, nil], _], _, _} = documents(c.state)
    ident = Files.read!(Path.join(c.state, "cluster"))
    {:ok, port} = Postgres.start(c.state, ident)

    try do
      # The lock of VACUUM. Whoever asks for a stronger one waits for its end, and behind them
      # everybody who opens or saves a file.
      {:ok, conn} = Postgres.connect(c.state, port, ident, @database)
      Postgrex.query!(conn, "BEGIN", [])

      for table <- ~w(drive.nodes drive.versions drive.uploads drive.chunks carry.mark carry.sent),
          do:
            Postgrex.query!(
              conn,
              "LOCK TABLE perimetr_#{table} IN SHARE UPDATE EXCLUSIVE MODE",
              []
            )

      work =
        Task.async(fn -> {export(c, c.state), Postgres.permit!(c.state, port, ident)} end)

      result = Task.yield(work, 60_000)
      GenServer.stop(conn)
      assert {:ok, {{:ok, %{"number" => 2}}, :ok}} = result
    after
      Postgres.stop(c.state, port, ident)
    end
  end

  test "the words for the search stay behind: the new computer reads the documents itself", c do
    sql(c.state, fn q ->
      q.("CREATE SCHEMA base_pilot_search", [])
      q.("CREATE TABLE base_pilot_search.texts (body text, words tsvector)", [])
      q.("CREATE INDEX texts_by_word ON base_pilot_search.texts USING gin (words)", [])

      q.("INSERT INTO base_pilot_search.texts VALUES ('secret words', 'secret')", [])
    end)

    assert {:ok, _} = export(c, c.state, finished: true)
    state = import!(c, "other")
    assert sql(state, & &1.("SELECT count(*) FROM base_pilot_search.texts", [])) == [[0]]
    assert documents(state) == documents(c.state)
  end

  test "the rights of people from outside come along, and the service can go on with them", c do
    sql(c.state, fn q ->
      q.("SET ROLE #{@database}", [])
      q.("CREATE SCHEMA #{PerimetrDrive.Guests.schema()}", [])
      for part <- String.split(PerimetrDrive.Guests.ddl(), ";"), do: q.(part, [])

      q.("INSERT INTO perimetr_drive_guests.rights VALUES ('w', '7', $1, 'read')", [@small])
    end)

    assert {:ok, _} = export(c, c.state, finished: true)

    sql(import!(c, "other"), fn q ->
      q.("SET ROLE #{@database}", [])
      rights = "SELECT * FROM perimetr_drive_guests.rights"
      assert q.(rights, []) == [["w", "7", @small, "read"]]
      q.("DELETE FROM perimetr_drive_guests.rights", [])
      assert q.(rights, []) == []
    end)
  end

  test "without the mark of a clean stop the data is taken only on request", c do
    {:ok, _} = export(c, c.state)
    assert_raise Refused, ~r/not finished/, fn -> import!(c, "two") end
    refute File.exists?(Path.join(c.top, "two"))

    two = import!(c, "two", unfinished: true)
    # Rights withdrawn after the last export must not come back silently.
    assert File.exists?(Path.join(two, "data/RESTORE"))
    assert File.exists?(Path.join(two, "data/setup.code"))
    assert PerimetrCloud.Runtime.existing!(two, String.duplicate("b", 40))["root"] == two
  end

  test "a wrong key, a damaged and a missing file are refused and leave nothing", c do
    {:ok, _} = export(c, c.state, finished: true)
    assert_raise Refused, fn -> import!(%{c | key: :crypto.strong_rand_bytes(32)}, "two") end

    [pack] = packs(c)
    path = Path.join(c.place, pack)
    good = File.read!(path)
    <<head::binary-size(200), byte, rest::binary>> = good

    for bad <- [
          <<head::binary, Bitwise.bxor(byte, 1), rest::binary>>,
          binary_part(good, 0, byte_size(good) - 32),
          good <> "x"
        ] do
      File.write!(path, bad)
      assert_raise Refused, fn -> import!(c, "two") end
    end

    File.rm!(path)
    assert_raise Refused, fn -> import!(c, "two") end
    assert_raise Refused, fn -> export(c, c.state) end
    assert Enum.sort(File.ls!(c.top)) == ["one", "place"]

    File.write!(path, good)
    assert documents(import!(c, "two")) == documents(c.state)
  end

  test "an export cut off before its last step is repeated without a loss", c do
    {:ok, _} = export(c, c.state)
    [mark] = sql(c.state, & &1.("SELECT series,number,digest FROM perimetr_carry.mark", []))
    sql(c.state, &version(&1, 2, "second"))
    {:ok, _} = export(c, c.state)

    # As after a power cut: the files are complete, the database does not know it.
    sql(c.state, fn q ->
      q.("DELETE FROM perimetr_carry.sent WHERE number = 2", [])
      q.("UPDATE perimetr_carry.mark SET series=$1, number=$2, digest=$3", mark)
    end)

    assert {:ok, %{"number" => 3}} = export(c, c.state, finished: true)
    assert documents(import!(c, "two")) == documents(c.state)
  end

  test "a place of another installation is refused, an empty one gets everything", c do
    {:ok, _} = export(c, c.state)
    other = installation(c, "other")
    assert_raise Refused, fn -> export(c, other) end

    place = Path.join(c.top, "new-place")
    File.mkdir!(place)
    {:ok, %{"number" => 1}} = export(%{c | place: place}, c.state, finished: true)
    assert documents(import!(%{c | place: place}, "two")) == documents(c.state)
  end

  test "an earlier release refuses our data in plain words, and we take what it wrote", c do
    {:ok, %{"format" => 2}} = export(c, c.state, finished: true)
    [name] = Enum.filter(File.ls!(c.place), &String.starts_with?(&1, "carry-"))
    parts = Carry.Sealed.read!(c.place, name, c.key, [], &[&2, &1]) |> elem(0)
    manifest = parts |> IO.iodata_to_binary() |> Jason.decode!()

    as = fn format ->
      File.rm!(Path.join(c.place, name))
      Carry.Sealed.write!(c.place, name, c.key, [Jason.encode!(%{manifest | "format" => format})])
    end

    as.(3)
    assert_raise Refused, ~r/needs another version of the server/, fn -> import!(c, "two") end
    as.(1)
    assert documents(import!(c, "two")) == documents(c.state)
    assert {:ok, %{"format" => 2, "number" => 2}} = export(c, Path.join(c.top, "two"))
  end
end
