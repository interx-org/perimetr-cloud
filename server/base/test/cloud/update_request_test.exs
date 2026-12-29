defmodule PerimetrCloud.UpdateRequestTest do
  # Without systemd the installer replaces the programs and leaves a request;
  # the service copies its data and moves it to the new build.
  use ExUnit.Case, async: false
  alias PerimetrCloud.{Backup, Files, Postgres, Refused, Runtime}

  @moduletag timeout: 400_000
  @moduletag capture_log: true
  @old String.duplicate("a", 40)
  @new String.duplicate("b", 40)

  defmodule Engine do
    use GenServer

    def child_spec(opts),
      do: %{id: __MODULE__, start: {GenServer, :start_link, [__MODULE__, opts]}, shutdown: 5000}

    def status, do: :ready
    def unlimited, do: []
    def init(opts), do: {:ok, opts}
  end

  defmodule Full do
    def create(_, _), do: raise(Refused, "not enough disk space for the copy")
  end

  setup do
    Process.flag(:trap_exit, true)
    old = Application.get_env(:perimetr_base, :cloud)
    env = for {"BASE_" <> _, _} = pair <- System.get_env(), do: pair
    Application.put_env(:perimetr_base, :cloud, office: Engine, backup: Backup)
    Application.put_env(:perimetr_base, :serve, true)
    home = System.tmp_dir!() |> Path.join("u" <> Files.random(4)) |> Path.expand()
    Files.mkdir!(home)
    File.mkdir!(Path.join(home, "service"))

    on_exit(fn ->
      Application.put_env(:perimetr_base, :serve, false)
      Application.put_env(:perimetr_base, :cloud, old)
      System.put_env(env)
      File.rm_rf!(home)
    end)

    host = PerimetrCloud.System.suggest() || flunk("this test needs a private network address")
    package = "PERIMETR_TEST_PACKAGE" |> System.fetch_env!() |> Path.expand()
    c = %{home: home, host: host, port: pair(host), package: package}
    settings = %{ip: host, clients: host <> "/32", port: c.port}
    File.write!(Path.join(home, "service/new.json"), Jason.encode!(settings))
    run!(c, @old)
    c
  end

  test "the data is copied once and moved, and returns without another copy", c do
    sign_in(c)
    # Other programs alone never take the data over.
    assert {:error, %Refused{message: message}} = start(c, @new)
    assert message =~ "another build"
    assert revision(c) == @old

    failed = Path.join(c.home, "service/update-failed.txt")
    File.write!(failed, "an earlier attempt")
    request(c, @old, @new)
    run!(c, @new)
    assert revision(c) == @new
    refute File.exists?(asked(c))
    refute File.exists?(failed)
    assert [copy] = Backup.list(Path.join(c.home, "copies"))
    manifest = Path.join([c.home, "copies", copy, "manifest.json"])
    assert manifest |> File.read!() |> Jason.decode!() |> Map.fetch!("revision") == @old

    request(c, @new, @old, %{back: true})
    run!(c, @old)
    assert revision(c) == @old
    assert Backup.list(Path.join(c.home, "copies")) == [copy]
  end

  test "without a copy nothing changes and the previous build continues", c do
    sign_in(c)
    Application.put_env(:perimetr_base, :cloud, office: Engine, backup: Full)
    request(c, @old, @new)
    assert {:error, %Refused{message: message}} = start(c, @new)
    assert message =~ "not enough disk space"
    assert File.read!(Path.join(c.home, "service/update-failed.txt")) == message
    assert revision(c) == @old

    request(c, @new, @old, %{back: true})
    run!(c, @old)
    refute File.exists?(asked(c))
  end

  test "a request for other builds is refused", c do
    sign_in(c)
    request(c, String.duplicate("c", 40), @new)
    assert {:error, %Refused{}} = start(c, @new)
    assert revision(c) == @old
    refute File.exists?(Path.join(c.home, "copies"))
  end

  test "before the first login there is nothing to copy", c do
    request(c, @old, @new)
    run!(c, @new)
    assert revision(c) == @new
    assert File.exists?(code(c))
    refute File.exists?(Path.join(c.home, "copies"))
  end

  test "a copy of the previous build replaces the data, which stays aside", c do
    copy = updated(c)
    File.write!(Path.join(c.home, "service/restore-failed.txt"), "an earlier attempt")
    restore(c, %{copy: copy})
    run!(c, @new)
    assert organization(c) == "Проба"
    assert revision(c) == @new
    # Nobody enters with old access: the owner starts with a new code.
    assert File.exists?(code(c))
    assert sql(c, &"SELECT phase FROM #{&1}.settings") == [["recover"]]
    assert [_] = aside(c)
    for name <- ~w(restore.json restore-failed.txt), do: refute(File.exists?(service(c, name)))
  end

  test "a damaged or unknown copy changes nothing and the service goes on", c do
    copy = updated(c)
    File.write!(Path.join([c.home, "copies", copy, "files/ca.crt"]), "damaged")

    for {name, reason} <- [{copy, "damaged file"}, {"../state", "no such copy"}] do
      restore(c, %{copy: name})
      run!(c, @new)
      assert organization(c) == "Позже"
      assert File.read!(service(c, "restore-failed.txt")) =~ reason
      refute File.exists?(service(c, "restore.json"))
      assert aside(c) == []
    end
  end

  test "a restore cut off by a power failure is finished", c do
    copy = updated(c)
    name = "state-replaced-0123456789abcdef"
    File.rename!(Path.join(c.home, "state"), Path.join(c.home, name))
    File.mkdir!(Path.join(c.home, ".restore-0123"))
    restore(c, %{copy: copy, aside: name})
    run!(c, @new)
    assert organization(c) == "Проба"
    assert aside(c) == [name]
    refute File.exists?(Path.join(c.home, ".restore-0123"))
  end

  test "an encrypted outside archive restores the data and wipes the archive and key", c do
    copy = updated(c)
    archive = service(c, "outside-restore.tar.gpg")
    pass = "secret-outside-passphrase"

    {:ok, _} =
      PerimetrCloud.PGP.pack_and_encrypt!(Path.join(c.home, "copies"), copy, archive, pass)

    # Wrong password first: nothing changes, archive and request with key are wiped.
    restore(c, %{archive: "outside-restore.tar.gpg", key: "wrong-passphrase"})
    run!(c, @new)
    assert organization(c) == "Позже"
    assert File.read!(service(c, "restore-failed.txt")) =~ "password"
    refute File.exists?(archive)
    refute File.exists?(service(c, "restore.json"))
    assert aside(c) == []

    # Correct password: data is restored, new setup.code is issued, archive and key are wiped.
    {:ok, _} =
      PerimetrCloud.PGP.pack_and_encrypt!(Path.join(c.home, "copies"), copy, archive, pass)

    restore(c, %{archive: "outside-restore.tar.gpg", key: pass})
    run!(c, @new)
    assert organization(c) == "Проба"
    assert revision(c) == @new
    assert File.exists?(code(c))
    assert sql(c, &"SELECT phase FROM #{&1}.settings") == [["recover"]]
    assert [_] = aside(c)

    for name <- ~w(outside-restore.tar.gpg restore.json restore-failed.txt),
        do: refute(File.exists?(service(c, name)))
  end

  # The update leaves a copy of the old build; then the work goes on.
  defp updated(c) do
    sign_in(c)
    request(c, @old, @new)
    run!(c, @new)
    sql(c, &"UPDATE #{&1}.settings SET organization='Позже'")
    [copy] = Backup.list(Path.join(c.home, "copies"))
    copy
  end

  defp organization(c) do
    [[name]] = sql(c, &"SELECT organization FROM #{&1}.settings")
    name
  end

  defp restore(c, asked), do: File.write!(service(c, "restore.json"), Jason.encode!(asked))
  defp service(c, name), do: Path.join([c.home, "service", name])
  defp aside(c), do: Enum.filter(File.ls!(c.home), &String.starts_with?(&1, "state-replaced-"))

  # As after the first sign-in of the owner.
  defp sign_in(c) do
    sql(c, &"UPDATE #{&1}.settings SET phase='active', organization='Проба'")
    hash = String.duplicate("A", 96)

    sql(
      c,
      &"INSERT INTO #{&1}.users(id,name,login,role,active,password_hash) VALUES (1,'В','v','owner',1,'#{hash}')"
    )

    File.rm!(code(c))
  end

  # The service is stopped; `text` gets the name of the schema.
  defp sql(c, text) do
    state = Path.join(c.home, "state")
    ident = Files.read!(Path.join(state, "cluster"))
    {:ok, port} = Postgres.start(state, ident)

    try do
      {:ok, conn} = Postgres.connect(state, port, ident, "perimetr_base_qa")
      find = "SELECT schemaname::text FROM pg_tables WHERE tablename='used_codes'"
      [[schema]] = Postgrex.query!(conn, find, []).rows
      rows = Postgrex.query!(conn, text.(schema), []).rows
      GenServer.stop(conn)
      rows
    after
      Postgres.stop(state, port, ident)
    end
  end

  defp run!(c, revision) do
    {:ok, pid} = start(c, revision)
    assert Runtime.ready?(c.host, c.port, Path.join(c.home, "state"), revision)
    Supervisor.stop(pid, :shutdown, 200_000)
  end

  defp start(c, revision),
    do: Runtime.start_link(home: c.home, package: c.package, revision: revision)

  defp code(c), do: Path.join(c.home, "state/data/setup.code")
  defp asked(c), do: Path.join(c.home, "service/update.json")

  defp request(c, from, to, more \\ %{}) do
    [from, to] = Enum.map([from, to], &String.slice(&1, 0, 12))
    File.write!(asked(c), Jason.encode!(Map.merge(%{from: from, to: to}, more)))
  end

  defp revision(c) do
    path = Path.join(c.home, "state/installation.json")
    path |> File.read!() |> Jason.decode!() |> Map.fetch!("revision")
  end

  defp pair(host) do
    port = Enum.random(20_000..29_000)

    try do
      for p <- [port, port + 1], do: PerimetrCloud.System.free_port!(host, p)
      port
    rescue
      Refused -> pair(host)
    end
  end
end
