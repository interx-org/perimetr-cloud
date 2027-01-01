Code.require_file("support/firm.exs", __DIR__)

defmodule PerimetrBase.ClientsTest do
  @moduledoc "The clients of the company and their people, on a real database."
  use ExUnit.Case, async: false
  alias PerimetrBase.{Accounts, Clients, DB, Drive, Firm, Office, Repo}
  alias PerimetrDrive, as: D

  @moduletag :tmp_dir
  @moduletag :drive_qa
  if System.get_env("BASE_DRIVE_QA") != "1", do: @moduletag(:skip)

  setup %{tmp_dir: dir} do
    schema = Firm.start(dir)
    firm = Firm.staff()
    client = Firm.client("Ромашка", firm.office)
    olga = Firm.person(client, "olga", "Ольга Ким", "Бухгалтер")
    Map.merge(firm, %{schema: schema, client: client, olga: olga})
  end

  test "the owner makes a client and its people, and nobody else does", c do
    pavel = Firm.person(c.client, "pavel", "Павел Лис", "Логист")
    second = Firm.client("Лютик", c.elsewhere)
    assert {:ok, [lutik, romashka]} = DB.read(fn db, _ -> Clients.list(db) end)
    assert %{id: ^second, name: "Лютик", office: "Склад", active: true, people: []} = lutik
    assert %{name: "Ромашка", office: "Офис", people: [olga, lis]} = romashka

    assert %{name: "Ольга Ким", job: "Бухгалтер", login: "olga", active: true} = olga
    assert {olga.id, lis.id} == {c.olga.id, pavel.id}
    refute inspect(romashka) =~ "hash"

    # Another name, job and login. The number stays, and so do the rights.
    change = %{"name" => "Ольга Цой", "job_title" => "Директор", "login" => "olga.c"}
    assert {:ok, _} = Firm.admin(["people", c.olga.id], change)
    assert {:ok, _} = Firm.admin(["clients", c.client], %{"name" => "Ромашка плюс"})

    assert {:ok, [_, %{name: "Ромашка плюс", people: [olga, _]}]} =
             DB.read(fn db, _ -> Clients.list(db) end)

    assert %{name: "Ольга Цой", job: "Директор", login: "olga.c"} = olga

    for user <- [
          %{"id" => c.maria.id, "role" => "employee"},
          %{"id" => 9, "role" => "manager"},
          nil
        ],
        {path, params} <- [
          {"clients", %{"name" => "Чужой", "office_id" => to_string(c.office)}},
          {["people", c.olga.id, "status"], %{"active" => "0"}}
        ],
        do: assert({:error, :forbidden} == Firm.admin(path, params, user))
  end

  test "what does not fit is refused and changes nothing", c do
    person = %{"name" => "Пётр", "login" => "petr", "password" => Firm.password()}
    people = ["clients", c.client, "people"]

    for {path, params} <- [
          {"clients", %{"name" => "Ромашка", "office_id" => to_string(c.office)}},
          {"clients", %{"name" => "", "office_id" => to_string(c.office)}},
          {"clients", %{"name" => "Новый", "office_id" => "999"}},
          {"clients", %{"name" => "Новый"}},
          {people, %{person | "login" => "olga"}},
          {people, %{person | "login" => "О!"}},
          {people, %{person | "password" => "short"}},
          {people, %{person | "name" => " "}},
          {["clients", 999, "people"], person},
          {["people", c.olga.id], %{"name" => "Ольга", "login" => "x"}},
          {["people", 999], %{"name" => "Ольга", "login" => "olga"}},
          {["people", c.maria.id], %{"name" => "Мария", "login" => "maria"}},
          {["people", c.maria.id, "status"], %{"active" => "0"}},
          {["people", c.olga.id, "status"], %{"active" => "yes"}},
          {["clients", c.client, "delete"], %{}}
        ],
        do: assert({:error, _} = Firm.admin(path, params))

    assert {:ok, [%{people: [%{name: "Ольга Ким"}]}]} = DB.read(fn db, _ -> Clients.list(db) end)
  end

  test "an employee and a person of a client are never the same account", c do
    # The numbers do not meet, so no right of the one can ever be a right of the other.
    assert c.olga.id > 1_000_000_000_000 and c.maria.id < 1_000

    assert_raise Postgrex.Error, fn ->
      DB.run(Repo, "UPDATE #{c.schema}_clients.people SET id=5 WHERE id=#{c.olga.id}")
    end

    # Not even the owner can turn the one into the other.
    save = fn path, params -> DB.transaction(fn db, _ -> Office.save(db, path, params) end) end
    params = %{"name" => "Мария", "login" => "maria", "role" => "client", "office_ids" => []}
    assert {:error, _} = save.(["employees", c.maria.account], params)
    assert {:error, _} = save.(["employees", c.olga.account], %{params | "role" => "employee"})
    assert {:error, _} = save.(["employees", c.olga.account, "status"], %{"active" => "0"})
  end

  test "everybody signs in at their own door only", c do
    # The same login may belong to both. They stay two accounts with two passwords.
    Firm.person(c.client, "maria", "Мария Другая")
    assert %{external: true, user: %{"name" => "Мария Другая"}} = Firm.ctx("maria")
    assert {:error, :credentials} = Clients.login("ivan", Firm.password(), "203.0.113.7")
    assert {:error, :credentials} = Clients.login("root", Firm.password(), "203.0.113.7")

    office = fn login ->
      DB.transaction(fn db, _ ->
        Accounts.login(db, %{"login" => login, "password" => Firm.password()})
      end)
    end

    assert {:error, :credentials} = office.("olga")
    assert {:ok, {:login, sid}} = office.("maria")

    # A session opens nothing at the other door, whatever it is called there.
    {:ok, guest} = Clients.login("olga", Firm.password(), "203.0.113.7")
    assert {:ok, %{session: "ext:" <> rest}} = Drive.context({:ext, guest})
    assert {:error, _} = Drive.context({:ext, sid})
    for key <- [guest, {:web, guest}, {:app, guest}], do: assert({:error, _} = Drive.context(key))
    assert {:error, :anonymous} = Drive.web_context(guest)
    d = Drive.handle()
    assert {:ok, []} = D.list(d, "ext:" <> rest)
    for kind <- ~w(web app), do: assert({:error, :unauthorized} = D.list(d, "#{kind}:" <> rest))
    root = String.duplicate("0", 32)
    assert {:error, :unauthorized} = D.path(d, "dav:#{root}:#{guest}", root, [], :children)
  end

  test "a blocked person or client is out at once and comes back with the same rights", c do
    maria = Firm.session(c.maria)
    t = Firm.tree(maria, %{"Общая" => %{"Ромашка" => %{"a.txt" => "text"}, "Тайна.txt" => "x"}})
    d = Drive.handle()
    :ok = D.grant(d, maria, t["Ромашка"], c.olga.account, :write)

    for {path, door} <- [
          {["people", c.olga.id, "status"], :credentials},
          {["clients", c.client, "status"], :credentials}
        ] do
      ctx = Firm.ctx("olga")
      assert {:ok, [%{id: top}]} = D.list(d, ctx.session)
      assert top == t["Общая"]
      assert {:ok, file} = D.open_file(d, ctx.session, t["a.txt"])
      assert {:ok, _} = Firm.admin(path, %{"active" => "0", "agree" => "1"})

      # The session, a download that has begun, and the next sign-in.
      assert {:error, :unauthorized} = D.list(d, ctx.session)
      assert {:error, :unauthorized} = D.read_chunk(d, ctx.session, file.id, file.version, 0, 4)
      assert {:error, ^door} = Clients.login("olga", Firm.password(), "203.0.113.7")
      # The employee still sees whom it was open to, and that it is not now.
      assert {:ok, [%{active: false, level: :write}]} = D.viewers(d, maria, t["Ромашка"])

      assert {:ok, _} = Firm.admin(path, %{"active" => "1"})
      # The old session does not come back, the rights do.
      assert {:error, :unauthorized} = D.list(d, ctx.session)
      assert {:ok, {_, :write}} = D.rights(d, Firm.ctx("olga").session, t["a.txt"])
    end

    # A client that was blocked as a whole admits nobody who is blocked alone.
    {:ok, _} = Firm.admin(["people", c.olga.id, "status"], %{"active" => "0"})

    for active <- ~w(0 1),
        do:
          {:ok, _} =
            Firm.admin(["clients", c.client, "status"], %{"active" => active, "agree" => "1"})

    assert {:error, :credentials} = Clients.login("olga", Firm.password(), "203.0.113.7")
  end

  test "a new password ends every session, and one person has only some of them", c do
    [first | rest] = for _ <- 1..5, do: Firm.ctx("olga").session
    d = Drive.handle()
    assert {:ok, []} = D.list(d, first)
    # One more ends the oldest, not somebody else's.
    pavel = Firm.outside(Firm.person(c.client, "pavel", "Павел"))
    last = Firm.ctx("olga").session
    assert {:error, :unauthorized} = D.list(d, first)
    for s <- [pavel, last | rest], do: assert({:ok, []} = D.list(d, s))

    new = "another long password"

    assert {:error, :invalid} =
             Firm.admin(["people", c.olga.id, "password"], %{"password" => "short"})

    assert {:ok, _} = Firm.admin(["people", c.olga.id, "password"], %{"password" => new})
    for s <- [last | rest], do: assert({:error, :unauthorized} = D.list(d, s))
    assert {:ok, []} = D.list(d, pavel)
    assert {:error, :credentials} = Clients.login("olga", Firm.password(), "203.0.113.7")
    assert {:ok, _} = Clients.login("olga", new, "203.0.113.7")
  end

  test "a password that changes while the old one is checked lets nobody in with the old one",
       c do
    people = "#{c.schema}_clients.people"
    me = self()

    # The new one is written and not yet there for others. A sign-in reads the old one, finds
    # that it fits and waits for the lock.
    change =
      Task.async(fn ->
        DB.read(fn db, _ ->
          sql = "UPDATE #{people} SET password_hash=reverse(password_hash) WHERE id=$1"
          1 = DB.run(db, sql, [c.olga.id])
          send(me, :written)
          receive do: (:commit -> :ok)
        end)
      end)

    assert_receive :written, 5_000
    login = Task.async(fn -> Clients.login("olga", Firm.password(), "203.0.113.7") end)
    Firm.eventually(fn -> Firm.rows("SELECT 1 FROM pg_locks WHERE NOT granted") != [] end)
    send(change.pid, :commit)
    assert Task.await(login) == {:error, :credentials}
    assert Firm.rows("SELECT 1 FROM #{c.schema}_clients.sessions") == []
    assert {:ok, _} = Task.await(change)
  end

  test "a session ends by itself and by signing out", c do
    ctx = Firm.ctx("olga")
    d = Drive.handle()
    "ext:" <> rest = ctx.session
    [_, sid] = String.split(rest, ":", parts: 2)
    :ok = Clients.logout(sid)
    assert {:error, :unauthorized} = D.list(d, ctx.session)

    ctx = Firm.ctx("olga")
    DB.run(Repo, "UPDATE #{c.schema}_clients.sessions SET expires=#{System.system_time(:second)}")
    assert {:error, :unauthorized} = D.list(d, ctx.session)
  end

  test "a client belongs to one office, and employees see the clients of theirs", c do
    other = Firm.client("Лютик", c.elsewhere)
    vera = Firm.person(other, "vera", "Вера Мак", "Директор")
    blocked = Firm.person(c.client, "pavel", "Павел Лис")
    {:ok, _} = Firm.admin(["people", blocked.id, "status"], %{"active" => "0"})
    maria = Firm.session(c.maria)

    people = Clients.outsiders(maria)
    assert Map.keys(people) == Enum.sort([c.olga.account, blocked.account])
    olga = %{account: c.olga.account, name: "Ольга Ким", job: "Бухгалтер"}
    assert people[c.olga.account] == Map.merge(olga, %{client: "Ромашка", active: true})
    refute people[blocked.account].active
    {:ok, _} = Firm.admin(["clients", c.client, "status"], %{"active" => "0", "agree" => "1"})
    refute Clients.outsiders(maria)[c.olga.account].active
    {:ok, _} = Firm.admin(["clients", c.client, "status"], %{"active" => "1"})
    # Nobody from outside learns who the other clients are, or who works here.
    assert Clients.outsiders(Firm.outside(c.olga)) == %{}
    assert Clients.outsiders("nobody") == %{}
    assert {:error, :forbidden} = Drive.recipients(Firm.outside(c.olga))

    t = Firm.tree(maria, %{"Общая" => %{"a.txt" => "text"}})
    d = Drive.handle()
    assert {:error, _} = D.grant(d, maria, t["a.txt"], vera.account, :read)
    assert {:ok, []} = D.viewers(d, maria, t["a.txt"])
    # An office that a client still belongs to stays.
    path = ["offices", to_string(c.elsewhere), "delete"]
    params = %{"confirm" => "yes", "original" => "Склад"}
    assert {:error, :has_clients} = DB.transaction(fn db, _ -> Office.save(db, path, params) end)
  end

  test "a restart keeps the people and ends the sessions", c do
    ctx = Firm.ctx("olga")
    Firm.restart(c.tmp_dir, c.schema)
    assert {:error, :unauthorized} = D.list(Drive.handle(), ctx.session)
    assert %{user: %{"name" => "Ольга Ким"}} = Firm.ctx("olga")
  end

  test "a restored copy keeps clients, people and rights, and admits nobody by itself", c do
    maria = Firm.session(c.maria)
    t = Firm.tree(maria, %{"Общая" => %{"Ромашка" => %{"a.txt" => "text"}}})
    :ok = D.grant(Drive.handle(), maria, t["Ромашка"], c.olga.account, :read)
    guest = Firm.ctx("olga").session

    code = Firm.code(c.tmp_dir)
    File.touch!(Path.join(c.tmp_dir, "RESTORE"))
    Firm.restart(c.tmp_dir, c.schema)

    assert {:error, _} = D.list(Drive.handle(), guest)
    assert {:error, :credentials} = Clients.login("olga", Firm.password(), "203.0.113.7")

    {:ok, _} =
      DB.transaction(fn db, _ ->
        Accounts.unlock(db, "recover", %{"code" => code, "password" => "the owner is back 1"})
      end)

    # Like the employees: a new password, then the owner admits them.
    assert {:error, :credentials} = Clients.login("olga", Firm.password(), "203.0.113.7")
    assert {:error, :reset} = Firm.admin(["people", c.olga.id, "status"], %{"active" => "1"})

    assert {:ok, _} =
             Firm.admin(["people", c.olga.id, "password"], %{"password" => Firm.password()})

    assert {:ok, _} = Firm.admin(["people", c.olga.id, "status"], %{"active" => "1"})
    guest = Firm.ctx("olga").session
    # The owner of the folder is not back yet.
    assert {:ok, []} = D.list(Drive.handle(), guest)

    id = to_string(c.maria.id)
    password = %{"password" => Firm.password()}

    {:ok, _} =
      DB.transaction(fn db, _ -> Office.save(db, ["employees", id, "password"], password) end)

    Firm.employed(c.maria, "1")
    assert {:ok, {_, :read}} = D.rights(Drive.handle(), guest, t["a.txt"])
  end

  test "a damaged or foreign store stops the start instead of opening something", c do
    DB.run(Repo, "ALTER TABLE #{c.schema}_clients.people DROP COLUMN job_title")
    :ok = stop_supervised(PerimetrBase)
    options = [dir: c.tmp_dir, qa_schema: c.schema, http: false]
    assert {:error, _} = start_supervised({PerimetrBase, options})
  end
end
