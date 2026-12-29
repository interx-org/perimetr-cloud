defmodule PerimetrCloud.HandoverTest do
  # Two homes stand in for the two systems of one computer. They run in turn.
  use ExUnit.Case, async: false
  alias PerimetrCloud.{Carry, Files, Handover, Postgres, Refused, Runtime, TLS}

  @moduletag timeout: 400_000
  @moduletag capture_log: true
  @revision String.duplicate("a", 40)
  @database "perimetr_base_qa"

  defmodule Engine do
    use GenServer

    def child_spec(opts),
      do: %{id: __MODULE__, start: {GenServer, :start_link, [__MODULE__, opts]}, shutdown: 5000}

    def status, do: :ready
    def unlimited, do: []
    def init(opts), do: {:ok, opts}
  end

  defmodule Host do
    @moduledoc "The service manager of a system where every command succeeds."
    def systemctl(_), do: {"", 0}
    def wait_ready(_, :site), do: :ok
  end

  setup do
    Process.flag(:trap_exit, true)
    old = Application.get_env(:perimetr_base, :cloud)
    env = for {"BASE_" <> _, _} = pair <- System.get_env(), do: pair
    Application.put_env(:perimetr_base, :cloud, office: Engine)
    Application.put_env(:perimetr_base, :serve, true)
    top = System.tmp_dir!() |> Path.join("hand-" <> Files.random(4)) |> Path.expand()
    Files.mkdir!(top)

    on_exit(fn ->
      Application.put_env(:perimetr_base, :serve, false)
      Application.put_env(:perimetr_base, :cloud, old)
      System.put_env(env)
      File.rm_rf!(top)
    end)

    place = Path.join(top, "place")
    File.mkdir!(place)
    host = PerimetrCloud.System.suggest() || flunk("this test needs a private network address")
    package = "PERIMETR_TEST_PACKAGE" |> System.fetch_env!() |> Path.expand()
    c = %{top: top, place: place, key: :crypto.strong_rand_bytes(32), host: host}
    c = Map.merge(c, %{port: pair(host), package: package})
    one = home(c, "one")
    install(c, one)
    Map.merge(c, %{one: one, two: home(c, "two")})
  end

  defp home(c, name) do
    home = Path.join(c.top, name)
    Files.mkdir!(home)
    Files.atomic!(Path.join(home, "handover.key"), c.key)
    Files.atomic!(Path.join(home, "handover.json"), Jason.encode!(%{place: c.place}))
    home
  end

  # As right after the installation: nobody has signed in yet.
  defp create(c, home) do
    state = Path.join(home, "state")

    Postgres.create!(state, c.package, fn part, ident ->
      TLS.create!(part, c.host)

      meta = %{
        root: state,
        cluster: ident,
        target: PerimetrCloud.System.target(),
        host: c.host,
        clients: c.host <> "/32",
        port: c.port,
        revision: @revision,
        fixed: true
      }

      Files.atomic!(Path.join(part, "installation.json"), Jason.encode!(meta))
    end)
  end

  # As after the first sign-in of the owner.
  defp install(c, home) do
    state = Path.join(home, "state")
    create(c, home)
    {:ok, pid} = start(c, home)
    # Nothing leaves an installation without an owner.
    assert Carry.latest(c.place, c.key) == nil
    stop(pid)
    assert Carry.latest(c.place, c.key) == nil

    sql(home, fn q ->
      [[schema]] = q.("SELECT schemaname::text FROM pg_tables WHERE tablename='used_codes'")
      q.("UPDATE #{schema}.settings SET phase='active', organization='Проба'")

      q.(
        "INSERT INTO #{schema}.users(id,name,login,role,active,password_hash) VALUES (1,'В','v','owner',1,'#{String.duplicate("A", 96)}')"
      )

      q.("CREATE TABLE public.trial (word text)")
    end)

    File.rm!(Path.join(state, "data/setup.code"))
  end

  defp start(c, home, opts \\ []),
    do: Runtime.start_link([home: home, package: c.package, revision: @revision] ++ opts)

  defp stop(pid), do: Supervisor.stop(pid, :shutdown, 200_000)

  defp sql(home, work) do
    state = Path.join(home, "state")
    ident = Files.read!(Path.join(state, "cluster"))
    running = Postgres.running_port(state)
    port = running || elem(Postgres.start(state, ident), 1)

    try do
      {:ok, conn} = Postgres.connect(state, port, ident, @database)
      result = work.(&Postgrex.query!(conn, &1, []).rows)
      GenServer.stop(conn)
      result
    after
      unless running, do: Postgres.stop(state, port, ident)
    end
  end

  defp say(home, word), do: sql(home, & &1.("INSERT INTO public.trial VALUES ('#{word}')"))

  defp words(home),
    do: sql(home, & &1.("SELECT word FROM public.trial ORDER BY 1")) |> Enum.concat()

  defp latest(c), do: Carry.latest(c.place, c.key)
  defp ready?(c, home), do: Runtime.ready?(c.host, c.port, Path.join(home, "state"), @revision)
  defp aside(home, kind), do: home |> File.ls!() |> Enum.filter(&String.starts_with?(&1, kind))

  test "each system continues with the work of the other one", c do
    {:ok, pid} = start(c, c.one)
    assert eventually(fn -> latest(c)["finished"] == false end)
    say(c.one, "first")
    stop(pid)
    assert latest(c)["finished"]
    assert Postgres.running_port(Path.join(c.one, "state")) == nil

    {:ok, pid} = start(c, c.two)
    assert ready?(c, c.two)
    # From now on a power cut must not look like a clean stop of the first one.
    refute latest(c)["finished"]
    assert latest(c)["cluster"] == File.read!(Path.join(c.two, "state/cluster"))
    assert words(c.two) == ["first"]
    say(c.two, "second")
    stop(pid)

    {:ok, pid} = start(c, c.one)
    assert ready?(c, c.one)
    assert words(c.one) == ["first", "second"]
    # The former data stays until the next handover.
    assert [_] = aside(c.one, "state-before-")
    stop(pid)

    # Its own data is the newest: nothing is taken.
    cluster = File.read!(Path.join(c.one, "state/cluster"))
    {:ok, pid} = start(c, c.one)
    assert File.read!(Path.join(c.one, "state/cluster")) == cluster
    stop(pid)
  end

  test "the connection file follows the data that was taken", c do
    # Installed by the command of the server, with data and an authority of its own.
    config = %{home: c.two, name: "two", ip: c.host, port: c.port, org: "Проба"}
    File.write!(Path.join(c.two, "config.json"), Jason.encode!(config))
    File.write!(Path.join(c.two, "connect.json"), Jason.encode!(%{ca: "of the former data"}))

    {:ok, pid} = start(c, c.one)
    stop(pid)
    {:ok, pid} = start(c, c.two)
    stop(pid)

    profile = c.two |> Path.join("connect.json") |> File.read!() |> Jason.decode!()
    assert profile["ca"] == File.read!(Path.join(c.two, "state/ca.crt"))
    assert profile["ca"] == File.read!(Path.join(c.one, "state/ca.crt"))
    assert {profile["host"], profile["port"], profile["org"]} == {c.host, c.port, "Проба"}
  end

  # Another computer has an address of its own; employees keep one authority.
  # Its site is not started here: this computer cannot serve that address.
  test "each system keeps its own address", c do
    other = %{c | host: "10.99.2.1"}
    create(other, c.two)
    {:ok, pid} = start(c, c.one)
    say(c.one, "first")
    code = Handover.share!(c.one, c.place)
    stop(pid)

    assert Handover.share!(c.two, c.place, code) == code
    Handover.take!(c.two, c.package, @revision)
    assert words(c.two) == ["first"]
    taken = record(c.two)
    assert {taken["host"], taken["clients"]} == {other.host, other.host <> "/32"}
    assert taken["addresses"] == [other.host, c.host]
    ca = File.read!(Path.join(c.two, "state/ca.crt"))
    assert ca == File.read!(Path.join(c.one, "state/ca.crt"))

    say(c.two, "second")
    state = Path.join(c.two, "state")
    {:ok, _} = Carry.export(state, c.package, c.place, c.key, finished: true)

    {:ok, pid} = start(c, c.one)
    assert ready?(c, c.one)
    assert words(c.one) == ["first", "second"]
    stop(pid)
    back = record(c.one)
    assert {back["host"], back["clients"]} == {c.host, c.host <> "/32"}
    profile = c.one |> Path.join("connect.json") |> File.read!() |> Jason.decode!()
    assert profile["host"] == c.host
    assert profile["addresses"] == [c.host, other.host]
    assert profile["ca"] == ca
  end

  defp record(home),
    do: home |> Path.join("state/installation.json") |> File.read!() |> Jason.decode!()

  # Stops like the service does: a whole system of its own, not only our processes.
  @whole """
  defmodule Whole.Engine do
    use GenServer

    def child_spec(opts),
      do: %{id: __MODULE__, start: {GenServer, :start_link, [__MODULE__, opts]}, shutdown: 5000}

    def status, do: :ready
    def unlimited, do: []
    def init(opts), do: {:ok, opts}
  end

  defmodule Whole do
    use Application
    def start(_, opts), do: PerimetrCloud.Runtime.start_link(opts)
  end

  [file] = System.argv()
  {paths, env, opts} = file |> File.read!() |> :erlang.binary_to_term()
  Code.append_paths(paths)
  :ok = Application.load(:perimetr_base)
  Application.put_all_env(perimetr_base: Keyword.merge(env, serve: false, cloud: [office: Whole.Engine]))
  {:ok, _} = Application.ensure_all_started(:perimetr_base)
  Application.put_env(:perimetr_base, :serve, true)
  about = [vsn: ~c"1", modules: [], registered: [], applications: [:perimetr_base], mod: {Whole, opts}]
  :ok = :application.load({:application, :whole, about})
  :ok = Application.start(:whole)
  IO.puts("started")
  System.stop()
  Process.sleep(:infinity)
  """

  test "a stop of the whole service leaves a finished state", c do
    script = Path.join(c.top, "whole.exs")
    given = Path.join(c.top, "whole.term")
    File.write!(script, @whole)
    opts = [home: c.one, package: c.package, revision: @revision]
    env = Application.get_all_env(:perimetr_base)
    paths = for path <- :code.get_path(), do: path |> to_string() |> Path.expand()
    File.write!(given, :erlang.term_to_binary({paths, env, opts}))
    ebin = :elixir |> Application.app_dir("ebin") |> Path.expand()
    args = ["+fnu", "-noshell", "-pa", ebin, "-s", "elixir", "start_cli", "-extra", script, given]

    {text, code} = System.cmd(System.find_executable("erl"), args, stderr_to_stdout: true)
    assert {code, text =~ "started"} == {0, true}, text
    assert latest(c)["finished"], text
    assert Postgres.running_port(Path.join(c.one, "state")) == nil
  end

  test "unfinished work of the other system is taken only after a decision", c do
    state = Path.join(c.one, "state")
    {:ok, _} = Carry.export(state, c.package, c.place, c.key)
    assert {:error, %Refused{message: message}} = start(c, c.two)
    assert message =~ "not finished"
    refute File.exists?(Path.join(c.two, "state"))

    config = %{place: c.place, accept: latest(c)["digest"]}
    Files.atomic!(Path.join(c.two, "handover.json"), Jason.encode!(config))
    {:ok, pid} = start(c, c.two)
    assert ready?(c, c.two)
    # Employees stay blocked until the owner has signed in again.
    assert File.exists?(Path.join(c.two, "state/data/setup.code"))
    stop(pid)
  end

  test "the owner joins both systems with one code", c do
    for home <- [c.one, c.two],
        name <- ~w(handover.json handover.key),
        do: File.rm!(Path.join(home, name))

    code = Handover.share!(c.one, c.place)
    # Asked again, it shows the same code.
    assert Handover.share!(c.one, c.place) == code
    # Nothing is there yet for the second system.
    assert_raise Refused, fn -> Handover.share!(c.two, c.place, code) end

    {:ok, pid} = start(c, c.one)
    say(c.one, "first")
    stop(pid)

    # Without the code, or with a wrong one, the second system changes nothing.
    other = Handover.share!(home(c, "three"), tap(Path.join(c.top, "other"), &File.mkdir!/1))
    assert_raise Refused, fn -> Handover.share!(c.two, c.place) end
    assert_raise Refused, fn -> Handover.share!(c.two, c.place, other) end
    assert_raise Refused, fn -> Handover.share!(c.two, c.place, "abc") end
    refute File.exists?(Path.join(c.two, "handover.json"))
    refute File.exists?(Path.join(c.two, "handover.key"))

    # As a person types it.
    assert Handover.share!(c.two, c.place, " " <> String.downcase(code) <> "\n") == code
    {:ok, pid} = start(c, c.two)
    assert words(c.two) == ["first"]
    stop(pid)
  end

  test "the owner accepts exactly the unfinished state that was shown", c do
    state = Path.join(c.one, "state")
    {:ok, _} = Carry.export(state, c.package, c.place, c.key)
    shown = Handover.waiting(c.two)
    assert shown["digest"] == latest(c)["digest"]
    {:ok, _} = Carry.export(state, c.package, c.place, c.key)
    # The other system went on after the question.
    assert_raise Refused, fn -> Handover.accept!(c.two, shown["digest"]) end

    Handover.accept!(c.two, Handover.waiting(c.two)["digest"])
    {:ok, pid} = start(c, c.two)
    assert ready?(c, c.two)
    stop(pid)
  end

  test "whoever accepts unfinished data is told how to sign in again", c do
    {:ok, _} = Carry.export(Path.join(c.one, "state"), c.package, c.place, c.key)
    Application.put_env(:perimetr_base, :cloud, office: Engine, host: Host)
    config = %{home: c.two, name: "two", ip: c.host, port: c.port, revision: @revision}
    File.write!(Path.join(c.two, "config.json"), Jason.encode!(config))

    text =
      ExUnit.CaptureIO.capture_io([input: "yes\n"], fn ->
        send(self(), {:code, PerimetrCloud.CLI.main(["accept"], home: c.two)})
      end)

    assert_received {:code, 0}
    # Sign-in stays closed until then, see Carry.import!/5.
    assert text =~ Path.join(c.two, "state/data/setup.code")
    assert text =~ "https://#{c.host}:#{c.port}/"
    assert text =~ "new password"
  end

  test "without a command of the server the service itself joins both systems", c do
    for home <- [c.one, c.two],
        name <- ~w(handover.json handover.key),
        do: File.rm!(Path.join(home, name))

    # A refused request changes nothing and the service goes on.
    ask(c.one, %{place: Path.join(c.top, "nowhere")})
    {:ok, pid} = start(c, c.one)
    stop(pid)
    assert service(c.one, "handover-failed.txt") =~ "missing"
    refute File.exists?(Path.join(c.one, "handover.json"))
    refute File.exists?(Path.join(c.one, "handover.key"))
    assert service(c.one, "handover-request.json") == nil

    ask(c.one, %{place: c.place})
    {:ok, pid} = start(c, c.one)
    say(c.one, "first")
    stop(pid)
    assert service(c.one, "handover-failed.txt") == nil
    assert service(c.one, "handover-request.json") == nil
    code = service(c.one, "handover-code.txt")
    assert code == Handover.share!(c.one, c.place)

    # The data belongs to one port, so another one is refused.
    three = home(c, "three")
    for name <- ~w(handover.json handover.key), do: File.rm!(Path.join(three, name))
    Files.mkdir!(Path.join(three, "state"))
    record = Jason.encode!(%{host: c.host, port: c.port + 2})
    Files.atomic!(Path.join(three, "state/installation.json"), record)
    ask(three, %{place: c.place, code: code})
    assert {:error, _} = start(c, three)
    assert service(three, "handover-failed.txt") =~ "same port"
    refute File.exists?(Path.join(three, "handover.json"))

    ask(c.two, %{place: c.place, code: code})
    {:ok, pid} = start(c, c.two)
    assert words(c.two) == ["first"]
    stop(pid)
    assert service(c.two, "handover-failed.txt") == nil
  end

  test "the service names the unfinished state and takes it when asked", c do
    {:ok, _} = Carry.export(Path.join(c.one, "state"), c.package, c.place, c.key)
    File.mkdir!(Path.join(c.two, "service"))
    assert {:error, %Refused{}} = start(c, c.two)
    shown = c.two |> service("handover-waiting.json") |> Jason.decode!()
    assert shown == Map.take(latest(c), ~w(created digest))

    ask(c.two, %{accept: shown["digest"]})
    {:ok, pid} = start(c, c.two)
    assert ready?(c, c.two)
    stop(pid)
    assert service(c.two, "handover-waiting.json") == nil
    assert service(c.two, "handover-failed.txt") == nil
  end

  defp ask(home, asked) do
    File.mkdir_p!(Path.join(home, "service"))
    File.write!(Path.join(home, "service/handover-request.json"), Jason.encode!(asked))
  end

  defp service(home, name) do
    case File.read(Path.join([home, "service", name])) do
      {:ok, text} -> text
      {:error, :enoent} -> nil
    end
  end

  test "edits that never left this system are kept when newer data is taken", c do
    state = Path.join(c.one, "state")
    {:ok, _} = Carry.export(state, c.package, c.place, c.key)
    say(c.one, "only here")
    config = %{place: c.place, accept: latest(c)["digest"]}
    Files.atomic!(Path.join(c.two, "handover.json"), Jason.encode!(config))
    {:ok, pid} = start(c, c.two)
    stop(pid)
    # The owner has signed in on the second system.
    for name <- ~w(setup.code RESTORE), do: File.rm(Path.join(c.two, "state/data/" <> name))
    {:ok, _} = Carry.export(Path.join(c.two, "state"), c.package, c.place, c.key, finished: true)

    {:ok, pid} = start(c, c.one)
    assert words(c.one) == []
    stop(pid)
    assert [kept] = aside(c.one, "state-unfinished-")
    assert File.exists?(Path.join([c.one, kept, "db/PG_VERSION"]))
  end

  test "without the shared place the service does not start and changes nothing", c do
    File.rmdir!(c.place)
    assert {:error, %Refused{message: message}} = start(c, c.one)
    assert message =~ "place"
    assert Postgres.running_port(Path.join(c.one, "state")) == nil
    File.mkdir!(c.place)

    # A place that disappears later does not stop the work of the people.
    {:ok, pid} = start(c, c.one, carry_every: 500)
    assert eventually(fn -> (latest(c)["number"] || 0) >= 2 end)
    away = c.place <> "-away"
    assert eventually(fn -> File.rename(c.place, away) == :ok end)
    Process.sleep(2500)
    assert ready?(c, c.one)
    File.rename!(away, c.place)
    number = latest(c)["number"]
    assert eventually(fn -> latest(c)["number"] > number end)
    stop(pid)
    assert latest(c)["finished"]
  end

  test "three systems with their own addresses pass the data in turn", c do
    two_cfg = %{c | host: "10.99.2.2"}
    three_cfg = %{c | host: "10.99.3.3"}
    three = Path.join(c.top, "three")
    Files.mkdir!(three)
    create(two_cfg, c.two)
    create(three_cfg, three)

    for home <- [c.one, c.two],
        name <- ~w(handover.json handover.key),
        do: File.rm!(Path.join(home, name))

    # 1 -> 2 -> 1 -> 3 -> 2
    code = Handover.share!(c.one, c.place)
    {:ok, pid} = start(c, c.one)
    say(c.one, "sys1-a")
    stop(pid)

    assert Handover.share!(c.two, c.place, code) == code
    key = File.read!(Path.join(c.two, "handover.key"))
    Handover.take!(c.two, c.package, @revision)
    assert words(c.two) == ["sys1-a"]
    # The empty initial installation of a joining system is not unfinished work.
    assert aside(c.two, "state-unfinished-") == []
    assert [_] = aside(c.two, "state-before-")
    say(c.two, "sys2-a")
    {:ok, _} = Carry.export(Path.join(c.two, "state"), c.package, c.place, key, finished: true)

    {:ok, pid} = start(c, c.one)
    assert words(c.one) == ["sys1-a", "sys2-a"]
    say(c.one, "sys1-b")
    stop(pid)

    assert Handover.share!(three, c.place, code) == code
    Handover.take!(three, c.package, @revision)
    assert words(three) == ["sys1-a", "sys1-b", "sys2-a"]
    assert record(three)["addresses"] == ["10.99.3.3", c.host, "10.99.2.2"]
    say(three, "sys3-a")
    {:ok, _} = Carry.export(Path.join(three, "state"), c.package, c.place, key, finished: true)

    # System 2 jumps straight from its earlier state over both 1 and 3.
    Handover.take!(c.two, c.package, @revision)
    assert words(c.two) == ["sys1-a", "sys1-b", "sys2-a", "sys3-a"]
    meta_two = record(c.two)

    assert {meta_two["host"], meta_two["addresses"]} ==
             {"10.99.2.2", ["10.99.2.2", "10.99.3.3", c.host]}

    ca = File.read!(Path.join(c.one, "state/ca.crt"))
    assert File.read!(Path.join(c.two, "state/ca.crt")) == ca
    assert File.read!(Path.join(three, "state/ca.crt")) == ca
  end

  test "an unmounted empty folder does not let an old computer start in parallel", c do
    {:ok, pid} = start(c, c.one)
    say(c.one, "first")
    stop(pid)

    # The stick moved to the second computer; an empty mountpoint stays on the first.
    stick = c.place <> "-stick"
    File.rename!(c.place, stick)
    File.mkdir!(c.place)

    assert {:error, %Refused{message: message}} = start(c, c.one)
    assert message =~ "no data"
    assert Postgres.running_port(Path.join(c.one, "state")) == nil

    # When a stick breaks, the owner may explicitly share to a new empty one.
    _code = Handover.share!(c.one, c.place)
    {:ok, pid} = start(c, c.one)
    assert eventually(fn -> latest(c) != nil end)
    stop(pid)
    assert latest(c)["finished"]

    # After that first export, an empty folder is refused again.
    File.rm_rf!(c.place)
    File.mkdir!(c.place)
    assert {:error, %Refused{}} = start(c, c.one)
  end

  test "refuses to start or accept while another computer serves this data", c do
    # Real TLS verification: only a live server signed by our own CA counts.
    own_tls = Path.join(c.top, "own-tls")
    foreign_tls = Path.join(c.top, "foreign-tls")
    for d <- [own_tls, foreign_tls], do: Files.mkdir!(d) && TLS.create!(d, "127.0.0.1")
    own_ca = File.read!(Path.join(own_tls, "ca.crt"))
    {:ok, live_port, close_own} = tls_peer(own_tls)
    {:ok, foreign_port, close_foreign} = tls_peer(foreign_tls)

    on_exit(fn ->
      close_own.()
      close_foreign.()
    end)

    assert Handover.peer_alive?("127.0.0.1", live_port, own_ca)
    refute Handover.peer_alive?("127.0.0.1", foreign_port, own_ca)
    close_own.()
    refute Handover.peer_alive?("127.0.0.1", live_port, own_ca)

    # Now with a second computer whose address answers under the shared CA.
    defmodule LivePeer do
      def peer_alive?("10.99.2.1", _, _), do: true
      def peer_alive?(_, _, _), do: false
    end

    Application.put_env(:perimetr_base, :cloud, office: Engine, peer: LivePeer)
    other = %{c | host: "10.99.2.1"}
    create(other, c.two)
    code = Handover.share!(c.one, c.place)
    {:ok, pid} = start(c, c.one)
    say(c.one, "first")
    stop(pid)

    assert Handover.share!(c.two, c.place, code) == code
    Handover.take!(c.two, c.package, @revision)
    # System 2 left unfinished data AND is still running at 10.99.2.1.
    {:ok, _} = Carry.export(Path.join(c.two, "state"), c.package, c.place, c.key, finished: false)

    assert_raise Refused, ~r/10\.99\.2\.1/, fn ->
      Handover.accept!(c.one, latest(c)["digest"])
    end

    # Even with a finished mark on the stick, starting while 10.99.2.1 serves is refused.
    {:ok, _} = Carry.export(Path.join(c.two, "state"), c.package, c.place, c.key, finished: true)
    assert {:error, %Refused{message: msg}} = start(c, c.one)
    assert msg =~ "10.99.2.1"
  end

  test "a running server stops without overwriting when another computer took over", c do
    test_pid = self()

    {:ok, pid} =
      start(c, c.one, carry_every: 300, on_superseded: fn -> send(test_pid, :superseded) end)

    on_exit(fn -> if Process.alive?(pid), do: stop(pid) end)
    assert eventually(fn -> latest(c) != nil end)

    # While system 1 is reachable on the network, live TLS detection blocks takeover.
    assert_raise Refused, ~r/#{Regex.escape(c.host)}/, fn ->
      Handover.accept!(c.two, latest(c)["digest"])
    end

    # Air-gapped takeover: system 2 imports and moves ahead while offline.
    away = c.place <> "-taken"
    File.rename!(c.place, away)
    two_state = Path.join(c.two, "state")
    Carry.import!(away, c.key, two_state, c.package, revision: @revision, unfinished: true)
    for name <- ~w(setup.code RESTORE), do: File.rm(Path.join(two_state, "data/" <> name))
    say(c.two, "from-two")
    {:ok, taken} = Carry.export(two_state, c.package, away, c.key, finished: true)

    # The stick comes back to the still-running system 1.
    File.rename!(away, c.place)
    assert_receive :superseded, 5_000
    stop(pid)

    # System 1 did not overwrite system 2's state on stop.
    assert latest(c)["digest"] == taken["digest"]
    assert latest(c)["cluster"] == File.read!(Path.join(c.two, "state/cluster"))
  end

  defp tls_peer(dir) do
    {:ok, listener} =
      :ssl.listen(0,
        ip: {127, 0, 0, 1},
        certfile: Path.join(dir, "server.crt"),
        keyfile: Path.join(dir, "server.key"),
        versions: [:"tlsv1.3", :"tlsv1.2"],
        reuseaddr: true,
        log_level: :none
      )

    {:ok, {_, port}} = :ssl.sockname(listener)

    acceptor =
      spawn(fn ->
        Stream.repeatedly(fn ->
          with {:ok, sock} <- :ssl.transport_accept(listener, 5_000),
               {:ok, ssl_sock} <- :ssl.handshake(sock, 5_000) do
            :ssl.close(ssl_sock)
          end
        end)
        |> Enum.take_while(fn _ -> true end)
      end)

    {
      :ok,
      port,
      fn ->
        Process.exit(acceptor, :kill)
        :ssl.close(listener)
      end
    }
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

  defp eventually(fun, left \\ 150) do
    cond do
      fun.() -> true
      left == 0 -> false
      true -> Process.sleep(100) && eventually(fun, left - 1)
    end
  end
end
