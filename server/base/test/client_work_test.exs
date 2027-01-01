Code.require_file("support/firm.exs", __DIR__)

defmodule PerimetrBase.ClientWorkTest do
  @moduledoc "People of clients at work with files, and employees beside them, on a real database."
  use ExUnit.Case, async: false
  import Plug.Conn
  import Plug.Test

  alias PerimetrBase.{
    ClientRules,
    DB,
    Drive,
    DriveDocs,
    DriveEditor,
    DriveStream,
    Firm,
    Pages,
    Password,
    Repo
  }

  alias PerimetrBase.Router
  alias PerimetrDrive, as: D

  @moduletag :tmp_dir
  @moduletag :drive_qa
  if System.get_env("BASE_DRIVE_QA") != "1", do: @moduletag(:skip)

  @home "http://127.0.0.1:47631"

  setup %{tmp_dir: dir} do
    Firm.start(dir)
    firm = Firm.staff()
    client = Firm.client("Ромашка", firm.office)
    olga = Firm.person(client, "olga", "Ольга Ким", "Бухгалтер")
    maria = Firm.session(firm.maria)

    t =
      Firm.tree(maria, %{
        "Клиенты" => %{
          "Ромашка" => %{"Счета" => %{"счёт.txt" => "сто"}, "Договор.txt" => "текст"},
          "Премии.txt" => "тайна"
        }
      })

    d = Drive.handle()
    :ok = D.grant(d, maria, t["Счета"], olga.account, :write)
    :ok = D.grant(d, maria, t["Договор.txt"], olga.account, :read)

    Map.merge(firm, %{
      client: client,
      olga: olga,
      s: maria,
      guest: Firm.outside(olga),
      t: t,
      d: d
    })
  end

  defp dav(c) do
    secret = Password.token()
    :ok = D.device(c.d, c.s, c.t["Клиенты"], Password.digest(secret))
    auth = "Basic " <> Base.encode64(c.t["Клиенты"] <> ":" <> secret)

    fn method, path, to, headers ->
      encode = &URI.encode(&1, fn ch -> ch == ?/ or URI.char_unreserved?(ch) end)
      to = if to, do: [{"destination", @home <> "/dav/" <> encode.(to)}], else: []

      conn(method, @home <> "/dav/" <> encode.(path), "")
      |> then(
        &Enum.reduce([{"authorization", auth} | to] ++ headers, &1, fn {k, v}, c ->
          put_req_header(c, k, v)
        end)
      )
      |> Router.call([])
    end
  end

  defp put_file(c, who, target, bytes, size \\ nil) do
    size = size || byte_size(bytes)

    with {:ok, %{id: id}} <- D.begin_upload(c.d, who, target, size, :fresh),
         {:ok, _} <- D.chunk(c.d, who, id, 0, bytes),
         do: D.publish(c.d, who, target, size, id)
  end

  defp documents do
    System.put_env("CLOUD_DOCS_ORIGIN", "https://10.0.0.9:8443")
    on_exit(fn -> System.delete_env("CLOUD_DOCS_ORIGIN") end)
    start_supervised!(DriveDocs)
  end

  # What each client has stored, by name.
  defp stored do
    rows = Firm.rows("SELECT name, stored FROM #{DB.clients_schema!(Repo)}.clients ORDER BY name")
    Map.new(rows, &{&1["name"], &1["stored"]})
  end

  defp events, do: for(line <- Firm.journal(), do: {line.event, line.actor.name, line.name})

  test "a network drive opens nothing to a client by a move, and says why", c do
    dav = dav(c)

    # Windows and macOS both send the whole address, with and without the slash of a folder.
    for {from, to, headers} <- [
          {"Премии.txt", "Ромашка/Счета/Премии.txt", []},
          {"Премии.txt", "Ромашка/Счета/Премии.txt", [{"overwrite", "F"}]},
          {"Премии.txt", "Ромашка/Счета/Премии.txt", [{"overwrite", "T"}]},
          {"Ромашка/Договор.txt", "Договор.txt", []},
          {"Ромашка/", "Ромашка и другие/", []}
        ] do
      answer = dav.("MOVE", from, to, headers)

      if from == "Ромашка/" do
        assert answer.status == 201
        assert dav.("MOVE", "Ромашка и другие/", "Ромашка/", []).status == 201
      else
        if to =~ "Счета" do
          assert answer.status == 403
          assert answer.resp_body =~ "new-viewers"
          assert answer.resp_body =~ "Эта папка открыта клиенту"
        else
          # Out of the folder: nobody new.
          assert answer.status == 201
          assert dav.("MOVE", to, from, []).status == 201
        end
      end
    end

    assert {:error, :not_found} = D.stat(c.d, c.guest, c.t["Премии.txt"])
    assert dav.("GET", "Премии.txt", nil, []).resp_body == "тайна"

    # Copying on the server would show the content as well, and does not exist.
    copy = dav.("COPY", "Премии.txt", "Ромашка/Счета/Премии.txt", [])
    assert copy.status == 405
    refute get_resp_header(copy, "allow") |> hd() =~ "COPY"
    assert {:ok, [%{name: "счёт.txt"}]} = D.list(c.d, c.guest, c.t["Счета"])
  end

  test "a network drive gives a client no right to edit by a move", c do
    dav = dav(c)
    contract = c.t["Договор.txt"]
    refused = {:error, :forbidden}
    assert refused == D.upload_version(c.d, c.guest, contract, 1, "чужое")

    # Olga reads the contract, and may edit what is in that folder.
    answer = dav.("MOVE", "Ромашка/Договор.txt", "Ромашка/Счета/Договор.txt", [])
    assert answer.status == 403
    assert answer.resp_body =~ "new-viewers"

    # Nor in the place of a file there.
    {:ok, bill} = D.stat(c.d, c.s, c.t["счёт.txt"])
    there = @home <> "/dav/" <> URI.encode("Ромашка/Счета/счёт.txt", &URI.char_unreserved?/1)
    there = String.replace(there, "%2F", "/")
    over = [{"overwrite", "T"}, {"if", "<#{there}> ([#{D.etag(bill)}])"}]
    answer = dav.("MOVE", "Ромашка/Договор.txt", "Ромашка/Счета/счёт.txt", over)
    assert answer.status == 403
    assert answer.resp_body =~ "new-viewers"
    assert refused == D.upload_version(c.d, c.guest, contract, 1, "чужое")
    assert dav.("GET", "Ромашка/Счета/счёт.txt", nil, []).resp_body == "сто"
    refute Enum.any?(events(), &match?({"move", _, _}, &1))

    # Out of the folder she may do less.
    assert dav.("MOVE", "Ромашка/Счета/счёт.txt", "Ромашка/счёт.txt", []).status == 201
  end

  test "a download that has begun is finished from the version it began with", c do
    id = c.t["счёт.txt"]
    old = String.duplicate("старое ", 1000)
    {:ok, _} = D.upload_version(c.d, c.s, id, 1, old)
    {:ok, file} = D.open_file(c.d, c.guest, id)

    get = fn who, file, headers ->
      conn(:get, "/")
      |> then(&Enum.reduce(headers, &1, fn {k, v}, c -> put_req_header(c, k, v) end))
      |> DriveStream.download(who, file, nil)
    end

    half = div(byte_size(old), 2)
    first = get.(c.guest, file, [{"range", "bytes=0-#{half - 1}"}])
    {:ok, _} = D.upload_version(c.d, c.s, id, 2, String.duplicate("новое ", 2000))

    # The browser comes back with the same address, which holds the version and the pin.
    {:ok, again} = D.open_file(c.d, c.guest, id, {2, file.pin})
    [tag] = get_resp_header(first, "etag")

    for more <- [[], [{"if-range", tag}]] do
      rest = get.(c.guest, again, [{"range", "bytes=#{half}-"} | more])
      assert {first.status, rest.status} == {206, 206}
      assert first.resp_body <> rest.resp_body == old
    end

    # The pin lives as long as the server has its secret, not only as long as it runs.
    assert {:ok, _} = D.open_file(Drive.handle(), Firm.outside(c.olga), id, {2, file.pin})

    # Nothing goes on once the right, the person or the client is gone.
    {:ok, _} = Firm.admin(["people", c.olga.id, "revoke"], %{"node" => c.t["Счета"]})
    assert get.(c.guest, again, []).status == 503
    :ok = D.grant(c.d, c.s, c.t["Счета"], c.olga.account, :read)
    assert get.(c.guest, again, []).resp_body == old
    {:ok, _} = Firm.admin(["clients", c.client, "status"], %{"active" => "0", "agree" => "1"})
    assert get.(c.guest, again, []).status == 503
  end

  test "what a client sends has a limit for a file, for the client and for what waits", c do
    folder = c.t["Счета"]
    new = &{:new, folder, &1}

    assert {:error, :file_too_large} =
             D.begin_upload(c.d, c.guest, new.("a"), ClientRules.file_size() + 1, :fresh)

    # Employees may send what they could before.
    assert {:ok, _} = D.begin_upload(c.d, c.s, new.("a"), ClientRules.file_size() + 1, :fresh)

    # The size belongs to the client, so its people share it.
    pavel = Firm.person(c.client, "pavel", "Павел Лис")
    :ok = D.grant(c.d, c.s, folder, pavel.account, :write)
    pavel = Firm.outside(pavel)
    sql = "UPDATE #{DB.clients_schema!(Repo)}.clients SET quota=1000 WHERE id=$1"
    DB.run(Repo, sql, [c.client])
    x = &String.duplicate("x", &1)
    assert {:ok, _} = put_file(c, c.guest, new.("1.txt"), x.(600))
    assert {:error, :client_full} = put_file(c, pavel, new.("2.txt"), x.(401))
    assert {:error, :client_full} = D.upload(c.d, pavel, folder, "2.txt", x.(401))

    # A part that lies on the disk counts before it is a file, whoever has sent it.
    {:ok, %{id: late}} = D.begin_upload(c.d, pavel, new.("4.txt"), 200, :fresh)
    {:ok, %{id: waits}} = D.begin_upload(c.d, c.guest, new.("3.txt"), 300, :fresh)
    {:ok, 300} = D.chunk(c.d, c.guest, waits, 0, x.(300))
    assert {:error, :client_full} = put_file(c, pavel, new.("4.txt"), x.(200))
    assert {:error, :client_full} = D.chunk(c.d, pavel, late, 0, x.(200))
    :ok = D.abandon(c.d, c.guest, new.("3.txt"), 300, waits)
    assert {:ok, _} = put_file(c, pavel, new.("4.txt"), x.(200))

    # Another client and the employees have room, and the admin can give more.
    other = Firm.client("Василёк", c.office)
    vera = Firm.person(other, "vera", "Вера Мак")
    :ok = D.grant(c.d, c.s, folder, vera.account, :write)
    assert {:ok, _} = put_file(c, Firm.outside(vera), new.("5.txt"), x.(900))
    assert {:ok, _} = put_file(c, c.s, new.("6.txt"), x.(5000))
    assert {:error, :client_full} = put_file(c, pavel, new.("7.txt"), x.(300))

    # With nothing left a document opens for reading only, and the page can say why.
    {:ok, doc} = D.upload(c.d, c.s, folder, "Акт.docx", "PK")

    documents()

    info = fn ->
      {:ok, cap} = DriveDocs.issue(Firm.ctx("olga"), doc.id, 1)
      {:ok, info} = DriveDocs.call(:info, cap)
      {info.edit, info[:why]}
    end

    assert info.() == {true, nil}
    assert {:ok, _} = put_file(c, pavel, new.("8.txt"), x.(200))
    assert info.() == {false, {"docs.client_full", %{}}}
    {:ok, _} = Firm.admin(["clients", c.client, "quota"], %{"gigabytes" => "1"})
    assert info.() == {true, nil}
    assert {:ok, _} = put_file(c, pavel, new.("7.txt"), x.(300))

    # What nobody finishes has an end as well.
    for n <- 1..ClientRules.unfinished(),
        do: {:ok, _} = D.begin_upload(c.d, c.guest, new.("w#{n}"), 1, :fresh)

    assert {:error, :too_many_uploads} = D.begin_upload(c.d, c.guest, new.("w"), 1, :fresh)
    assert {:error, :too_many_uploads} = D.upload(c.d, c.guest, folder, "w", "x")
    assert {:ok, _} = put_file(c, pavel, new.("w"), "x")
  end

  test "employees see who has brought a file, and the journal has all of it", c do
    folder = c.t["Счета"]
    {:ok, file} = put_file(c, c.guest, {:new, folder, "акт.txt"}, "один")
    {:ok, _} = put_file(c, c.guest, {:version, file.id, 1}, "два")
    {:ok, _} = D.upload_version(c.d, c.s, file.id, 2, "три")
    {:ok, _} = put_file(c, c.guest, {:beside, %{file | version: 2}}, "четыре")

    ctx = Firm.web(c.maria)
    {:ok, versions} = D.versions(c.d, c.s, file.id)

    authors = DriveEditor.authors(ctx, file, versions)
    for v <- [1, 2], do: assert(%{author: "Ольга Ким (Ромашка)", coauthors: []} = authors[v])

    {:ok, history} = DriveEditor.history(ctx, file.id, nil)
    assert inspect(history) =~ "Ольга Ким (Ромашка)"

    :ok = D.grant(c.d, c.s, file.id, c.olga.account, :read)
    :ok = D.revoke(c.d, c.s, file.id, c.olga.account)

    assert [
             {"revoke", "Мария Петрова", "акт.txt"},
             {"grant", "Мария Петрова", "акт.txt"},
             {"upload.copy", "Ольга Ким", copy},
             {"upload.version", "Ольга Ким", "акт.txt"},
             {"upload", "Ольга Ким", "акт.txt"} | _
           ] = events()

    assert copy =~ "акт"
    refute inspect(Firm.journal()) =~ "четыре"
    # A share among employees is no matter of a client.
    before = events()
    :ok = D.grant(c.d, c.s, c.t["Клиенты"], c.ivan.account, :read)
    assert events() == before
  end

  test "the journal says to whom a file or a folder from the bin is open again", c do
    other = Firm.person(Firm.client("Василёк", c.office), "vera", "Вера Мак")
    :ok = D.grant(c.d, c.s, c.t["Ромашка"], other.account, :read)
    {:ok, draft} = D.upload(c.d, c.s, c.t["Счета"], "Черновик.txt", "черновик")

    returned = fn ->
      for %{event: "undelete"} = line <- Firm.journal(),
          do: {line.name, line.actor.name, line.client, line.person.name}
    end

    # Both see the folder above, and each client finds the line among its own.
    {:ok, _} = D.trash(c.d, c.s, draft.id, 1)
    {:ok, _} = D.undelete(c.d, c.s, draft.id)
    assert {:ok, _} = D.stat(c.d, c.guest, draft.id)

    assert Enum.sort(returned.()) == [
             {"Черновик.txt", "Мария Петрова", "Василёк", "Вера Мак"},
             {"Черновик.txt", "Мария Петрова", "Ромашка", "Ольга Ким"}
           ]

    # A folder in which something is open.
    {:ok, _} = D.trash(c.d, c.s, c.t["Ромашка"], nil)
    {:ok, _} = D.undelete(c.d, c.s, c.t["Ромашка"])
    assert {:ok, _} = D.stat(c.d, c.guest, c.t["Договор.txt"])

    assert Enum.sort(Enum.take(returned.(), 2)) == [
             {"Ромашка", "Мария Петрова", "Василёк", "Вера Мак"},
             {"Ромашка", "Мария Петрова", "Ромашка", "Ольга Ким"}
           ]

    # What no client sees is no matter of theirs, and neither is a refusal.
    before = Firm.journal()
    {:ok, _} = D.trash(c.d, c.s, c.t["Премии.txt"], 1)
    {:ok, _} = D.undelete(c.d, c.s, c.t["Премии.txt"])
    assert {:error, :not_found} = D.undelete(c.d, c.s, c.t["Премии.txt"])
    assert Firm.journal() == before
  end

  ## Open documents

  test "the work of a client is noted and counted whoever submits the save", c do
    documents()
    doc = Firm.tree(c.s, %{"Документы" => %{"План.docx" => "PK"}})["План.docx"]
    pavel = Firm.person(c.client, "pavel", "Павел Лис")
    vera = Firm.person(Firm.client("Василёк", c.office), "vera", "Вера Мак")
    for who <- [c.olga, pavel, vera], do: :ok = D.grant(c.d, c.s, doc, who.account, :write)

    # What a save with both of them adds to the journal and to the clients.
    save = fn who, other, more, op ->
      {:ok, %{version: version}} = D.stat(c.d, c.s, doc)

      [cap, peer] =
        for ctx <- [who, other] do
          {:ok, cap} = DriveDocs.issue(ctx, doc, version)
          cap
        end

      size = 5000 + version
      before = {events(), stored()}
      data = "PK\x03\x04" <> String.duplicate("a", size - 4)
      fields = %{expected: version, total: size, peer: peer}

      case op do
        :version ->
          {:ok, %{upload: id}} = DriveDocs.call(:begin, cap, Map.delete(fields, :peer))
          {:ok, _} = DriveDocs.call(:chunk, cap, %{upload: id, offset: 0, data: data})
          fields = fields |> Map.merge(more) |> Map.put(:upload, id)
          {:ok, _} = DriveDocs.call(:finish, cap, fields)

        :copy ->
          {:ok, _} = D.upload_version(c.d, c.s, doc, version, "PK другое")
          request = Map.put(fields, :request_id, Firm.random(32))
          {:ok, %{upload: id}} = DriveDocs.call(:recovery_begin, cap, request)
          part = %{upload: id, offset: 0, data: data, peer: peer}
          {:ok, _} = DriveDocs.call(:recovery_chunk, cap, part)
          fields = fields |> Map.merge(more) |> Map.put(:upload, id)
          {:ok, _} = DriveDocs.call(:recovery_finish, cap, fields)
      end

      for cap <- [cap, peer], do: DriveDocs.call(:release, cap)
      {all, now} = {events(), stored()}

      grown =
        for {name, bytes} <- now, bytes > elem(before, 1)[name], into: %{} do
          assert bytes - elem(before, 1)[name] == size
          {name, true}
        end

      lines =
        for {event, name, _} <- Enum.take(all, length(all) - length(elem(before, 0))),
            do: {event, name}

      {Enum.sort(lines), Map.keys(grown)}
    end

    maria = Firm.web(c.maria)
    [olga, pavel, vera] = for login <- ~w(olga pavel vera), do: Firm.ctx(login)
    # Every line below is a new one, not one more time of the line before.
    fresh = fn result ->
      DB.run(Repo, "UPDATE #{DB.clients_schema!(Repo)}.journal SET last=1") && result
    end

    for op <- [:version, :copy], name = if(op == :copy, do: "edit.copy", else: "edit") do
      mine = {[{name, "Ольга Ким"}], ["Ромашка"]}
      assert fresh.(save.(maria, olga, %{}, op)) == mine
      assert fresh.(save.(olga, maria, %{}, op)) == mine
      # Whoever only looks on has done nothing.
      assert fresh.(save.(maria, olga, %{silent: true}, op)) == {[], []}
      assert fresh.(save.(olga, vera, %{silent: true}, op)) == mine
      # Two of one client have made one version, two clients have it both.
      both = Enum.sort([{name, "Ольга Ким"}, {name, "Павел Лис"}])
      assert fresh.(save.(olga, pavel, %{}, op)) == {both, ["Ромашка"]}
      both = Enum.sort([{name, "Ольга Ким"}, {name, "Вера Мак"}])
      assert fresh.(save.(vera, olga, %{}, op)) == {both, ["Василёк", "Ромашка"]}
    end
  end

  test "every change of what somebody may see reaches the open documents at once", c do
    registry = PerimetrCloud.Office.Registry
    start_supervised!({Registry, keys: :unique, name: registry})
    # As a connection of the editor and the process of a file have it.
    {:ok, _} = Registry.register(registry, {:relay, self()}, nil)
    {:ok, _} = Registry.register(registry, {:file, "any"}, nil)

    told = fn what, work ->
      heard = fn wait ->
        for m <- [:check, :shared], do: receive(do: (^m -> true), after: (wait -> false))
      end

      heard.(0)
      work.()
      assert {what, heard.(500)} == {what, [true, true]}
    end

    folder = c.t["Ромашка"]

    person = fn active ->
      {:ok, _} = Firm.admin(["people", c.olga.id, "status"], %{"active" => active})
    end

    told.("a right is given", fn -> :ok = D.grant(c.d, c.s, folder, c.olga.account, :write) end)
    told.("it is taken back", fn -> :ok = D.revoke(c.d, c.s, folder, c.olga.account) end)

    told.("the owner takes one back", fn ->
      {:ok, _} = Firm.admin(["people", c.olga.id, "revoke"], %{"node" => c.t["Счета"]})
    end)

    told.("a person is blocked", fn -> person.("0") end)
    person.("1")

    told.("a client is blocked", fn ->
      {:ok, _} = Firm.admin(["clients", c.client, "status"], %{"active" => "0", "agree" => "1"})
    end)

    {:ok, _} = Firm.admin(["clients", c.client, "status"], %{"active" => "1"})

    told.("a new password", fn ->
      new = %{"password" => "another password 1"}
      {:ok, _} = Firm.admin(["people", c.olga.id, "password"], new)
    end)

    told.("a move", fn ->
      :ok = D.grant(c.d, c.s, c.t["Счета"], c.olga.account, :read)
      for m <- [:check, :shared], do: assert_receive(^m)
      way = {:move, ["Ромашка", "Премии.txt"]}
      {:ok, _} = D.path(c.d, c.s, c.t["Клиенты"], ["Премии.txt"], way)
    end)

    {:ok, _} = D.trash(c.d, c.s, c.t["счёт.txt"], 1)
    told.("back from the bin", fn -> {:ok, _} = D.undelete(c.d, c.s, c.t["счёт.txt"]) end)

    told.("an employee is blocked", fn -> Firm.employed(c.maria, "0") end)

    told.("their folder has another owner", fn ->
      consent = %{"to" => c.ivan.account, "agree" => "1"}
      {:ok, _} = Firm.admin(["folders", c.t["Клиенты"], "transfer"], consent)
    end)
  end

  test "an employee who signs out, or loses a right, is out of open documents at once", c do
    registry = PerimetrCloud.Office.Registry
    start_supervised!({Registry, keys: :unique, name: registry})
    {:ok, _} = Registry.register(registry, {:relay, self()}, nil)

    told = fn what, work ->
      receive(do: (:check -> :ok), after: (0 -> :ok))
      answer = work.()
      assert {what, receive(do: (:check -> true), after: (500 -> false))} == {what, true}
      answer
    end

    app = fn path, body, headers ->
      conn(:post, @home <> path, Jason.encode!(body))
      |> put_req_header("origin", @home)
      |> put_req_header("content-type", "application/json")
      |> then(&Enum.reduce(headers, &1, fn {k, v}, c -> put_req_header(c, k, v) end))
      |> Router.call([])
    end

    computer = fn ->
      body = %{"login" => "ivan", "password" => Firm.password(), "device" => "Mac"}
      Jason.decode!(app.("/app/login", body, []).resp_body)["token"]
    end

    maria = Pages.enter("maria")
    right = %{"root" => c.t["Клиенты"], "target" => c.ivan.account}

    told.("a share is given", fn ->
      Pages.saved(maria, "/drive/grant", Map.put(right, "role", "write"))
    end)

    told.("a share is taken back", fn -> Pages.saved(maria, "/drive/revoke", right) end)

    ivan = Pages.enter("ivan")
    told.("out of the site", fn -> assert Pages.post(ivan, "/logout", %{}).status == 303 end)

    token = computer.()
    auth = [{"authorization", "Bearer " <> token}]
    told.("out of the program", fn -> assert app.("/app/logout", %{}, auth).status == 200 end)

    computer.()
    ivan = Pages.enter("ivan")
    [_, id] = Regex.run(~r{action="/computers/(\d+)"}, Pages.get("/computers", ivan).resp_body)
    told.("a computer is removed", fn -> Pages.saved(ivan, "/computers/" <> id, %{}) end)

    told.("a new password", fn ->
      new = "another password 2"
      old = Firm.password()
      params = %{"current_password" => old, "password" => new, "confirmation" => new}
      assert Pages.post(ivan, "/password", params).status == 303
    end)

    assert Pages.get("/drive", ivan).status != 200
  end

  # The page of the editor ends at this answer, see Room.
  test "a client may go a little beyond their space in an open document, not further", c do
    documents()
    doc = Firm.tree(c.s, %{"Документы" => %{"План.docx" => "PK"}})["План.docx"]
    :ok = D.grant(c.d, c.s, doc, c.olga.account, :write)
    {:ok, hers} = DriveDocs.issue(Firm.ctx("olga"), doc, 1)
    {:ok, staff} = DriveDocs.issue(Firm.web(c.maria), doc, 1)

    space = fn stored ->
      sql = "UPDATE #{DB.clients_schema!(Repo)}.clients SET quota=1000000000, stored=$1"
      DB.run(Repo, sql, [stored])

      {:ok, %{over: over}} = DriveDocs.call(:space, hers)
      over
    end

    reserve = 64 * 1_048_576
    assert space.(0) == false
    assert space.(1_000_000_000 + reserve - 1) == false
    assert space.(1_000_000_000 + reserve) == true
    # The limits of clients are not those of employees.
    assert DriveDocs.call(:space, staff) == {:ok, %{over: false}}

    # Whoever has saved a version since then asks as well.
    {:ok, _} = D.upload_version(c.d, c.s, doc, 1, "PK2")
    assert space.(1_000_000_000 + reserve) == true
  end

  # The process of a document takes this answer for "a client may see it now".
  test "the grant of a document says that the file has another place, name or content", c do
    documents()

    for {name, change} <- [
          {"Переезд.docx", &{:move, ["Ромашка", "Счета", &1]}},
          {"Имя.docx", &{:move, ["Другое " <> &1]}},
          {"Правка.docx", nil}
        ] do
      {:ok, file} = D.upload(c.d, c.s, c.t["Клиенты"], name, "PK")
      {:ok, cap} = DriveDocs.issue(Firm.web(c.maria), file.id, 1)
      assert {:ok, %{shown: false}} = DriveDocs.call(:info, cap)

      if change do
        {:ok, %{gain: gain}} = D.move_preview(c.d, c.s, file.id, c.t["Счета"])
        told = %{shown: Enum.map(gain, & &1.account_id)}
        {:ok, _} = D.path(c.d, c.s, c.t["Клиенты"], [name], change.(name), told)
      else
        {:ok, _} = D.upload_version(c.d, c.s, file.id, 1, "PK2")
      end

      assert {:error, :conflict} = DriveDocs.call(:info, cap)
      assert DriveDocs.call(:clients, cap) == {:ok, %{any: true}}
    end

    {:ok, file} = D.upload(c.d, c.s, c.t["Клиенты"], "Последний.docx", "PK")
    {:ok, cap} = DriveDocs.issue(Firm.web(c.maria), file.id, 1)
    DB.run(Repo, "TRUNCATE #{DB.clients_schema!(Repo)}.clients CASCADE")
    assert DriveDocs.call(:clients, cap) == {:ok, %{any: false}}
  end

  test "a person of a client has so many documents open, and an employee more", c do
    documents()
    doc = Firm.tree(c.s, %{"Документы" => %{"План.docx" => "PK"}})["План.docx"]
    pavel = Firm.person(c.client, "pavel", "Павел Лис")
    for who <- [c.olga, pavel], do: :ok = D.grant(c.d, c.s, doc, who.account, :write)
    issue = fn ctx, count -> for _ <- 1..count, do: DriveDocs.issue(ctx, doc, 1) end

    hers = issue.(Firm.ctx("olga"), 20)
    assert Enum.all?(hers, &match?({:ok, _}, &1))
    # Another sign-in of the same person is no way around.
    assert issue.(Firm.ctx("olga"), 1) == [{:error, :busy}]
    # Nobody else has less by that.
    assert [{:ok, _}] = issue.(Firm.ctx("pavel"), 1)
    assert Enum.all?(issue.(Firm.web(c.maria), 21), &match?({:ok, _}, &1))
    # A document that is closed makes room.
    {:ok, cap} = hd(hers)
    {:ok, _} = DriveDocs.call(:release, cap)
    assert [{:ok, _}, {:error, :busy}] = issue.(Firm.ctx("olga"), 2)
  end

  ## Names

  test "a copy beside a file names nobody, and the history names its author", c do
    d = %{c.d | copy_clock: fn -> ~U[2026-12-31 10:00:00Z] end}
    {:ok, file} = D.stat(d, c.s, c.t["счёт.txt"])
    {:ok, _} = D.upload_version(d, c.s, file.id, 1, "два")

    names =
      for {who, author} <- [{c.guest, "Ольга Ким (Ромашка)"}, {c.s, "Мария Петрова"}] do
        {:ok, copy} = put_file(%{c | d: d}, who, {:beside, file}, "моё")
        {:ok, versions} = D.versions(d, c.s, copy.id)

        if who == c.guest,
          do:
            assert(
              %{1 => %{author: ^author}} = DriveEditor.authors(Firm.web(c.maria), copy, versions)
            )

        copy.name
      end

    assert names == [
             "счёт_Клиент_2026-12-31_10-00-00.txt",
             "счёт_Сотрудник_2026-12-31_10-00-00.txt"
           ]
  end

  test "a document tells a client nothing of anybody, and an employee everything", c do
    documents()

    t = Firm.tree(c.s, %{"Документы" => %{"План.docx" => "PK", "Свой.docx" => "PK"}})
    :ok = D.grant(c.d, c.s, t["План.docx"], c.olga.account, :write)

    info = fn ctx, id ->
      {:ok, cap} = DriveDocs.issue(ctx, id, 1)
      {cap, elem(DriveDocs.call(:info, cap), 1)}
    end

    {_, mine} = info.(Firm.web(c.maria), t["План.docx"])
    assert %{label: "Мария Петрова", role: "Сотрудник", external: false, shown: true} = mine
    {cap, hers} = info.(Firm.ctx("olga"), t["План.docx"])
    # By these the people of one client are counted together.
    assert {mine.client, hers.client} == {nil, Firm.ctx("olga").user["client_id"]}
    assert is_integer(hers.client)

    assert %{label: "Ольга Ким (Ромашка)", own: "Ольга Ким", role: "Клиент", external: true} =
             hers

    assert hers.edit
    assert {_, %{shown: false}} = info.(Firm.web(c.maria), t["Свой.docx"])

    # The grant is worth as much as the right behind it.
    assert {:ok, _} = DriveDocs.call(:check, cap)
    {:ok, _} = Firm.admin(["people", c.olga.id, "status"], %{"active" => "0"})
    assert {:error, _} = DriveDocs.call(:check, cap)
  end
end
