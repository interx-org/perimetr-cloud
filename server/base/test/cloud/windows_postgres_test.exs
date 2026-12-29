defmodule PerimetrCloud.WindowsPostgresTest do
  use ExUnit.Case, async: true
  alias PerimetrCloud.{Files, Postgres, Refused}

  @moduletag :windows
  @moduletag :tmp_dir

  setup %{tmp_dir: dir}, do: %{dir: Path.expand(dir)}

  describe "a lock left by a power cut" do
    setup %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "db"))
      %{data: Path.join(dir, "db")}
    end

    test "is left to PostgreSQL when its process is gone", %{data: data, dir: dir} do
      path = lock(data, dead())
      assert Postgres.running_port(dir) == nil
      assert Postgres.check_start_lock!(data) == :ok
      assert File.exists?(path)
    end

    test "is removed when its number now belongs to another program", %{data: data, dir: dir} do
      path = lock(data, System.pid())
      assert Postgres.running_port(dir) == nil
      assert Postgres.check_start_lock!(data) == :ok
      refute File.exists?(path)
    end

    test "protects a live database and a surviving worker", %{data: data, dir: dir} do
      pid = survivor(dir)

      for owner <- [pid, System.pid()] do
        path = lock(data, owner)
        assert_raise Refused, fn -> Postgres.check_start_lock!(data) end
        assert File.exists?(path)
        assert Postgres.running_port(dir) == 40000
      end
    end

    test "stops the start when it names another folder", %{data: data} do
      path = lock(data, dead(), "C:/other/db")
      assert_raise Refused, fn -> Postgres.check_start_lock!(data) end
      assert File.exists?(path)
    end
  end

  @tag timeout: 240_000
  test "a cluster is created, verified, protected and stopped", %{dir: dir} do
    package = System.fetch_env!("PERIMETR_TEST_PACKAGE") |> Path.expand()
    state = Path.join(dir, "state")
    ident = Postgres.create!(state, package)
    assert Postgres.dbid(Path.join(state, "db")) == ident
    assert File.ls!(dir) == ["state"]
    refute File.exists?(Path.join(state, "init-password"))
    for name <- ~w(db pg data), do: Files.private!(Path.join(state, name))

    {:ok, port} = Postgres.start(state, ident)

    on_exit(fn ->
      if port = Postgres.running_port(state), do: Postgres.stop(state, port, ident)
    end)

    assert Postgres.running_port(state) == port
    assert_raise Refused, fn -> Postgres.start(state, ident) end

    {:ok, conn} = Postgres.connect(state, port, ident)

    assert %{rows: [["perimetr_owner", "127.0.0.1"]]} =
             Postgrex.query!(
               conn,
               "SELECT current_user::text, current_setting('listen_addresses')",
               []
             )

    GenServer.stop(conn)

    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, foreign} = :inet.port(socket)
    assert_raise Refused, fn -> Postgres.connect(state, foreign, ident) end
    assert_raise Refused, fn -> Postgres.connect(state, port, "1234567890123456789") end

    assert Postgres.stop(state, port, ident) == :ok
    assert Postgres.running_port(state) == nil
    assert_raise Refused, fn -> Postgres.connect(state, port, ident) end

    # A lock that names a foreign listener does not lead the password there.
    lock(Path.join(state, "db"), System.pid(), Path.join(state, "db"), foreign)
    assert_raise Refused, fn -> Postgres.connect(state, foreign, ident) end
    assert :gen_tcp.accept(socket, 0) == {:error, :timeout}
  end

  defp lock(data, pid, folder \\ nil, port \\ 40000) do
    path = Path.join(data, "postmaster.pid")

    lines =
      ["#{pid}", folder || data, "1700000000", "#{port}", "", "127.0.0.1", "", "ready   "]

    File.write!(path, Enum.join(lines, "\n") <> "\n")
    path
  end

  defp system(name) do
    root = System.fetch_env!("SystemRoot") |> String.replace("\\", "/")
    root <> "/System32/" <> name
  end

  # It runs for a second, so the number is known before the program ends.
  defp dead do
    args = ["-n", "2", "127.0.0.1"]
    port = Port.open({:spawn_executable, system("ping.exe")}, [:exit_status, args: args])
    {:os_pid, pid} = Port.info(port, :os_pid)
    assert_receive {^port, {:exit_status, _}}, 10_000
    pid
  end

  # Any program that runs from the place of our own postgres.exe.
  defp survivor(dir) do
    program = Path.join(dir, "pg/bin/postgres.exe")
    File.mkdir_p!(Path.dirname(program))
    File.cp!(PerimetrCloud.System.helper(), program)

    values =
      for v <- ["", system("ping.exe"), "-n", "60", "127.0.0.1"], do: "x" <> Base.encode64(v)

    port = Port.open({:spawn_executable, program}, args: ["quiet" | values])
    {:os_pid, pid} = Port.info(port, :os_pid)
    Process.sleep(300)
    pid
  end
end
