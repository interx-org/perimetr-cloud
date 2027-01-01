Code.require_file("support/firm.exs", __DIR__)
Code.require_file("support/waiting.exs", __DIR__)

defmodule PerimetrBase.DriveAccessTest do
  @moduledoc "What an employee sees about clients on the pages of the Drive, on a real database."
  use ExUnit.Case, async: false
  import Plug.Conn
  import PerimetrBase.Pages
  alias PerimetrBase.{Drive, Firm, Locale, Waiting}
  alias PerimetrDrive, as: D

  @moduletag :tmp_dir
  @moduletag :drive_qa
  @moduletag :capture_log
  if System.get_env("BASE_DRIVE_QA") != "1", do: @moduletag(:skip)

  setup %{tmp_dir: dir} do
    schema = Firm.start(dir)
    firm = Firm.staff()
    s = Firm.session(firm.maria)

    t =
      Firm.tree(s, %{
        "Клиенты" => %{
          "Ромашка" => %{
            "Бухгалтерия" => %{"счёт.txt" => "сто"},
            "Логистика" => %{},
            "Договор.txt" => "текст"
          },
          "План.txt" => "тайна"
        }
      })

    Map.merge(firm, %{
      schema: schema,
      dir: dir,
      s: s,
      t: t,
      d: Drive.handle(),
      page: enter("maria")
    })
  end

  defp clients(c) do
    client = Firm.client("Ромашка", c.office)
    olga = Firm.person(client, "olga", "Ольга Ким", "Бухгалтер")
    pavel = Firm.person(client, "pavel", "Павел Лис")
    Map.merge(c, %{client: client, olga: olga, pavel: pavel})
  end

  defp grant(c, node, person, level \\ :read),
    do: :ok = D.grant(c.d, c.s, c.t[node], person.account, level)

  defp seen(path, c), do: path |> text(c.page) |> String.replace(~r/\s+/, " ")

  test "without clients the pages have nothing new", c do
    for path <- [
          "/drive",
          "/drive?folder=" <> c.t["Ромашка"],
          "/drive/history?id=" <> c.t["План.txt"],
          "/drive/bin"
        ],
        page = get(path, c.page).resp_body,
        word <- ~w(/drive/clients /drive/access /drive/move /drive/person клиентов),
        do: refute(page =~ word)

    for path <- [
          "access?id=" <> c.t["Ромашка"],
          "clients",
          "person?id=1000000000",
          "move?id=" <> c.t["План.txt"]
        ],
        do: assert(get("/drive/" <> path, c.page).status == 404, path)

    # Clients of another office are nothing to them either.
    Firm.person(Firm.client("Лютик", c.elsewhere), "vera", "Вера Мак")
    refute get("/drive", c.page).resp_body =~ "/drive/clients"
    assert get("/drive/clients", c.page).status == 404
  end

  test "the owner of a folder sees who can open it and why, gives, changes and takes back", c do
    c = clients(c)
    folder = c.t["Бухгалтерия"]
    path = "/drive/access?id=" <> folder
    assert get("/drive?folder=" <> folder, c.page).resp_body =~ ~s(href="#{path}")
    page = seen(path, c)
    assert page =~ "Никто из клиентов этого не видит"
    # Whose people they are is there before anything is given.
    assert page =~ "Ромашка: Ольга Ким · Бухгалтер"
    assert page =~ "не из вашей компании"

    share = &Map.merge(%{"id" => &1, "target" => c.olga.account, "role" => "read"}, &2)
    {^path, page} = saved(c.page, "/drive/share", share.(folder, %{}))
    assert plain(page) =~ "Видят: 1" and plain(page) =~ "Ольга Ким (Ромашка)"
    assert plain(page) =~ "право выдано здесь: Может читать"
    # More rights are not the brightest button, and taking back is not hidden.
    assert page.resp_body =~ ~r/<button class="quiet">Изменить на «Может править»<\/button>/
    assert page.resp_body =~ ~r/<button class="secondary"[^>]*>Забрать<\/button>/

    # A right from above counts too, and the stronger one wins.
    {_, _} = saved(c.page, "/drive/share", share.(c.t["Ромашка"], %{"role" => "write"}))
    page = seen(path, c)

    assert page =~
             "Может править · право от папки «Ромашка»: Может править · право выдано здесь: Может читать"

    file = seen("/drive/access?id=" <> c.t["счёт.txt"], c)
    assert file =~ "право от папки «Бухгалтерия»: Может читать"
    # Above they see only the names on the way.
    top = seen("/drive/access?id=" <> c.t["Клиенты"], c)
    assert top =~ "Видят: 0" and top =~ "видно только название"

    {_, _} = saved(c.page, "/drive/unshare", share.(c.t["Ромашка"], %{}))
    assert {:ok, {_, :read}} = D.rights(c.d, Firm.outside(c.olga), folder)
    {_, _} = saved(c.page, "/drive/share", share.(folder, %{"role" => "write"}))
    assert {:ok, {_, :write}} = D.rights(c.d, Firm.outside(c.olga), folder)

    # Whoever cannot sign in now is still in the list, but gets nothing new.
    {:ok, _} = Firm.admin(["people", c.olga.id, "status"], %{"active" => "0"})
    page = seen(path, c)
    assert page =~ "Ольга Ким (Ромашка)" and page =~ "вход отключён"
    refute page =~ "Ромашка: Ольга Ким"
  end

  test "nobody but the owner of the folder has this page, and a colleague is no client", c do
    c = clients(c)
    :ok = D.grant(c.d, c.s, c.t["Клиенты"], c.ivan.account, :write)
    ivan = enter("ivan")
    folder = get("/drive?folder=" <> c.t["Бухгалтерия"], ivan)
    refute folder.resp_body =~ "/drive/access"
    assert get("/drive/access?id=" <> c.t["Бухгалтерия"], ivan).status == 403
    give = %{"id" => c.t["Бухгалтерия"], "target" => c.olga.account, "role" => "read"}
    assert post(ivan, "/drive/share", give).status == 403

    for bad <- [
          %{"target" => c.ivan.account},
          %{"role" => "owner"},
          %{"target" => "x"},
          %{"id" => "x"}
        ],
        do: assert(post(c.page, "/drive/share", Map.merge(give, bad)).status in [404, 422])

    # And the other way round: a colleague cannot be put out by this form.
    out = %{"id" => c.t["Клиенты"], "target" => c.ivan.account}
    assert post(c.page, "/drive/unshare", out).status == 422
  end

  test "a person has a page with all that is open to them in the own folders", c do
    c = clients(c)
    grant(c, "Бухгалтерия", c.olga, :write)
    grant(c, "Договор.txt", c.olga)
    ivan = Firm.session(c.ivan)
    other = Firm.tree(ivan, %{"Иваново" => %{"план.txt" => "x"}})
    :ok = D.grant(c.d, ivan, other["план.txt"], c.olga.account, :read)
    {:ok, _} = D.trash(c.d, c.s, c.t["Договор.txt"], 1)

    assert get("/drive", c.page).resp_body =~ ~s(<a href="/drive/clients">)
    list = get("/drive/clients", c.page).resp_body
    path = "/drive/person?id=" <> c.olga.account
    assert list =~ "Ромашка" and list =~ ~s(href="#{path}")
    page = seen(path, c)
    assert page =~ "Ольга Ким" and page =~ "Клиент «Ромашка», не из вашей компании"
    assert page =~ "Открыто в ваших папках: 2"
    assert page =~ "Клиенты / Ромашка / Бухгалтерия Может править"
    assert page =~ "Клиенты / Ромашка / Договор.txt Может читать · в корзине"
    refute page =~ "Иваново"

    {^path, page} =
      saved(c.page, "/drive/unshare", %{
        "id" => c.t["Договор.txt"],
        "target" => c.olga.account,
        "back" => "person"
      })

    assert plain(page) =~ "Открыто в ваших папках: 1"

    for id <- [c.ivan.account, "x", "9"],
        do: assert(get("/drive/person?id=" <> id, c.page).status == 404)
  end

  test "names of employees in old copies are shown before the folder is opened", c do
    c = clients(c)
    folder = c.t["Бухгалтерия"]
    refute seen("/drive/access?id=" <> folder, c) =~ "имена сотрудников"

    for name <- [
          "План_Мария Петрова_2026-12-30_10-00-00.txt",
          "Смета_Сотрудник_2026-12-30_10-00-00.txt",
          "Offer_Client_2026-12-30_10-00-00.txt"
        ],
        do: {:ok, _} = D.upload(c.d, c.s, folder, name, "x")

    for id <- [folder, c.t["Клиенты"]] do
      page = seen("/drive/access?id=" <> id, c)
      assert page =~ "имена сотрудников" and page =~ "План_Мария Петрова_2026"
      refute page =~ "Смета_"
      refute page =~ "Offer_"
    end
  end

  ## Before something is seen

  test "a move asks first when a client will see it, and names them", c do
    c = clients(c)
    grant(c, "Бухгалтерия", c.olga)
    grant(c, "Ромашка", c.pavel)
    file = c.t["План.txt"]
    start = "/drive/move?id=" <> file
    assert get("/drive/history?id=" <> file, c.page).resp_body =~ ~s(href="#{start}")

    # From folder to folder, to the place.
    page = get(start, c.page).resp_body
    assert page =~ "to=" <> c.t["Ромашка"]
    refute page =~ "Переместить сюда</button>"
    page = get(start <> "&to=" <> c.t["Ромашка"], c.page)
    assert page.resp_body =~ "to=" <> c.t["Бухгалтерия"]
    assert page.resp_body =~ "Переместить сюда</button>"

    to = %{"id" => file, "to" => c.t["Бухгалтерия"]}
    asked = post(c.page, "/drive/move", to)
    assert asked.status == 200
    text = plain(asked)
    assert text =~ "После переноса это увидят люди клиентов"
    # It says what is moved.
    assert asked.resp_body =~ ~r/<h1>Переместить · <bdi>[^<]+<\/bdi><\/h1>/

    assert text =~ "Ольга Ким (Ромашка)" and text =~ "Павел Лис (Ромашка)" and
             text =~ "Может читать"

    # Nothing has happened yet.
    assert {:ok, %{parent_id: parent}} = D.stat(c.d, c.s, file)
    assert parent == c.t["Клиенты"]

    [_, told] = Regex.run(~r/name="told" value="([^"]+)"/, asked.resp_body)

    # Somebody more by now: they are shown first.
    vera = Firm.person(Firm.client("Василёк", c.office), "vera", "Вера Мак")
    grant(c, "Бухгалтерия", vera)
    again = post(c.page, "/drive/move", Map.put(to, "told", told))
    assert again.status == 200 and plain(again) =~ "Вера Мак (Василёк)"
    assert {:ok, %{parent_id: ^parent}} = D.stat(c.d, c.s, file)

    [_, told] = Regex.run(~r/name="told" value="([^"]+)"/, again.resp_body)
    {url, _} = saved(c.page, "/drive/move", Map.put(to, "told", told))
    assert url == "/drive?folder=" <> c.t["Бухгалтерия"]
    assert {:ok, _} = D.stat(c.d, Firm.outside(vera), file)
  end

  test "a move that shows nothing new is done at once, one that raises a right is told", c do
    c = clients(c)
    grant(c, "Ромашка", c.olga)
    grant(c, "Логистика", c.olga, :write)
    {_, _} = saved(c.page, "/drive/move", %{"id" => c.t["счёт.txt"], "to" => c.t["Клиенты"]})
    assert {:error, :not_found} = D.stat(c.d, Firm.outside(c.olga), c.t["счёт.txt"])

    asked = post(c.page, "/drive/move", %{"id" => c.t["Договор.txt"], "to" => c.t["Логистика"]})
    assert plain(asked) =~ "Раньше могли только читать, теперь смогут править"
    [_, told] = Regex.run(~r/name="told" value="([^"]+)"/, asked.resp_body)
    # It is no way for a client to see more than was said.
    lie = String.replace(told, "write", "read")
    to = %{"id" => c.t["Договор.txt"], "to" => c.t["Логистика"]}
    assert post(c.page, "/drive/move", Map.put(to, "told", lie)).status == 200
    {_, _} = saved(c.page, "/drive/move", Map.put(to, "told", told))
    assert {:ok, {_, :write}} = D.rights(c.d, Firm.outside(c.olga), c.t["Договор.txt"])
  end

  test "a move does not replace anything, and goes only where it can", c do
    c = clients(c)
    {:ok, twin} = D.upload(c.d, c.s, c.t["Логистика"], "План.txt", "другой")
    answer = post(c.page, "/drive/move", %{"id" => c.t["План.txt"], "to" => c.t["Логистика"]})
    assert answer.status == 409 and plain(answer) =~ "Это имя уже занято"
    assert {:ok, %{version: 1}} = D.stat(c.d, c.s, twin.id)

    other = Firm.tree(c.s, %{"Другая" => %{}})["Другая"]

    for {id, to} <- [
          {c.t["План.txt"], other},
          {c.t["План.txt"], "x"},
          {c.t["Клиенты"], c.t["Ромашка"]},
          {c.t["Ромашка"], c.t["Логистика"]}
        ] do
      assert post(c.page, "/drive/move", %{"id" => id, "to" => to}).status in [403, 404, 409, 422]
      assert get("/drive/move?id=#{id}&to=#{to}", c.page).status in [200, 403, 404, 422]
    end

    # A whole folder moves with what is in it.
    {_, _} = saved(c.page, "/drive/move", %{"id" => c.t["Бухгалтерия"], "to" => c.t["Логистика"]})
    assert {:ok, %{parent_id: _}} = D.stat(c.d, c.s, c.t["счёт.txt"])
  end

  test "what comes back from the bin is announced to those who will see it", c do
    c = clients(c)
    grant(c, "Ромашка", c.olga)
    {:ok, _} = D.trash(c.d, c.s, c.t["Договор.txt"], 1)
    {:ok, _} = D.trash(c.d, c.s, c.t["План.txt"], 1)
    id = %{"id" => c.t["Договор.txt"], "name" => "Договор.txt"}
    assert get("/drive/bin", c.page).resp_body =~ ~s(name="name" value="Договор.txt")

    asked = post(c.page, "/drive/undelete", id)
    assert asked.resp_body =~ ~r/<h1>[^<]+ · <bdi>Договор.txt<\/bdi><\/h1>/
    assert asked.status == 200
    assert plain(asked) =~ "После возврата из корзины это увидят люди клиентов"
    assert plain(asked) =~ "Ольга Ким (Ромашка)"
    assert {:error, :not_found} = D.stat(c.d, c.s, c.t["Договор.txt"])
    [_, told] = Regex.run(~r/name="told" value="([^"]+)"/, asked.resp_body)
    {_, _} = saved(c.page, "/drive/undelete", Map.put(id, "told", told))
    assert {:ok, _} = D.stat(c.d, Firm.outside(c.olga), c.t["Договор.txt"])

    # Nobody from outside sees the other one.
    {_, _} = saved(c.page, "/drive/undelete", %{"id" => c.t["План.txt"]})
  end

  test "who gets a right between the question and the return is asked about first", c do
    c = clients(c)
    {:ok, _} = D.trash(c.d, c.s, c.t["Договор.txt"], 1)
    {:ok, above} = D.stat(c.d, c.s, c.t["Ромашка"])
    me = self()

    # Reading goes on beside this transaction, so the page finds nobody. The return waits for
    # it, and then somebody has a right.
    grant =
      Task.async(fn ->
        c.d.store.transaction(c.d.repo, fn tx ->
          p = %{workspace_id: Drive.workspace(c.schema, c.office)}
          :ok = c.d.store.lock_shared(tx, p.workspace_id)
          send(me, :held)
          receive do: (:go -> :ok)
          :ok = c.d.store.put(tx, p, above, c.olga.account, {:grant, :read})
          {:ok, nil}
        end)
      end)

    assert_receive :held, 5_000
    id = %{"id" => c.t["Договор.txt"], "name" => "Договор.txt"}
    back = Task.async(fn -> post(c.page, "/drive/undelete", id) end)

    Firm.eventually(fn ->
      Firm.rows("SELECT 1 FROM pg_locks WHERE locktype='advisory' AND NOT granted") != []
    end)

    send(grant.pid, :go)
    assert {:ok, _} = Task.await(grant)
    asked = Task.await(back)
    assert asked.status == 200 and plain(asked) =~ "Ольга Ким (Ромашка)"
    assert {:error, :not_found} = D.stat(c.d, c.s, c.t["Договор.txt"])
  end

  ## What a client has done

  test "a file says what a client has done to it last, and the history names them", c do
    c = clients(c)
    grant(c, "Бухгалтерия", c.olga, :write)
    olga = Firm.outside(c.olga)
    {:ok, _} = D.upload_version(c.d, olga, c.t["счёт.txt"], 1, "двести")
    {:ok, new} = D.upload(c.d, olga, c.t["Бухгалтерия"], "новый.txt", "x")
    {:ok, _} = D.upload_version(c.d, c.s, new.id, 1, "y")

    page = seen("/drive?folder=" <> c.t["Бухгалтерия"], c)
    assert page =~ ~r/Изменено клиентом: Ольга Ким \(Ромашка\), 20\d\d-\d\d-\d\d \d\d:\d\d UTC/
    assert page =~ "Загружено клиентом: Ольга Ким (Ромашка)"

    history = seen("/drive/history?id=" <> c.t["счёт.txt"], c)
    assert history =~ ~r/Ольга Ким \(Ромашка\) · 20\d\d-\d\d-\d\d \d\d:\d\d UTC/
    refute seen("/drive?folder=" <> c.t["Ромашка"], c) =~ "клиентом"
  end

  test "work of a client that is in no file is shown, and goes beside it as a copy", c do
    c = clients(c)
    state = Waiting.start(c.dir)

    {:ok, file} =
      D.upload(c.d, c.s, c.t["Бухгалтерия"], "Смета.docx", PerimetrCloud.OfficeFixtures.docx("a"))

    grant(c, "Бухгалтерия", c.olga, :write)
    path = Waiting.put(state, file, [c.olga.account], [c.client], "правка клиента")

    for page <- ["/drive", "/drive/history?id=" <> file.id] do
      text = seen(page, c)
      assert text =~ "Правки клиентов, которые не вошли в файл"
      assert text =~ "Смета.docx" and text =~ "Ольга Ким (Ромашка)"
      refute text =~ "права править у автора больше нет"
    end

    # In the bin it waits as well: the owner learns that, but has to restore the file first.
    {:ok, _} = D.trash(c.d, c.s, file.id, 1)
    page = get("/drive", c.page)
    assert plain(page) =~ "Смета.docx" and plain(page) =~ "Файл в корзине. Верните его"
    refute page.resp_body =~ ~s(name="record")
    refute plain(get("/drive", enter("ivan"))) =~ "Смета.docx"
    {:ok, _} = D.undelete(c.d, c.s, file.id)

    :ok = D.revoke(c.d, c.s, c.t["Бухгалтерия"], c.olga.account)
    page = get("/drive", c.page)
    assert plain(page) =~ "права править у автора больше нет"
    [_, record] = Regex.run(~r/name="record" value="([^"]+)"/, page.resp_body)

    # A colleague who may write there neither sees it nor can do it.
    :ok = D.grant(c.d, c.s, c.t["Клиенты"], c.ivan.account, :write)
    ivan = enter("ivan")
    refute plain(get("/drive", ivan)) =~ "не вошли в файл"
    assert post(ivan, "/drive/keep", %{"record" => record}).status == 404

    for odd <- ["x", "../x", record <> "0"],
        do: assert(post(c.page, "/drive/keep", %{"record" => odd}).status == 404)

    assert File.exists?(path)

    # As long as the document is open, it puts its work into the file itself.
    Waiting.hold(file.id, [path])
    refute plain(get("/drive", c.page)) =~ "не вошли в файл"
    answer = post(c.page, "/drive/keep", %{"record" => record})
    assert answer.status == 409
    assert plain(answer) =~ "Ольга Ким"
    assert File.exists?(path)
    {:ok, nodes} = D.list(c.d, c.s, c.t["Бухгалтерия"])
    assert Enum.sort(for n <- nodes, do: n.name) == ["Смета.docx", "счёт.txt"]
    Waiting.let_go()

    {url, _} = saved(c.page, "/drive/keep", %{"record" => record})
    assert url == "/drive?folder=" <> c.t["Бухгалтерия"]
    refute File.exists?(path)
    refute plain(get("/drive", c.page)) =~ "не вошли в файл"
    {:ok, nodes} = D.list(c.d, c.s, c.t["Бухгалтерия"])
    assert [copy] = for(n <- nodes, n.name =~ ~r/\AСмета_Клиент_20.*\.docx\z/, do: n)
    {:ok, %{bytes: bytes}} = D.download(c.d, c.s, copy.id)
    assert bytes == PerimetrCloud.OfficeFixtures.docx("правка клиента")
    assert {:ok, %{version: 1}} = D.stat(c.d, c.s, file.id)
    # Whose work it is stays known.
    assert seen("/drive/history?id=" <> copy.id, c) =~ "Ольга Ким (Ромашка)"
    # Once more is nothing.
    assert post(c.page, "/drive/keep", %{"record" => record}).status == 404
  end

  test "names of people and companies are text, whatever they look like", c do
    client = Firm.client("<i>Ромашка</i>", c.office)
    olga = Firm.person(client, "olga", "Ольга <b>Ким</b>", "<u>Бухгалтер</u>")
    grant(c, "Бухгалтерия", olga, :write)
    {:ok, _} = D.upload_version(c.d, Firm.outside(olga), c.t["счёт.txt"], 1, "двести")
    {:ok, new} = D.upload(c.d, Firm.outside(olga), c.t["Бухгалтерия"], "Новый.docx", "x")
    state = Waiting.start(c.dir)
    Waiting.put(state, new, [olga.account], [client], "правка")
    {:ok, _} = D.trash(c.d, c.s, c.t["счёт.txt"], 2)
    books = c.t["Бухгалтерия"]

    asked = [
      get("/drive/access?id=" <> books, c.page),
      get("/drive/access?id=" <> c.t["Ромашка"], c.page),
      get("/drive/clients", c.page),
      get("/drive/person?id=" <> olga.account, c.page),
      get("/drive?folder=" <> books, c.page),
      get("/drive/history?id=" <> new.id, c.page),
      get("/drive", c.page),
      # The questions before a move and the way back from the bin.
      post(c.page, "/drive/move", %{"id" => c.t["Договор.txt"], "to" => books}),
      post(c.page, "/drive/undelete", %{"id" => c.t["счёт.txt"]})
    ]

    admin = enter("root")
    pages = ["/clients", "/clients/#{client}", "/clients/journal"]

    shown =
      for {answer, n} <- Enum.with_index(asked ++ Enum.map(pages, &get(&1, admin))) do
        for tag <- ~w(b i u), do: assert({n, answer.resp_body =~ "<#{tag}>"} == {n, false})
        answer.resp_body =~ "&lt;"
      end

    assert shown == List.duplicate(true, 12)
  end

  test "a change of the language stays on the page", c do
    c = clients(c)
    grant(c, "Ромашка", c.olga)
    id = c.t["Ромашка"]

    for path <- [
          "/drive/access?id=" <> id,
          "/drive/clients",
          "/drive/person?id=" <> c.olga.account,
          "/drive/move?id=#{c.t["Договор.txt"]}&to=#{id}"
        ] do
      [plain, query] = String.split(path <> "?", "?") |> Enum.take(2)
      assert Locale.destination(plain, URI.decode_query(query)) == path

      for {lang, _} <- Locale.languages(), lang != "ru" do
        answer = post(c.page, "/language", %{"locale" => lang, "return_to" => path})
        assert get_resp_header(answer, "location") == [path]
        page = path |> get(answer) |> plain()

        rest =
          String.replace(
            page,
            ~r/Ромашка|Клиенты|Офис|ОФИС|Русский|Ольга Ким|Павел Лис|Бухгалтер(ия)?|Логистика|Договор|Василёк/,
            ""
          )

        refute rest =~ ~r/\p{Cyrillic}/u, "#{lang} #{path}"
      end
    end
  end
end
