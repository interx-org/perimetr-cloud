defmodule PerimetrCloud.PostgresTest do
  use ExUnit.Case, async: true
  alias PerimetrCloud.{Files, Postgres, Refused}

  # Its counterpart is windows_postgres_test.exs.
  @moduletag :unix
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    %{dir: Path.expand(dir)}
  end

  describe "a lock left by a power cut" do
    setup %{dir: dir} do
      File.mkdir!(Path.join(dir, "db"))
      File.chmod!(Path.join(dir, "db"), 0o700)
      %{data: Path.join(dir, "db")}
    end

    test "is left to PostgreSQL when its process is gone", %{data: data, dir: dir} do
      path = lock(data, dead())
      assert Postgres.check_start_lock!(data) == :ok
      assert File.exists?(path)
      assert Postgres.running_port(dir) == nil
    end

    test "is removed when its number now belongs to another program", %{data: data, dir: dir} do
      path = lock(data, System.pid())
      assert Postgres.running_port(dir) == nil
      assert Postgres.check_start_lock!(data) == :ok
      refute File.exists?(path)
    end

    test "is removed when its number now belongs to another user", %{data: data, dir: dir} do
      path = lock(data, foreigner())
      assert Postgres.running_port(dir) == nil
      assert Postgres.check_start_lock!(data) == :ok
      refute File.exists?(path)
    end

    test "protects a live database and a surviving worker", %{data: data, dir: dir} do
      pid = sleeper(data)

      for owner <- [pid, System.pid()] do
        path = lock(data, owner)
        assert_raise Refused, fn -> Postgres.check_start_lock!(data) end
        assert File.exists?(path)
        assert Postgres.running_port(dir) == 40000
      end
    end

    test "stops the start when it is not understood", %{data: data} do
      for {line, value} <- [
            {0, "-1"},
            {0, "0"},
            {0, "1"},
            {0, "bad"},
            {0, "99999999999999999"},
            {1, "/tmp/other"},
            {3, "bad"},
            {5, "*"},
            {7, "starting"}
          ] do
        path = lock(data, dead(), &List.replace_at(&1, line, value))
        assert_raise Refused, fn -> Postgres.check_start_lock!(data) end
        assert File.exists?(path)
      end
    end
  end

  test "reserved ports are never chosen" do
    assert Postgres.free_port() in 1024..65535
    refute Postgres.free_port() in [5432, 47631]
  end

  describe "a private cluster" do
    @describetag timeout: 180_000

    test "is created, verified, protected and stopped", %{dir: dir} do
      package = package!()
      state = Path.join(dir, "state")
      ident = Postgres.create!(state, package)
      assert ident =~ ~r/\A[1-9][0-9]+\z/
      assert Postgres.dbid(Path.join(state, "db")) == ident
      assert_raise Refused, fn -> Postgres.create!(state, package) end
      refute File.exists?(Path.join(state, "init-password"))
      for name <- ~w(db pg data), do: Files.private!(Path.join(state, name))

      {:ok, port} = Postgres.start(state, ident)
      on_exit(fn -> stop_quietly(state, ident) end)
      assert Postgres.running_port(state) == port
      assert listeners(port) == ["127.0.0.1"]
      assert_raise Refused, fn -> Postgres.start(state, ident) end

      {:ok, conn} = Postgres.connect(state, port, ident)

      %{rows: [[user, data]]} =
        Postgrex.query!(conn, "SELECT current_user::text, current_setting('data_directory')")

      assert user == "perimetr_owner"
      assert data == Path.join(state, "db")

      %{rows: [[flags]]} =
        Postgrex.query!(conn, """
        SELECT rolsuper::text || rolcreatedb::text || rolcreaterole::text
        FROM pg_roles WHERE rolname = 'perimetr_base_qa'
        """)

      assert flags == "falsefalsefalse"

      # On macOS an ordinary fsync leaves the data in the cache of the disk.
      if :os.type() == {:unix, :darwin} do
        assert Postgrex.query!(conn, "SHOW wal_sync_method").rows == [["fsync_writethrough"]]
      end

      GenServer.stop(conn)

      # Rights of the application role on the document store.
      {:ok, conn} = Postgres.connect(state, port, ident, "perimetr_base_qa")

      %{rows: [[update, create, insert]]} =
        Postgrex.query!(conn, """
        SELECT has_table_privilege('perimetr_base_qa','perimetr_drive.versions','UPDATE,DELETE'),
               has_schema_privilege('perimetr_base_qa','perimetr_drive','CREATE'),
               has_table_privilege('perimetr_base_qa','perimetr_drive.versions','INSERT')
        """)

      assert {update, create, insert} == {false, false, true}

      # An installation of an earlier release: it could not give a folder to a colleague.
      role = "SELECT has_column_privilege('perimetr_base_qa','perimetr_drive.nodes',$1,'UPDATE')"
      allowed? = fn column -> Postgrex.query!(conn, role, [column]).rows == [[true]] end

      Postgrex.query!(
        conn,
        "REVOKE UPDATE(owner_id) ON perimetr_drive.nodes FROM perimetr_base_qa"
      )

      refute allowed?.("owner_id")

      for _ <- 1..2 do
        assert Postgres.permit!(state, port, ident) == :ok
        assert allowed?.("owner_id")
      end

      for column <- ~w(id root_id workspace_id), do: refute(allowed?.(column))
      GenServer.stop(conn)

      # Another cluster identity, another port and a foreign listener are refused.
      assert_raise Refused, fn -> Postgres.connect(state, port, "1234567890123456789") end
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, foreign} = :inet.port(socket)
      assert_raise Refused, fn -> Postgres.connect(state, foreign, ident) end

      assert Postgres.stop(state, port, ident) == :ok
      assert Postgres.running_port(state) == nil
      assert_raise Refused, fn -> Postgres.connect(state, port, ident) end

      # A lock that names a foreign listener does not lead the password there.
      lock(Path.join(state, "db"), System.pid(), &List.replace_at(&1, 3, "#{foreign}"))
      assert_raise Refused, fn -> Postgres.connect(state, foreign, ident) end
      assert :gen_tcp.accept(socket, 0) == {:error, :timeout}
    end

    test "gets the programs of the running package", %{dir: dir} do
      package = package!()
      part = Path.join(dir, "part")
      Files.mkdir!(part)
      assert Postgres.install!(package, part) == :ok
      marker = File.stat!(Path.join(part, "pg"))
      assert Postgres.install!(package, part) == :ok
      assert File.stat!(Path.join(part, "pg")).inode == marker.inode

      # Another build, or programs without a mark from the previous generation.
      File.rm!(Path.join(part, "pg/.package"))
      File.write!(Path.join(part, "pg/old"), "")
      assert Postgres.install!(package, part) == :ok
      refute File.exists?(Path.join(part, "pg/old"))
      assert File.ls!(part) == ["pg"]
    end

    test "leaves nothing behind when it cannot be created", %{dir: dir} do
      File.mkdir!(Path.join(dir, "empty"))

      assert_raise Refused, fn ->
        Postgres.create!(Path.join(dir, "state"), Path.join(dir, "empty"))
      end

      assert File.ls!(dir) == ["empty"]
    end

    @tag :mac
    test "stops an orphaned postmaster on macOS only when no other BEAM of that home runs", %{
      dir: dir
    } do
      home = Path.join(dir, "home")
      Files.mkdir!(home)
      state = Path.join(home, "state")
      ident = Postgres.create!(state, package!())
      {:ok, port} = Postgres.start(state, ident)
      on_exit(fn -> stop_quietly(state, ident) end)

      [beam] = Path.wildcard("#{:code.root_dir()}/erts-*/bin/beam.smp")
      erl = Path.join(to_string(:code.root_dir()), "bin/erl")

      sibling =
        Port.open({:spawn_executable, erl}, [
          :binary,
          args: ["-noshell", "-eval", "io:format(\"~s~n\", [os:getpid()]), timer:sleep(30000)."]
        ])

      assert_receive {^sibling, {:data, line}}, 10_000
      other = String.trim(line)

      on_exit(fn ->
        System.cmd("/bin/kill", ["-9", other], stderr_to_stdout: true)
      end)

      assert Postgres.stop_orphan(home, [beam]) == :ok
      assert Postgres.running_port(state) == port

      System.cmd("/bin/kill", ["-9", other], stderr_to_stdout: true)
      Process.sleep(100)

      assert Postgres.stop_orphan(home, [beam]) == :ok
      assert Postgres.running_port(state) == nil
    end
  end

  defp package! do
    System.get_env("PERIMETR_TEST_PACKAGE") ||
      flunk("PERIMETR_TEST_PACKAGE: a folder with the unpacked postgres/")
  end

  defp stop_quietly(state, ident) do
    if port = Postgres.running_port(state), do: Postgres.stop(state, port, ident)
  end

  defp lock(data, pid, change \\ & &1) do
    path = Path.join(data, "postmaster.pid")
    lines = ["#{pid}", data, "1700000000", "40000", "", "127.0.0.1", "  1 2", "ready   "]
    File.write!(path, Enum.join(change.(lines), "\n") <> "\n")
    path
  end

  # A process of the administrator, but not the first one.
  defp foreigner do
    {out, 0} = System.cmd("ps", ~w(-A -o pid= -o uid=))

    Enum.find_value(String.split(out, "\n"), fn line ->
      case String.split(line) do
        [pid, "0"] when pid not in ["0", "1"] -> pid
        _ -> nil
      end
    end)
  end

  defp dead do
    {pid, 0} = System.cmd("/bin/sh", ["-c", "echo $$"])
    String.trim(pid)
  end

  defp sleeper(dir) do
    port = Port.open({:spawn_executable, "/bin/sleep"}, args: ["30"], cd: dir)
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("/bin/kill", ["-9", "#{pid}"], stderr_to_stdout: true) end)
    Process.sleep(200)
    pid
  end

  defp listeners(port), do: listeners(:os.type(), port)

  defp listeners({:unix, :darwin}, port) do
    {out, 0} = System.cmd("/usr/sbin/lsof", ~w(-w -nP -iTCP:#{port} -sTCP:LISTEN -Fn))

    for "n" <> address <- String.split(out, "\n"),
        do: String.replace_suffix(address, ":#{port}", "")
  end

  defp listeners(_, port) do
    wanted = port |> Integer.to_string(16) |> String.pad_leading(4, "0")

    for line <- "/proc/net/tcp" |> File.read!() |> String.split("\n"),
        [_, local, _, "0A" | _] <- [String.split(line)],
        [address, ^wanted] <- [String.split(local, ":")],
        do: if(address == "0100007F", do: "127.0.0.1", else: address)
  end
end
