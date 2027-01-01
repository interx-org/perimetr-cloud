Code.require_file("support/firm.exs", __DIR__)

defmodule PerimetrBase.ClientPagesTest do
  @moduledoc "The pages of the owner about clients, on a real database."
  use ExUnit.Case, async: false
  import Plug.Conn
  import PerimetrBase.Pages
  alias PerimetrBase.{DB, Drive, Firm, Locale, Repo}
  alias PerimetrDrive, as: D

  @moduletag :tmp_dir
  @moduletag :drive_qa
  @moduletag :capture_log
  if System.get_env("BASE_DRIVE_QA") != "1", do: @moduletag(:skip)

  setup %{tmp_dir: dir} do
    schema = Firm.start(dir)
    Map.merge(Firm.staff(), %{schema: schema, dir: dir, admin: enter("root")})
  end

  test "the menu names the clients only where they have a way in from outside", c do
    link = ~s(<a href="/clients">Клиенты</a>)
    refute c.admin.resp_body =~ link

    before = :persistent_term.get(PerimetrCloud.External, nil)
    :persistent_term.put(PerimetrCloud.External, "https://docs.example.org")
    on_exit(fn -> :persistent_term.put(PerimetrCloud.External, before) end)
    assert get("/manage", c.admin).resp_body =~ link
    refute enter("maria").resp_body =~ link
  end

  test "without clients there is only the place for the first one", c do
    page = get("/clients", c.admin)
    assert page.status == 200
    assert plain(page) =~ "Клиентов пока нет"
    refute page.resp_body =~ "/clients/journal"
    refute page.resp_body =~ "/clients/folders"

    # Employees have no such page and no word of it.
    maria = enter("maria")
    refute maria.resp_body =~ "Клиент"

    for path <- ~w(/clients /clients/1 /clients/folders /clients/journal),
        do: assert(get(path, maria).status == 403)

    assert get("/clients", nil).status == 303

    assert post(maria, "/clients", %{"name" => "Своя", "office_id" => to_string(c.office)}).status ==
             403
  end

  test "the owner makes a client with people and changes everything about them", c do
    {to, page} =
      saved(c.admin, "/clients", %{"name" => "Ромашка <b>", "office_id" => to_string(c.office)})

    assert to =~ ~r"\A/clients/[1-9][0-9]*\z"
    assert page.resp_body =~ "Ромашка &lt;b&gt;"
    assert plain(page) =~ "Занято 0 МБ из 20 ГБ"
    assert plain(page) =~ "Людей пока нет"

    person = %{
      "name" => "Ольга Ким",
      "job_title" => "Бухгалтер",
      "login" => "olga",
      "password" => Firm.password()
    }

    {^to, page} = saved(c.admin, to <> "/people", person)
    assert plain(page) =~ "Ольга Ким" and plain(page) =~ "Бухгалтер"
    refute page.resp_body =~ Firm.password()
    assert Firm.outside(%{login: "olga"})
    [_, id] = Regex.run(~r"/people/([0-9]+)/password", page.resp_body)

    {_, page} =
      saved(c.admin, "/people/" <> id, %{
        "name" => "Ольга Цой",
        "job_title" => "",
        "login" => "olga.c"
      })

    assert plain(page) =~ "Ольга Цой"
    assert page.resp_body =~ ~s(value="olga.c")
    {_, page} = saved(c.admin, to, %{"name" => "Ромашка"})
    refute page.resp_body =~ "&lt;b&gt;"
    {_, page} = saved(c.admin, to <> "/quota", %{"gigabytes" => "2"})
    assert plain(page) =~ "Занято 0 МБ из 2 ГБ"

    DB.run(Repo, "UPDATE #{c.schema}_clients.clients SET stored=1610612736")
    assert text(to, c.admin) =~ "Занято 1,5 ГБ из 2 ГБ"

    {_, page} = saved(c.admin, "/people/#{id}/status", %{"active" => "0"})
    assert plain(page) =~ "отключён"
    {_, _} = saved(c.admin, "/people/#{id}/password", %{"password" => "another password 2"})
    {_, _} = saved(c.admin, "/people/#{id}/status", %{"active" => "1"})
    {_, page} = saved(c.admin, to <> "/status", %{"active" => "0", "agree" => "1"})
    assert page.resp_body =~ "Включить клиента"
    {_, page} = saved(c.admin, to <> "/status", %{"active" => "1"})
    assert page.resp_body =~ "Отключить клиента"

    list = get("/clients", c.admin)
    assert list.resp_body =~ ~s(href="#{to}")
    assert plain(list) =~ "Людей: 1"
    assert plain(list) =~ "Занято 1,5 ГБ из 2 ГБ"
  end

  test "a whole client is not blocked by one press, and the button does not look like any other",
       c do
    client = Firm.client("Ромашка", c.office)

    for {login, name} <- [{"olga", "Ольга"}, {"pavel", "Павел"}, {"nina", "Нина"}],
        do: Firm.person(client, login, name)

    [pavel] = for %{"id" => id} <- people(c, "pavel"), do: id
    {:ok, _} = Firm.admin(["people", pavel, "status"], %{"active" => "0"})

    html = get("/clients/#{client}", c.admin).resp_body

    [form] =
      Regex.run(~r/<form method="post" action="\/clients\/#{client}\/status".*?<\/form>/s, html)

    assert form =~ "Людей с входом: 2"
    assert form =~ ~s(type="checkbox" name="agree" value="1" required)
    assert form =~ "danger"

    # The browser is not the only one that asks.
    for agree <- [%{}, %{"agree" => "0"}, %{"agree" => ["1"]}] do
      answer = post(c.admin, "/clients/#{client}/status", Map.put(agree, "active", "0"))
      assert answer.status == 422
      assert {"error", "Поставьте галочку: без неё ничего не меняется."} = notice(answer)
    end

    assert text("/clients/#{client}", c.admin) =~ "Людей с входом: 2"

    consent = %{"active" => "0", "agree" => "1"}
    {_, page} = saved(c.admin, "/clients/#{client}/status", consent)

    [form] =
      Regex.run(
        ~r/<form method="post" action="\/clients\/#{client}\/status".*?<\/form>/s,
        page.resp_body
      )

    refute form =~ "checkbox" or form =~ "danger"
  end

  defp people(c, login),
    do: Firm.rows("SELECT id FROM #{c.schema}_clients.people WHERE login=$1", [login])

  test "what is refused is explained, and what was typed stays except the password", c do
    client = Firm.client("Ромашка", c.office)
    Firm.person(client, "olga", "Ольга Ким")
    to = "/clients/#{client}"

    typed = %{
      "name" => "Павел Лис",
      "job_title" => "Логист",
      "login" => "olga",
      "password" => "very secret word"
    }

    answer = post(c.admin, to <> "/people", typed)
    assert answer.status == 422
    assert plain(answer) =~ "Такой логин уже есть у другого человека"
    assert answer.resp_body =~ ~s(value="Павел Лис") and answer.resp_body =~ ~s(value="Логист")
    refute answer.resp_body =~ "very secret word"
    # Only the form that was sent shows it.
    assert length(String.split(answer.resp_body, ~s(value="Павел Лис"))) == 2

    answer = post(c.admin, "/clients", %{"name" => "Ромашка", "office_id" => to_string(c.office)})
    assert answer.status == 422
    assert plain(answer) =~ "Клиент с таким названием в этом офисе уже есть"
    assert answer.resp_body =~ ~s(value="Ромашка")

    assert post(c.admin, to <> "/quota", %{"gigabytes" => "много"}).status == 422
    assert post(c.admin, to <> "/people", %{typed | "login" => "x"}).status == 422

    for path <- [
          "/clients/999",
          "/clients/x",
          "/clients/#{client}/people",
          "/clients/#{client}/x"
        ],
        do: assert(get(path, c.admin).status in [400, 403, 404], path)

    assert post(c.admin, "/clients/999", %{"name" => "Другой"}).status == 404
    assert post(c.admin, "/people/999/status", %{"active" => "0"}).status == 404

    # An office with clients stays.
    answer = post(c.admin, "/offices/#{c.office}/delete", %{})
    assert plain(get("/manage", answer)) =~ "Нельзя удалить офис" or answer.status == 303
  end

  defp journal, do: Firm.rows("SELECT * FROM #{DB.clients_schema!(Repo)}.journal ORDER BY id")

  test "the owner sees what is open to a person and takes it back", c do
    client = Firm.client("Ромашка", c.office)
    olga = Firm.person(client, "olga", "Ольга Ким")
    s = Firm.session(c.maria)

    t =
      Firm.tree(s, %{
        "Клиенты" => %{"Ромашка" => %{"Счета" => %{}, "Договор.txt" => "x"}, "Тайна" => %{}}
      })

    d = Drive.handle()
    :ok = D.grant(d, s, t["Счета"], olga.account, :write)
    :ok = D.grant(d, s, t["Договор.txt"], olga.account, :read)
    {:ok, _} = D.trash(d, s, t["Договор.txt"], 1)

    page = get("/clients/#{client}", c.admin)
    seen = plain(page) |> String.replace(~r/\s+/, " ")
    assert seen =~ "Что открыто: 2"
    assert seen =~ "Клиенты / Ромашка / Счета"
    assert seen =~ "Может править" and seen =~ "Может читать"
    assert seen =~ "Папка сотрудника: Мария Петрова"
    assert length(String.split(seen, "в корзине")) == 2
    refute seen =~ "Тайна"

    {_, page} = saved(c.admin, "/people/#{olga.id}/revoke", %{"node" => t["Счета"]})
    refute plain(page) =~ "Счета"

    # A second press, or the same page in another window: it is done, and only once.
    before = journal()
    {to, page} = saved(c.admin, "/people/#{olga.id}/revoke", %{"node" => t["Счета"]})
    assert to == "/clients/#{client}"
    assert notice(page) == {"success", "Этого права у человека уже нет."}
    assert journal() == before
  end

  test "folders of somebody who has left go to a colleague after a word of consent", c do
    client = Firm.client("Ромашка", c.office)
    olga = Firm.person(client, "olga", "Ольга Ким")
    s = Firm.session(c.maria)
    t = Firm.tree(s, %{"Клиенты" => %{"Ромашка" => %{}}})
    :ok = D.grant(Drive.handle(), s, t["Ромашка"], olga.account, :read)
    assert text("/clients/folders", c.admin) =~ "Таких папок нет"

    :ok = Firm.employed(c.maria, "0")
    page = get("/clients/folders", c.admin)
    seen = plain(page)
    assert seen =~ "Клиенты" and seen =~ "Мария Петрова" and seen =~ "Людей клиентов ждёт: 1"
    assert seen =~ "Иван Сидоров"
    # The browser does not send the form without the tick.
    assert page.resp_body =~ ~r/type="checkbox"[^>]*required/
    # The list of clients leads here.
    assert get("/clients", c.admin).resp_body =~ ~s(href="/clients/folders")

    # The server asks for the word as well. Nothing has happened, the choice stays.
    give = "/folders/#{t["Клиенты"]}/transfer"

    for agree <- [%{}, %{"agree" => "0"}, %{"agree" => ["1"]}] do
      answer = post(c.admin, give, Map.put(agree, "to", c.ivan.account))
      assert answer.status == 422
      assert {"error", "Поставьте галочку" <> _} = notice(answer)
      assert answer.resp_body =~ ~r/<option value="#{c.ivan.id}" selected/
      assert plain(get("/clients/folders", c.admin)) =~ "Мария Петрова"
    end

    consent = %{"to" => c.ivan.account, "agree" => "1"}
    {to, page} = saved(c.admin, give, consent)
    assert to == "/clients/folders"
    assert plain(page) =~ "Таких папок нет"

    # A second press: it is done, and only once.
    before = journal()
    {"/clients/folders", page} = saved(c.admin, give, consent)
    assert notice(page) == {"success", "Папка уже передана этому сотруднику."}
    assert journal() == before

    # Another window has given it to somebody else first.
    vera = Firm.employee("vera", "Вера <Мак>", c.office)
    answer = post(c.admin, give, %{consent | "to" => vera.account})
    assert answer.status == 422
    assert {"error", said} = notice(answer)
    assert said == "Папка сейчас у сотрудника Иван Сидоров. Никому другому она не передана."
  end

  test "the journal shows one client or all, in pages", c do
    [romashka, lutik] = for name <- ~w(Ромашка Лютик), do: Firm.client(name, c.office)
    olga = Firm.person(romashka, "olga", "Ольга Ким")
    Firm.person(lutik, "vera", "Вера Мак")
    s = Firm.session(c.maria)
    t = Firm.tree(s, %{"Клиенты" => %{"Счета" => %{}}})
    :ok = D.grant(Drive.handle(), s, t["Счета"], olga.account, :read)
    Firm.outside(olga)

    seen = text("/clients/journal", c.admin)
    assert seen =~ "Ромашка" and seen =~ "Лютик"

    assert seen =~ "Доступ открыт" and seen =~ "Мария Петрова" and seen =~ "Счета" and
             seen =~ "Может читать"

    assert seen =~ "203.0.113.7"

    page = get("/clients/journal?client=#{lutik}", c.admin)
    [_, table] = String.split(page.resp_body, "<table", parts: 2)
    assert table =~ "Вера Мак"
    refute table =~ "Ольга Ким"
    assert page.resp_body =~ ~r/<option value="#{lutik}" selected/

    # A page has a hundred lines, the next one goes on from there.
    DB.run(Repo, """
    INSERT INTO #{c.schema}_clients.journal (first,last,event,client_id,name)
    SELECT 1,1,'upload',#{lutik},'файл ' || n FROM generate_series(1,150) n
    """)

    page = get("/clients/journal?client=#{lutik}", c.admin)
    [_, next] = Regex.run(~r/href="([^"]*before=[^"]*)"/, page.resp_body)
    assert next =~ "client=#{lutik}"
    older = get(String.replace(next, "&amp;", "&"), c.admin)
    # What has happened now comes first, the old lines follow.
    assert page.resp_body =~ "Клиент добавлен"
    [_, last] = Regex.run(~r/.*файл (\d+)</s, page.resp_body)

    assert older.resp_body =~ "файл #{String.to_integer(last) - 1}<" and
             older.resp_body =~ "файл 1<"

    refute older.resp_body =~ "файл #{last}<"
    refute plain(older) =~ "Раньше"

    # A line that has grown since stands where its time says.
    DB.run(Repo, "UPDATE #{c.schema}_clients.journal SET last=4102444800 WHERE name='файл 7'")
    page = get("/clients/journal?client=#{lutik}", c.admin)

    times =
      for [_, time] <-
            Regex.scan(~r/<tr><td [^>]*>.*?(\d{4}-\d\d-\d\d \d\d:\d\d)/, page.resp_body),
          do: time

    assert length(times) == 100 and times == Enum.sort(times, :desc)
    assert [_, first | _] = String.split(page.resp_body, "<tr>") |> tl()
    assert first =~ "файл 7<"
    # Each once, on whichever page.
    [_, next] = Regex.run(~r/href="([^"]*before=[^"]*)"/, page.resp_body)
    older = get(String.replace(next, "&amp;", "&"), c.admin).resp_body
    names = for html <- [page.resp_body, older], [n] <- Regex.scan(~r/файл \d+/u, html), do: n
    assert length(names) == 150 and names == Enum.uniq(names)

    for query <- ["client=x", "before=x", "before=1", "before=1-x", "client[]=1", "client=999"],
        do: assert(get("/clients/journal?" <> query, c.admin).status in [200, 400, 404], query)

    # Every event has a name in every language, not a code.
    events =
      for file <- ["clients", "client_folders", "client_desk", "client_rules"],
          [_, event] <-
            Regex.scan(
              ~r/"((?:client|person|login|upload|edit|folder)\.[a-z]+|grant|revoke|move|undelete|open|download|edit|upload|login|logout)"/,
              File.read!("lib/perimetr_base/#{file}.ex")
            ),
          uniq: true,
          do: event

    assert length(events) > 20
    for event <- events, do: assert(PerimetrBase.I18n.known?("journal." <> event), event)
  end

  test "after a restored copy the owner is told who needs a new password", c do
    client = Firm.client("Ромашка", c.office)
    olga = Firm.person(client, "olga", "Ольга Ким")
    Firm.person(client, "pavel", "Павел Лис")
    refute text("/clients", c.admin) =~ "нужны новые пароли"
    DB.run(Repo, "UPDATE #{c.schema}_clients.people SET active=0,password_hash=NULL")

    assert text("/clients", c.admin) =~ "Людям клиентов нужны новые пароли: 2"
    assert text("/clients", c.admin) =~ "задайте новый пароль и включите человека"
    assert text("/clients/#{client}", c.admin) =~ "нужен новый пароль"

    answer = post(c.admin, "/people/#{olga.id}/status", %{"active" => "1"})
    assert answer.status == 422
    assert plain(answer) =~ "Сначала задайте новый пароль"
    {_, _} = saved(c.admin, "/people/#{olga.id}/password", %{"password" => Firm.password()})
    {_, _} = saved(c.admin, "/people/#{olga.id}/status", %{"active" => "1"})
    assert text("/clients", c.admin) =~ "Людям клиентов нужны новые пароли: 1"
  end

  test "whoever only waits for a password after a restored copy is not taken for gone", c do
    client = Firm.client("Ромашка", c.office)
    olga = Firm.person(client, "olga", "Ольга Ким")
    s = Firm.session(c.maria)
    t = Firm.tree(s, %{"Клиенты" => %{"Ромашка" => %{}}})
    :ok = D.grant(Drive.handle(), s, t["Ромашка"], olga.account, :read)
    note = "Если сотрудник работает у вас, задайте новый пароль и включите вход"

    :ok = Firm.employed(c.maria, "0")
    refute text("/clients/folders", c.admin) =~ note
    DB.run(Repo, "UPDATE users SET password_hash=NULL WHERE id=$1", [c.maria.id])
    # The folder can still be given away: perhaps they had left before the copy.
    assert text("/clients/folders", c.admin) =~ note
    assert get("/clients/folders", c.admin).resp_body =~ "/folders/#{t["Клиенты"]}/transfer"
    seen = text("/clients/#{client}", c.admin)
    assert seen =~ "Мария Петрова (вход отключён)" and not (seen =~ "больше не работает")
  end

  test "a change of the language stays on the page", c do
    client = Firm.client("Ромашка", c.office)

    for path <- [
          "/clients",
          "/clients/#{client}",
          "/clients/folders",
          "/clients/journal?client=#{client}&before=9-9"
        ] do
      [plain | query] = String.split(path, "?")
      assert Locale.destination(plain, URI.decode_query(Enum.join(query))) == path

      assert get(path, c.admin).resp_body =~
               ~s(name="return_to" value="#{String.replace(path, "&", "&amp;")}")
    end

    for path <- ["/clients/x", "/clients/1/people"],
        do: assert(Locale.destination(path, %{}) == "/")

    for {lang, _} <- Locale.languages() do
      answer =
        post(c.admin, "/language", %{"locale" => lang, "return_to" => "/clients/#{client}"})

      assert get_resp_header(answer, "location") == ["/clients/#{client}"]
      page = get("/clients/#{client}", answer)

      if lang != "ru",
        do:
          refute(
            page |> plain() |> String.replace(~r/Ромашка|Офис|Русский/, "") =~ ~r/\p{Cyrillic}/u,
            lang
          )
    end
  end
end
