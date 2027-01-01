Code.require_file("../office_fixtures.exs", __DIR__)
Code.require_file("../office_drive.exs", __DIR__)
Code.require_file("../office_legacy.exs", __DIR__)

defmodule PerimetrCloud.Office.RoomTest do
  use ExUnit.Case, async: false
  alias PerimetrCloud.Office.{Package, Pending, Room, Rooms}
  alias PerimetrCloud.OfficeDrive, as: Drive
  alias PerimetrCloud.OfficeLegacy, as: Old
  import PerimetrCloud.OfficeFixtures
  @moduletag :tmp_dir
  @moduletag :capture_log
  @registry PerimetrCloud.Office.Registry
  @big 2_500_000

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    start_supervised!({Registry, keys: :unique, name: @registry})
    drive = start_supervised!(Drive)
    Drive.file(drive, "f1", "Отчёт.docx", docx("start"))
    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, 1_000_000)
    {:ok, answers} = Agent.start_link(fn -> [] end)
    {:ok, engine} = Agent.start_link(fn -> :ok end)
    {:ok, dir: dir, drive: drive, clock: clock, answers: answers, engine: engine, me: self()}
  end

  ## Tools

  # The tests open one file, which may be another one than usual.
  defp room(ctx, file \\ nil) do
    file = file || ctx[:doc] || "f1"

    case Registry.lookup(@registry, {:file, file}) do
      [{pid, _}] ->
        pid

      [] ->
        %{drive: drive, clock: clock, answers: answers, me: test, engine: engine} = ctx

        options = %{
          file: file,
          state: ctx.dir,
          ticks: false,
          now: fn -> :atomics.get(clock, 1) end,
          base: &Drive.call(drive, &1, &2, &3),
          engine: fn ->
            with :ok <- Agent.get(engine, & &1),
                 do:
                   {:ok,
                    %{config: fn config, key, tag -> Map.merge(config, %{key: key, tag: tag}) end}}
          end,
          force_save: fn key, nonce ->
            send(test, {:force_save, key, nonce})

            Agent.get_and_update(answers, fn
              [a | rest] -> {a, rest}
              [] -> {:sent, []}
            end)
          end,
          departure: fn room, key, nonce ->
            send(test, {:departure, room, key, nonce, self()})
            receive do: (:end -> :ok)
          end
        }

        start_supervised!({Room, options}, id: make_ref())
    end
  end

  # The file process answers all earlier messages first.
  defp sync(ctx), do: :sys.get_state(room(ctx))
  defp advance(ctx, ms), do: :atomics.add(ctx.clock, 1, ms)
  defp now(ctx), do: :atomics.get(ctx.clock, 1)
  defp ask(ctx, request), do: GenServer.call(room(ctx), request)

  defp tick(ctx, ms, message \\ :autosave) do
    advance(ctx, ms)
    send(room(ctx), message)
    sync(ctx)
  end

  # As when the service is killed: only what is on the disk stays.
  defp kill(ctx) do
    pid = room(ctx)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    Process.sleep(20)
  end

  defp start(ctx, cap), do: ask(ctx, {:start, cap})

  defp open(ctx, user, opts \\ []) do
    cap = Drive.grant(ctx.drive, ctx[:doc] || "f1", user, opts)
    {:ok, sid, config} = start(ctx, cap)
    ask(ctx, {:socket, config.key, ctx.me})

    %{
      cap: cap,
      sid: sid,
      key: config.key,
      tag: config.tag,
      ident: config.editorConfig.user.id,
      config: config
    }
  end

  defp notice(ctx, p), do: ask(ctx, {:notice, p.sid})
  defp auth(ctx, p), do: ask(ctx, {:auth, p.sid})
  defp change(ctx, p), do: assert(ask(ctx, {:changed, p.sid}))
  defp the(ctx, key), do: sync(ctx).rooms[key]

  # What a finished callback of the engine brings.
  defp export(ctx, p, data, opts \\ []) do
    {:ok, parts} = Package.parts(p.config.document.fileType, data)
    advance(ctx, 1)

    e = %{
      status: opts[:status] || 6,
      user: opts[:user] || p.ident,
      userdata: opts[:nonce],
      unchanged: opts[:unchanged] || false,
      position: now(ctx) * 1_000_000,
      data: data,
      digest: :crypto.hash(:sha256, data),
      parts: parts
    }

    ask(ctx, {:export, p.key, e})
  end

  defp asked(p) do
    key = p.key
    assert_receive {:force_save, ^key, nonce}
    nonce
  end

  defp answers(ctx, list), do: Agent.update(ctx.answers, fn _ -> List.wrap(list) end)

  # The answer of the engine to a command arrives from another process.
  defp settled(ctx, p) do
    Process.sleep(10)
    the(ctx, p.key)
  end

  # One edit that the autosave publishes.
  defp autosaved(ctx, p, data) do
    change(ctx, p)
    tick(ctx, 3_000)
    nonce = asked(p)
    assert export(ctx, p, data, nonce: nonce) == :ok
  end

  defp version(ctx), do: Drive.get(ctx.drive, "f1").version
  defp content(ctx), do: Drive.get(ctx.drive, "f1").data
  defp pending(ctx), do: Pending.inventory(ctx.dir)
  defp big(text), do: docx(text, extra: [{"word/media/a.bin", :crypto.strong_rand_bytes(@big)}])

  ## Opening

  test "the configuration gives exactly the rights of the grant", ctx do
    p = open(ctx, "7")
    c = p.config

    assert %{documentType: "word", document: %{fileType: "docx", title: "Отчёт.docx", key: key}} =
             c

    assert key == p.key

    assert c.document.permissions == %{
             edit: true,
             review: true,
             comment: true,
             download: false,
             print: false
           }

    assert c.editorConfig.mode == "edit"
    assert c.editorConfig.coEditing == %{mode: "fast", change: false}
    assert c.editorConfig.customization == %{forcesave: true, autosave: true, plugins: false}
    assert c.editorConfig.user.name == "Имя 7"
    assert Drive.calls(ctx.drive, :opened) == [{p.cap, %{}}]
    assert notice(ctx, p) == "live"

    v = open(ctx, "8", edit: false)
    assert v.config.editorConfig.mode == "view"
    refute Map.has_key?(v.config.editorConfig, :coEditing)
    assert Enum.all?(Map.values(v.config.document.permissions), &(&1 == false))
    refute v.key == p.key
    assert length(Drive.calls(ctx.drive, :opened)) == 1
  end

  test "a grant that is gone, a big file and a foreign file open nothing", ctx do
    cap = Drive.grant(ctx.drive, "f1", "7")
    Drive.revoke(ctx.drive, cap)
    assert start(ctx, cap) == {:error, :unavailable}
    assert start(ctx, "unknown") == {:error, :unavailable}

    for info <- [%{size: 0}, %{size: 104_857_601}, %{id: "other"}, %{name: "a.odt"}] do
      good = %{id: "f1", version: 1, name: "a.docx", user: "7", label: "x", edit: true, size: 5}
      Drive.next(ctx.drive, :info, {:ok, Map.merge(good, info)})
      assert start(ctx, Drive.grant(ctx.drive, "f1", "7")) == {:error, :unavailable}
    end

    assert sync(ctx).rooms == %{}
    assert Drive.live(ctx.drive) == []
  end

  test "without the engine only a person with rights learns the reason", ctx do
    Agent.update(ctx.engine, fn _ -> {:error, :stopped} end)
    assert start(ctx, Drive.grant(ctx.drive, "f1", "7")) == {:error, :stopped}
    assert start(ctx, "stranger") == {:error, :unavailable}
    Agent.update(ctx.engine, fn _ -> {:error, :unavailable} end)
    assert start(ctx, Drive.grant(ctx.drive, "f1", "7")) == {:error, :unavailable}
    assert Drive.live(ctx.drive) == []
    assert sync(ctx).sessions == %{}
    Agent.update(ctx.engine, fn _ -> :ok end)
    open(ctx, "7")
  end

  test "no editor without a recorded opening version, and nothing is left of it", ctx do
    Drive.next(ctx.drive, :opened, {:error, :unavailable})
    assert start(ctx, Drive.grant(ctx.drive, "f1", "7")) == {:error, :unavailable}
    assert %{rooms: r, sessions: s, tags: t} = sync(ctx)
    assert {r, s, t} == {%{}, %{}, %{}}
    p = open(ctx, "7")
    Drive.next(ctx.drive, :opened, {:error, :unavailable})
    assert start(ctx, Drive.grant(ctx.drive, "f1", "8")) == {:error, :unavailable}
    assert the(ctx, p.key).users == [{p.ident, p.cap}]
    assert auth(ctx, p) == {:ok, p.key}
  end

  test "two editors share a room; the third and a second window are told why", ctx do
    a = open(ctx, "7")
    assert {:error, {:occupied, mine}} = start(ctx, Drive.grant(ctx.drive, "f1", "7"))
    assert mine =~ "уже открыт у вас"
    b = open(ctx, "8")
    assert b.key == a.key
    assert {:error, {:occupied, full}} = start(ctx, Drive.grant(ctx.drive, "f1", "9"))
    assert full =~ "уже правят двое"
    assert {:error, {:occupied, ^mine}} = start(ctx, Drive.grant(ctx.drive, "f1", "8"))
    # A reader always gets in, a stranger learns nothing.
    refute open(ctx, "9", edit: false).key == a.key
    assert start(ctx, "stranger") == {:error, :unavailable}
    assert length(the(ctx, a.key).users) == 2
  end

  test "nobody joins before the first editor is connected", ctx do
    {:ok, _, _} = start(ctx, Drive.grant(ctx.drive, "f1", "7"))
    assert start(ctx, Drive.grant(ctx.drive, "f1", "8")) == {:error, :unavailable}
  end

  test "an editor whose rights are gone does not block the next one", ctx do
    for fields <- [[live: false], [edit: false]] do
      a = open(ctx, "7")
      Drive.change(ctx.drive, a.cap, fields)
      b = open(ctx, "8")
      refute b.key == a.key
      assert auth(ctx, a) == :error
      assert sync(ctx).quarantine[a.key]
      ask(ctx, {:done, b.key})
    end
  end

  test "sessions are limited, dead ones do not count", ctx do
    viewers = for i <- 1..64, do: open(ctx, "v#{i}", edit: false)
    assert start(ctx, Drive.grant(ctx.drive, "f1", "x", edit: false)) == {:error, :unavailable}
    send(room(ctx), {:DOWN, make_ref(), :process, self(), :x})
    [first | _] = viewers
    assert ask(ctx, {:done, first.key}) == {:ok, :ok}
    open(ctx, "y", edit: false)
  end

  test "a launch that never connects ends, a connected one does not", ctx do
    {:ok, sid, config} = start(ctx, Drive.grant(ctx.drive, "f1", "7"))
    tick(ctx, 59_000, :sweep)
    assert the(ctx, config.key)
    tick(ctx, 1_000, :sweep)
    refute the(ctx, config.key)
    assert ask(ctx, {:notice, sid}) == "denied"
    assert Drive.live(ctx.drive) == []

    p = open(ctx, "7")
    tick(ctx, 181_000, :sweep)
    assert the(ctx, p.key)
  end

  test "a slow line is no reason to end a launch while its page is there", ctx do
    {:ok, sid, config} = start(ctx, Drive.grant(ctx.drive, "f1", "7"))

    for _ <- 1..15 do
      tick(ctx, 50_000, :sweep)
      assert ask(ctx, {:notice, sid}) == "live"
    end

    # Nobody else's question counts.
    tick(ctx, 50_000, :sweep)
    assert ask(ctx, {:notice, "stranger"}) == "denied"
    tick(ctx, 10_000, :sweep)
    refute the(ctx, config.key)
  end

  # The page of somebody whose editor is not there asks on, also for files of the document.
  defp waits(ctx, sid, ms) do
    for _ <- 1..div(ms, 5_000) do
      tick(ctx, 5_000, :sweep)
      assert ask(ctx, {:notice, sid}) == "live"
      assert {:ok, _} = ask(ctx, {:auth, sid})
    end
  end

  defp comes(ctx, user, opts \\ []),
    do: start(ctx, Drive.grant(ctx.drive, ctx[:doc] || "f1", user, opts))

  test "an editor that is not there keeps nobody else out for longer than three minutes", ctx do
    client = [external: true]

    for {first, other} <- [{client, []}, {[], client}, {[], []}] do
      {:ok, sid, config} = comes(ctx, "7", first)
      waits(ctx, sid, 175_000)
      assert comes(ctx, "8", other) == {:error, :unavailable}
      waits(ctx, sid, 5_000)
      assert {:ok, next, %{editorConfig: %{mode: "edit"}} = again} = comes(ctx, "8", other)
      refute again.key == config.key
      # The page reads that it has to open the document again, and may no more.
      assert ask(ctx, {:notice, sid}) == "denied"
      assert ask(ctx, {:auth, sid}) == :error
      assert ask(ctx, {:again, sid}) == :error
      # The new one has as much time.
      waits(ctx, next, 175_000)
      assert comes(ctx, "9") == {:error, :unavailable}
      assert {version(ctx), pending(ctx)} == {1, []}
      kill(ctx)
    end
  end

  test "a slow editor keeps its document as long as nobody else needs it", ctx do
    {:ok, sid, config} = comes(ctx, "7")
    waits(ctx, sid, 900_000)
    # A reader does not.
    assert {:ok, _, %{editorConfig: %{mode: "view"}}} = comes(ctx, "8", edit: false)
    assert ask(ctx, {:notice, sid}) == "live"
    ask(ctx, {:socket, config.key, ctx.me})
    assert ask(ctx, {:changed, sid})
    # Now it is there, and the other one joins it.
    assert {:ok, _, again} = comes(ctx, "8")
    assert again.key == config.key
  end

  test "the PDF form of an editor that is not there is free for somebody else, too", ctx do
    pdf_file(ctx)
    {:ok, sid, _} = comes(ctx, "7")
    assert {:ok, _, %{editorConfig: %{mode: "view"}}} = comes(ctx, "8")
    waits(ctx, sid, 180_000)
    assert {:ok, _, %{editorConfig: %{mode: "edit"}}} = comes(ctx, "8")
  end

  test "nobody gets more time by opening the document again", ctx do
    again = fn sid, _ ->
      {:ok, next, _} = ask(ctx, {:again, sid})
      next
    end

    anew = fn user ->
      fn sid, client ->
        assert ask(ctx, {:farewell, sid}) == :ok
        {:ok, next, _} = comes(ctx, user, external: true, client: client)
        next
      end
    end

    # The editor was there for a moment, and then the document was opened anew.
    seen = fn sid, client ->
      {:ok, key} = ask(ctx, {:auth, sid})
      ask(ctx, {:socket, key, ctx.me})
      ask(ctx, {:done, key})
      {:ok, next, _} = comes(ctx, "1", external: true, client: client)
      next
    end

    # With the button, from the Drive, and by two people of one client in turn.
    for {open, client} <- [{again, 1}, {anew.("1"), 1}, {anew.("2"), 1}, {seen, 1}] do
      {:ok, sid, _} = comes(ctx, "1", external: true, client: client)

      sid =
        Enum.reduce(1..3, sid, fn _, sid ->
          waits(ctx, sid, 50_000)
          open.(sid, client)
        end)

      waits(ctx, sid, 25_000)
      assert comes(ctx, "8") == {:error, :unavailable}
      waits(ctx, sid, 5_000)
      assert {:ok, _, %{editorConfig: %{mode: "edit"}}} = comes(ctx, "8")
      kill(ctx)
    end
  end

  test "only the time without an editor counts, and it is forgotten", ctx do
    {:ok, sid, config} = comes(ctx, "7")
    waits(ctx, sid, 120_000)
    ask(ctx, {:socket, config.key, ctx.me})
    tick(ctx, 5_000, :sweep)
    tick(ctx, 100_000, :sweep)
    ask(ctx, {:done, config.key})

    # Two minutes were used up before, and not the time with an editor.
    {:ok, sid, _} = comes(ctx, "7")
    waits(ctx, sid, 50_000)
    assert comes(ctx, "8") == {:error, :unavailable}
    waits(ctx, sid, 15_000)
    assert ask(ctx, {:farewell, sid}) == :ok
    {:ok, sid, _} = comes(ctx, "8")
    ask(ctx, {:farewell, sid})
    for _ <- 1..40, do: tick(ctx, 5_000, :sweep)

    {:ok, sid, _} = comes(ctx, "7")
    waits(ctx, sid, 175_000)
    assert comes(ctx, "8") == {:error, :unavailable}
  end

  test "who leaves before the editor is there leaves the document free", ctx do
    {:ok, sid, config} = start(ctx, Drive.grant(ctx.drive, "f1", "7"))
    assert ask(ctx, {:farewell, sid}) == :ok
    # The engine has never heard of this document.
    refute_receive {:force_save, _, _}, 20
    # A window that stays goes on.
    assert the(ctx, config.key)
    refute open(ctx, "8").key == config.key
    assert ask(ctx, {:notice, sid}) == "denied"
    assert version(ctx) == 1
  end

  test "the same page may leave and come with the same grant", ctx do
    cap = Drive.grant(ctx.drive, "f1", "7")
    {:ok, sid, config} = start(ctx, cap)
    ask(ctx, {:farewell, sid})
    assert {:ok, _, again} = start(ctx, cap)
    refute again.key == config.key
    assert Drive.live(ctx.drive) == [cap]
  end

  ## An editor that never came to life

  test "the page opens the document again at once, and nothing is left of the first try", ctx do
    # Before the editor was connected, and after.
    for open <- [&start(ctx, Drive.grant(ctx.drive, "f1", &1)), &connected(ctx, &1)] do
      {:ok, sid, config} = open.("7")
      assert {:ok, next, again} = ask(ctx, {:again, sid})
      refute again.key == config.key
      refute again.editorConfig.user.id == config.editorConfig.user.id
      assert again.editorConfig.mode == "edit"
      assert ask(ctx, {:auth, sid}) == :error
      assert ask(ctx, {:notice, sid}) == "denied"
      assert ask(ctx, {:auth, next}) == {:ok, again.key}
      assert {length(Drive.live(ctx.drive)), version(ctx), pending(ctx)} == {1, 1, []}

      # It works like any other, and the next person finds it connected.
      ask(ctx, {:socket, again.key, ctx.me})
      assert ask(ctx, {:changed, next})
      assert open(ctx, "8").key == again.key
      ask(ctx, {:done, again.key})
    end
  end

  defp connected(ctx, user) do
    p = open(ctx, user)
    {:ok, p.sid, p.config}
  end

  test "trying again beside a colleague ends nothing for them", ctx do
    a = open(ctx, "7")
    change(ctx, a)
    {:ok, sid, config} = start(ctx, Drive.grant(ctx.drive, "f1", "8"))
    assert config.key == a.key
    assert {:ok, next, again} = ask(ctx, {:again, sid})
    assert again.key == a.key
    refute again.editorConfig.user.id == config.editorConfig.user.id
    assert auth(ctx, a) == {:ok, a.key}
    assert ask(ctx, {:auth, next}) == {:ok, a.key}
    assert [{first, _}, {second, _}] = the(ctx, a.key).users
    assert {first, second} == {a.ident, again.editorConfig.user.id}

    # The engine tells that the first try has left. That is nobody's work.
    gone = config.editorConfig.user.id
    ask(ctx, {:left, a.key, gone, a.ident})
    assert notice(ctx, a) == "saving"
    tick(ctx, 3_000)
    assert export(ctx, a, docx("one"), nonce: asked(a)) == :ok
    assert {version(ctx), pending(ctx), Drive.copies(ctx.drive)} == {2, [], []}
  end

  test "the one who came first may try again too", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    assert {:ok, _, again} = ask(ctx, {:again, a.sid})
    assert again.key == b.key
    assert auth(ctx, b) == {:ok, b.key}
    change(ctx, b)
    tick(ctx, 3_000)
    assert export(ctx, b, docx("one"), nonce: asked(b)) == :ok
    assert version(ctx) == 2
  end

  test "whoever has typed here is not opened again", ctx do
    p = open(ctx, "7")
    change(ctx, p)
    assert ask(ctx, {:again, p.sid}) == {:error, :unavailable}
    assert auth(ctx, p) == {:ok, p.key}
    autosaved(ctx, p, docx("one"))
    assert ask(ctx, {:again, p.sid}) == {:error, :unavailable}
    assert auth(ctx, p) == {:ok, p.key}

    # Nor beside the unsaved work of somebody who has left.
    a = open(ctx, "8")
    change(ctx, a)
    ask(ctx, {:done, p.key})
    b = open(ctx, "7")
    c = open(ctx, "8")
    change(ctx, b)
    {:ok, nonce} = ask(ctx, {:left, b.key, b.ident, c.ident})
    assert {:error, :unavailable} = ask(ctx, {:again, c.sid})
    assert auth(ctx, c) == {:ok, c.key}
    assert export(ctx, b, docx("two"), nonce: nonce) == :ok
  end

  test "without the right there is no second try", ctx do
    {:ok, sid, config} = start(ctx, Drive.grant(ctx.drive, "f1", "7"))
    Drive.revoke(ctx.drive, the(ctx, config.key).writer)
    assert ask(ctx, {:again, sid}) == :error
    assert ask(ctx, {:again, "stranger"}) == :error
  end

  test "a reader tries again as well", ctx do
    p = open(ctx, "7", edit: false)
    assert {:ok, next, again} = ask(ctx, {:again, p.sid})
    refute again.key == p.key
    assert again.editorConfig.mode == "view"
    assert ask(ctx, {:auth, next}) == {:ok, again.key}
    assert length(Drive.live(ctx.drive)) == 1
  end

  test "trying again makes no second copy of the work that waited", ctx do
    p = open(ctx, "7")
    change(ctx, p)
    Drive.next(ctx.drive, :finish, {:error, :failed})
    Drive.next(ctx.drive, :outcome, {:error, :failed})
    assert export(ctx, p, docx("lost")) == :error
    assert length(pending(ctx)) == 1
    kill(ctx)
    Drive.replace(ctx.drive, "f1", docx("outside"))
    {:ok, sid, _} = start(ctx, Drive.grant(ctx.drive, "f1", "7"))
    assert length(Drive.copies(ctx.drive)) == 1
    assert {:ok, next, _} = ask(ctx, {:again, sid})
    assert {:ok, _, _} = ask(ctx, {:again, next})
    assert {length(Drive.copies(ctx.drive)), pending(ctx)} == {1, []}
  end

  test "a viewer may reconnect for a minute; an editor is never dropped by that", ctx do
    test = self()

    connect = fn key ->
      spawn(fn ->
        GenServer.call(room(ctx), {:socket, key, self()}) && send(test, :in)
        receive do: (:end -> :ok)
      end)
    end

    for {edit, alive} <- [{false, false}, {true, true}] do
      {:ok, _, %{key: key}} = start(ctx, Drive.grant(ctx.drive, "f1", "7", edit: edit))
      pid = connect.(key)
      assert_receive :in
      Process.exit(pid, :kill)
      Process.sleep(10)
      tick(ctx, 59_000, :sweep)
      assert the(ctx, key)
      pid = connect.(key)
      assert_receive :in
      tick(ctx, 60_000, :sweep)
      assert the(ctx, key)
      Process.exit(pid, :kill)
      Process.sleep(10)
      tick(ctx, 60_000, :sweep)
      assert the(ctx, key) != nil == alive
    end
  end

  test "a new version ends old views at the next start, not the editor's own", ctx do
    v = open(ctx, "8", edit: false)
    p = open(ctx, "7")
    assert export(ctx, p, docx("new")) == :ok
    assert version(ctx) == 2
    Drive.replace(ctx.drive, "f1", docx("outside"))
    w = open(ctx, "9", edit: false)
    refute the(ctx, v.key)
    assert the(ctx, p.key)
    assert the(ctx, w.key)
  end

  test "the process of a file ends with its last trace", ctx do
    p = open(ctx, "7", edit: false)
    pid = room(ctx)
    ref = Process.monitor(pid)
    ask(ctx, {:done, p.key})
    send(pid, :sweep)
    refute_receive {:DOWN, ^ref, _, _, _}, 50
    assert ask(ctx, {:tagged, p.key, p.tag})
    refute ask(ctx, {:tagged, p.key, "other"})
    advance(ctx, 1_400_000)
    send(pid, :sweep)
    assert_receive {:DOWN, ^ref, _, _, :normal}
  end

  ## Rights

  test "every request asks the Drive again", ctx do
    p = open(ctx, "7")
    assert auth(ctx, p) == {:ok, p.key}

    for fields <- [[edit: false], [live: false]] do
      Drive.change(ctx.drive, p.cap, edit: true, live: true)
      assert auth(ctx, p) == {:ok, p.key}
      Drive.change(ctx.drive, p.cap, fields)
      assert auth(ctx, p) == :error
      assert notice(ctx, p) == "denied"
    end

    Drive.change(ctx.drive, p.cap, edit: true, live: true)
    Drive.next(ctx.drive, :check, {:error, :unavailable})
    assert auth(ctx, p) == :error
    Drive.next(ctx.drive, :check, {:error, :unavailable})
    assert notice(ctx, p) == "pending"
    assert ask(ctx, {:auth, "unknown"}) == :error
    assert ask(ctx, {:notice, "unknown"}) == "denied"
  end

  test "lost rights of one author close the room for both", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    assert auth(ctx, b) == {:ok, a.key}
    Drive.change(ctx.drive, a.cap, edit: false)
    assert auth(ctx, b) == :error
    assert auth(ctx, a) == :error
    assert notice(ctx, b) == "denied"
    assert sync(ctx).quarantine[a.key]
    # Whoever still has rights starts again.
    refute open(ctx, "8").key == a.key
  end

  test "a session ends after 20 idle minutes; traffic renews it, a status request does not",
       ctx do
    p = open(ctx, "7", edit: false)
    advance(ctx, 1_100_000)
    assert auth(ctx, p) == {:ok, p.key}
    advance(ctx, 1_100_000)
    assert notice(ctx, p) == "live"
    advance(ctx, 100_000)
    assert notice(ctx, p) == "denied"
    assert auth(ctx, p) == :error
  end

  test "a changed file refuses the editor and is named to the person", ctx do
    p = open(ctx, "7")
    Drive.replace(ctx.drive, "f1", docx("outside"))
    assert auth(ctx, p) == :error
    assert notice(ctx, p) == "conflict"
  end

  ## The engine reads the document

  test "the source is one version, block by block, with rights each time", ctx do
    data = big("source")
    Drive.file(ctx.drive, "f1", "a.docx", data)
    p = open(ctx, "7")
    assert {:ok, %{total: total, version: 1}} = ask(ctx, {:source, p.key})
    assert total == byte_size(data)
    blocks = for at <- 0..(total - 1)//1_048_576, do: elem(ask(ctx, {:read, p.key, 1, at}), 1)
    assert IO.iodata_to_binary(blocks) == data
    assert ask(ctx, {:read, p.key, 2, 0}) == :error
    assert ask(ctx, {:read, p.key, 1, total}) == :error
    Drive.revoke(ctx.drive, p.cap)
    assert ask(ctx, {:read, p.key, 1, 0}) == :error
    assert ask(ctx, {:source, p.key}) == :error
    assert ask(ctx, {:source, "unknown"}) == :error
  end

  ## Autosave

  test "saves after a pause, and only a receipt counts as saved", ctx do
    p = open(ctx, "7")
    change(ctx, p)
    assert notice(ctx, p) == "saving"
    tick(ctx, 2_900)
    refute_received {:force_save, _, _}
    tick(ctx, 100)
    nonce = asked(p)
    assert nonce =~ ~r/\Aauto-[0-9a-f]{32}\z/
    # Neither the accepted command nor time is a receipt.
    settled(ctx, p)
    assert notice(ctx, p) == "saving"
    assert export(ctx, p, docx("one"), nonce: nonce) == :ok
    assert notice(ctx, p) == "saved"
    assert {version(ctx), content(ctx)} == {2, docx("one")}
    assert pending(ctx) == []
    assert auth(ctx, p) == {:ok, p.key}
  end

  test "typing without a pause is saved after 30 s, slow typing is no pause", ctx do
    p = open(ctx, "7")

    for _ <- 1..14 do
      change(ctx, p)
      tick(ctx, 2_100)
    end

    refute_received {:force_save, _, _}
    change(ctx, p)
    tick(ctx, 600)
    asked(p)
  end

  test "one command at a time, and changes during it are saved again", ctx do
    p = open(ctx, "7")
    change(ctx, p)
    tick(ctx, 3_000)
    nonce = asked(p)
    change(ctx, p)
    tick(ctx, 10_000)
    refute_received {:force_save, _, _}
    assert export(ctx, p, docx("one"), nonce: nonce) == :ok
    assert notice(ctx, p) == "saving"
    tick(ctx, 100)
    assert export(ctx, p, docx("two"), nonce: asked(p)) == :ok
    assert notice(ctx, p) == "saved"
    assert version(ctx) == 3
  end

  test "a change just before the command is sent again: it takes another way", ctx do
    p = open(ctx, "7")
    change(ctx, p)
    advance(ctx, 1)
    ask(ctx, {:save_now, p.sid})
    tick(ctx, 100)
    nonce = asked(p)
    assert export(ctx, p, docx("one"), nonce: nonce) == :ok
    assert notice(ctx, p) == "saving"
    tick(ctx, 3_000)
    asked(p)
  end

  test "equal content publishes no version but is a receipt", ctx do
    p = open(ctx, "7")
    autosaved(ctx, p, docx("start", time: 5))
    # The bytes of the first export are the ones of the file itself.
    assert version(ctx) == 2
    autosaved(ctx, p, docx("start", time: 6))
    assert version(ctx) == 2
    assert notice(ctx, p) == "saved"
  end

  test "a save request skips the pause; reading the state does not", ctx do
    p = open(ctx, "7")
    change(ctx, p)
    tick(ctx, 600)
    assert notice(ctx, p) == "saving"
    tick(ctx, 0)
    refute_received {:force_save, _, _}
    assert ask(ctx, {:save_now, p.sid}) == "saving"
    tick(ctx, 0)
    asked(p)
  end

  test "viewers and strangers cause no save", ctx do
    v = open(ctx, "8", edit: false)
    assert ask(ctx, {:changed, v.sid})
    refute ask(ctx, {:changed, "unknown"})
    ask(ctx, {:save_now, v.sid})
    tick(ctx, 40_000)
    refute_received {:force_save, _, _}
  end

  test "without the callback the command failed after a minute", ctx do
    p = open(ctx, "7")
    answers(ctx, :unknown)
    change(ctx, p)
    tick(ctx, 3_000)
    asked(p)
    settled(ctx, p)
    tick(ctx, 59_000)
    refute_received {:force_save, _, _}
    assert notice(ctx, p) == "saving"
    tick(ctx, 1_000)
    assert notice(ctx, p) == "pending"
    tick(ctx, 15_000)
    asked(p)
  end

  test "a refusal is repeated with growing pauses and shown", ctx do
    p = open(ctx, "7")
    answers(ctx, [:refused, :refused, :refused, :refused, :refused])
    change(ctx, p)
    tick(ctx, 3_000)
    asked(p)
    settled(ctx, p)

    for wait <- [5_000, 15_000, 30_000, 60_000] do
      tick(ctx, wait - 100)
      refute_received {:force_save, _, _}
      tick(ctx, 100)
      asked(p)
      settled(ctx, p)
      assert notice(ctx, p) == "pending"
    end
  end

  test "`none` is a receipt only for changes before an accepted export", ctx do
    p = open(ctx, "7")
    answers(ctx, [:none, :none, :none])
    change(ctx, p)
    tick(ctx, 3_000)
    asked(p)
    settled(ctx, p)
    # No export at all: the engine must be asked again.
    assert notice(ctx, p) == "saving"
    # The save button exports without our nonce.
    assert export(ctx, p, docx("button")) == :ok
    tick(ctx, 5_000)
    asked(p)
    settled(ctx, p)
    assert notice(ctx, p) == "saved"

    change(ctx, p)
    Drive.next(ctx.drive, :finish, {:error, :unavailable})
    Drive.next(ctx.drive, :outcome, {:error, :unavailable})
    assert export(ctx, p, docx("fails")) == :error
    tick(ctx, 3_000)
    refute_received {:force_save, _, _}
    assert notice(ctx, p) == "pending"
  end

  test "a result that never arrived is asked for again", ctx do
    p = open(ctx, "7")
    change(ctx, p)
    tick(ctx, 3_000)
    nonce = asked(p)
    settled(ctx, p)
    assert ask(ctx, {:unsaved, p.key, nonce}) == :ok
    assert notice(ctx, p) == "pending"
    tick(ctx, 5_000)
    assert export(ctx, p, docx("one"), nonce: asked(p)) == :ok
    assert notice(ctx, p) == "saved"
  end

  test "a foreign or late nonce confirms nothing by itself", ctx do
    p = open(ctx, "7")
    change(ctx, p)
    tick(ctx, 3_000)
    nonce = asked(p)
    assert export(ctx, p, docx("one"), nonce: "auto-" <> String.duplicate("0", 32)) == :ok
    assert notice(ctx, p) == "saving"
    assert the(ctx, p.key).auto.nonce == nonce
  end

  test "both editors share one command, and both are asked before it is published", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, a)
    change(ctx, b)
    tick(ctx, 3_000)
    nonce = asked(a)
    refute_received {:force_save, _, _}
    assert export(ctx, b, docx("both"), nonce: nonce) == :ok
    assert version(ctx) == 2
    assert [{cap, %{peer: peer}}] = Drive.calls(ctx.drive, :finish)
    assert {cap, peer} == {b.cap, a.cap}
    assert notice(ctx, a) == "saved"
  end

  test "who has only looked on is no author of the save", ctx do
    a = open(ctx, "7")
    b = open(ctx, "1000000000001", external: false)

    silent = fn op ->
      ctx.drive |> Drive.calls(op) |> List.last() |> elem(1) |> Map.get(:silent)
    end

    save = fn who, text ->
      tick(ctx, 3_000)
      assert export(ctx, who, docx(text), nonce: asked(a)) == :ok
      silent.(:finish)
    end

    change(ctx, a)
    assert save.(a, "one") == true
    change(ctx, b)
    # The engine may name the other one.
    assert save.(a, "two") == nil
    change(ctx, a)
    change(ctx, b)
    assert save.(b, "three") == nil
    change(ctx, b)
    assert save.(b, "four") == true

    # The answer was lost, and the second try says the same, whatever happens meanwhile.
    change(ctx, a)
    Drive.next(ctx.drive, :finish, {:error, :unavailable})
    Drive.next(ctx.drive, :outcome, {:error, :unavailable})
    tick(ctx, 3_000)
    assert export(ctx, a, docx("five"), nonce: asked(a)) == :error
    change(ctx, b)
    tick(ctx, 5_000, :sweep)
    assert content(ctx) == docx("five")
    assert silent.(:finish) == true

    # A copy is told in the same way.
    tick(ctx, 60_000)
    assert export(ctx, b, docx("six"), nonce: asked(a)) == :ok
    Drive.replace(ctx.drive, "f1", docx("outside"))
    change(ctx, b)
    assert export(ctx, b, docx("seven")) == :ok
    assert silent.(:recovery_finish) == true
    change(ctx, a)
    assert export(ctx, b, docx("eight")) == :ok
    assert silent.(:recovery_finish) == nil
  end

  ## Publication

  test "a large file is published in blocks, other requests go on meanwhile", ctx do
    p = open(ctx, "7")
    data = big("large")
    test = self()
    spawn_link(fn -> send(test, {:done, export(ctx, p, data)}) end)
    for _ <- 1..20, do: assert(auth(ctx, p) == {:ok, p.key})
    assert_receive {:done, :ok}, 5000
    assert content(ctx) == data
    assert length(Drive.calls(ctx.drive, :chunk)) == 3
    assert auth(ctx, p) == {:ok, p.key}
  end

  test "the private record is on disk before the finish and leaves after it", ctx do
    p = open(ctx, "7")
    %{drive: drive, dir: dir} = ctx
    test = self()

    :sys.replace_state(room(ctx), fn s ->
      %{
        s
        | base: fn op, cap, fields ->
            if op == :finish,
              do:
                send(test, {:pending, for(f <- Pending.inventory(dir), do: Pending.read(dir, f))})

            Drive.call(drive, op, cap, fields)
          end
      }
    end)

    data = docx("one")
    assert export(ctx, p, data) == :ok
    assert_received {:pending, [{:ok, meta, ^data}]}

    assert %{
             "upload" => "u" <> _,
             "submitter" => "7",
             "version" => 1,
             "original_name" => "Отчёт.docx"
           } = meta

    assert pending(ctx) == []
  end

  test "no private record, no publication", ctx do
    p = open(ctx, "7")
    File.write!(Path.join(ctx.dir, "docs-recovery.key"), "damaged")
    change(ctx, p)
    assert export(ctx, p, docx("one")) == :error
    assert version(ctx) == 1
    assert notice(ctx, p) == "pending"
    assert [{_, _}] = Drive.calls(ctx.drive, :abandon)
  end

  test "a full disk is named, and the next export can succeed", ctx do
    p = open(ctx, "7")
    PerimetrCloud.Files.mkdir!(Pending.dir(ctx.dir))
    filler = Path.join(Pending.dir(ctx.dir), "filler")
    {:ok, file} = :file.open(filler, [:write, :raw])
    :file.position(file, 2 * 1024 * 1_048_576)
    :file.truncate(file)
    change(ctx, p)
    assert export(ctx, p, docx("one")) == :error
    assert notice(ctx, p) == "full"
    File.rm!(filler)
    assert export(ctx, p, docx("one")) == :ok
    assert version(ctx) == 2
    refute notice(ctx, p) == "full"
  end

  test "repeated and older callbacks publish nothing", ctx do
    p = open(ctx, "7")
    assert export(ctx, p, docx("one")) == :ok
    {:ok, parts} = Package.parts("docx", docx("old"))

    old = %{
      status: 6,
      user: p.ident,
      userdata: nil,
      unchanged: false,
      position: 5,
      data: docx("old"),
      digest: "x",
      parts: parts
    }

    assert ask(ctx, {:export, p.key, old}) == :error
    assert export(ctx, p, docx("two"), user: "9-forged") == :error
    assert ask(ctx, {:export, "unknown", old}) == :error
    assert version(ctx) == 2
  end

  test "the lost answer of a finish: the receipt decides", ctx do
    p = open(ctx, "7")
    Drive.next(ctx.drive, :finish, :lost)
    change(ctx, p)
    assert export(ctx, p, docx("one")) == :ok
    assert version(ctx) == 2
    assert pending(ctx) == []
    assert export(ctx, p, docx("two")) == :ok
    assert version(ctx) == 3
  end

  test "an unknown result is kept and resolved later, never published twice", ctx do
    p = open(ctx, "7")
    Drive.next(ctx.drive, :finish, :lost)
    Drive.next(ctx.drive, :outcome, [{:error, :unavailable}, {:error, :unavailable}])
    change(ctx, p)
    assert export(ctx, p, docx("one")) == :error
    assert [_] = pending(ctx)
    assert notice(ctx, p) == "pending"
    tick(ctx, 0, :sweep)
    assert [_] = pending(ctx)
    # The pause grows, so the next attempt is not at once.
    tick(ctx, 3_000, :sweep)
    assert [_] = pending(ctx)
    tick(ctx, 1_000, :sweep)
    assert pending(ctx) == []
    assert version(ctx) == 2
    assert Drive.copies(ctx.drive) == []
    assert length(Drive.calls(ctx.drive, :finish)) == 1
    assert auth(ctx, p) == {:ok, p.key}
  end

  test "a finish that never arrived is repeated with the same upload", ctx do
    p = open(ctx, "7")
    Drive.next(ctx.drive, :finish, {:error, :unavailable})
    assert export(ctx, p, docx("one")) == :ok
    assert version(ctx) == 2
    assert [{_, %{upload: u}}, {_, %{upload: u}}] = Drive.calls(ctx.drive, :finish)
  end

  test "a new export never replaces one with an unknown result", ctx do
    p = open(ctx, "7")
    Drive.next(ctx.drive, :finish, {:error, :unavailable})
    Drive.next(ctx.drive, :outcome, List.duplicate({:error, :unavailable}, 3))
    assert export(ctx, p, docx("one")) == :error
    [first] = pending(ctx)
    kept = File.read!(first)
    assert export(ctx, p, docx("two")) == :error
    # The same edits again need no second record.
    assert export(ctx, p, docx("one", time: 9)) == :error
    assert length(pending(ctx)) == 2
    assert File.read!(first) == kept
    tick(ctx, 5_000, :sweep)
    assert content(ctx) == docx("one")
    assert [_] = pending(ctx)
    assert notice(ctx, p) == "pending"
  end

  ## Changes outside the editor

  test "a file changed outside becomes a separate copy, never a new version", ctx do
    p = open(ctx, "7")
    change(ctx, p)
    Drive.replace(ctx.drive, "f1", docx("outside"))
    assert export(ctx, p, docx("mine")) == :ok
    assert content(ctx) == docx("outside")
    assert [%{user: "7", version: 1, data: data}] = Drive.copies(ctx.drive)
    assert data == docx("mine")
    assert notice(ctx, p) == "copy"
    assert pending(ctx) == []
    # The same content again makes no second copy.
    assert export(ctx, p, docx("mine", time: 4)) == :ok
    assert length(Drive.copies(ctx.drive)) == 1
  end

  test "changed outside between the check and the finish", ctx do
    p = open(ctx, "7")
    Drive.next(ctx.drive, :finish, {:error, :conflict})
    assert export(ctx, p, docx("mine")) == :ok
    assert version(ctx) == 1
    assert [_] = Drive.copies(ctx.drive)
    assert pending(ctx) == []
    # This room only makes copies from now on, and nobody joins it.
    Drive.replace(ctx.drive, "f1", docx("outside"))
    refute open(ctx, "8").key == p.key
  end

  test "an unknown finish and a change outside: a copy that names the upload", ctx do
    p = open(ctx, "7")
    Drive.next(ctx.drive, :finish, {:error, :unavailable})
    Drive.next(ctx.drive, :outcome, {:error, :unavailable})
    assert export(ctx, p, docx("mine")) == :error
    Drive.replace(ctx.drive, "f1", docx("outside"))
    tick(ctx, 5_000, :sweep)
    assert [%{data: data}] = Drive.copies(ctx.drive)
    assert data == docx("mine")
    assert content(ctx) == docx("outside")
    [{_, %{upload: u}} | _] = Drive.calls(ctx.drive, :finish)
    assert [{_, %{original_upload: ^u}}] = Drive.calls(ctx.drive, :recovery_begin)
    assert pending(ctx) == []
  end

  # What waits on the server for its copy.
  defp waiting(ctx) do
    for path <- pending(ctx),
        {:ok, meta, data} = Pending.read(ctx.dir, path),
        do: {meta["authors"], data}
  end

  test "without room for one more copy the last work waits on the server, and only that", ctx do
    p = open(ctx, "7")
    Drive.replace(ctx.drive, "f1", docx("outside"))
    full = {:error, :too_many_copies}

    # Refused at the start or at the end of the transfer.
    for {step, text} <- [
          {:recovery_begin, "one"},
          {:recovery_finish, "two"},
          {:recovery_begin, "two"}
        ] do
      change(ctx, p)
      Drive.next(ctx.drive, step, full)
      tick(ctx, 3_000)
      # The engine and the page may rely on it.
      assert export(ctx, p, docx(text), nonce: asked(p)) == :ok
      assert waiting(ctx) == [{["7"], docx(text)}]
      assert notice(ctx, p) == "copies"
      # Nobody else takes it while the document is open, see DriveWaiting.
      assert ask(ctx, :held) == pending(ctx)
    end

    # What is typed after that is not there yet.
    change(ctx, p)
    assert notice(ctx, p) == "saving"
    Drive.next(ctx.drive, :recovery_begin, full)
    tick(ctx, 3_000)
    assert export(ctx, p, docx("three"), nonce: asked(p)) == :ok
    assert notice(ctx, p) == "copies"

    # Somebody made room. Nobody has to type anything for it.
    tick(ctx, 5_000, :sweep)
    assert Drive.copies(ctx.drive) == []
    tick(ctx, 30_000, :sweep)
    assert [%{data: data, user: "7", version: 1}] = Drive.copies(ctx.drive)
    assert data == docx("three")
    assert {waiting(ctx), notice(ctx, p)} == {[], "copy"}
    # The engine sends the same once more in the end, which makes no second one.
    assert export(ctx, p, docx("three"), status: 2) == :ok
    assert length(Drive.copies(ctx.drive)) == 1
    assert ask(ctx, :held) == []
    assert content(ctx) == docx("outside")
  end

  test "the next export makes the copy too, and nothing waits any more", ctx do
    p = open(ctx, "7")
    change(ctx, p)
    Drive.replace(ctx.drive, "f1", docx("outside"))
    Drive.next(ctx.drive, :recovery_begin, {:error, :too_many_copies})
    assert export(ctx, p, docx("one")) == :ok
    change(ctx, p)
    assert export(ctx, p, docx("one and two")) == :ok
    assert [%{data: data}] = Drive.copies(ctx.drive)
    assert data == docx("one and two")
    assert {waiting(ctx), notice(ctx, p)} == {[], "copy"}
  end

  test "a tab that is closed without room for a copy loses nothing", ctx do
    full = {:error, :too_many_copies}

    # The engine sends the last words when nobody is there any more. The page has shown
    # something before, or the person has closed it at once.
    for {before, text} <- [{["one"], "one and last"}, {[], "only"}] do
      ctx = Map.put(ctx, :doc, text)
      Drive.file(ctx.drive, text, "Отчёт.docx", docx("start"))
      p = open(ctx, "1000000000001", external: true)
      change(ctx, p)
      Drive.replace(ctx.drive, text, docx("outside"))
      Drive.next(ctx.drive, :recovery_begin, List.duplicate(full, 5))
      for part <- before, do: assert(export(ctx, p, docx(part)) == :ok)
      assert export(ctx, p, docx(text), status: 2) == :ok
      assert waiting(ctx) == [{["1000000000001"], docx(text)}]
      assert the(ctx, p.key).closed

      # Still no room: it waits further, and the work goes on beside it.
      Drive.next(ctx.drive, :recovery_begin, [])
      Drive.next(ctx.drive, :restart_begin, [full, full])
      q = open(ctx, "1000000000001", external: true)
      assert notice(ctx, q) == "copies"
      change(ctx, q)
      assert notice(ctx, q) == "saving"
      tick(ctx, 3_000)
      assert export(ctx, q, docx("outside and new"), nonce: asked(q)) == :ok
      assert Drive.get(ctx.drive, text).data == docx("outside and new")
      assert notice(ctx, q) == "copies"
      assert [_] = waiting(ctx)

      # An employee has made room.
      for _ <- 1..2, do: tick(ctx, 30_000, :sweep)
      assert waiting(ctx) == []
      assert %{data: data, version: version} = List.last(Drive.copies(ctx.drive))
      assert {data, version} == {docx(text), 1}
      assert notice(ctx, q) == "copy"
      ask(ctx, {:done, q.key})
    end
  end

  test "a restart keeps all that waits, and each becomes a copy", ctx do
    full = {:error, :too_many_copies}
    old = crashed(ctx, "older")
    File.touch!(old, System.os_time(:second) - 100)
    crashed(ctx, "newer", version: 1)
    both = crashed(ctx, "both", authors: ["7", "8"])
    foreign = crashed(ctx, "foreign", file: "f2")
    Drive.next(ctx.drive, :restart_begin, List.duplicate(full, 10))
    p = open(ctx, "7")
    # Nothing says that the newer one holds the work of the older one.
    assert File.exists?(old)
    assert {["7"], docx("newer")} in waiting(ctx)
    assert File.exists?(both) and File.exists?(foreign)
    assert notice(ctx, p) == "copies"

    # The new work comes to a conflict as well and waits beside them.
    change(ctx, p)
    Drive.replace(ctx.drive, "f1", docx("outside"))
    Drive.next(ctx.drive, :recovery_begin, List.duplicate(full, 10))
    assert export(ctx, p, docx("newest")) == :ok
    mine = for {["7"], data} <- waiting(ctx), data != docx("foreign"), do: data
    assert Enum.sort(mine) == Enum.sort([docx("older"), docx("newer"), docx("newest")])
    assert File.exists?(both) and File.exists?(foreign)

    # The service stops hard. Everything is on the disk.
    kill(ctx)
    Drive.next(ctx.drive, :restart_begin, [])
    # Of both records the page names the one that was tried last.
    assert notice(ctx, open(ctx, "7")) in ["copy", "await_peer"]
    # The oldest comes first, so the copies stand in the order of the work.
    assert [%{data: first} | _] = copies = Drive.copies(ctx.drive)
    assert first == docx("older")
    made = for copy <- copies, do: copy.data
    assert Enum.sort(made) == Enum.sort([docx("older"), docx("newer"), docx("newest")])
    open(ctx, "8")
    assert length(Drive.copies(ctx.drive)) == 4
    assert pending(ctx) == [foreign]
  end

  test "two works of one person on different days both wait and both become copies", ctx do
    full = List.duplicate({:error, :too_many_copies}, 20)
    who = "1000000000001"
    a = open(ctx, who, external: true)
    change(ctx, a)
    Drive.replace(ctx.drive, "f1", docx("employee 1"))
    Drive.next(ctx.drive, :recovery_begin, full)
    assert export(ctx, a, docx("monday, first save")) == :ok
    change(ctx, a)
    # Within one document the newer save holds all of the older one.
    assert export(ctx, a, docx("monday"), status: 2) == :ok
    assert waiting(ctx) == [{[who], docx("monday")}]

    # The next day the file is opened again, without the work of the day before.
    Drive.next(ctx.drive, :restart_begin, full)
    b = open(ctx, who, external: true)
    assert notice(ctx, b) == "copies"
    change(ctx, b)
    Drive.replace(ctx.drive, "f1", docx("employee 2"))
    assert export(ctx, b, docx("tuesday"), status: 2) == :ok

    assert Enum.sort(waiting(ctx)) ==
             Enum.sort([{[who], docx("monday")}, {[who], docx("tuesday")}])

    assert Drive.copies(ctx.drive) == []

    # Somebody has made room.
    for op <- [:recovery_begin, :restart_begin], do: Drive.next(ctx.drive, op, [])
    c = open(ctx, who, external: true)
    assert notice(ctx, c) == "copy"
    made = for copy <- Drive.copies(ctx.drive), do: copy.data
    assert Enum.sort(made) == Enum.sort([docx("monday"), docx("tuesday")])
    assert pending(ctx) == []
  end

  test "no room for a copy after a conflict or an unknown finish loses nothing", ctx do
    p = open(ctx, "7")
    full = {:error, :too_many_copies}
    Drive.next(ctx.drive, :finish, {:error, :conflict})
    Drive.next(ctx.drive, :recovery_begin, full)
    assert export(ctx, p, docx("one")) == :ok
    assert {waiting(ctx), notice(ctx, p)} == {[{["7"], docx("one")}], "copies"}

    # The file has moved on, so the next person gets a room of their own.
    Drive.replace(ctx.drive, "f1", docx("outside"))
    q = open(ctx, "8")
    Drive.next(ctx.drive, :finish, {:error, :unavailable})
    Drive.next(ctx.drive, :outcome, {:error, :unavailable})
    assert export(ctx, q, docx("two")) == :error
    assert length(pending(ctx)) == 2
    Drive.replace(ctx.drive, "f1", docx("outside again"))
    Drive.next(ctx.drive, :recovery_begin, [full, full])
    tick(ctx, 5_000, :sweep)
    assert notice(ctx, q) == "copies"
    assert Enum.sort(waiting(ctx)) == Enum.sort([{["7"], docx("one")}, {["8"], docx("two")}])
    assert Drive.copies(ctx.drive) == []
    # Each of them gets their own in the end.
    for _ <- 1..3, do: tick(ctx, 30_000, :sweep)
    made = for copy <- Drive.copies(ctx.drive), do: {copy.user, copy.data}
    assert Enum.sort(made) == Enum.sort([{"7", docx("one")}, {"8", docx("two")}])
    assert pending(ctx) == []
  end

  test "what waits never takes the space that every save needs", ctx do
    p = open(ctx, "1000000000001", external: true)
    change(ctx, p)
    Drive.replace(ctx.drive, "f1", docx("outside"))
    Drive.next(ctx.drive, :recovery_begin, List.duplicate({:error, :too_many_copies}, 3))
    # Half of the space for records is taken already.
    other = Path.join(Pending.dir(ctx.dir), "big.incomplete")
    PerimetrCloud.Files.mkdir!(Pending.dir(ctx.dir))
    {:ok, file} = :file.open(other, [:write, :raw])
    {:ok, _} = :file.position(file, 1024 * 1_048_576)
    :ok = :file.truncate(file)
    :ok = :file.close(file)
    tick(ctx, 3_000)
    assert export(ctx, p, docx("one"), nonce: asked(p)) == :error
    assert {pending(ctx), notice(ctx, p)} == {[], "full"}
    File.rm!(other)
    tick(ctx, 60_000)
    assert export(ctx, p, docx("one"), nonce: asked(p)) == :ok
    assert {waiting(ctx), notice(ctx, p)} == {[{["1000000000001"], docx("one")}], "copies"}
  end

  test "the work of one client that waits leaves room for that of another", ctx do
    full = List.duplicate({:error, :too_many_copies}, 20)
    a = open(ctx, "1000000000001", external: true, client: 1)
    change(ctx, a)
    Drive.replace(ctx.drive, "f1", docx("outside"))
    Drive.next(ctx.drive, :recovery_begin, full)
    assert export(ctx, a, docx("one"), status: 2) == :ok
    assert [large] = pending(ctx)
    assert {:ok, %{"clients" => [1]}, _} = Pending.read(ctx.dir, large)
    # A quarter of all the space, which is half of what may wait. Only the size grows here.
    {:ok, file} = :file.open(large, [:read, :write, :raw])
    {:ok, _} = :file.position(file, 512 * 1_048_576)
    :ok = :file.truncate(file)
    :ok = :file.close(file)

    for {who, client, result, told} <- [
          {"1000000000002", 1, :error, "full"},
          {"1000000000003", 2, :ok, "copies"}
        ] do
      p = open(ctx, who, external: true, client: client)
      change(ctx, p)
      Drive.replace(ctx.drive, "f1", docx("outside of " <> who))
      Drive.next(ctx.drive, :recovery_begin, full)
      tick(ctx, 3_000)
      assert export(ctx, p, docx("of " <> who), nonce: asked(p)) == result
      assert notice(ctx, p) == told
      ask(ctx, {:done, p.key})
    end

    # What waits is never thrown away to make room.
    assert File.exists?(large)
    assert length(pending(ctx)) == 2
  end

  test "a copy that fails stays private and is made by the next export", ctx do
    p = open(ctx, "7")
    Drive.replace(ctx.drive, "f1", docx("outside"))
    Drive.next(ctx.drive, :recovery_finish, {:error, :unavailable})
    assert export(ctx, p, docx("mine")) == :error
    assert [_] = pending(ctx)
    assert notice(ctx, p) == "pending"
    assert export(ctx, p, docx("mine")) == :ok
    assert pending(ctx) == []
    assert length(Drive.copies(ctx.drive)) == 1
  end

  test "a copy of two authors names both", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    Drive.replace(ctx.drive, "f1", docx("outside"))
    assert export(ctx, a, docx("both")) == :ok
    assert [%{user: "7", peer: peer}] = Drive.copies(ctx.drive)
    assert peer == b.cap
  end

  ## Lost rights

  test "whoever gets the right back finds their last work at once", ctx do
    who = "1000000000001"
    full = {:error, :too_many_copies}

    # The work waited already, or is only kept because the right was gone.
    for {waits, n} <- [{true, 1}, {false, 2}] do
      a = open(ctx, who, external: true)
      change(ctx, a)
      Drive.replace(ctx.drive, "f1", docx("outside #{n}"))

      if waits do
        Drive.next(ctx.drive, :recovery_begin, full)
        assert export(ctx, a, docx("work #{n}")) == :ok
        change(ctx, a)
      end

      Drive.revoke(ctx.drive, a.cap)
      assert notice(ctx, a) == "denied"
      # The page is closed, and the engine ends the document with the last work.
      assert export(ctx, a, docx("last #{n}"), status: 2) == :error
      assert docx("last #{n}") in for({_, data} <- waiting(ctx), do: data)
      # It may say so again.
      assert export(ctx, a, docx("last #{n}"), status: 2) == :error

      b = open(ctx, who, external: true)
      assert notice(ctx, b) == "copy"
      assert waiting(ctx) == []
      assert docx("last #{n}") in for(copy <- Drive.copies(ctx.drive), do: copy.data)
      ask(ctx, {:done, b.key})
    end
  end

  test "an export after revocation is only kept", ctx do
    p = open(ctx, "7")
    change(ctx, p)

    for {fields, text} <- [{[edit: false], "one"}, {[live: false], "two"}] do
      Drive.change(ctx.drive, p.cap, fields)
      assert export(ctx, p, docx(text)) == :error
      assert notice(ctx, p) == "denied"
    end

    assert version(ctx) == 1
    assert Drive.copies(ctx.drive) == []
    assert length(pending(ctx)) == 2

    for path <- pending(ctx),
        do: assert({:ok, %{"upload" => nil, "submitter" => "7"}, _} = Pending.read(ctx.dir, path))
  end

  test "rights lost between two blocks or at the finish", ctx do
    for {op, answers} <- [chunk: [:ok, {:error, :forbidden}], finish: [{:error, :forbidden}]] do
      p = open(ctx, "7")
      %{drive: drive} = ctx

      :sys.replace_state(room(ctx), fn s ->
        %{
          s
          | base: fn asked, cap, fields ->
              reply = Drive.call(drive, asked, cap, fields)
              if asked == op and reply == {:error, :forbidden}, do: Drive.revoke(drive, cap)
              reply
            end
        }
      end)

      Drive.next(drive, op, answers)
      before = length(pending(ctx))
      assert export(ctx, p, big("#{op}")) == :error
      assert version(ctx) == 1
      assert length(pending(ctx)) == before + 1
      assert notice(ctx, p) == "denied"
    end
  end

  test "a failed rights check publishes nothing and keeps the export", ctx do
    p = open(ctx, "7")
    change(ctx, p)
    Drive.next(ctx.drive, :check, {:error, :unavailable})
    assert export(ctx, p, docx("one")) == :error
    assert version(ctx) == 1
    assert [_] = pending(ctx)
    assert notice(ctx, p) == "pending"
  end

  test "an export of two after one lost the rights is kept with both names", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, a)
    change(ctx, b)
    Drive.revoke(ctx.drive, a.cap)
    assert export(ctx, b, docx("both")) == :error
    assert export(ctx, b, docx("both"), status: 2) == :error
    assert version(ctx) == 1
    [path] = pending(ctx)
    assert {:ok, %{"authors" => ["7", "8"], "submitter" => "8"}, _} = Pending.read(ctx.dir, path)
    assert Drive.copies(ctx.drive) == []
    assert Drive.live(ctx.drive) == []
  end

  test "who keeps the right gets a copy of their own work, without the one who lost it", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, b)
    Drive.revoke(ctx.drive, a.cap)
    assert export(ctx, b, docx("mine")) == :ok
    assert [%{user: "8", peer: nil, version: 1, data: data}] = Drive.copies(ctx.drive)
    assert data == docx("mine")
    assert {version(ctx), pending(ctx)} == {1, []}
    assert notice(ctx, b) == "denied"

    # The engine ends the document later, and names whom it likes. The same is not saved twice.
    assert export(ctx, a, docx("mine", time: 4)) == :ok
    assert length(Drive.copies(ctx.drive)) == 1
    assert Drive.live(ctx.drive) == [b.cap]
    assert export(ctx, a, docx("mine and more"), status: 2) == :ok
    assert [_, %{user: "8", peer: nil, data: data}] = Drive.copies(ctx.drive)
    assert data == docx("mine and more")
    assert {version(ctx), pending(ctx), Drive.live(ctx.drive)} == {1, [], []}
    c = open(ctx, "8")
    assert notice(ctx, c) == "live"
  end

  test "without room for a copy only the last work of who stays waits on the server", ctx do
    Drive.show(ctx.drive, "f1")
    a = open(ctx, "7")
    b = open(ctx, "1000000000001", external: true)
    change(ctx, b)
    Drive.revoke(ctx.drive, a.cap)
    full = {:error, :too_many_copies}
    Drive.next(ctx.drive, :restart_begin, [full, full, full])

    for text <- ~w(one two three) do
      assert export(ctx, b, docx(text)) == :error
      assert [path] = pending(ctx)
      assert {:ok, _, data} = Pending.read(ctx.dir, path)
      assert data == docx(text)
    end

    # Another reason is no reason to forget anything.
    Drive.next(ctx.drive, :restart_begin, [{:error, :unavailable}])
    assert export(ctx, b, docx("four")) == :error
    assert length(pending(ctx)) == 2

    for path <- pending(ctx),
        {:ok, _, data} = Pending.read(ctx.dir, path),
        data == docx("four"),
        do: Pending.delete(path)

    # An employee has made room.
    assert export(ctx, b, docx("five"), status: 2) == :ok
    assert [%{user: "1000000000001", data: data}] = Drive.copies(ctx.drive)
    assert data == docx("five")
    assert pending(ctx) == []
  end

  test "a lost right counts before a file that changed, whoever came first", ctx do
    for {first, second} <- [{"7", "8"}, {"8", "7"}] do
      had = length(Drive.copies(ctx.drive))
      people = for user <- [first, second], into: %{}, do: {user, open(ctx, user)}
      %{"7" => a, "8" => b} = people
      change(ctx, b)
      Drive.replace(ctx.drive, "f1", docx("outside of #{first}"))
      Drive.revoke(ctx.drive, a.cap)
      export(ctx, b, docx("mine #{first}"), status: 2)
      # The old grant is for the version before, so the copy waits for a new one.
      for path <- pending(ctx),
          do: assert({:ok, %{"authors" => ["8"]}, _} = Pending.read(ctx.dir, path))

      open(ctx, "8")
      assert length(Drive.copies(ctx.drive)) == had + 1
      assert %{user: "8", peer: nil} = List.last(Drive.copies(ctx.drive))
      assert pending(ctx) == []
      send(room(ctx), :engine_lost)
      sync(ctx)
    end
  end

  test "what the lost author typed counts until a save confirms it", ctx do
    for {typed, copies} <- [before: 1, during: 0, later: 0] do
      Drive.file(ctx.drive, "f1", "Отчёт.docx", docx("start"))
      had = length(Drive.copies(ctx.drive))
      a = open(ctx, "7")
      b = open(ctx, "8")
      change(ctx, a)
      tick(ctx, 3_000)
      nonce = asked(a)
      # The export was made at some moment after the command. Nobody knows whether it has this.
      if typed == :during, do: change(ctx, a)
      assert export(ctx, b, docx("both #{typed}"), nonce: nonce) == :ok
      if typed == :later, do: change(ctx, a)
      change(ctx, b)
      Drive.change(ctx.drive, a.cap, edit: false)
      # Seen first at the traffic of either of them.
      assert auth(ctx, b) == :error
      result = export(ctx, b, docx("more #{typed}"), status: 2)
      assert result == if(copies == 1, do: :ok, else: :error)
      assert length(Drive.copies(ctx.drive)) == had + copies
      assert version(ctx) == 2
      assert length(pending(ctx)) == 1 - copies
      for path <- pending(ctx), do: Pending.delete(path)
      assert Drive.live(ctx.drive) == []
    end
  end

  test "nothing new after a lost right makes no copy", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    autosaved(ctx, b, docx("saved"))
    Drive.revoke(ctx.drive, a.cap)
    assert export(ctx, b, docx("saved", time: 4), status: 2) == :ok
    assert {version(ctx), Drive.copies(ctx.drive), pending(ctx)} == {2, [], []}
    assert Drive.live(ctx.drive) == []
  end

  test "a right lost at the finish leaves no record that needs both", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, b)
    %{drive: drive} = ctx

    :sys.replace_state(room(ctx), fn s ->
      base = fn op, cap, fields ->
        if op == :finish, do: Drive.revoke(drive, a.cap)
        Drive.call(drive, op, cap, fields)
      end

      %{s | base: base}
    end)

    assert export(ctx, b, docx("mine")) == :ok
    assert [%{user: "8", peer: nil}] = Drive.copies(ctx.drive)
    assert {version(ctx), pending(ctx)} == {1, []}
  end

  test "without an answer of the Drive the work of the other is kept in their name", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, b)
    Drive.revoke(ctx.drive, a.cap)
    Drive.next(ctx.drive, :restart_begin, {:error, :unavailable})
    assert export(ctx, b, docx("mine"), status: 2) == :error
    [path] = pending(ctx)
    assert {:ok, %{"authors" => ["8"], "submitter" => "8"}, _} = Pending.read(ctx.dir, path)
    # The next start of this person makes the copy.
    c = open(ctx, "8")
    assert notice(ctx, c) == "copy"
    assert [%{user: "8", peer: nil}] = Drive.copies(ctx.drive)
    assert pending(ctx) == []
  end

  defp authors(ctx) do
    for path <- pending(ctx) do
      {:ok, %{"authors" => authors}, _} = Pending.read(ctx.dir, path)
      authors
    end
  end

  test "a save without an answer waits for nobody who lost the right since", ctx do
    for status <- [6, 2] do
      Drive.file(ctx.drive, "f1", "Отчёт.docx", docx("start"))
      had = length(Drive.copies(ctx.drive))
      a = open(ctx, "7")
      b = open(ctx, "8")
      change(ctx, b)
      Drive.next(ctx.drive, :finish, {:error, :unavailable})
      Drive.next(ctx.drive, :outcome, {:error, :unavailable})
      assert export(ctx, b, docx("mine #{status}")) == :error
      assert authors(ctx) == [["7", "8"]]
      Drive.revoke(ctx.drive, a.cap)
      change(ctx, b)
      assert export(ctx, b, docx("mine #{status} and more"), status: status) == :ok
      made = Drive.copies(ctx.drive) |> Enum.drop(had)
      assert Enum.all?(made, &match?(%{user: "8", peer: nil}, &1))
      wanted = for text <- ["mine #{status}", "mine #{status} and more"], do: docx(text)
      assert Enum.sort(for c <- made, do: c.data) == Enum.sort(wanted)
      assert {version(ctx), pending(ctx)} == {1, []}
      if status == 6, do: export(ctx, b, docx("mine 6 and more", time: 4), status: 2)
      assert length(Drive.copies(ctx.drive)) == had + 2
      c = open(ctx, "8")
      assert notice(ctx, c) == "live"
      ask(ctx, {:done, c.key})
    end
  end

  test "the last save without an answer needs no other export to be kept", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, b)
    Drive.next(ctx.drive, :finish, {:error, :unavailable})
    Drive.next(ctx.drive, :outcome, List.duplicate({:error, :unavailable}, 2))
    assert export(ctx, b, docx("mine"), status: 2) == :error
    Drive.revoke(ctx.drive, a.cap)
    # The Drive is still silent, then it answers.
    tick(ctx, 1_000, :sweep)
    assert {Drive.copies(ctx.drive), authors(ctx)} == {[], [["7", "8"]]}
    tick(ctx, 10_000, :sweep)
    assert [%{user: "8", peer: nil, data: data}] = Drive.copies(ctx.drive)
    assert data == docx("mine")
    assert {version(ctx), pending(ctx)} == {1, []}
  end

  test "the engine may have named the lost author for the save without an answer", ctx do
    # Only they could ask what became of it. The grant of the other one tells as much.
    for {lost, version, copies} <- [
          {{:error, :unavailable}, 1, ["one", "one and two"]},
          {:lost, 2, ["one and two"]}
        ] do
      Drive.file(ctx.drive, "f1", "Отчёт.docx", docx("start"))
      had = length(Drive.copies(ctx.drive))
      a = open(ctx, "7")
      b = open(ctx, "8")
      change(ctx, b)
      Drive.next(ctx.drive, :finish, lost)
      Drive.next(ctx.drive, :outcome, {:error, :unavailable})
      assert export(ctx, a, docx("one")) == :error
      Drive.revoke(ctx.drive, a.cap)
      change(ctx, b)
      assert export(ctx, b, docx("one and two"), status: 2) == :ok
      made = Drive.copies(ctx.drive) |> Enum.drop(had)
      assert Enum.all?(made, &match?(%{user: "8", peer: nil}, &1))
      assert Enum.sort(for c <- made, do: c.data) == Enum.sort(Enum.map(copies, &docx/1))
      assert {version(ctx), pending(ctx)} == {version, []}
      c = open(ctx, "8")
      assert notice(ctx, c) == "live"
      ask(ctx, {:done, c.key})
    end
  end

  test "a lost author who typed too does not hold the room without an answer", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, a)
    change(ctx, b)
    Drive.next(ctx.drive, :finish, {:error, :unavailable})
    Drive.next(ctx.drive, :outcome, {:error, :unavailable})
    assert export(ctx, a, docx("both")) == :error
    Drive.revoke(ctx.drive, a.cap)
    tick(ctx, 10_000, :sweep)
    refute the(ctx, a.key)
    assert {authors(ctx), Drive.copies(ctx.drive)} == {[["7", "8"]], []}
    # The other one can go on.
    c = open(ctx, "8")
    autosaved(ctx, c, docx("later"))
    assert notice(ctx, c) == "saved"
  end

  test "records of earlier exports go to the one who inherits", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, b)
    Drive.next(ctx.drive, :begin, {:error, :unavailable})
    # The engine may name either of them.
    assert export(ctx, a, docx("one")) == :error
    Drive.next(ctx.drive, :begin, {:error, :unavailable})
    assert export(ctx, b, docx("one and two")) == :error
    assert authors(ctx) == [["7", "8"], ["7", "8"]]
    Drive.revoke(ctx.drive, a.cap)
    # The Drive takes one of them now, the other one at the next start.
    Drive.next(ctx.drive, :restart_begin, [{:error, :unavailable}])
    assert export(ctx, b, docx("one, two and three"), status: 2) == :ok
    assert authors(ctx) == [["8"]]
    assert length(Drive.copies(ctx.drive)) == 2
    c = open(ctx, "8")
    assert notice(ctx, c) == "copy"
    assert pending(ctx) == []
    copies = Drive.copies(ctx.drive)
    assert Enum.all?(copies, &match?(%{user: "8", peer: nil}, &1))
    wanted = for text <- ["one", "one and two", "one, two and three"], do: docx(text)
    assert Enum.sort(for c <- copies, do: c.data) == Enum.sort(wanted)
  end

  test "a record with unconfirmed edits of the lost author still needs both", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, a)
    tick(ctx, 3_000)
    Drive.next(ctx.drive, :begin, {:error, :unavailable})
    assert export(ctx, b, docx("text of 7"), nonce: asked(a)) == :error
    # They take it back, and the next save confirms that. The first text never was in the Drive.
    change(ctx, a)
    tick(ctx, 10_000)
    assert export(ctx, b, docx("clean"), nonce: asked(a)) == :ok
    Drive.revoke(ctx.drive, a.cap)
    change(ctx, b)
    assert export(ctx, b, docx("clean and mine"), status: 2) == :ok
    assert [%{user: "8", peer: nil, data: data}] = Drive.copies(ctx.drive)
    assert data == docx("clean and mine")
    assert authors(ctx) == [["7", "8"]]
    c = open(ctx, "8")
    assert notice(ctx, c) == "await_peer"
    assert length(Drive.copies(ctx.drive)) == 1
  end

  test "a record with what the file already holds makes no copy for the one who inherits", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, b)
    Drive.next(ctx.drive, :begin, {:error, :unavailable})
    assert export(ctx, a, docx("one")) == :error
    tick(ctx, 3_000)
    assert export(ctx, b, docx("one", time: 4), nonce: asked(b)) == :ok
    assert authors(ctx) == [["7", "8"]]
    Drive.revoke(ctx.drive, a.cap)
    assert export(ctx, b, docx("one"), status: 2) == :ok
    assert {version(ctx), Drive.copies(ctx.drive), pending(ctx)} == {2, [], []}
  end

  test "a record from before a save stays one of its own version", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, b)
    Drive.next(ctx.drive, :begin, {:error, :unavailable})
    assert export(ctx, b, docx("one")) == :error
    autosaved(ctx, b, docx("two"))
    Drive.revoke(ctx.drive, a.cap)
    change(ctx, b)
    assert export(ctx, b, docx("three"), status: 2) == :ok
    made = for c <- Drive.copies(ctx.drive), do: {c.user, c.peer, c.version, c.data}
    assert made == [{"8", nil, 1, docx("one")}, {"8", nil, 2, docx("three")}]
    assert {version(ctx), pending(ctx)} == {2, []}
  end

  test "records of those who worked here before keep their names", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, b)
    Drive.next(ctx.drive, :begin, {:error, :unavailable})
    assert export(ctx, b, docx("with 7")) == :error
    {nonce, _} = left(ctx, a, b)
    assert export(ctx, b, docx("with 7 and more"), nonce: nonce) == :ok
    c = open(ctx, "9")
    Drive.revoke(ctx.drive, c.cap)
    assert export(ctx, b, docx("last"), status: 2) == :ok
    assert authors(ctx) == [["7", "8"]]
    assert [%{user: "8", peer: nil}] = Drive.copies(ctx.drive)
  end

  ## Two authors, one leaves

  defp left(ctx, a, b) do
    assert {:ok, nonce} = ask(ctx, {:left, a.key, a.ident, b.ident})
    assert_receive {:departure, _, _, ^nonce, pid}
    {nonce, pid}
  end

  test "who leaves keeps their name bound until an export proves their work", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, a)
    {nonce, pid} = left(ctx, a, b)
    assert notice(ctx, a) == "denied"
    assert notice(ctx, b) == "handoff"
    # No autosave meanwhile, the departure asks itself.
    tick(ctx, 5_000)
    refute_received {:force_save, _, _}
    # An unrelated save proves nothing about the departure.
    assert export(ctx, b, docx("other")) == :ok
    assert length(the(ctx, a.key).users) == 2
    assert export(ctx, a, docx("last"), nonce: nonce) == :ok
    assert the(ctx, a.key).users == [{b.ident, b.cap}]
    refute a.cap in Drive.live(ctx.drive)
    send(pid, :end)
    # The engine still names the one who left as the last editor.
    assert export(ctx, a, docx("later")) == :ok
    assert {cap, fields} = List.last(Drive.calls(ctx.drive, :finish))
    assert {cap, fields[:peer]} == {b.cap, nil}
    assert export(ctx, a, docx("later"), status: 2) == :ok
    refute the(ctx, a.key)
  end

  test "a departure without proof keeps both names; the late proof still counts", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, a)
    {nonce, pid} = left(ctx, a, b)
    assert ask(ctx, {:handoff_pending, a.key, nonce, false}) == {:ok, :ok}
    send(pid, :end)
    Process.sleep(10)
    assert notice(ctx, b) == "retry"
    assert length(the(ctx, a.key).users) == 2
    # Later edits are still saved, with both authors asked.
    change(ctx, b)
    tick(ctx, 3_000)
    assert export(ctx, b, docx("more"), nonce: asked(b)) == :ok
    assert {_, %{peer: _}} = List.last(Drive.calls(ctx.drive, :finish))
    assert export(ctx, b, docx("proof"), nonce: nonce) == :ok
    assert the(ctx, a.key).users == [{b.ident, b.cap}]
  end

  test "`none` ends a departure only if every change has a receipt", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    autosaved(ctx, a, docx("one"))
    {nonce, pid} = left(ctx, a, b)
    assert ask(ctx, {:handoff_pending, a.key, nonce, true}) == {:ok, :ok}
    assert the(ctx, a.key).users == [{b.ident, b.cap}]
    assert notice(ctx, b) == "saved"
    send(pid, :end)

    c = open(ctx, "9")
    change(ctx, c)
    {nonce, _} = left(ctx, c, b)
    assert ask(ctx, {:handoff_pending, c.key, nonce, true}) == {:ok, :ok}
    assert length(the(ctx, c.key).users) == 2
    assert notice(ctx, b) == "retry"
  end

  test "a departure names exactly the two editors", ctx do
    a = open(ctx, "7")
    assert ask(ctx, {:left, a.key, a.ident, "8-x"}) == :error
    b = open(ctx, "8")

    for {x, y} <- [{a.ident, a.ident}, {a.ident, "9-x"}, {"9-x", b.ident}],
        do: assert(ask(ctx, {:left, a.key, x, y}) == :error)

    refute_received {:departure, _, _, _, _}
  end

  test "the departure asks up to three times and waits for the autosave", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    change(ctx, a)
    tick(ctx, 3_000)
    auto = asked(a)
    {nonce, _} = left(ctx, a, b)
    assert ask(ctx, {:checkpoint, a.key, nonce}) == :wait
    test = self()

    pause = fn ms ->
      send(test, {:pause, ms})
      if(ms == 200, do: advance(ctx, 60_000))
    end

    ask_engine = fn _, ^nonce -> {send(test, :asked), :refused} |> elem(1) end
    Rooms.departure(room(ctx), a.key, nonce, ask_engine, pause)
    for ms <- [200, 2_000, 5_000], do: assert_received({:pause, ^ms})
    for _ <- 1..3, do: assert_received(:asked)
    refute_received :asked
    assert notice(ctx, b) == "retry"
    refute auto == nonce
    # A settled departure asks nothing.
    assert export(ctx, a, docx("x"), nonce: nonce) == :ok
    assert Rooms.departure(room(ctx), a.key, nonce, ask_engine, pause) == nil
    refute_received :asked
  end

  ## Closing and opening again

  defp farewell(ctx, p, state \\ :none) do
    answers(ctx, state)
    ask(ctx, {:farewell, p.sid})
  end

  test "after a confirmed close the document opens again at once", ctx do
    p = open(ctx, "7")
    autosaved(ctx, p, docx("one"))
    assert farewell(ctx, p) == :ok
    # The goodbye alone ends nothing.
    assert auth(ctx, p) == {:ok, p.key}
    q = open(ctx, "7")
    refute q.key == p.key
    assert auth(ctx, p) == :error
    assert notice(ctx, p) == "denied"
    assert notice(ctx, q) == "live"
    # The late export of the old room holds nothing new.
    assert export(ctx, p, docx("one", time: 7), status: 2) == :ok
    assert version(ctx) == 2
    assert pending(ctx) == []
    assert sync(ctx).settled == %{}
    autosaved(ctx, q, docx("two"))
    assert version(ctx) == 3
  end

  test "many times in a row, with and without edits", ctx do
    Enum.reduce(1..12, nil, fn i, old ->
      p = open(ctx, "7")
      if rem(i, 2) == 0, do: autosaved(ctx, p, docx("#{i}"))
      if old, do: assert(export(ctx, old, content(ctx), status: 2, unchanged: true) == :ok)
      assert farewell(ctx, p) == :ok
      p
    end)

    assert version(ctx) == 7
    assert pending(ctx) == []
  end

  test "someone else can open it too, or join before anyone reopens", ctx do
    p = open(ctx, "7")
    farewell(ctx, p)
    refute open(ctx, "8").key == p.key
  end

  test "a goodbye is taken back by a change, a save or doubt of the engine", ctx do
    p = open(ctx, "7")

    occupied = fn ->
      assert {:error, {:occupied, _}} = start(ctx, Drive.grant(ctx.drive, "f1", "7"))
    end

    farewell(ctx, p)
    ask(ctx, {:save_now, p.sid})
    occupied.()
    farewell(ctx, p)
    # Only reading the state does not.
    notice(ctx, p)
    change(ctx, p)
    occupied.()
    tick(ctx, 3_000)
    assert export(ctx, p, docx("x"), nonce: asked(p) && the(ctx, p.key).auto.nonce) == :ok

    for state <- [:sent, :refused, :unknown] do
      advance(ctx, 61_000)
      farewell(ctx, p, state)
      occupied.()
    end
  end

  test "a room with anything unsettled is not left", ctx do
    p = open(ctx, "7")
    flush()
    change(ctx, p)
    assert farewell(ctx, p) == :ok
    refute_received {:force_save, _, _}
    assert ask(ctx, {:farewell, "unknown"}) == :error

    for change <- [
          %{copy: "x"},
          %{detached: true},
          %{recovering: true},
          %{escrow: "x"},
          %{retained: true},
          %{held: ["x"]},
          %{storage_full: true},
          %{restart_blocked: true},
          %{notice: :await_peer},
          %{export_ok: false}
        ] do
      :sys.replace_state(room(ctx), fn s ->
        put_in(s.rooms[p.key], Map.merge(s.rooms[p.key], Map.merge(%{first: nil}, change)))
      end)

      farewell(ctx, p)
      refute_received {:force_save, _, _}
      clean = Map.take(%PerimetrCloud.Office.Room{}, Map.keys(change))

      :sys.replace_state(room(ctx), fn s ->
        put_in(s.rooms[p.key], Map.merge(s.rooms[p.key], clean))
      end)
    end

    farewell(ctx, p)
    assert_received {:force_save, _, _}
  end

  defp flush, do: receive(do: (_ -> flush()), after: (0 -> :ok))

  test "one of two never lets the room go", ctx do
    a = open(ctx, "7")
    open(ctx, "8")
    flush()
    farewell(ctx, a)
    refute_received {:force_save, _, _}
    assert {:error, {:occupied, _}} = start(ctx, Drive.grant(ctx.drive, "f1", "7"))
  end

  test "the late export with other content is kept, never published", ctx do
    p = open(ctx, "7")
    autosaved(ctx, p, docx("one"))
    farewell(ctx, p)
    open(ctx, "7")
    assert export(ctx, p, docx("more"), status: 6, unchanged: true) == :error
    assert export(ctx, p, docx("x"), status: 2, user: "9-forged") == :error
    assert version(ctx) == 2
    [path] = pending(ctx)
    assert {:ok, %{"version" => 2}, data} = Pending.read(ctx.dir, path)
    assert data == docx("more")
    # The engine numbers shapes at random; its signed word counts for the last one.
    assert export(ctx, p, docx("renumbered"), status: 2, unchanged: true) == :ok
    assert length(pending(ctx)) == 1
  end

  test "the engine ends a settled room without an export", ctx do
    for request <- [&{:done, &1}, &{:unsaved, &1, nil}] do
      p = open(ctx, "7")
      farewell(ctx, p)
      q = open(ctx, "7")
      ask(ctx, request.(p.key))
      assert sync(ctx).settled == %{}
      assert auth(ctx, q) == {:ok, q.key}
      ask(ctx, {:done, q.key})
    end
  end

  test "a final export without news needs no version even if nobody reopens", ctx do
    p = open(ctx, "7")
    autosaved(ctx, p, docx("one"))
    farewell(ctx, p)
    assert export(ctx, p, docx("renumbered"), status: 2, unchanged: true) == :ok
    assert version(ctx) == 2
    refute the(ctx, p.key)
  end

  test "what the file has already waits for nobody after a lost right", ctx do
    # Alone, or both without the right.
    for {who, n} <- [{["7"], 1}, {["7", "8"], 2}] do
      all = [a | _] = for id <- who, do: open(ctx, id)
      autosaved(ctx, a, docx("saved #{n}"))
      for p <- all, do: Drive.revoke(ctx.drive, p.cap)
      # The engine ends the document with one more export of the same.
      assert export(ctx, a, docx("saved #{n}", time: 4), status: 2) == :ok
      assert {version(ctx), Drive.copies(ctx.drive), pending(ctx)} == {n + 1, [], []}
      assert Drive.live(ctx.drive) == []
    end
  end

  test "revoked between the close and the late export", ctx do
    p = open(ctx, "7")
    autosaved(ctx, p, docx("one"))
    farewell(ctx, p)
    Drive.revoke(ctx.drive, p.cap)
    assert export(ctx, p, docx("one"), status: 2, unchanged: true) == :ok
    assert version(ctx) == 2
  end

  test "the usual end: the last export closes the room and frees the grant", ctx do
    p = open(ctx, "7")
    change(ctx, p)
    assert export(ctx, p, docx("one"), status: 2) == :ok
    refute the(ctx, p.key)
    refute p.cap in Drive.live(ctx.drive)
    assert export(ctx, p, docx("two"), status: 2) == :error
    assert version(ctx) == 2
    assert open(ctx, "7")
  end

  ## PDF

  defp pdf_file(ctx, data \\ pdf("start")), do: Drive.file(ctx.drive, "f1", "Счёт.PDF", data)
  defp note(p), do: p.config[:note]

  test "a file of an old format is read, with the way to a new one", ctx do
    for {name, data, kind, type} <- [
          {"Отчёт.DOC", Old.doc(), "word", "doc"},
          {"a.xls", Old.xls(), "cell", "xls"},
          {"a.ppt", Old.ppt(), "slide", "ppt"},
          # The content decides what the engine reads.
          {"a.doc", "{\\rtf1 x}", "word", "rtf"},
          {"a.doc", docx("x"), "word", "docx"}
        ] do
      Drive.file(ctx.drive, "f1", name, data)
      p = open(ctx, "7")
      assert %{documentType: ^kind, document: %{fileType: ^type, title: ^name}} = p.config
      assert p.config.editorConfig.mode == "view"
      assert Enum.all?(Map.values(p.config.document.permissions), &(&1 == false))
      assert note(p) =~ "Старый формат"
      assert p.config.unreadable =~ "повреждён"
      assert p.config.convert.label == "Править в новом формате"
      ask(ctx, {:done, p.key})
    end

    for op <- [:opened, :begin, :convert, :follow], do: assert(Drive.calls(ctx.drive, op) == [])
  end

  test "an old file that cannot be edited says why and offers nothing", ctx do
    large = Old.doc() <> :binary.copy("x", 50 * 1_048_576)

    for {name, data, opts, reason} <- [
          {"a.doc", Old.doc(), [write: false], "нет права записи"},
          {"a.doc", Old.doc(password: true), [], "паролем"},
          {"a.xls", Old.xls(password: true), [], "паролем"},
          {"a.ppt", Old.ppt(password: true), [], "паролем"},
          {"a.doc", large, [], "больше 50 МБ"}
        ] do
      Drive.file(ctx.drive, "f1", name, data)
      p = open(ctx, "7", opts)
      assert note(p) =~ reason
      refute Map.has_key?(p.config, :convert)
      assert Map.has_key?(p.config, :locked) == (reason == "паролем")
      ask(ctx, {:done, p.key})
    end

    # Damaged, or something else under this name.
    for data <- [binary_part(Old.doc(), 0, 700), "MZ program", Old.xls(), "x"] do
      Drive.file(ctx.drive, "f1", "a.doc", data)
      cap = Drive.grant(ctx.drive, "f1", "7")
      assert {:error, {:occupied, text}} = start(ctx, cap)
      assert text =~ "повреждён"
    end
  end

  test "an old file with a copy offers this copy, a new version does not", ctx do
    Drive.file(ctx.drive, "f1", "Счёт.xls", Old.xls())
    cap = Drive.grant(ctx.drive, "f1", "7")
    {:ok, %{made: true}} = Drive.call(ctx.drive, :convert, cap, %{data: "PK"})
    p = open(ctx, "8")
    assert note(p) =~ "«Счёт.xlsx»"
    assert p.config.convert.label == "Открыть «Счёт.xlsx»"
    refute Map.has_key?(open(ctx, "9", write: false).config, :convert)
    Drive.replace(ctx.drive, "f1", Old.xls(sheet: 2))
    ask(ctx, {:done, p.key})
    assert open(ctx, "8").config.convert.label == "Править в новом формате"
  end

  test "a PDF is edited, saved and closed like the other formats", ctx do
    pdf_file(ctx)
    p = open(ctx, "7")
    assert %{documentType: "pdf", document: %{fileType: "pdf", isForm: false}} = p.config
    assert %{edit: true, download: false} = p.config.document.permissions
    assert p.config.editorConfig.mode == "edit"
    assert note(p) == nil
    autosaved(ctx, p, pdf("one"))
    assert notice(ctx, p) == "saved"
    assert {version(ctx), content(ctx)} == {2, pdf("one")}
    assert pending(ctx) == []
    farewell(ctx, p)
    q = open(ctx, "8")
    refute q.key == p.key
    assert q.config.editorConfig.mode == "edit"
  end

  # The engine writes random numbers into every export of a PDF. Its signed word
  # tells whether something changed since the force save.
  test "the last export of a PDF without news is no version, with news it is", ctx do
    pdf_file(ctx)
    p = open(ctx, "7")
    autosaved(ctx, p, pdf("one"))
    assert export(ctx, p, pdf("one, random"), status: 2, unchanged: true) == :ok
    assert version(ctx) == 2
    refute the(ctx, p.key)

    q = open(ctx, "7")
    change(ctx, q)
    assert export(ctx, q, pdf("two"), status: 2) == :ok
    assert version(ctx) == 3
  end

  test "a last export of a PDF is published if the force save before it was not", ctx do
    pdf_file(ctx)
    p = open(ctx, "7")
    change(ctx, p)
    Drive.next(ctx.drive, :begin, {:error, :unavailable})
    assert export(ctx, p, pdf("one")) == :error
    assert version(ctx) == 1
    assert export(ctx, p, pdf("one, random"), status: 2, unchanged: true) == :ok
    assert {version(ctx), content(ctx)} == {2, pdf("one, random")}
  end

  test "one person edits a PDF, the others read it and are told who edits", ctx do
    pdf_file(ctx)
    a = open(ctx, "7")
    b = open(ctx, "8")
    refute b.key == a.key
    assert b.config.editorConfig.mode == "view"
    assert Enum.all?(Map.values(b.config.document.permissions), &(&1 == false))
    assert note(b) =~ "Имя 7"
    # The same person in a second window.
    c = open(ctx, "7")
    assert c.config.editorConfig.mode == "view"
    assert note(c) =~ "у вас"
    assert length(the(ctx, a.key).users) == 1
    assert Drive.calls(ctx.drive, :opened) == [{a.cap, %{}}]
    assert export(ctx, b, pdf("reader")) == :error
    assert version(ctx) == 1

    # Whoever may only read anyway hears no names.
    assert note(open(ctx, "9", edit: false)) == "Только чтение: правки не сохраняются."

    # Saves of the editor do not end the reading, lost rights do.
    autosaved(ctx, a, pdf("one"))
    assert auth(ctx, b) == {:ok, b.key}
    open(ctx, "9", edit: false)
    assert auth(ctx, b) == {:ok, b.key}
    assert notice(ctx, b) == "live"
    Drive.revoke(ctx.drive, b.cap)
    assert auth(ctx, b) == :error
    assert notice(ctx, b) == "denied"
  end

  ## Names

  defp name(p), do: p.config.editorConfig.user.name
  defp labels(ctx, p), do: ask(ctx, {:labels, p.sid})

  test "the engine knows no names of a file that somebody outside may see", ctx do
    Drive.show(ctx.drive, "f1")
    a = open(ctx, "7")
    assert name(a) == "Сотрудник"
    b = open(ctx, "1000000000001", external: true)
    assert {a.key, "Клиент"} == {b.key, name(b)}
    refute inspect({a.config, b.config}) =~ "Имя"

    # Only the employee learns who works there, of both.
    assert labels(ctx, a) == %{a.ident => "Имя 7", b.ident => "Имя 1000000000001 (Ромашка)"}
    # Somebody from outside reads their own name and no other.
    assert labels(ctx, b) == %{b.ident => "Имя 1000000000001"}
    # Who only reads is alone there, and nothing of it is saved.
    reader = open(ctx, "1000000000002", external: true, edit: false)
    assert name(reader) == "Имя 1000000000002"
    refute reader.key == a.key

    # Among employees all is as before.
    Drive.file(ctx.drive, "f2", "План.docx", docx("start"))

    {:ok, sid, config} =
      GenServer.call(room(ctx, "f2"), {:start, Drive.grant(ctx.drive, "f2", "7")})

    assert config.editorConfig.user.name == "Имя 7"
    assert GenServer.call(room(ctx, "f2"), {:labels, sid}) == nil
  end

  test "who edits a PDF is told to a client without the name", ctx do
    pdf_file(ctx)
    Drive.show(ctx.drive, "f1")
    a = open(ctx, "7")
    b = open(ctx, "1000000000001", external: true)
    assert b.config.editorConfig.mode == "view"
    assert note(b) =~ "правит Сотрудник"
    refute note(b) =~ "Имя"
    assert note(open(ctx, "8")) =~ "правит Имя 7"
    assert notice(ctx, a) == "live"
  end

  test "a client does not join even one employee whose name the engine knows", ctx do
    a = open(ctx, "7")
    assert name(a) == "Имя 7"
    Drive.show(ctx.drive, "f1")
    b = open(ctx, "1000000000001", external: true)
    refute b.key == a.key
    assert b.config.editorConfig.mode == "view"
    assert note(b) =~ "правит сотрудник"
    refute inspect(b.config) =~ "Имя 7"
  end

  test "a document with names ends when its file is opened to a client, with all saved", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    assert {name(a), name(b)} == {"Имя 7", "Имя 8"}
    change(ctx, b)

    # Something else was opened: nothing happens here.
    send(room(ctx), :shared)
    refute the(ctx, a.key).exposed
    Drive.show(ctx.drive, "f1")
    send(room(ctx), :shared)

    # Until the end the client can read what is saved, and is told why.
    c = open(ctx, "1000000000001", external: true)
    refute c.key == a.key
    assert c.config.editorConfig.mode == "view"
    assert note(c) =~ "правит сотрудник"

    # First the edit is saved as always.
    tick(ctx, 3_000)
    assert export(ctx, a, docx("work"), user: b.ident, nonce: asked(a)) == :ok
    assert content(ctx) == docx("work")
    assert notice(ctx, a) == "saved"

    # The engine holds something newer yet, so it goes on.
    answers(ctx, [:sent])
    advance(ctx, 700)
    tick(ctx, 250)
    asked(a)
    settled(ctx, a)
    assert auth(ctx, a) == {:ok, a.key}
    assert export(ctx, a, docx("more"), user: b.ident) == :ok

    # Now it has nothing, and somebody types at that moment.
    advance(ctx, 60_000)
    answers(ctx, [:none])
    :sys.suspend(room(ctx))
    send(room(ctx), :autosave)
    change = Task.async(fn -> ask(ctx, {:changed, b.sid}) end)
    Process.sleep(20)
    :sys.resume(room(ctx))
    assert Task.await(change)
    settled(ctx, a)
    assert auth(ctx, b) == {:ok, a.key}
    asked(a)
    tick(ctx, 3_000)
    assert export(ctx, a, docx("last"), user: b.ident, nonce: asked(a)) == :ok

    answers(ctx, [:none])
    tick(ctx, 3_500)
    asked(a)
    settled(ctx, a)

    for p <- [a, b] do
      assert auth(ctx, p) == :error
      refute ask(ctx, {:changed, p.sid})
      assert notice(ctx, p) == "reopen"
    end

    assert content(ctx) == docx("last")
    # The late export of the engine is no version, and one with news would be kept.
    v = version(ctx)
    assert export(ctx, a, docx("last"), status: 2) == :ok
    assert version(ctx) == v

    # Everybody opens it again, without names.
    again = open(ctx, "7")
    guest = open(ctx, "1000000000001", external: true)
    assert {name(again), name(guest)} == {"Сотрудник", "Клиент"}
    assert again.key == guest.key
    assert notice(ctx, again) == "live"
  end

  # Lets the engine say that it holds nothing newer, as often as it is asked.
  defp calm(ctx, p, seconds) do
    for _ <- 1..div(seconds, 5) do
      answers(ctx, [:none])
      tick(ctx, 5_000)
      settled(ctx, p)
    end
  end

  test "whether a client sees a file is asked until the Drive answers", ctx do
    a = open(ctx, "7")
    assert name(a) == "Имя 7"
    Drive.next(ctx.drive, :info, List.duplicate({:error, :unavailable}, 3))
    send(room(ctx), :shared)
    calm(ctx, a, 60)
    # It was something else that was opened.
    assert auth(ctx, a) == {:ok, a.key}
    asks = length(Drive.calls(ctx.drive, :info))
    calm(ctx, a, 60)
    assert length(Drive.calls(ctx.drive, :info)) == asks

    Drive.show(ctx.drive, "f1")
    Drive.next(ctx.drive, :info, List.duplicate({:error, :unavailable}, 3))
    send(room(ctx), :shared)
    calm(ctx, a, 60)
    assert notice(ctx, a) == "reopen"
    # The first editor may be gone without a word, the other one still knows.
    b = open(ctx, "8")
    assert name(b) == "Сотрудник"
  end

  test "a file that has changed since counts as open to a client, and its document ends", ctx do
    # Nothing was typed: there is nothing to save.
    a = open(ctx, "7")
    Drive.replace(ctx.drive, "f1", docx("outside"))
    send(room(ctx), :shared)
    calm(ctx, a, 10)
    assert notice(ctx, a) == "reopen"
    assert Drive.copies(ctx.drive) == []

    # The work goes into one copy, with the names that were there already, and that is all.
    b = open(ctx, "8")
    change(ctx, b)
    Drive.replace(ctx.drive, "f1", docx("outside again"))
    send(room(ctx), :shared)
    tick(ctx, 3_000)
    assert export(ctx, b, docx("work"), nonce: asked(b)) == :ok
    assert notice(ctx, b) == "copy"
    calm(ctx, b, 10)
    assert notice(ctx, b) == "reopen_copy"
    refute ask(ctx, {:changed, b.sid})
    assert [%{data: data}] = Drive.copies(ctx.drive)
    assert data == docx("work")

    # Also if the copy was made before the client could see anything.
    c = open(ctx, "9")
    change(ctx, c)
    Drive.replace(ctx.drive, "f1", docx("outside once more"))
    tick(ctx, 3_000)
    assert export(ctx, c, docx("more"), nonce: asked(c)) == :ok
    calm(ctx, c, 60)
    assert notice(ctx, c) == "copy"
    send(room(ctx), :shared)
    calm(ctx, c, 10)
    assert notice(ctx, c) == "reopen_copy"
    assert length(Drive.copies(ctx.drive)) == 2
  end

  test "in a company without clients nobody ever hears of a client", ctx do
    Drive.alone(ctx.drive)
    a = open(ctx, "7")
    change(ctx, a)
    Drive.replace(ctx.drive, "f1", docx("outside"))
    # Another employee is switched off, which lets every document ask.
    send(room(ctx), :shared)
    tick(ctx, 3_000)
    assert export(ctx, a, docx("work"), nonce: asked(a)) == :ok
    calm(ctx, a, 60)
    assert notice(ctx, a) == "copy"
    refute the(ctx, a.key).closed

    # Without an answer the question comes again, and nothing ends before.
    Drive.next(ctx.drive, :clients, List.duplicate({:error, :unavailable}, 2))
    send(room(ctx), :shared)
    calm(ctx, a, 60)
    assert length(Drive.calls(ctx.drive, :clients)) == 4
    assert notice(ctx, a) == "copy"
  end

  test "a page that waits hears why its document ended, whoever opens the file next", ctx do
    a = open(ctx, "7")
    Drive.show(ctx.drive, "f1")
    send(room(ctx), :shared)
    calm(ctx, a, 10)
    # Somebody else opens the file before the page has asked again.
    c = open(ctx, "1000000000001", external: true)
    assert c.config.editorConfig.mode == "edit"
    assert notice(ctx, a) == "reopen"
    assert notice(ctx, c) == "live"
  end

  test "a page whose document has ended still hears where its work is", ctx do
    who = "1000000000001"

    for {answers, code} <- [
          {[], "copy_end"},
          {[{:error, :too_many_copies}], "copies_end"}
        ] do
      p = open(ctx, who, external: true)
      change(ctx, p)
      Drive.replace(ctx.drive, "f1", docx("outside, " <> code))
      Drive.next(ctx.drive, :recovery_begin, answers)
      # The engine is alone with the document and ends it.
      assert export(ctx, p, docx(code), status: 2) == :ok
      assert notice(ctx, p) == code
      assert auth(ctx, p) == :error
      refute ask(ctx, {:changed, p.sid})
      # Also after the next one has begun.
      next = open(ctx, "7")
      assert notice(ctx, p) == code
      ask(ctx, {:done, next.key})
    end

    # An autosave has made the copy, and nothing was typed since.
    p = open(ctx, "8")
    change(ctx, p)
    Drive.replace(ctx.drive, "f1", docx("outside, at last"))
    tick(ctx, 3_000)
    assert export(ctx, p, docx("work of 8"), nonce: asked(p)) == :ok
    ask(ctx, {:done, p.key})
    assert notice(ctx, p) == "copy_end"

    # Nothing else is promised to the others: here all is in the file itself.
    q = open(ctx, "9")
    autosaved(ctx, q, docx("in place"))
    assert export(ctx, q, docx("in place"), status: 2) == :ok
    assert notice(ctx, q) == "denied"
  end

  test "documents that have ended take no place from the next ones", ctx do
    for n <- 1..7 do
      p = open(ctx, "1000000000001", external: true)
      change(ctx, p)
      Drive.replace(ctx.drive, "f1", docx("outside #{n}"))
      assert export(ctx, p, docx("work #{n}"), status: 2) == :ok
      assert notice(ctx, p) == "copy_end"
    end
  end

  test "a document with names whose editor has lost the right asks the other one", ctx do
    a = open(ctx, "7")
    b = open(ctx, "8")
    Drive.revoke(ctx.drive, a.cap)
    Drive.show(ctx.drive, "f1")
    send(room(ctx), :shared)
    assert the(ctx, a.key).exposed
    assert b.key == a.key
  end

  test "a client whose space is used up reads, and is told why", ctx do
    p = open(ctx, "1000000000001", external: true, full: true)
    assert p.config.editorConfig.mode == "view"
    assert note(p) =~ "Место для ваших файлов закончилось"
    # What is open already goes on: nothing that was typed is refused for it.
    q = open(ctx, "1000000000001", external: true)
    Drive.change(ctx.drive, q.cap, full: true)
    assert auth(ctx, q) == {:ok, q.key}
    autosaved(ctx, q, docx("work"))
    assert content(ctx) == docx("work")
  end

  test "a client far beyond their space stops after the last save, an employee goes on", ctx do
    guest = open(ctx, "1000000000001", external: true)
    staff = open(ctx, "7")

    save = fn who, text ->
      change(ctx, who)
      tick(ctx, 3_000)
      assert export(ctx, who, docx(text), nonce: asked(guest)) == :ok
      assert content(ctx) == docx(text)
    end

    save.(guest, "one")
    assert notice(ctx, guest) == "saved"

    # The next save tells that the space is gone. What was typed is in it.
    Drive.change(ctx.drive, guest.cap, over: true)
    save.(guest, "two")
    assert notice(ctx, guest) == "limit"
    assert notice(ctx, staff) == "saved"
    # The page saves the rest first, and asks for that in the usual way.
    change(ctx, guest)
    assert ask(ctx, {:save_now, guest.sid}) == "saving"
    tick(ctx, 3_000)
    assert export(ctx, guest, docx("three"), nonce: asked(guest)) == :ok
    assert ask(ctx, {:save_now, guest.sid}) == "saved"

    # A page that does not listen is stopped here. All that came before is saved.
    advance(ctx, 100_000)
    change(ctx, guest)
    advance(ctx, 30_000)
    refute ask(ctx, {:changed, guest.sid})
    tick(ctx, 0)
    assert export(ctx, guest, docx("four"), nonce: asked(guest)) == :ok
    assert content(ctx) == docx("four")
    save.(staff, "five")

    # Somebody has given them more.
    Drive.change(ctx.drive, guest.cap, over: false)
    save.(staff, "six")
    assert ask(ctx, {:changed, guest.sid})
    refute notice(ctx, guest) == "limit"
    # Nobody asks for employees alone.
    assert Enum.all?(Drive.calls(ctx.drive, :space), &(elem(&1, 0) == guest.cap))
  end

  test "a client leaves room for the other clients, and all of them for the employees", ctx do
    guest = fn n, client ->
      who = "10000000000#{n}"
      Drive.grant(ctx.drive, "f1", who, external: true, edit: false, client: client)
    end

    # Five documents for one person.
    one = guest.(10, 1)
    for _ <- 1..5, do: assert({:ok, _, _} = start(ctx, one))
    assert {:error, {:occupied, why}} = start(ctx, one)
    assert why =~ "У вас уже открыто 5 документов"

    # Half of all for one client.
    for n <- 11..12, _ <- 1..5, do: assert({:ok, _, _} = start(ctx, guest.(n, 1)))
    assert {:ok, _, _} = start(ctx, guest.(13, 1))
    assert {:error, {:occupied, why}} = start(ctx, guest.(13, 1))
    assert why =~ "вашей компании"
    assert why =~ "16"

    # The other half is for the others.
    for n <- 20..22, _ <- 1..5, do: assert({:ok, _, _} = start(ctx, guest.(n, 2)))
    assert {:ok, _, _} = start(ctx, guest.(30, 3))
    assert Enum.count(sync(ctx).sessions) == 32
    assert {:error, {:occupied, why}} = start(ctx, guest.(31, 3))
    assert why =~ "Попробуйте позже"
    refute why =~ "вашей компании"
    assert {:ok, _, _} = start(ctx, Drive.grant(ctx.drive, "f1", "7"))
  end

  test "a PDF that is still loading at its editor is open for reading", ctx do
    pdf_file(ctx)
    {:ok, _, _} = start(ctx, Drive.grant(ctx.drive, "f1", "7"))
    assert open(ctx, "8").config.editorConfig.mode == "view"
  end

  test "the next person edits a PDF after its editor lost the rights", ctx do
    pdf_file(ctx)
    a = open(ctx, "7")
    Drive.change(ctx.drive, a.cap, edit: false)
    assert open(ctx, "8").config.editorConfig.mode == "edit"
    assert auth(ctx, a) == :error
  end

  test "an encrypted or signed PDF is only read, with the reason", ctx do
    far = String.duplicate("x", 1_048_576 - 60)

    for {data, reason} <- [
          {pdf("x", more: "/Encrypt 5 0 R"), "зашифрован"},
          {pdf("x", more: "/Encrypt<</V 4>>"), "зашифрован"},
          {pdf("x", body: "<< /Type /Sig /ByteRange [0 1 2 3] >>"), "подпис"},
          # The word lies on the border of two blocks.
          {pdf("x", body: far <> "/ByteRange\n[0 1 2 3]"), "подпис"}
        ] do
      pdf_file(ctx, data)
      p = open(ctx, "7")
      assert p.config.editorConfig.mode == "view"
      assert note(p) =~ reason
      refute note(open(ctx, "8", edit: false)) =~ reason
      ask(ctx, {:done, p.key})
    end

    assert Drive.calls(ctx.drive, :opened) == []

    pdf_file(ctx, pdf("x", more: "/EncryptMetadata false", body: "/ByteRanges"))
    assert open(ctx, "7").config.editorConfig.mode == "edit"
  end

  test "a PDF changed outside becomes a copy, also from an unresolved record", ctx do
    pdf_file(ctx)
    p = open(ctx, "7")
    Drive.replace(ctx.drive, "f1", pdf("outside"))
    assert export(ctx, p, pdf("mine"), status: 2) == :ok
    assert version(ctx) == 2
    assert [%{data: data}] = Drive.copies(ctx.drive)
    assert data == pdf("mine")

    crashed(ctx, "lost", ext: "pdf", name: "Счёт.PDF", version: 2, data: pdf("lost"))
    assert notice(ctx, open(ctx, "7")) == "copy"
    assert List.last(Drive.copies(ctx.drive)).data == pdf("lost")
    assert pending(ctx) == []
  end

  ## After a restart

  # Leaves one unresolved export behind, as a crash would.
  defp crashed(ctx, text, opts \\ []) do
    {data, opts} = Keyword.pop(opts, :data, docx(text))
    {:ok, parts} = Package.parts(opts[:ext] || "docx", data)

    export =
      Map.merge(
        %{
          authors: ["7"],
          submitter: "7",
          file: "f1",
          version: 1,
          ext: "docx",
          upload: nil,
          name: "Отчёт.docx"
        },
        Map.new(opts)
      )

    {:ok, path} = Pending.write(ctx.dir, export, data, parts)
    path
  end

  test "an unresolved export becomes a separate copy at the next start of its author", ctx do
    crashed(ctx, "lost")
    crashed(ctx, "foreign", file: "f2")
    # Someone else sees nothing of it.
    v = open(ctx, "8")
    assert notice(ctx, v) == "live"
    ask(ctx, {:done, v.key})
    assert length(pending(ctx)) == 2
    p = open(ctx, "7")
    assert notice(ctx, p) == "copy"
    assert [%{user: "7", version: 1, data: data}] = Drive.copies(ctx.drive)
    assert data == docx("lost")
    assert version(ctx) == 1
    assert [_] = pending(ctx)
    # A viewer never settles anything.
    crashed(ctx, "again")
    open(ctx, "7", edit: false)
    assert length(pending(ctx)) == 2
  end

  test "a published export is recognized by its upload, no copy is made", ctx do
    p = open(ctx, "7")
    Drive.next(ctx.drive, :finish, :lost)
    Drive.next(ctx.drive, :outcome, {:error, :unavailable})
    assert export(ctx, p, docx("one")) == :error
    [_] = pending(ctx)
    send(room(ctx), :engine_lost)
    q = open(ctx, "7")
    assert pending(ctx) == []
    assert Drive.copies(ctx.drive) == []
    assert version(ctx) == 2
    assert notice(ctx, q) == "live"
  end

  test "the work of two needs both of them again", ctx do
    crashed(ctx, "both", authors: ["7", "8"])
    a = open(ctx, "7")
    assert notice(ctx, a) == "await_peer"
    assert [_] = pending(ctx)
    b = open(ctx, "8")
    assert notice(ctx, b) == "copy"
    assert [%{user: "7", peer: peer}] = Drive.copies(ctx.drive)
    assert peer == b.cap
    assert pending(ctx) == []
  end

  test "a copy that fails now is kept and named, and made at the next start", ctx do
    path = crashed(ctx, "lost")
    Drive.next(ctx.drive, :recovery_finish, {:error, :unavailable})
    p = open(ctx, "7")
    assert notice(ctx, p) == "pending"
    assert pending(ctx) == [path]
    ask(ctx, {:done, p.key})
    q = open(ctx, "7")
    assert notice(ctx, q) == "copy"
    assert pending(ctx) == []
  end

  test "a record from before is kept while there is no room for a copy", ctx do
    path = crashed(ctx, "lost")
    Drive.next(ctx.drive, :restart_begin, {:error, :too_many_copies})
    p = open(ctx, "7")
    assert notice(ctx, p) == "copies"
    assert pending(ctx) == [path]
    ask(ctx, {:done, p.key})
    assert notice(ctx, open(ctx, "7")) == "copy"
    assert pending(ctx) == []
  end

  test "damaged records stop nobody and stay", ctx do
    path = crashed(ctx, "lost")
    File.write!(path, "damaged")
    assert notice(ctx, open(ctx, "7")) == "live"
    assert File.read!(path) == "damaged"
  end

  test "a record of a live room is not taken by another start", ctx do
    a = open(ctx, "7")
    Drive.next(ctx.drive, :check, {:error, :unavailable})
    assert export(ctx, a, docx("held")) == :error
    ask(ctx, {:socket, a.key, self()})
    open(ctx, "8")
    assert [_] = pending(ctx)
    assert Drive.copies(ctx.drive) == []
  end

  ## The engine ends

  test "open pages learn that the engine stopped, strangers do not", ctx do
    a = open(ctx, "7")
    v = open(ctx, "8", edit: false)
    change(ctx, a)
    send(room(ctx), :engine_lost)
    assert notice(ctx, a) == "stopped"
    assert notice(ctx, v) == "stopped"
    assert auth(ctx, a) == :error
    refute ask(ctx, {:changed, a.sid})
    Drive.next(ctx.drive, :check, {:error, :unavailable})
    assert notice(ctx, a) == "pending"
    Drive.revoke(ctx.drive, a.cap)
    assert notice(ctx, a) == "denied"
    # A new start needs no waiting.
    q = open(ctx, "8")
    assert notice(ctx, q) == "live"
  end

  test "a finished export is still published when the engine ends", ctx do
    p = open(ctx, "7")
    data = big("last")
    %{drive: drive} = ctx
    pid = room(ctx)

    :sys.replace_state(pid, fn s ->
      %{
        s
        | base: fn op, cap, fields ->
            if op == :chunk and fields.offset == 0, do: send(pid, :engine_lost)
            Drive.call(drive, op, cap, fields)
          end
      }
    end)

    assert export(ctx, p, data) == :ok
    assert content(ctx) == data
    assert notice(ctx, p) == "stopped"
    assert auth(ctx, p) == :error
  end

  test "before the service stops everything is saved at once", ctx do
    p = open(ctx, "7")
    assert ask(ctx, :drain)
    change(ctx, p)
    refute ask(ctx, :drain)
    nonce = asked(p)
    refute ask(ctx, :drain)
    refute_received {:force_save, _, _}
    advance(ctx, 600)
    change(ctx, p)
    assert export(ctx, p, docx("one"), nonce: nonce) == :ok
    refute ask(ctx, :drain)
    advance(ctx, 600)
    assert export(ctx, p, docx("two"), nonce: asked(p)) == :ok
    refute ask(ctx, :drain)
    asked(p)
  end

  test "a mistake in one request ends neither the room nor its work", ctx do
    p = open(ctx, "7")
    change(ctx, p)
    pid = room(ctx)
    assert ask(ctx, {:export, p.key, %{odd: true}}) == :error
    assert ask(ctx, {:tagged, p.key, nil}) == :error
    assert room(ctx) == pid
    assert auth(ctx, p) == {:ok, p.key}
    assert notice(ctx, p) == "saving"
    refute inspect(:sys.get_status(pid), limit: :infinity) =~ p.cap
  end
end
