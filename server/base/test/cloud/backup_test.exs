defmodule PerimetrCloud.BackupTest do
  # Every case runs against a real private PostgreSQL, never a mock.
  use ExUnit.Case, async: true
  import Bitwise
  import ExUnit.CaptureIO
  alias PerimetrCloud.{Backup, Files, Postgres, Refused}

  @moduletag timeout: 300_000
  @database "perimetr_base_qa"
  @edit String.duplicate("c", 32) <> ".pending"

  setup_all do
    package =
      System.get_env("PERIMETR_TEST_PACKAGE") ||
        flunk("PERIMETR_TEST_PACKAGE: a folder with the unpacked postgres/")

    # Windows gives both paths with backslashes.
    package = Path.expand(package)
    top = System.tmp_dir!() |> Path.join("b" <> Files.random(4)) |> Path.expand()
    Files.mkdir!(top)
    on_exit(fn -> File.rm_rf!(top) end)
    state = Path.join(top, "state")

    ident =
      Postgres.create!(state, package, fn part, ident ->
        for name <- ~w(ca.crt server.crt server.key),
            do: Files.atomic!(Path.join(part, name), "synthetic " <> name)

        Files.atomic!(Path.join(part, "docs-recovery.key"), String.duplicate("k", 32))
        Files.mkdir!(Path.join(part, "pending-docs"))
        Files.atomic!(Path.join([part, "pending-docs", @edit]), "unpublished edit")
        File.rm!(Path.join(part, "data/setup.code"))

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

        Files.atomic!(Path.join(part, "installation.json"), Jason.encode!(meta))
      end)

    in_database(state, ident, fn conn ->
      sql!(
        conn,
        "CREATE TABLE t (id bigint PRIMARY KEY, body bytea NOT NULL, digest text NOT NULL)"
      )

      sql!(conn, """
      INSERT INTO t SELECT i, b, md5(b) FROM
        (SELECT i, decode(repeat(md5(i::text), 4096), 'hex') b FROM generate_series(1, 400) i) x
      """)
    end)

    %{top: top, state: state, ident: ident, package: package}
  end

  # Every test has copies of its own; the installation is shared, so tests run one by one.
  setup c do
    out = Path.join(c.top, "copies-" <> Files.random(4))
    Files.mkdir!(out)
    on_exit(fn -> File.rm_rf!(out) end)
    %{out: out}
  end

  defp sql!(conn, sql, params \\ []), do: Postgrex.query!(conn, sql, params, timeout: 60_000).rows

  defp in_database(state, ident, work) do
    {:ok, port} = Postgres.start(state, ident)

    try do
      {:ok, conn} = Postgres.connect(state, port, ident, @database)
      result = work.(conn)
      GenServer.stop(conn)
      result
    after
      Postgres.stop(state, port, ident)
    end
  end

  defp rows(state, ident) do
    [row] =
      in_database(state, ident, fn conn ->
        sql!(conn, "SELECT count(*), max(id), count(*) FILTER (WHERE md5(body) <> digest) FROM t")
      end)

    row
  end

  defp fresh(c, name) do
    path = Path.join(c.top, name <> "-" <> Files.random(4))
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  defp tree(top) do
    for name <- File.ls!(top), path = Path.join(top, name), info = File.lstat!(path) do
      if info.type == :directory, do: [{path, info} | tree(path)], else: [{path, info}]
    end
    |> List.flatten()
  end

  defp leftovers(c), do: Enum.filter(File.ls!(c.top), &String.starts_with?(&1, ".restore-"))

  test "a running database is copied while it is being written", c do
    {:ok, port} = Postgres.start(c.state, c.ident)
    {:ok, conn} = Postgres.connect(c.state, port, c.ident, @database)
    [[base]] = sql!(conn, "SELECT max(id) FROM t")
    done = :atomics.new(2, [])
    :atomics.put(done, 1, base)

    writer =
      Task.async(fn ->
        Stream.iterate(base + 1, &(&1 + 1))
        |> Enum.reduce_while(nil, fn i, _ ->
          sql!(conn, """
          INSERT INTO t SELECT #{i}, b, md5(b) FROM
            (SELECT decode(repeat(md5('#{i}'), 1024), 'hex') b) x
          """)

          :atomics.put(done, 1, i)
          if rem(i, 40) == 0, do: sql!(conn, "CHECKPOINT")
          if :atomics.get(done, 2) == 1, do: {:halt, :ok}, else: {:cont, nil}
        end)
      end)

    wait_until(fn -> :atomics.get(done, 1) > base + 20 end)
    before = :atomics.get(done, 1)
    {:ok, copy} = Backup.create(c.state, c.out)
    later = :atomics.get(done, 1)
    :atomics.put(done, 2, 1)
    assert Task.await(writer) == :ok
    assert later > before, "no write happened during the copy"
    # The temporary slot is gone and the original stays up.
    assert sql!(conn, "SELECT count(*) FROM pg_replication_slots") == [[0]]
    GenServer.stop(conn)
    assert Postgres.running_port(c.state) == port
    Postgres.stop(c.state, port, c.ident)

    new = fresh(c, "restored")
    assert Backup.restore(copy, new, c.package) == :ok
    [count, last, broken] = rows(new, c.ident)
    assert broken == 0
    assert count == last, "a hole means an inconsistent copy"
    assert last >= before
  end

  test "an unpublished edit is never lost between the folder and the database", c do
    {:ok, port} = Postgres.start(c.state, c.ident)
    {:ok, conn} = Postgres.connect(c.state, port, c.ident, @database)
    sql!(conn, "CREATE TABLE edits (name text PRIMARY KEY)")
    pending = &Path.join([c.state, "pending-docs", &1 <> ".pending"])
    for name <- ["published", "replaced"], do: Files.atomic!(pending.(name), "first")
    copied = &(Path.wildcard(Path.join(c.out, &1), match_dot: true) != [])

    service =
      Task.async(fn ->
        # The folder was read once, the database is being copied.
        wait_until(fn -> copied.(".partial-*/files/db/base") end)
        Files.atomic!(pending.("replaced"), "again")
        Files.atomic!(pending.("late"), "late")
        # The database is copied: this publication is not in it any more.
        wait_until(fn -> copied.(".partial-*/files/db/pg_wal/*") end)
        sql!(conn, "INSERT INTO edits VALUES ('published')")
        File.rm!(pending.("published"))
      end)

    {:ok, copy} = Backup.create(c.state, c.out)
    Task.await(service)
    for name <- ["replaced", "late"], do: File.rm!(pending.(name))
    sql!(conn, "DROP TABLE edits")
    GenServer.stop(conn)
    Postgres.stop(c.state, port, c.ident)

    new = fresh(c, "edits")
    assert Backup.restore(copy, new, c.package) == :ok
    kept = &File.read(Path.join([new, "pending-docs", &1 <> ".pending"]))
    assert kept.("published") == {:ok, "first"}
    assert kept.("replaced") == {:ok, "again"}
    assert kept.("late") == {:ok, "late"}
    assert in_database(new, c.ident, &sql!(&1, "SELECT name FROM edits")) == []
  end

  test "a stopped database and private files are copied and restored", c do
    {:ok, copy} = Backup.create(c.state, c.out)
    refute File.exists?(Path.join(c.state, "db/postmaster.pid"))
    new = fresh(c, "restored")
    assert Backup.restore(copy, new, c.package) == :ok
    assert rows(new, c.ident) == rows(c.state, c.ident)
    assert File.read!(Path.join(new, "docs-recovery.key")) == String.duplicate("k", 32)
    assert File.read!(Path.join([new, "pending-docs", @edit])) == "unpublished edit"

    for name <- ~w(installation.json provisioned),
        do: assert(Jason.decode!(File.read!(Path.join(new, name)))["root"] == new)

    # Base takes this as a restored installation: no old session, grant or device survives.
    assert %{restore: true} =
             PerimetrBase.DataFiles.prepare!(Path.join(new, "data"))

    assert File.read!(Path.join(new, "data/RESTORE")) == ""
    assert File.read!(Path.join(new, "data/setup.code")) =~ ~r/\A[0-9a-f]{64}\n\z/

    receipt = Jason.decode!(File.read!(Path.join(new, "restored.json")))
    manifest = Files.sha256(File.read!(Path.join(copy, "manifest.json")))
    assert receipt == %{"root" => new, "cluster" => c.ident, "manifest" => manifest}

    for {path, info} <- tree(new) ++ tree(c.out),
        not Files.windows?() and info.type != :symlink and
          not String.starts_with?(path, Path.join(new, "pg")),
        do: assert((info.mode &&& 0o77) == 0, path)

    for path <- [new, Path.join(new, "db"), Path.join(new, "data"), copy],
        do: assert(Files.private!(path) == :ok)
  end

  test "a damaged, missing or added file is refused before anything is created", c do
    {:ok, copy} = Backup.create(c.state, c.out)
    {:ok, manifest, _} = Backup.verify(copy)
    {name, _} = Enum.max_by(manifest["files"], fn {_, [size, _]} -> size end)
    target = Path.join([copy, "files", name])
    raw = File.read!(target)
    size = byte_size(raw) - 1
    <<head::binary-size(^size), last>> = raw

    refused = fn ->
      new = fresh(c, "bad")
      assert_raise Refused, fn -> Backup.verify(copy) end
      assert_raise Refused, fn -> Backup.restore(copy, new, c.package) end
      refute File.exists?(new)
      assert leftovers(c) == []
    end

    File.write!(target, [head, bxor(last, 1)])
    refused.()
    File.rm!(target)
    refused.()
    File.ln_s!("/etc/hostname", target)
    refused.()
    File.rm!(target)
    File.write!(target, raw)
    assert {:ok, _, _} = Backup.verify(copy)
    extra = Path.join(copy, "files/db/extra")
    File.write!(extra, "x")
    refused.()
    File.rm!(extra)
    assert {:ok, _, _} = Backup.verify(copy)
  end

  test "a manifest cannot lead outside the copy", c do
    {:ok, copy} = Backup.create(c.state, c.out)
    path = Path.join(copy, "manifest.json")
    good = Jason.decode!(File.read!(path))

    for change <- [
          &put_in(&1["files"]["../outside"], [0, "x"]),
          &put_in(&1["dirs"], ["../outside" | &1["dirs"]]),
          &put_in(&1["dirs"], ["/tmp/outside" | &1["dirs"]]),
          &put_in(&1["format"], 2),
          &put_in(&1["files"]["db/backup_label"], "x"),
          &Map.delete(&1, "cluster"),
          fn _ -> [] end
        ] do
      File.write!(path, Jason.encode!(change.(good)))
      assert_raise Refused, fn -> Backup.restore(copy, fresh(c, "bad"), c.package) end
    end
  end

  test "nothing is overwritten and another system is refused", c do
    {:ok, copy} = Backup.create(c.state, c.out)
    assert_raise Refused, fn -> Backup.restore(copy, c.state, c.package) end
    path = Path.join(copy, "manifest.json")
    own = Jason.encode!(PerimetrCloud.System.target())
    File.write!(path, String.replace(File.read!(path), own, ~s("another")))
    assert_raise Refused, ~r/system/, fn -> Backup.restore(copy, fresh(c, "w"), c.package) end

    assert_raise Refused, ~r/outside/, fn ->
      Backup.create(c.state, Path.join(c.state, "data"))
    end
  end

  test "an unknown state file stops the copy", c do
    odd = Path.join(c.state, "new-secret.key")
    File.write!(odd, "x")
    on_exit(fn -> File.rm(odd) end)
    assert_raise Refused, ~r/new-secret.key/, fn -> Backup.create(c.state, c.out) end
    assert File.ls!(c.out) == []
  end

  test "an unfinished setup or restore is not copied", c do
    for name <- ~w(setup.code RESTORE) do
      mark = Path.join([c.state, "data", name])
      File.write!(mark, "")

      try do
        assert_raise Refused, ~r/setup/, fn -> Backup.create(c.state, c.out) end
      after
        File.rm!(mark)
      end
    end
  end

  test "a copy that cannot be finished leaves nothing, also no running database", c do
    pending = Path.join(c.state, "pending-docs")
    link = Path.join(pending, "link.pending")
    File.ln_s!("/etc/hostname", link)
    on_exit(fn -> File.rm(link) end)
    assert_raise Refused, fn -> Backup.create(c.state, c.out) end
    File.rm!(link)
    link = Path.join(c.state, "db/link")
    File.ln_s!("/etc/hostname", link)
    on_exit(fn -> File.rm(link) end)
    assert_raise Refused, fn -> Backup.create(c.state, c.out) end
    assert File.ls!(c.out) == []
    assert Postgres.running_port(c.state) == nil
  end

  test "WAL lost during the copy means there is no copy", c do
    lost = fn _, _ -> ["0000000100000000000000FF"] end
    assert_raise Refused, ~r/WAL recycled/, fn -> Backup.create(c.state, c.out, lost) end
    assert File.ls!(c.out) == []
    assert Postgres.running_port(c.state) == nil
  end

  test "a WAL file with other contents than its name means there is no copy", c do
    name = "0000000100000000000000FE"
    path = Path.join([c.state, "db/pg_wal", name])
    on_exit(fn -> File.rm(path) end)

    reused = fn _, _ ->
      File.write!(path, :binary.copy(<<0>>, 16 * 1024 * 1024))
      [name]
    end

    assert_raise Refused, ~r/WAL recycled/, fn -> Backup.create(c.state, c.out, reused) end
    assert File.ls!(c.out) == []
  end

  # On Windows the job of the service ends everything together.
  @tag :unix
  test "a killed copy leaves no database running and no partial copy", c do
    # A program of its own, because the whole BEAM has to die.
    script = """
    Task.start(fn -> PerimetrCloud.Backup.create(#{inspect(c.state)}, #{inspect(c.out)}) end)
    Process.sleep(:infinity)
    """

    paths = Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)])

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: paths ++ ["-e", script]
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)

    wait_until(fn ->
      File.ls!(c.out) != [] and File.exists?(Path.join(c.state, "db/postmaster.pid"))
    end)

    System.cmd("kill", ["-KILL", "#{pid}"])
    lock = Path.join(c.state, "db/postmaster.pid")
    wait_until(fn -> File.ls!(c.out) == [] and not File.exists?(lock) end)
    assert Postgres.running_port(c.state) == nil
  end

  test "the nightly run keeps the newest copies and foreign folders", c do
    cfg = %{home: c.top, copies: c.out, keep: 3}

    for day <- 1..5, do: File.mkdir!(Path.join(c.out, "2026120#{day}T020000Z-0000000#{day}"))
    File.mkdir!(Path.join(c.out, "family photos"))
    # Left by a service that was killed; on Linux the guard removes it at once.
    cut = Path.join(c.out, ".partial-20261206T020000Z-00000006")
    if Files.windows?(), do: File.mkdir_p!(Path.join(cut, "files"))
    text = capture_io(fn -> assert Backup.scheduled(cfg) == :ok end)
    assert [_, made] = Regex.run(~r/Copy ready: (.+)\n/, text)

    assert Backup.list(c.out) == [
             "20261204T020000Z-00000004",
             "20261205T020000Z-00000005",
             Path.basename(made)
           ]

    assert "family photos" in File.ls!(c.out)
    refute File.exists?(cut)
  end

  defp wait_until(fun, left \\ 30_000) do
    cond do
      fun.() -> :ok
      left == 0 -> flunk("nothing happened in time")
      true -> Process.sleep(1) && wait_until(fun, left - 1)
    end
  end

  test "the WAL range crosses a log file boundary" do
    assert Backup.segments("0000000100000000000000FE", "000000010000000100000001") == [
             "0000000100000000000000FE",
             "0000000100000000000000FF",
             "000000010000000100000000",
             "000000010000000100000001"
           ]
  end

  test "a reversed range or another timeline is refused" do
    for {a, b} <- [
          {"000000010000000000000002", "000000010000000000000001"},
          {"000000010000000000000002", "000000020000000000000002"},
          {"x", "y"}
        ],
        do: assert_raise(Refused, fn -> Backup.segments(a, b) end)
  end
end
