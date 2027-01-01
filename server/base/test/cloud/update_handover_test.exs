defmodule PerimetrCloud.UpdateHandoverTest do
  # A server that shares its data with other computers is updated from 0.2.3, which cannot
  # read what this release writes. The code of 0.2.3 is taken from the history.
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  alias PerimetrCloud.{Backup, Carry, Files, Install, Launchd, Postgres, Refused, Runtime}
  alias PerimetrCloud.{Systemd, TLS, Update}

  @moduletag timeout: 400_000
  @moduletag capture_log: true
  @former "d645803"
  @old String.duplicate("a", 40)
  @new String.duplicate("b", 40)
  @next String.duplicate("c", 40)
  @database "perimetr_base_qa"

  unless System.find_executable("git") &&
           match?({_, 0}, System.cmd("git", ["cat-file", "-e", @former], stderr_to_stdout: true)),
         do: @moduletag(skip: "this copy has no history")

  defmodule Engine do
    use GenServer

    def child_spec(opts),
      do: %{id: __MODULE__, start: {GenServer, :start_link, [__MODULE__, opts]}, shutdown: 5000}

    def status, do: Application.get_env(:perimetr_base, :trial_engine, :ready)
    def unlimited, do: []
    def init(opts), do: {:ok, opts}
  end

  defmodule Host do
    @moduledoc "systemd and launchd with one service, which runs in this very system."
    alias PerimetrCloud.UpdateHandoverTest, as: Test

    def set(values), do: Agent.update(__MODULE__, &Map.merge(&1, Map.new(values)))
    def get(key), do: Agent.get(__MODULE__, & &1[key])

    def units, do: get(:units)
    def domain, do: "gui/501"
    def linger?, do: true
    def usable?(_), do: true

    def systemctl(["start" | _]), do: start()
    def systemctl(["stop" | _]), do: stop()
    def systemctl(_), do: {"", 0}

    def launchctl(["kickstart" | _]), do: start()
    def launchctl(["bootout" | _]), do: stop()
    def launchctl(["print" | _]), do: if(get(:pid), do: {"state = running\n", 0}, else: {"", 113})
    def launchctl(_), do: {"", 0}

    def wait_ready(cfg, need) do
      if work = get(:work), do: work.(cfg)
      PerimetrCloud.Host.wait_ready(cfg, need, get(:patience))
    end

    # The unit names the build; only the code of that one may run.
    defp start do
      texts = for name <- File.ls!(units()), do: File.read!(Path.join(units(), name))
      build = Enum.find([:old, :new, :next], &(Enum.join(texts) =~ Test.build(&1)))
      {:ok, pid} = Test.start(get(:c), build)
      # The service goes on when whoever updates is gone.
      if get(:apart), do: Process.unlink(pid) && :persistent_term.put(Test, pid)
      set(pid: pid)
      {"", 0}
    end

    defp stop do
      if pid = get(:pid), do: Supervisor.stop(pid, :shutdown, 200_000)
      set(pid: nil)
      {"", 0}
    end
  end

  setup_all do
    for name <- ~w(carry handover runtime) do
      {code, 0} =
        System.cmd("git", ["show", "#{@former}:server/base/lib/perimetr_cloud/#{name}.ex"])

      code
      |> String.replace(
        "alias PerimetrCloud.{Carry, Files,",
        "alias Former.Carry\nalias PerimetrCloud.{Files,"
      )
      |> String.replace(~r/PerimetrCloud\.(Carry|Handover|Runtime)\b/, "Former.\\1")
      |> Code.compile_string()
    end

    :ok
  end

  setup do
    Process.flag(:trap_exit, true)
    old = Application.get_env(:perimetr_base, :cloud)
    env = for {"BASE_" <> _, _} = pair <- System.get_env(), do: pair
    parts = [office: Engine, backup: Backup, host: Host]
    Application.put_env(:perimetr_base, :cloud, parts)
    Application.put_env(:perimetr_base, :serve, true)
    top = System.tmp_dir!() |> Path.join("uh" <> Files.random(4)) |> Path.expand()
    for path <- [top, Path.join(top, "one"), Path.join(top, "one/copies")], do: Files.mkdir!(path)
    for name <- ~w(place units), do: File.mkdir!(Path.join(top, name))

    on_exit(fn ->
      left = :persistent_term.get(__MODULE__, nil)
      if left && Process.alive?(left), do: stop(left)
      Application.put_env(:perimetr_base, :serve, false)
      Application.put_env(:perimetr_base, :cloud, old)
      Application.delete_env(:perimetr_base, :trial_engine)
      System.put_env(env)
      File.rm_rf!(top)
    end)

    host = PerimetrCloud.System.suggest() || flunk("this test needs a private network address")
    package = "PERIMETR_TEST_PACKAGE" |> System.fetch_env!() |> Path.expand()
    c = %{top: top, home: Path.join(top, "one"), place: Path.join(top, "place"), package: package}
    c = Map.merge(c, %{key: :crypto.strong_rand_bytes(32), host: host, port: pair(host)})
    start = %{c: c, units: Path.join(top, "units"), patience: 30}
    start_supervised!(%{id: Host, start: {Agent, :start_link, [fn -> start end, [name: Host]]}})
    Files.atomic!(Path.join(c.home, "handover.key"), c.key)
    Files.atomic!(Path.join(c.home, "handover.json"), Jason.encode!(%{place: c.place}))
    install(c)
    c
  end

  def build(:old), do: Install.build(@old)
  def build(:new), do: Install.build(@new)
  def build(:next), do: Install.build(@next)

  def start(c, build) do
    {module, revision} =
      case build do
        :old -> {Former.Runtime, @old}
        :new -> {Runtime, @new}
        :next -> {Runtime, @next}
      end

    opts = [home: c.home, package: c.package, revision: revision, carry_every: 300]
    apply(module, :start_link, [opts])
  end

  # A server of 0.2.3 whose owner has signed in.
  defp install(c) do
    state = Path.join(c.home, "state")

    Postgres.create!(state, c.package, fn part, ident ->
      TLS.create!(part, c.host)
      clients = c.host <> "/32"
      meta = %{root: state, cluster: ident, target: PerimetrCloud.System.target(), host: c.host}
      meta = Map.merge(meta, %{clients: clients, port: c.port, revision: @old, fixed: true})
      Files.atomic!(Path.join(part, "installation.json"), Jason.encode!(meta))
    end)

    {:ok, pid} = start(c, :old)
    stop(pid)

    sql(c, fn q ->
      [[schema]] = q.("SELECT schemaname::text FROM pg_tables WHERE tablename='used_codes'")
      q.("UPDATE #{schema}.settings SET phase='active', organization='Проба'")
      hash = String.duplicate("A", 96)

      q.(
        "INSERT INTO #{schema}.users(id,name,login,role,active,password_hash) VALUES (1,'В','v','owner',1,'#{hash}')"
      )

      q.("CREATE TABLE public.trial (word text)")
    end)

    File.rm!(Path.join(state, "data/setup.code"))
  end

  defp stop(pid), do: Supervisor.stop(pid, :shutdown, 200_000)

  defp cfg(c) do
    cfg = %{"home" => c.home, "name" => "perimetr-cloud", "ip" => c.host, "port" => c.port}
    more = %{"clients" => c.host <> "/32", "copies" => Path.join(c.home, "copies"), "keep" => 3}
    cfg |> Map.merge(more) |> Map.put("revision", @old)
  end

  defp services(module) do
    parts = Application.get_env(:perimetr_base, :cloud)
    Application.put_env(:perimetr_base, :cloud, Keyword.put(parts, :services, module))
  end

  defp sql(c, home \\ nil, work) do
    state = Path.join(home || c.home, "state")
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

  defp say(c, word), do: sql(c, & &1.("INSERT INTO public.trial VALUES ('#{word}')"))

  defp words(c, home \\ nil),
    do: sql(c, home, & &1.("SELECT word FROM public.trial ORDER BY 1")) |> Enum.concat()

  # Everything in the shared place, to the byte.
  defp place(c) do
    for name <- File.ls!(c.place),
        into: %{},
        do: {name, Files.sha256_file!(Path.join(c.place, name))}
  end

  # What the other computer gets, with the code of this release or of 0.2.3.
  defp other(c, carry) do
    home = Path.join(c.top, "two-" <> Files.random(4))
    Files.mkdir!(home)
    state = Path.join(home, "state")
    apply(carry, :import!, [c.place, c.key, state, c.package, [revision: @old]])
    words(c, home)
  end

  # Another computer with 0.2.3 takes the data, works and hands it over again.
  defp elsewhere(c) do
    home = Path.join(c.top, "other")
    Files.mkdir!(home)
    state = Path.join(home, "state")
    apply(Former.Carry, :import!, [c.place, c.key, state, c.package, [revision: @old]])
    more = [state, c.package, c.place, c.key, [finished: true]]
    {:ok, _} = apply(Former.Carry, :export, more)
  end

  defp format(c), do: if(last = Carry.latest(c.place, c.key), do: last["format"])
  defp finished?(c), do: Carry.latest(c.place, c.key)["finished"]

  # 0.2.3 as the service, with one word of work that the place knows.
  defp former!(c) do
    cfg = cfg(c)
    Install.write_units!(cfg)
    Install.save!(cfg)
    Install.launch!(cfg)
    say(c, "before")
    assert eventually(fn -> format(c) == 1 and not finished?(c) end)
    cfg
  end

  # The terminal of the update is closed while the new build gets ready. The next attempt
  # fails: the site works, the editor does not.
  defp closed!(c, cfg) do
    Host.set(apart: true, work: fn _ -> Process.exit(self(), :kill) end)
    {pid, ref} = spawn_monitor(fn -> capture_io(fn -> Update.run(cfg, @new) end) end)
    assert_receive {:DOWN, ^ref, _, ^pid, :killed}, 120_000
    state = Path.join(c.home, "state")
    assert eventually(fn -> Runtime.ready?(c.host, c.port, state, @new) end)
    say(c, "cut off")
    Application.put_env(:perimetr_base, :trial_engine, {:failed, "no memory"})
    Host.set(apart: false, work: nil, patience: 5)
  end

  for module <- [Systemd, Launchd] do
    describe "#{inspect(module)}:" do
      @describetag :unix

      test "after an update that fails 0.2.3 hands over all work", c do
        services(unquote(module))
        cfg = former!(c)
        test = self()
        Application.put_env(:perimetr_base, :trial_engine, {:failed, "no memory"})

        # The site of the new build works, so people do, but its editor never gets ready.
        work = fn cfg ->
          if cfg["revision"] == @new do
            before = place(c)
            state = Path.join(c.home, "state")
            assert eventually(fn -> Runtime.ready?(c.host, c.port, state, @new) end)
            say(c, "meanwhile")
            Process.sleep(1_500)
            send(test, {:place, before, place(c)})
          else
            send(test, {:returned, place(c)})
          end
        end

        Host.set(work: work, patience: 5)

        capture_io(fn ->
          assert_raise Refused, ~r/previous version is running/, fn -> Update.run(cfg, @new) end
        end)

        assert_received {:place, before, later}
        assert later == before
        assert Runtime.ready?(c.host, c.port, Path.join(c.home, "state"), @old)
        say(c, "after")
        Install.stop!(cfg)
        assert {format(c), finished?(c)} == {1, true}
        assert other(c, Former.Carry) == ["after", "before", "meanwhile"]
        assert File.ls!(c.home) |> Enum.filter(&(&1 =~ "trial")) == []
      end

      test "after an update that was cut off and one that fails 0.2.3 works", c do
        services(unquote(module))
        cfg = former!(c)
        closed!(c, cfg)
        state = Path.join(c.home, "state")

        capture_io(fn ->
          assert_raise Refused, ~r/previous version is running/, fn -> Update.run(cfg, @new) end
        end)

        assert Runtime.ready?(c.host, c.port, state, @old)
        say(c, "after")
        Install.stop!(cfg)
        assert {format(c), finished?(c)} == {1, true}
        assert other(c, Former.Carry) == ["after", "before", "cut off"]
        assert File.ls!(c.home) |> Enum.filter(&(&1 =~ "update-")) == []
      end

      # By then the place is no longer one that 0.2.3 reads.
      test "a build that was left alone finishes its update, and returns after the next one", c do
        services(unquote(module))
        cfg = former!(c)
        closed!(c, cfg)
        assert Install.load!(c.home)["revision"] == @old

        age(c, 21)
        assert eventually(fn -> format(c) == 2 and not finished?(c) end)
        assert Install.load!(c.home) == %{cfg | "revision" => @new}
        assert File.read!(Path.join(c.home, "perimetr")) =~ build(:new)
        assert File.ls!(c.home) |> Enum.filter(&(&1 =~ "update-")) == []

        capture_io(fn ->
          assert_raise Refused, ~r/previous version is running/, fn ->
            Update.run(Install.load!(c.home), @next)
          end
        end)

        assert Runtime.ready?(c.host, c.port, Path.join(c.home, "state"), @new)
        say(c, "after")
        Install.stop!(cfg)
        assert {format(c), finished?(c)} == {2, true}
        assert other(c, Carry) == ["after", "before", "cut off"]
      end

      test "after an update that succeeds the data goes on to the other computers", c do
        services(unquote(module))
        cfg = former!(c)
        test = self()

        work = fn _ ->
          Process.sleep(1_500)
          send(test, {:format, format(c)})
        end

        Host.set(work: work)
        capture_io(fn -> Update.run(cfg, @new) end)
        assert_received {:format, 1}
        # Without anybody who stops or starts it.
        assert eventually(fn -> format(c) == 2 and not finished?(c) end)
        say(c, "after")
        Install.stop!(%{cfg | "revision" => @new})
        assert {format(c), finished?(c)} == {2, true}
        assert other(c, Carry) == ["after", "before"]
      end
    end
  end

  # As the second update leaves it when it is cut off between the data and the mark.
  @tag :unix
  test "data that names a third build starts neither of the others", c do
    services(Systemd)
    cfg = former!(c)
    closed!(c, cfg)
    Install.stop!(cfg)
    Update.set_revision!(Path.join(c.home, "state"), [@new], @next)
    kept = Path.join(c.home, "update-previous.json")
    tried = kept |> File.read!() |> Jason.decode!() |> Map.put("tried", [@next, @new])
    Files.atomic!(kept, Jason.encode!(tried))
    before = place(c)
    assert {:error, _} = start(c, :new)
    assert {:error, _} = start(c, :old)
    assert place(c) == before

    capture_io(fn ->
      assert_raise Refused, ~r/previous version is running/, fn -> Update.run(cfg, @new) end
    end)

    assert Runtime.ready?(c.host, c.port, Path.join(c.home, "state"), @old)
    Install.stop!(cfg)
    assert {format(c), finished?(c)} == {1, true}
    assert other(c, Former.Carry) == ["before", "cut off"]
  end

  ## A Mac, where a stop waits for a copy that is being made

  # The site of the new build works, its editor does not get ready. The night begins.
  defp night!(c) do
    Application.put_env(:perimetr_base, :trial_engine, {:failed, "no memory"})

    work = fn cfg ->
      if cfg["revision"] == @new do
        state = Path.join(c.home, "state")
        assert eventually(fn -> Runtime.ready?(c.host, c.port, state, @new) end)
        File.write!(copying(c), "copy")
      end
    end

    Host.set(patience: 5, work: work)
  end

  defp copying(c), do: Path.join(c.home, "copying.txt")
  defp mark(c), do: Path.join(c.home, "update-trial.json")

  # The return has begun: it is now what the mark of the trial waits for.
  defp returning?(c) do
    with {:ok, raw} <- File.read(mark(c)),
         {:ok, %{"wait" => wait}} <- Jason.decode(raw),
         do: wait > 2 * 3600,
         else: (_ -> false)
  end

  defp later!(c, minutes) do
    kept = mark(c) |> File.read!() |> Jason.decode!()
    Files.atomic!(mark(c), Jason.encode!(%{kept | "at" => kept["at"] - minutes * 60}))
  end

  @tag :unix
  test "a return that waits for a copy finds the place as it was", c do
    services(Launchd)
    cfg = former!(c)
    night!(c)
    test = self()

    # Almost as long as a copy may take; the service looks every 300 ms.
    spawn_link(fn ->
      assert eventually(fn -> returning?(c) end, 600)
      before = place(c)
      later!(c, 115)
      Process.sleep(4_000)
      send(test, {:place, before, place(c), Install.load!(c.home)["revision"]})
      File.rm!(copying(c))
    end)

    told =
      capture_io(fn ->
        assert_raise Refused, ~r/previous version is running/, fn -> Update.run(cfg, @new) end
      end)

    assert told =~ "the server stops after it"
    assert_received {:place, before, before, @old}
    assert Runtime.ready?(c.host, c.port, Path.join(c.home, "state"), @old)
    say(c, "after")
    Install.stop!(cfg)
    assert {format(c), finished?(c)} == {1, true}
    assert other(c, Former.Carry) == ["after", "before"]
  end

  # Both the return and the next update wait for a copy.
  @tag :unix
  test "a return that is cut off while it waits for a copy does not last for ever", c do
    services(Launchd)
    cfg = former!(c)
    night!(c)
    Host.set(apart: true)
    {pid, ref} = spawn_monitor(fn -> capture_io(fn -> Update.run(cfg, @new) end) end)
    assert eventually(fn -> File.exists?(copying(c)) end, 600)
    assert eventually(fn -> returning?(c) end, 600)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, ^pid, :killed}
    before = place(c)
    Process.sleep(2_000)
    assert place(c) == before

    # The next update is asked for at once, and it is three hours later before the copy ends.
    test = self()

    spawn_link(fn ->
      capture_io(fn ->
        error = assert_raise Refused, fn -> Update.run(Install.load!(c.home), @new) end
        send(test, {:refused, error.message})
      end)
    end)

    Process.sleep(2_000)
    assert place(c) == before
    later!(c, 181)
    assert eventually(fn -> format(c) == 2 end)
    assert Install.load!(c.home)["revision"] == @new
    File.rm!(copying(c))
    assert_receive {:refused, message}, 60_000
    assert message =~ "finished by itself"
    assert eventually(fn -> Runtime.ready?(c.host, c.port, Path.join(c.home, "state"), @new) end)
    Install.stop!(cfg)
    assert {format(c), finished?(c)} == {2, true}
  end

  ## Without anybody who tells the end

  # As `Update.run` leaves it when its terminal is closed, or the computer loses its power.
  defp cut_off(c, minutes) do
    {:ok, pid} = start(c, :old)
    say(c, "before")
    stop(pid)
    Update.set_revision!(Path.join(c.home, "state"), [@old], @new)
    age(c, minutes)
  end

  defp age(c, minutes) do
    mark = %{to: @new, at: System.os_time(:second) - minutes * 60}
    Files.atomic!(Path.join(c.home, "update-trial.json"), Jason.encode!(mark))
  end

  test "an update that was cut off does not keep the place silent for good", c do
    cut_off(c, 1)
    before = place(c)
    {:ok, pid} = start(c, :new)
    say(c, "during")
    Process.sleep(2_000)
    stop(pid)
    # Whoever waits may still return to 0.2.3.
    assert place(c) == before

    # Nobody waits any more: the next start that works begins again.
    age(c, 21)
    {:ok, pid} = start(c, :new)
    assert eventually(fn -> format(c) == 2 and not finished?(c) end)
    stop(pid)
    assert finished?(c)
    assert other(c, Carry) == ["before", "during"]
  end

  test "a start that does not work writes nothing, however long ago the update was", c do
    cut_off(c, 21)
    before = place(c)
    # The site has no address to serve, as when something else has taken its port.
    {:ok, listener} = :gen_tcp.listen(c.port, ip: elem(:inet.parse_address(~c"#{c.host}"), 1))
    assert {:error, _} = start(c, :new)
    :gen_tcp.close(listener)
    assert place(c) == before
  end

  test "work of the new build stays when another computer went on without it", c do
    cut_off(c, 1)
    {:ok, pid} = start(c, :new)
    say(c, "only here")
    stop(pid)

    # The place tells of a clean stop, so the other computer takes it without a question.
    elsewhere(c)

    age(c, 21)
    {:ok, pid} = start(c, :new)
    stop(pid)
    assert words(c) == ["before"]
    assert [kept] = for("state-unfinished-" <> _ = name <- File.ls!(c.home), do: name)
    assert File.exists?(Path.join([c.home, kept, "db/PG_VERSION"]))
  end

  ## The installer of Windows

  defp request(c, from, to, more \\ %{}) do
    service = Path.join(c.home, "service")
    File.mkdir_p!(service)
    asked = Map.merge(%{from: build(from), to: build(to)}, more)
    File.write!(Path.join(service, "update.json"), Jason.encode!(asked))
  end

  defp trial(c), do: Path.join(c.home, "service/update-trial.json")

  test "an installer that returns to 0.2.3 finds the place as it was", c do
    {:ok, pid} = start(c, :old)
    say(c, "before")
    stop(pid)
    before = place(c)

    request(c, :old, :new)
    {:ok, pid} = start(c, :new)
    say(c, "meanwhile")
    Process.sleep(1_500)
    stop(pid)
    assert place(c) == before

    request(c, :new, :old, %{back: true})
    {:ok, pid} = start(c, :old)
    say(c, "after")
    stop(pid)
    assert {format(c), finished?(c)} == {1, true}
    assert other(c, Former.Carry) == ["after", "before", "meanwhile"]
  end

  test "an installer that is content says so with an empty file", c do
    {:ok, pid} = start(c, :old)
    stop(pid)
    request(c, :old, :new)
    {:ok, pid} = start(c, :new)
    Process.sleep(1_000)
    assert format(c) == 1
    assert File.exists?(trial(c))
    script = File.read!(Path.expand("../../../package/windows/server.iss", __DIR__))
    assert script =~ "WriteClosed(Data + '\\service', '#{Path.basename(trial(c))}', '');"
    File.write!(trial(c), "")
    # Also when it is stopped right after that.
    stop(pid)
    assert {format(c), finished?(c)} == {2, true}
  end

  test "an installer that was cut off right after the data was moved still has its trial", c do
    {:ok, pid} = start(c, :old)
    stop(pid)
    before = place(c)
    request(c, :old, :new)
    Update.set_revision!(Path.join(c.home, "state"), [@old], @new)
    {:ok, pid} = start(c, :new)
    Process.sleep(1_500)
    assert Update.trial(c.home, @new) == :waited
    refute File.exists?(Path.join(c.home, "service/update.json"))
    stop(pid)
    assert place(c) == before
  end

  test "data that the new build takes from another computer is not claimed by it too early", c do
    {:ok, pid} = start(c, :old)
    stop(pid)
    # The other computer worked last.
    elsewhere(c)
    before = place(c)

    request(c, :old, :new)
    {:ok, pid} = start(c, :new)
    Process.sleep(1_500)
    stop(pid)
    assert place(c) == before
    request(c, :new, :old, %{back: true})
    {:ok, pid} = start(c, :old)
    stop(pid)
    assert {format(c), finished?(c)} == {1, true}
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
