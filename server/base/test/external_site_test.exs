Code.require_file("support/firm.exs", __DIR__)
Code.require_file("support/words.exs", __DIR__)
Code.require_file("support/waiting.exs", __DIR__)

defmodule PerimetrBase.ExternalSiteTest do
  @moduledoc "The pages for people of clients, on a real database."
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn
  alias PerimetrBase.{Accounts, Clients, DB, Drive, Firm, Router}
  alias PerimetrCloud.External.{Attempts, Places, Site}
  alias PerimetrDrive, as: D

  @moduletag :tmp_dir
  @moduletag :drive_qa
  import ExUnit.CaptureLog
  @moduletag :capture_log
  if System.get_env("BASE_DRIVE_QA") != "1", do: @moduletag(:skip)

  @home "http://127.0.0.1:47631"
  @out "https://site.test"

  setup %{tmp_dir: dir} do
    Firm.start(dir)
    start_supervised!({Attempts, []})
    start_supervised!({Places, []})
    firm = Firm.staff()
    client = Firm.client("Ромашка", firm.office)
    olga = Firm.person(client, "olga", "Ольга Ким")
    other = Firm.person(Firm.client("Василёк", firm.office), "vera", "Вера Мак")
    s = Firm.session(firm.maria)

    t =
      Firm.tree(s, %{
        "Клиенты" => %{"Ромашка" => %{"a.docx" => "PK"}, "Закрытое" => %{"тайна.txt" => "x"}}
      })

    d = Drive.handle()
    :ok = D.grant(d, s, t["Ромашка"], olga.account, :write)
    more = %{client: client, olga: olga, vera: other, s: s, t: t, d: d, open: t["Ромашка"]}
    Map.merge(firm, more)
  end

  test "people of clients sign in, employees do not, and every refusal looks the same", ctx do
    assert %{status: 200} = page = out(:get, "/")
    assert page.resp_body =~ "Вход в облако"
    # How long a password must be helps nobody here.
    refute page.resp_body =~ "12 знаков"
    blocked = Firm.person(ctx.client, "pavel", "Павел")
    {:ok, _} = Firm.admin(["people", blocked.id, "status"], %{"active" => "0"})

    refusals =
      for {login, pass} <- [
            {"root", Firm.password()},
            {"maria", Firm.password()},
            {"nobody", Firm.password()},
            {"pavel", Firm.password()},
            {"olga", "a wrong password 1"},
            {"olga", "x"},
            {"<b>", Firm.password()}
          ] do
        answer = enter(login, pass)
        assert get_resp_header(answer, "set-cookie") == []
        {answer.status, plain(answer)}
      end

    assert [{403, _}] = Enum.uniq(refusals)
    assert %{status: 303} = answer = enter(" Olga ", Firm.password())

    assert [browser, session] = get_resp_header(answer, "set-cookie")

    assert session =~
             ~r/\A__Host-PerimetrGuest=[A-Za-z0-9_-]{43}; Secure; HttpOnly; SameSite=Strict; Path=\/\z/

    assert browser =~
             ~r/\A__Host-PerimetrBrowser=[^;]+; Secure; HttpOnly; SameSite=Strict; Path=\/; Max-Age=\d+\z/

    refute browser =~ "olga"

    # And the other way round: nobody from outside comes in where the employees do.
    params = %{"login" => "olga", "password" => Firm.password()}
    assert {:error, _} = DB.transaction(fn db, _ -> Accounts.login(db, params) end)
    [_, sid] = Regex.run(~r/=([^;]+)/, session)
    assert {:error, _} = Drive.web_context(sid)
    basic = "Basic " <> Base.encode64(ctx.open <> ":" <> sid)

    for authorization <- [basic, "Bearer " <> sid] do
      conn = conn("PROPFIND", @home <> "/dav/") |> put_req_header("depth", "1")

      assert (conn |> put_req_header("authorization", authorization) |> Router.call([])).status ==
               401
    end
  end

  test "the time of an answer does not tell who exists", _ do
    # The two take turns and the shortest time counts, so that a busy computer changes little.
    times =
      for n <- 1..4, login <- ~w(olga nobody) do
        {took, %{status: 403}} =
          :timer.tc(fn -> enter(login, "a wrong password 1", nil, {198, 51, 100, n}) end)

        {login, took}
      end

    [known, unknown] =
      for login <- ~w(olga nobody), do: Enum.min(for {^login, took} <- times, do: took)

    assert abs(known - unknown) < max(known, unknown) / 3
  end

  test "a guest sees the open folder and nothing else", ctx do
    guest = guest("olga")
    page = out(:get, "/", guest).resp_body
    assert page =~ "Ольга Ким"
    assert page =~ "Клиенты"
    # The top folder is only passed.
    top = out(:get, "/?folder=" <> ctx.t["Клиенты"], guest).resp_body
    assert top =~ "Ромашка"
    refute top =~ "Загрузить"
    inside = out(:get, "/?folder=" <> ctx.open, guest).resp_body
    assert inside =~ "a.docx" and inside =~ "Загрузить"
    # The name opens a document as it opens a text, and the person sees who they are.
    assert inside =~
             ~r/<form method="post" action="\/open" class="plain">.*?<button><bdi>a\.docx</s

    assert inside =~ ~s(<span class="who"><bdi>Ольга Ким</bdi></span>)

    for text <- [page, top, inside],
        word <- ["Закрытое", "Мария", "Василёк"],
        do: refute(text =~ word)

    missing = out(:get, "/?folder=" <> String.duplicate("0", 32), guest)

    for id <- [ctx.t["Закрытое"], ctx.t["тайна.txt"], ctx.t["a.docx"], "x"] do
      hidden = out(:get, "/?folder=" <> id, guest)
      assert {404, plain(missing)} == {hidden.status, plain(hidden)}
    end

    # Somebody from another client does not even see that this one exists.
    refute out(:get, "/", guest("vera")).resp_body =~ "Клиенты"

    for path <- ~w(/drive /app/list /dav/ /manage /setup /recover /employees/1 /clients),
        do: assert(out(:get, path, guest).status == 404)
  end

  test "what is no request of our pages is refused without a trace of an error", ctx do
    guest = guest("olga")
    odd = ~w(folder[]=1 folder=%00 folder=%ff id[a]=1 folder=../.. id=1&version=x&pin[]=1)

    for query <- odd,
        path <- ["/", "/download"],
        do: assert(out(:get, path <> "?" <> query, guest).status in [200, 400, 404])

    for body <- ["", "%", "login=1", "login[]=a&password[]=b", <<255>>, "login=%ff&password=%00"],
        do: assert(out(:post, "/login", nil, body).status in [400, 403])

    for query <-
          ["", "folder[]=1&name[]=2&size=1", "folder=#{ctx.open}&name=a/b&size=3"] ++
            ["folder=#{ctx.open}&name=a&size=-1", "file[]=1&version=2&size=3", "id[]=1"],
        step <- ["", "/chunk", "/finish", "/cancel"],
        do: assert(out(:post, "/upload#{step}?#{query}", guest).status in [400, 422])

    assert out(:post, "/upload/else", guest).status == 404
    assert out(:post, "/open", guest, "id[]=1").status == 404
  end

  test "files go up in blocks and come back whole, and a cut upload leaves no file", ctx do
    guest = guest("olga")
    data = :crypto.strong_rand_bytes(2_500_000)
    assert {200, id} = upload(guest, ctx.open, "отчёт.html", data)
    answer = download(guest, id)
    assert %{status: 200, resp_body: ^data} = answer
    # Whatever it is, the browser saves it and shows nothing of it at our address.
    assert ["application/octet-stream"] = get_resp_header(answer, "content-type")
    assert ["attachment" <> _] = get_resp_header(answer, "content-disposition")
    assert ["nosniff"] = get_resp_header(answer, "x-content-type-options")

    query = %{"folder" => ctx.open, "name" => "cut.bin", "size" => 2_000_000}
    begun = json(out(:post, "/upload?" <> URI.encode_query(query), guest))
    chunk = URI.encode_query(%{"id" => begun["id"], "offset" => 0})
    block = binary_part(data, 0, 1_048_576)
    assert out(:post, "/upload/chunk?" <> chunk, guest, block).status == 200
    finish = "/upload/finish?" <> URI.encode_query(Map.put(query, "id", begun["id"]))
    assert out(:post, finish, guest).status == 422
    cancel = "/upload/cancel?" <> URI.encode_query(Map.put(query, "id", begun["id"]))
    assert out(:post, cancel, guest).status == 200
    assert out(:post, cancel, guest).status == 422
    refute out(:get, "/?folder=" <> ctx.open, guest).resp_body =~ "cut.bin"

    closed = URI.encode_query(%{query | "folder" => ctx.t["Закрытое"]})
    assert out(:post, "/upload?" <> closed, guest).status == 422

    # A new version of what the person sees, and not of one that has changed since.
    version = %{"file" => id, "version" => 1, "size" => 3}
    begun = json(out(:post, "/upload?" <> URI.encode_query(version), guest))
    chunk = URI.encode_query(%{"id" => begun["id"], "offset" => 0})
    assert out(:post, "/upload/chunk?" <> chunk, guest, "new").status == 200
    finish = "/upload/finish?" <> URI.encode_query(Map.put(version, "id", begun["id"]))
    assert %{"version" => 2} = json(out(:post, finish, guest))
    assert %{status: 422} = again = out(:post, "/upload?" <> URI.encode_query(version), guest)
    assert %{"reason" => "conflict", "taken" => %{"version" => 2}} = json(again)

    # Employees read in the journal what has happened, without the content.
    assert ["upload.version", "download", "upload", "login"] =
             for(%{event: event, actor: %{name: "Ольга Ким"}} <- Firm.journal(), do: event)
  end

  test "a long folder is shown in parts, each file once, also when files come and go", ctx do
    guest = guest("olga")
    names = for n <- 1..120, do: "файл #{n}."

    files =
      for name <- names do
        {:ok, file} = D.upload(ctx.d, ctx.s, ctx.open, name <> "txt", "x")
        file
      end

    pages = fn between ->
      Stream.unfold("/?folder=" <> ctx.open, fn
        nil ->
          nil

        path ->
          text = out(:get, path, guest).resp_body
          between.(text)
          next = Regex.run(~r/<a rel="next" href="([^"]+)"/, text, capture: :all_but_first)
          {text, next && next |> hd() |> String.replace("&amp;", "&")}
      end)
      |> Enum.to_list()
    end

    shown = fn texts, name -> Enum.count(texts, &(&1 =~ name)) end
    assert [_, _, last] = texts = pages.(fn _ -> :ok end)
    assert for(name <- ["a.docx" | names], do: shown.(texts, name)) |> Enum.uniq() == [1]
    refute last =~ ~s(rel="next")

    # In the order in which people look for them, and folders before files.
    {:ok, _} = D.create_folder(ctx.d, ctx.s, ctx.open, "Ящик")

    order = fn texts ->
      Regex.scan(~r/<bdi>(файл \d+|Ящик|a\.docx)/, Enum.join(texts), capture: :all_but_first)
      |> List.flatten()
    end

    assert order.(pages.(fn _ -> :ok end)) == [
             "Ящик",
             "a.docx" | for(n <- 1..120, do: "файл #{n}")
           ]

    texts = pages.(fn _ -> :ok end)
    same = fn texts -> Enum.map(texts, &plain(%{resp_body: &1})) end
    assert same.(pages.(fn _ -> :ok end)) == same.(texts)

    # Somebody works in the folder meanwhile. What stays there is shown once all the same.
    {gone, stay} = Enum.split(files, 30)

    texts =
      pages.(fn text ->
        for file <- gone, text =~ file.name, do: D.trash(ctx.d, ctx.s, file.id, 1)
        {:ok, _} = D.upload(ctx.d, ctx.s, ctx.open, "новый #{System.unique_integer()}", "x")
      end)

    assert for(file <- stay, do: shown.(texts, file.name)) |> Enum.uniq() == [1]

    # Exactly one page has nothing after it. The top has the same link.
    {:ok, folder} = D.create_folder(ctx.d, ctx.s, ctx.open, "Ровно")
    for n <- 1..50, do: {:ok, _} = D.upload(ctx.d, ctx.s, folder.id, "#{n}.txt", "x")
    refute out(:get, "/?folder=" <> folder.id, guest).resp_body =~ ~s(rel="next")
    refute out(:get, "/", guest).resp_body =~ ~s(rel="next")

    for n <- 1..60 do
      {:ok, top} = D.create_folder(ctx.d, ctx.s, nil, "Проект #{n}-")
      {:ok, below} = D.create_folder(ctx.d, ctx.s, top.id, "Для клиента")
      :ok = D.grant(ctx.d, ctx.s, below.id, ctx.olga.account, :read)
    end

    first = out(:get, "/", guest).resp_body
    [next] = Regex.run(~r/<a rel="next" href="([^"]+)"/, first, capture: :all_but_first)
    second = out(:get, next, guest).resp_body
    for n <- 1..60, do: assert(shown.([first, second], "Проект #{n}-") == 1)

    for bad <- ["x", "", "../"],
        do: assert(out(:get, "/?after=" <> bad, guest).status == 404)
  end

  test "a person sees their own work that waits, and nothing of anybody else", ctx do
    state = PerimetrBase.Waiting.start(ctx.tmp_dir)
    pavel = Firm.person(ctx.client, "pavel", "Павел Лис")
    :ok = D.grant(ctx.d, ctx.s, ctx.open, pavel.account, :write)
    {:ok, far} = D.create_folder(ctx.d, ctx.s, ctx.t["Закрытое"], "Василёк")
    :ok = D.grant(ctx.d, ctx.s, far.id, ctx.vera.account, :write)
    [olga, pavel, vera] = for p <- [ctx.olga, pavel, ctx.vera], do: p.account

    {:ok, other} =
      DB.read(fn db, _ -> Clients.person!(db, to_string(ctx.vera.id))["client_id"] end)

    # Who has worked on the file, and where it lies.
    for {name, folder, authors, clients} <- [
          {"Ольгин.docx", ctx.open, [olga], [ctx.client]},
          {"Общий.docx", ctx.open, [pavel, olga], [ctx.client]},
          {"Павлов.docx", ctx.open, [pavel], [ctx.client]},
          {"Сотрудника.docx", ctx.open, [ctx.maria.account], []},
          {"Закрытый.docx", ctx.t["Закрытое"], [olga], [ctx.client]},
          {"Чужой.docx", far.id, [vera], [other]}
        ] do
      {:ok, file} = D.upload(ctx.d, ctx.s, folder, name, PerimetrCloud.OfficeFixtures.docx("a"))
      PerimetrBase.Waiting.put(state, file, authors, clients, name)
    end

    for {login, names} <- [
          {"olga", ["Общий.docx", "Ольгин.docx"]},
          {"pavel", ["Общий.docx", "Павлов.docx"]},
          {"vera", ["Чужой.docx"]}
        ] do
      page = out(:get, "/", guest(login)).resp_body
      assert page =~ "Ваши правки ещё ждут"
      assert {login, page |> names() |> Enum.sort()} == {login, names}
    end

    # Nobody waits for anything, so nothing is said.
    nobody = Firm.person(ctx.client, "nina", "Нина")
    :ok = D.grant(ctx.d, ctx.s, ctx.open, nobody.account, :write)
    refute out(:get, "/", guest("nina")).resp_body =~ "правки"
  end

  defp names(page), do: for([name] <- Regex.scan(~r/[А-я]+\.docx/u, page), do: name)

  test "names of files and folders are text, whatever they look like", ctx do
    guest = guest("olga")
    odd = &"#{&1} &lt;b&gt;R&amp;D&#x27;"
    {:ok, folder} = D.create_folder(ctx.d, ctx.s, ctx.open, odd.("папка"))
    {:ok, inner} = D.create_folder(ctx.d, ctx.s, folder.id, odd.("внутри"))

    files =
      for ending <- ~w(.docx .md .bin) do
        {:ok, file} = D.upload(ctx.d, ctx.s, folder.id, odd.("файл") <> ending, "x")
        file
      end

    state = PerimetrBase.Waiting.start(ctx.tmp_dir)
    PerimetrBase.Waiting.put(state, hd(files), [ctx.olga.account], [ctx.client], "правка")

    # What the browser shows is the name again, sign by sign.
    for {path, name, times} <- [
          {"/?folder=" <> ctx.open, odd.("папка"), 1},
          {"/?folder=" <> folder.id, odd.("папка"), 1},
          {"/?folder=" <> folder.id, odd.("внутри"), 1},
          {"/?folder=" <> folder.id, odd.("файл") <> ".md", 2},
          {"/?folder=" <> folder.id, odd.("файл") <> ".bin", 2},
          {"/?folder=" <> inner.id, odd.("внутри"), 1},
          {"/?folder=" <> inner.id, odd.("папка"), 1},
          {"/view?id=" <> Enum.at(files, 1).id, odd.("файл") <> ".md", 1}
        ] do
      page = out(:get, path, guest).resp_body
      shown = Plug.HTML.html_escape(name)
      assert {path, name, length(String.split(page, shown)) - 1 >= times} == {path, name, true}
      # Nothing of it stands there as it is.
      refute page =~ name
    end

    page = out(:get, "/", guest).resp_body
    assert page =~ Plug.HTML.html_escape(odd.("файл") <> ".docx")
    refute page =~ odd.("файл")
  end

  test "no page speaks of a Drive or a history, in any language", ctx do
    guest = guest("olga")

    png =
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
      )

    [{text, _}, {picture, _}, {other, _}] =
      for {name, data} <- [{"a.md", "x"}, {"b.png", png}, {"c.bin", "x"}] do
        {:ok, %{id: id}} = D.upload(ctx.d, ctx.s, ctx.open, name, data)
        {id, name}
      end

    gone = String.duplicate("0", 32)

    pages = [
      {"/", nil, 200},
      {"/", guest, 200},
      {"/?folder=#{ctx.open}", guest, 200},
      {"/?folder=#{gone}", guest, 404},
      {"/view?id=#{text}", guest, 200},
      {"/view?id=#{picture}", guest, 200},
      {"/view?id=#{other}", guest, 422},
      {"/nothing", guest, 404}
    ]

    for lang <- PerimetrBase.Words.languages(), {path, who, status} <- pages do
      answer = out(:get, path, who, "", [{"accept-language", lang}])
      assert {path, answer.status} == {path, status}
      # Only a page with a password of a network drive shows this warning.
      shown =
        Regex.replace(
          ~r/<(script|style).*?<\/\1>|data-device="[^"]*"|data-history=""/s,
          answer.resp_body,
          ""
        )

      if status == 200, do: assert(shown =~ ~s(<html lang="#{lang}"))
      assert {lang, path, PerimetrBase.Words.inside(shown, lang)} == {lang, path, []}
    end
  end

  test "a cut upload goes on where it stopped, also when only the last answer was lost", ctx do
    guest = guest("olga")
    size = 2_500_000
    data = :crypto.strong_rand_bytes(size)

    ask = fn step, q, body ->
      out(:post, "/upload#{step}?" <> URI.encode_query(q), guest, body)
    end

    query = %{"folder" => ctx.open, "name" => "видео.bin", "size" => size}
    first = json(ask.("", query, ""))
    assert %{"offset" => 0, "digest" => "", "block" => block, "id" => id} = first
    part = &binary_part(data, &1, min(block, size - &1))

    for at <- [0, block],
        do: assert(ask.("/chunk", %{"id" => id, "offset" => at}, part.(at)).status == 200)

    # Another page learns how far it came and can prove that it has the same file.
    digest = Enum.reduce([0, block], "", &:crypto.hash(:sha256, [&2, part.(&1)]))
    told = json(ask.("", query, ""))
    assert %{"id" => ^id, "offset" => at, "digest" => hex} = told
    assert {at, hex} == {2 * block, Base.encode16(digest, case: :lower)}
    # A part that has arrived already is not taken twice.
    assert ask.("/chunk", %{"id" => id, "offset" => block}, part.(block)).status == 422
    assert ask.("/chunk", %{"id" => id, "offset" => at}, part.(at)).status == 200
    finish = Map.put(query, "id", id)
    assert %{"id" => file, "version" => 1} = done = json(ask.("/finish", finish, ""))
    assert done == json(ask.("/finish", finish, ""))
    assert download(guest, file).resp_body == data

    # Whoever begins anew is asked what to do with the name.
    assert %{"reason" => "already_exists", "taken" => taken} = json(ask.("", query, ""))
    assert taken == %{"id" => file, "version" => 1, "kind" => "file", "name" => "видео.bin"}
    version = %{"file" => file, "version" => 1, "size" => 3}
    %{"id" => id} = json(ask.("", version, ""))
    assert ask.("/chunk", %{"id" => id, "offset" => 0}, "new").status == 200
    assert %{"version" => 2} = done = json(ask.("/finish", Map.put(version, "id", id), ""))
    assert done == json(ask.("/finish", Map.put(version, "id", id), ""))
    # The same words with another upload are no answer to it.
    other = String.duplicate("0", 32)
    assert json(ask.("/finish", %{finish | "id" => other}, ""))["reason"] == "already_exists"

    # A folder is in the way, or the name is none.
    {:ok, _} = D.create_folder(ctx.d, ctx.s, ctx.open, "Отчёты")
    folder = json(ask.("", %{query | "name" => "отчёты"}, ""))
    assert %{"taken" => %{"kind" => "folder"}} = folder
    assert %{"reason" => "invalid_name"} = json(ask.("", %{query | "name" => "a:b"}, ""))
  end

  test "only the upload that has made a version is told that it is done", ctx do
    guest = guest("olga")
    pavel = Firm.person(ctx.client, "pavel", "Павел")
    :ok = D.grant(ctx.d, ctx.s, ctx.open, pavel.account, :write)
    his = guest("pavel")
    ask = fn cookie, step, q -> out(:post, "/upload#{step}?" <> URI.encode_query(q), cookie) end

    begin = fn q, data ->
      %{"id" => id} = json(ask.(guest, "", q))
      part = "/upload/chunk?" <> URI.encode_query(%{"id" => id, "offset" => 0})
      assert out(:post, part, guest, data).status == 200
      id
    end

    {:ok, %{id: old}} = D.upload(ctx.d, ctx.s, ctx.open, "старый.bin", "00000")

    for {q, made, reason} <- [
          {%{"folder" => ctx.open, "name" => "база.bin", "size" => 5}, 1, "already_exists"},
          {%{"file" => old, "version" => 1, "size" => 5}, 2, "conflict"}
        ] do
      # Two windows, two files with the same name and size.
      first = begin.(q, "AAAAA")
      second = begin.(Map.put(q, "fresh", "1"), "BBBBB")
      finish = fn cookie, id -> ask.(cookie, "/finish", Map.put(q, "id", id)) end
      assert %{"version" => ^made, "id" => file} = done = json(finish.(guest, second))
      assert json(finish.(guest, second)) == done
      assert %{"reason" => ^reason, "taken" => %{"id" => ^file}} = json(finish.(guest, first))
      # A colleague with the same rights has not sent it either.
      assert json(finish.(his, second))["reason"] == reason
      # It stays true when somebody else has gone on with the file.
      {:ok, _} = D.upload_version(ctx.d, ctx.s, file, made, "после")
      assert json(finish.(guest, second)) == done
    end
  end

  test "bytes that were sent for a place that is taken by now take no space", ctx do
    guest = guest("olga")
    quota(8)
    ask = fn step, q -> out(:post, "/upload#{step}?" <> URI.encode_query(q), guest) end

    sent = fn q ->
      %{"id" => id} = json(ask.("", q))
      part = "/upload/chunk?" <> URI.encode_query(%{"id" => id, "offset" => 0})
      assert out(:post, part, guest, "AAAAA").status == 200
      Map.put(q, "id", id)
    end

    # The name was taken, the file was changed: both are told at the end.
    q = sent.(%{"folder" => ctx.open, "name" => "видео.bin", "size" => 5})
    {:ok, %{id: id}} = D.upload(ctx.d, ctx.s, ctx.open, "видео.bin", "сотрудник")
    assert json(ask.("/finish", q))["reason"] == "already_exists"
    # The answer was lost, and the truth is still the same.
    assert json(ask.("/finish", q))["reason"] == "already_exists"
    assert count_uploads(ctx) == 0
    q = sent.(%{"file" => id, "version" => 1, "size" => 5})
    {:ok, _} = D.upload_version(ctx.d, ctx.s, id, 1, "ещё раз")
    assert json(ask.("/finish", q))["reason"] == "conflict"
    assert count_uploads(ctx) == 0

    # Or the person does not want it any more, also when the file has changed since.
    q = sent.(%{"file" => id, "version" => 2, "size" => 5})
    {:ok, _} = D.upload_version(ctx.d, ctx.s, id, 2, "и ещё")
    assert ask.("/cancel", q).status == 200
    assert count_uploads(ctx) == 0

    # An end that comes too early costs nothing of what was sent.
    q = %{"folder" => ctx.open, "name" => "два.bin", "size" => 7}
    %{"id" => id} = json(ask.("", q))
    assert json(ask.("/finish", Map.put(q, "id", id)))["reason"] == "conflict"
    assert count_uploads(ctx) == 1
  end

  test "a cut upload does not take the space of the next try, others go on", ctx do
    guest = guest("olga")
    quota(4_000_000)
    size = 1_500_000
    half = :binary.copy("x", 1_048_576)
    tail = :binary.copy("x", size - byte_size(half))

    query = fn name -> %{"folder" => ctx.open, "name" => name, "size" => size} end
    ask = fn path, q, body -> out(:post, path <> "?" <> URI.encode_query(q), guest, body) end

    begin = fn q ->
      answer = ask.("/upload", q, "")
      assert {answer.status, json(answer)["error"]} == {200, nil}
      id = json(answer)["id"]
      assert ask.("/upload/chunk", %{"id" => id, "offset" => 0}, half).status == 200
      id
    end

    finish = fn q, id ->
      answer = ask.("/upload/chunk", %{"id" => id, "offset" => 1_048_576}, tail)
      if answer.status == 200, do: ask.("/upload/finish", Map.put(q, "id", id), ""), else: answer
    end

    # Another file at the same time is not touched by the tries.
    other = begin.(query.("другой.bin"))
    anew = &Map.put(query.(&1), "fresh", "1")
    ids = for _ <- 1..5, do: begin.(anew.("видео.bin"))
    # The file was changed before the next try, so its size is another one.
    changed = %{query.("видео.bin") | "size" => size - 7}
    assert ask.("/upload", changed, "").status == 200
    last = begin.(query.("видео.bin"))
    assert count_uploads(ctx) == 2
    for id <- ids, do: assert(finish.(query.("видео.bin"), id).status == 422)
    assert finish.(query.("видео.bin"), last).status == 200
    assert finish.(query.("другой.bin"), other).status == 200

    # A new version of a file works in the same way, and nobody else loses anything by it.
    quota(100_000_000)
    file = json(finish.(query.("отчёт.bin"), begin.(query.("отчёт.bin"))))["id"]
    pavel = Firm.person(ctx.client, "pavel", "Павел")
    :ok = D.grant(ctx.d, ctx.s, ctx.open, pavel.account, :write)
    s = Firm.outside(pavel)
    {:ok, %{id: his}} = D.begin_upload(ctx.d, s, {:version, file, 1}, 1, :fresh)
    {:ok, %{id: hers}} = D.begin_upload(ctx.d, ctx.s, {:version, file, 1}, 1, :fresh)
    version = %{"file" => file, "version" => 1, "size" => size}
    old = begin.(version)
    new = begin.(Map.put(version, "fresh", "1"))
    assert finish.(version, old).status == 422
    assert finish.(version, new).status == 200
    assert {:ok, 1} = D.chunk(ctx.d, s, his, 0, "x")
    assert {:ok, 1} = D.chunk(ctx.d, ctx.s, hers, 0, "x")
  end

  test "what nobody goes on with for an hour takes no space and goes away", ctx do
    guest = guest("olga")
    quota(3_000_000)
    half = :binary.copy("x", 1_048_576)

    begin = fn name ->
      q = URI.encode_query(%{"folder" => ctx.open, "name" => name, "size" => 1_500_000})
      answer = out(:post, "/upload?" <> q, guest)
      if answer.status == 200, do: json(answer)["id"], else: json(answer)["error"]
    end

    part = fn id, at, body ->
      q = URI.encode_query(%{"id" => id, "offset" => at})
      out(:post, "/upload/chunk?" <> q, guest, body).status
    end

    later = fn minutes ->
      DB.run(
        PerimetrBase.Repo,
        "UPDATE perimetr_drive.uploads SET expires=expires - $1 * interval '1 minute'",
        [minutes]
      )
    end

    for name <- ~w(1 2), do: assert(part.(begin.(name), 0, half) == 200)
    assert begin.("3") =~ "Место"
    later.(50)
    # A slow one is alive with every part.
    assert begin.("3") =~ "Место"
    slow = begin.("1")
    assert part.(slow, 1_048_576, "x") == 422
    assert part.(begin.("2"), 0, half) == 422

    DB.run(
      PerimetrBase.Repo,
      "UPDATE perimetr_drive.uploads SET expires=clock_timestamp() + interval '1 hour' WHERE id=$1",
      [slow]
    )

    later.(50)
    assert part.(slow, 1_048_576, "x") == 422
    assert part.(slow, 1_048_576, :binary.copy("x", 451_424)) == 200
    assert third = begin.("3")
    assert part.(third, 0, half) == 200
    later.(61)
    assert count_uploads(ctx) > 0
    # Nobody has to upload anything for that.
    :ok = PerimetrBase.DriveSpace.clean()
    assert count_uploads(ctx) == 0

    # Employees go on with theirs the next day, as before.
    {:ok, %{id: id}} = D.begin_upload(ctx.d, ctx.s, {:new, ctx.open, "big"}, 2_000_000)
    {:ok, _} = D.chunk(ctx.d, ctx.s, id, 0, half)
    later.(23 * 60)
    :ok = PerimetrBase.DriveSpace.clean()
    assert {:ok, %{id: ^id}} = D.begin_upload(ctx.d, ctx.s, {:new, ctx.open, "big"}, 2_000_000)
  end

  test "a download goes on after a break with the version it began with", ctx do
    guest = guest("olga")
    old = :crypto.strong_rand_bytes(300_000)
    {200, id} = upload(guest, ctx.open, "a.bin", old)
    assert %{status: 303} = first = out(:get, "/download?id=" <> id, guest)
    [address] = get_resp_header(first, "location")
    part = out(:get, address, guest, "", [{"range", "bytes=0-99999"}])
    assert part.status == 206
    {:ok, _} = D.upload_version(ctx.d, ctx.s, id, 1, "новая")

    rest = out(:get, address, guest, "", [{"range", "bytes=100000-"}])
    assert part.resp_body <> rest.resp_body == old
    assert get_resp_header(rest, "content-range") == ["bytes 100000-299999/300000"]
    # A new click gets the new one, and so does an old address without its pin.
    assert download(guest, id).resp_body == "новая"
    bare = "/download?" <> URI.encode_query(%{"id" => id, "version" => 1, "pin" => "1.x"})
    assert out(:get, bare, guest).status == 303
    assert out(:get, bare, guest, "", [{"range", "bytes=1-"}]).status == 404
    # The address is worth nothing to anybody else, and nothing without the right.
    assert out(:get, address, guest("vera")).status == 404
    :ok = D.revoke(ctx.d, ctx.s, ctx.open, ctx.olga.account)
    assert out(:get, address, guest).status == 404
  end

  test "a revoked right, a blocked person and a blocked client lose everything at once", ctx do
    guest = guest("olga")
    id = ctx.t["a.docx"]
    assert download(guest, id).status == 200
    :ok = D.revoke(ctx.d, ctx.s, ctx.open, ctx.olga.account)
    assert out(:get, "/download?id=" <> id, guest).status == 404
    assert out(:post, "/open", guest, "id=" <> id).status == 404

    for path <- [["people", ctx.olga.id, "status"], ["clients", ctx.client, "status"]] do
      guest = guest("olga")
      assert out(:get, "/", guest).resp_body =~ "Ольга Ким"
      {:ok, _} = Firm.admin(path, %{"active" => "0", "agree" => "1"})
      assert out(:get, "/", guest).resp_body =~ "Вход в облако"
      assert out(:post, "/upload", guest).status == 403
      assert enter("olga", Firm.password()).status == 403
      {:ok, _} = Firm.admin(path, %{"active" => "1"})
    end
  end

  test "a download that runs is cut, and the browser knows that it is not whole", ctx do
    guest = guest("olga")
    size = 30_000_000
    {200, id} = upload(guest, ctx.open, "big.bin", :binary.copy("x", size))
    [address] = get_resp_header(out(:get, "/download?id=" <> id, guest), "location")
    options = [plug: {Site, opts()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false]
    server = start_supervised!({Bandit, options})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    get = fn during ->
      {:ok, socket} =
        :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, recbuf: 65_536])

      :ok =
        :gen_tcp.send(socket, "GET #{address} HTTP/1.1\r\nhost: x\r\ncookie: #{guest}\r\n\r\n")

      {:ok, first} = :gen_tcp.recv(socket, 1_000_000, 5_000)
      assert first =~ "HTTP/1.1 200"
      during.()
      rest(socket, first)
    end

    whole = get.(fn -> :ok end)
    assert byte_size(whole) > size
    assert String.ends_with?(whole, "\r\n0\r\n\r\n")

    for {close, open} <- [
          {fn -> :ok = D.revoke(ctx.d, ctx.s, ctx.open, ctx.olga.account) end,
           fn -> :ok = D.grant(ctx.d, ctx.s, ctx.open, ctx.olga.account, :write) end},
          {fn -> {:ok, _} = Firm.admin(["people", ctx.olga.id, "status"], %{"active" => "0"}) end,
           fn -> :ok end}
        ] do
      cut = get.(close)
      assert byte_size(cut) < size
      refute String.ends_with?(cut, "0\r\n\r\n")
      refute cut =~ "Недоступно"
      open.()
    end
  end

  # The system takes little of an answer that nobody reads.
  defp listen do
    options = [plug: {Site, opts()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false]
    http = [http_options: [log_protocol_errors: false, compress: false]]
    small = [thousand_island_options: [transport_options: [sndbuf: 32_768]]]
    server = start_supervised!({Bandit, options ++ http ++ small})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    port
  end

  defp knock(port, method, path, cookie, size, body) do
    options = [:binary, active: false, recbuf: 32_768]
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, options)

    :gen_tcp.send(socket, [
      "#{method} #{path} HTTP/1.1\r\nhost: x\r\norigin: #{@out}\r\ncookie: #{cookie}\r\n",
      "content-length: #{size}\r\n\r\n",
      body
    ])

    socket
  end

  defp memory do
    for pid <- Process.list(), do: :erlang.garbage_collect(pid)
    :erlang.memory(:total)
  end

  test "a body that nobody asked for is not read, with an account or without", _ do
    port = listen()
    guest = guest("olga")
    before = memory()
    part = :binary.copy("x", 1_500_000)

    sockets =
      for {method, path, cookie} <- [
            {"GET", "/", ""},
            {"GET", "/", guest},
            {"GET", "/download?id=x", guest},
            {"GET", "/nothing", ""},
            {"POST", "/login", ""},
            {"POST", "/open", guest},
            {"POST", "/open", ""},
            {"POST", "/upload/chunk", ""},
            {"POST", "/upload/chunk", guest},
            {"POST", "/upload", guest},
            {"POST", "/upload/finish", guest},
            {"POST", "/logout", guest}
          ],
          _ <- 1..3 do
        {path, knock(port, method, path, cookie, 7_000_000, part)}
      end

    for {path, s} <- sockets do
      case :gen_tcp.recv(s, 0, 2_000) do
        {:ok, answer} -> assert answer =~ ~r/connection: close/i, path
        {:error, reason} -> assert {path, reason} == {path, :closed}
      end
    end

    Process.sleep(300)
    assert memory() - before < 5_000_000
    # The refused request to leave has ended nothing.
    assert out(:get, "/", guest).resp_body =~ "Ольга Ким"
  end

  test "one person sends and takes only a few parts at the same time", ctx do
    port = listen()
    guest = guest("olga")
    vera = guest("vera")
    query = %{"folder" => ctx.open, "name" => "part.bin", "size" => 2_000_000}
    %{"id" => id} = json(out(:post, "/upload?" <> URI.encode_query(query), guest))
    chunk = "/upload/chunk?" <> URI.encode_query(%{"id" => id, "offset" => 0})
    part = :binary.copy("x", 1_000_000)
    before = memory()
    sockets = for _ <- 1..20, do: knock(port, "POST", chunk, guest, 1_048_576, part)
    Process.sleep(500)
    assert memory() - before < 12_000_000
    # Somebody else is not held up.
    other = knock(port, "POST", "/upload/chunk?id=x&offset=0", vera, 3, "abc")
    assert {:ok, "HTTP/1.1 422" <> _} = :gen_tcp.recv(other, 0, 2_000)
    # The others come in when these have gone, in any order.
    {gone, left} = Enum.split(sockets, 8)
    Enum.each(gone, &:gen_tcp.close/1)
    for s <- left, do: :ok = :gen_tcp.send(s, :binary.copy("x", 48_576))
    for s <- left, do: assert({:ok, "HTTP/1.1 " <> _} = :gen_tcp.recv(s, 0, 10_000))
  end

  # A text as long as its page takes.
  defp long_text(ctx, name) do
    {:ok, %{id: id}} = D.upload(ctx.d, ctx.s, ctx.open, name, "x")
    text = :binary.copy("0123456789abcde\n", 131_072)
    size = byte_size(text)
    {:ok, up} = D.begin_upload(ctx.d, ctx.s, {:version, id, 1}, size)

    for at <- [0, 1_048_576],
        do: {:ok, _} = D.chunk(ctx.d, ctx.s, up.id, at, binary_part(text, at, 1_048_576))

    {:ok, _} = D.publish(ctx.d, ctx.s, {:version, id, 1}, size, up.id)
    id
  end

  test "a page with a long text keeps its place until the browser has it", ctx do
    path = "/view?id=" <> long_text(ctx, "Длинный.txt")
    port = listen()
    guest = guest("olga")
    before = memory()
    slow = for _ <- 1..16, do: knock(port, "GET", path, guest, 0, "")
    Process.sleep(2_000)
    # One of them waits for a slow browser, the others for a place.
    kinds = for {_, place} <- :sys.get_state(Places), do: place.kind
    assert Enum.sort(kinds) == [:body, :text]
    assert memory() - before < 16 * 1_048_576
    # Their place is free again when they are gone.
    Enum.each(slow, &:gen_tcp.close/1)
    assert all_free?()
    s = knock(port, "GET", path, guest, 0, "")
    assert {:ok, "HTTP/1.1 200" <> _} = :gen_tcp.recv(s, 0, 10_000)
  end

  defp all_free?,
    do: Enum.any?(1..100, fn _ -> Process.sleep(100) && :sys.get_state(Places) == %{} end)

  test "a browser that leaves is no error in the log, and a real error is one", ctx do
    path = "/view?id=" <> long_text(ctx, "Длинный.txt")
    port = listen()
    guest = guest("olga")
    # Of the web server too: it writes about what we leave to it.
    errors = fn log -> for line <- String.split(log, "\n"), line =~ "[error]", do: line end

    left =
      capture_log(fn ->
        s = knock(port, "GET", path, guest, 0, "")
        assert {:ok, "HTTP/1.1 200" <> _} = :gen_tcp.recv(s, 0, 10_000)
        :gen_tcp.close(s)
        assert all_free?()
        Process.sleep(200)
      end)

    assert errors.(left) == []

    broken =
      capture_log(fn ->
        stop_supervised!(Places)
        assert out(:get, path, guest).status == 503
      end)

    assert [line] = errors.(broken)
    assert line =~ "Outside: request failed: exit"
  end

  # A save as its page sends it.
  defp save_text(cookie, id, version, text) do
    headers = [
      {"content-type", "application/octet-stream"},
      {"content-length", to_string(byte_size(text))},
      {"file-id", id},
      {"file-version", to_string(version)},
      {"file-page", String.duplicate("a", 32)}
    ]

    out(:post, "/content", cookie, text, headers)
  end

  test "who reads slowly keeps no colleague from their texts, and their own last words", ctx do
    path = "/view?id=" <> long_text(ctx, "Длинный.txt")
    nina = Firm.person(ctx.client, "nina", "Нина Цой")
    :ok = D.grant(ctx.d, ctx.s, ctx.open, nina.account, :write)
    {:ok, %{id: note}} = D.upload(ctx.d, ctx.s, ctx.open, "Памятка.md", "one")
    {olga, nina} = {guest("olga"), guest("nina")}
    port = listen()
    for _ <- 1..4, do: knock(port, "GET", path, olga, 0, "")
    Process.sleep(1_500)

    s = knock(port, "GET", path, nina, 0, "")
    assert {:ok, "HTTP/1.1 200" <> _} = :gen_tcp.recv(s, 0, 5_000)
    :gen_tcp.close(s)
    assert save_text(nina, note, 1, String.duplicate("Нина ", 20_000)).status == 200
    # A page that is left sends its last words and does not hear the answer.
    assert save_text(olga, note, 2, "Ольга").status == 200
    assert {:ok, %{bytes: "Ольга"}} = D.download(ctx.d, ctx.s, note)
  end

  # The page of a text tries again. Without WebSocket the editor ends the document instead.
  test "slow texts leave room for the editor, for the same person too", ctx do
    path = "/view?id=" <> long_text(ctx, "Длинный.txt")
    nina = Firm.person(ctx.client, "nina", "Нина Цой")
    :ok = D.grant(ctx.d, ctx.s, ctx.open, nina.account, :read)
    port = listen()
    for who <- [guest("olga"), guest("nina")], _ <- 1..4, do: knock(port, "GET", path, who, 0, "")
    Process.sleep(1_500)

    for person <- [ctx.olga, nina] do
      # As the editor names them.
      place = Task.async(fn -> Places.take(:body, {ctx.client, to_string(person.id)}) end)
      assert {person.login, Task.await(place)} == {person.login, :ok}
    end
  end

  test "a connection that waits for its next request holds nothing of the last one", ctx do
    view = "/view?id=" <> long_text(ctx, "Длинный.txt")
    port = listen()
    guest = guest("olga")
    part = :binary.copy("x", 1_048_576)

    begin = fn n ->
      query = %{"folder" => ctx.open, "name" => "#{n}.bin", "size" => 2_000_000}
      json(out(:post, "/upload?" <> URI.encode_query(query), guest))["id"]
    end

    asks = [
      fn _ -> knock(port, "GET", view, guest, 0, "") end,
      fn n ->
        path = "/upload/chunk?" <> URI.encode_query(%{"id" => begin.(n), "offset" => 0})
        knock(port, "POST", path, guest, byte_size(part), part)
      end
    ]

    for ask <- asks do
      memory()
      before = :erlang.memory(:binary)

      idle =
        for n <- 1..12 do
          s = ask.(n)
          {:ok, "HTTP/1.1 200" <> _ = first} = :gen_tcp.recv(s, 0, 10_000)
          [_, size] = Regex.run(~r/content-length: (\d+)/i, first)
          [head, _] = :binary.split(first, "\r\n\r\n")
          left = byte_size(head) + 4 + String.to_integer(size) - byte_size(first)
          if left > 0, do: {:ok, _} = :gen_tcp.recv(s, left, 10_000)
          s
        end

      Process.sleep(300)
      # What the test has read itself does not count, nor what is left in the connections to the
      # database. Those of the browsers stay as they are.
      browser? = &match?({Bandit.DelegatingHandler, _, _}, :proc_lib.translate_initial_call(&1))
      {browsers, others} = Enum.split_with(Process.list(), browser?)
      assert length(browsers) >= 12
      Enum.each(others, &:erlang.garbage_collect/1)
      # It was over 40 MB when they kept it.
      assert :erlang.memory(:binary) - before < 10_000_000
      Enum.each(idle, &:gen_tcp.close/1)
      Process.sleep(200)
    end
  end

  defp rest(socket, data) do
    case :gen_tcp.recv(socket, 0, 1_000) do
      {:ok, more} -> rest(socket, [data | more])
      _ -> :gen_tcp.close(socket) && IO.iodata_to_binary(data)
    end
  end

  test "another site can post nothing", _ do
    guest = guest("olga")

    for origin <- [nil, "null", "https://evil.test", "https://docs.test"] do
      conn = conn(:post, @out <> "/logout") |> put_req_header("cookie", guest)
      conn = if origin, do: put_req_header(conn, "origin", origin), else: conn
      assert Site.call(conn, opts()).status == 403
    end

    assert out(:get, "/", guest).resp_body =~ "Клиенты"
    assert out(:post, "/logout", guest).status == 303
    assert out(:get, "/", guest).resp_body =~ "Вход в облако"
  end

  test "guessing from outside is stopped and does not touch the office", ctx do
    known = browser("olga")
    codes = for _ <- 1..100, do: enter("olga", "a wrong password 1").status
    assert Enum.count(codes, &(&1 == 403)) == 5
    assert Enum.count(codes, &(&1 == 429)) == 95
    assert %{status: 429} = answer = enter("olga", Firm.password())
    assert answer.resp_body =~ "через 1 мин."
    assert get_resp_header(answer, "retry-after") == ["60"]

    # An unknown login is stopped the same way, with the same words.
    for _ <- 1..5, do: enter("nobody", "a wrong password 1")
    assert plain(enter("nobody", "a wrong password 1")) == plain(answer)

    # The browser of this person, the others behind the same address, and the office.
    assert enter("olga", Firm.password(), known).status == 303
    assert enter("vera", Firm.password()).status == 303
    refute enter("olga", Firm.password(), String.replace(known, "=", "=x")).status == 303
    assert enter("vera", Firm.password(), known).status == 303
    assert %{user: %{"login" => "maria"}} = Firm.web(ctx.maria)
    assert Clients.outside?(ctx.olga.id)

    # One line each, however often. Of who does not exist only that somebody has tried.
    lines = for %{event: "login." <> what} = line <- Firm.journal(), do: {what, line}

    assert [{_, refused}] =
             for({"refused", %{actor: %{name: "Ольга Ким"}} = l} <- lines, do: {1, l})

    assert refused.times == 5 and refused.note == "127.0.0.1"
    assert Enum.any?(lines, &match?({"stopped", %{actor: %{name: "Ольга Ким"}, times: 1}}, &1))
    assert Enum.any?(lines, &match?({"refused", %{actor: %{name: nil}, times: 5}}, &1))
    refute inspect(lines) =~ "nobody"
    refute inspect(lines) =~ "wrong"
  end

  test "one address without an account does not close the door for anybody", ctx do
    known = browser("olga")

    attackers =
      for a <- 1..40 do
        spawn_link(fn ->
          for n <- Stream.iterate(1, &(&1 + 1)),
              do:
                if(
                  enter("guess#{a}x#{n}", "a wrong password 1", nil, {198, 51, 100, 9}).status ==
                    429,
                  do: Process.sleep(20)
                )
        end)
      end

    Process.sleep(1_000)

    # From a browser used before, from a new one, and ten colleagues at the same moment.
    for _ <- 1..5, do: assert(enter("olga", Firm.password(), known, address(1)).status == 303)
    for n <- 2..6, do: assert(enter("olga", Firm.password(), nil, address(n)).status == 303)
    many = for n <- 1..10, do: Firm.person(ctx.client, "person#{n}", "Человек #{n}").login

    tasks =
      for login <- many,
          do: Task.async(fn -> enter(login, Firm.password(), nil, address(7)).status end)

    assert Enum.uniq(Task.await_many(tasks, 30_000)) == [303]

    for pid <- attackers do
      Process.unlink(pid)
      Process.exit(pid, :kill)
    end
  end

  test "whoever gets a new password comes in, whatever others have guessed", ctx do
    for n <- 1..4, _ <- 1..5, do: enter("olga", "a wrong password 1", nil, address(n))
    assert enter("olga", Firm.password(), nil, address(9)).status == 429
    new = %{"password" => "another long password"}
    {:ok, _} = Firm.admin(["people", ctx.olga.id, "password"], new)
    assert enter("olga", new["password"], nil, address(9)).status == 303
  end

  test "an address of the old kind has one name in the journal", _ do
    enter("olga", "a wrong password 1", nil, {0, 0, 0, 0, 0, 0xFFFF, 0xC633, 0x6409})
    assert [%{note: "198.51.100.9"} | _] = Firm.journal()
  end

  test "a browser is known only for the login that was used in it, and only as we made it", _ do
    [olga, vera] = for login <- ~w(olga vera), do: browser(login)
    for _ <- 1..5, do: assert(enter("vera", "a wrong password 1").status == 403)
    [name, code] = String.split(vera, "=", parts: 2)
    [id, until, seal] = String.split(code, ".")
    later = to_string(String.to_integer(until) + 1)
    past = to_string(System.system_time(:second) - 1)

    for cookie <-
          [nil, olga, name <> "=", name <> "=" <> Enum.join([id, later, seal], ".")] ++
            [name <> "=" <> Enum.join([id, past, seal], "."), vera <> ".1", vera <> "1"],
        do: assert({cookie, enter("vera", Firm.password(), cookie).status} == {cookie, 429})

    assert enter("vera", Firm.password(), vera).status == 303
  end

  test "the pages have the frame and the language of the site, and no name of anybody else",
       ctx do
    {:ok, deep} =
      D.create_folder(ctx.d, ctx.s, ctx.open, "Акты <2026>" |> String.replace(~r/[<>]/, "'"))

    {:ok, _} = D.upload(ctx.d, ctx.s, deep.id, "Акт.pdf", "%PDF-")
    guest = guest("olga")
    page = out(:get, "/?folder=" <> deep.id, guest).resp_body
    # The way from the top, each step a link, and only what the person can do here.
    assert Regex.scan(~r/<a href="([^"]*)">(?:<bdi>)?(Все папки|Клиенты|Ромашка)/, page,
             capture: :all_but_first
           ) ==
             [
               ["/", "Все папки"],
               ["/?folder=" <> ctx.t["Клиенты"], "Клиенты"],
               ["/?folder=" <> ctx.open, "Ромашка"]
             ]

    assert page =~ "<h1><bdi>Акты &#39;2026&#39;</bdi></h1>"
    assert page =~ ~s(<span class="who"><bdi>Ольга Ким</bdi></span>)
    assert page =~ ~s(id="uploads") and page =~ ~s(data-name="Акт.pdf")

    for word <- ~w(Мария Василёк Закрытое /drive /manage /audit /password /computers),
        do: refute(page =~ word)

    :ok = D.grant(ctx.d, ctx.s, ctx.open, ctx.olga.account, :read)
    page = out(:get, "/?folder=" <> deep.id, guest).resp_body
    assert page =~ "Здесь можно смотреть и скачивать" and page =~ "Скачать"
    refute page =~ ~s(id="uploads")
    refute page =~ "data-name"

    # In the language of the browser, or in the one that was chosen for it.
    german = [{"accept-language", "de-DE,de;q=0.9"}]
    assert out(:get, "/", nil, "", german).resp_body =~ ~s(<html lang="de")

    assert out(:get, "/", guest, "", german).resp_body =~ "Alle Ordner" or
             out(:get, "/", guest, "", german).resp_body =~ "Ihre Ordner"

    form = fn code, back -> URI.encode_query(%{"locale" => code, "return_to" => back}) end
    here = "/?folder=" <> deep.id
    answer = out(:post, "/language", guest, form.("ar", here))
    assert {answer.status, get_resp_header(answer, "location")} == {303, [here]}

    assert [
             "__Host-PerimetrLanguage=ar; Secure; HttpOnly; SameSite=Strict; Path=/; Max-Age=31536000"
           ] = get_resp_header(answer, "set-cookie")

    assert out(:get, "/", guest <> "; __Host-PerimetrLanguage=ar", "", german).resp_body =~
             ~s(<html lang="ar" dir="rtl")

    assert [gone] =
             get_resp_header(out(:post, "/language", nil, form.("auto", "/")), "set-cookie")

    assert gone =~ "Max-Age=0"
    assert out(:post, "/language", guest, form.("xx", "/")).status == 400

    for bad <- [
          "https://evil.test/",
          "//evil.test",
          "/logout",
          "/view?id=1",
          "/view",
          "/?folder=<b>",
          "/?q=a"
        ],
        do:
          assert(
            {bad, ["/"]} ==
              {bad, get_resp_header(out(:post, "/language", guest, form.("ru", bad)), "location")}
          )

    # Every refusal is a page with a way back.
    assert %{status: 404} = lost = out(:get, "/?folder=x", guest)
    assert lost.resp_body =~ "Файл или папка недоступны" and lost.resp_body =~ ~s(<a href="/">)
  end

  test "texts and pictures open on their pages, everything else is only downloaded", ctx do
    guest = guest("olga")

    png =
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
      )

    put = fn name, data ->
      {:ok, file} = D.upload(ctx.d, ctx.s, ctx.open, name, data)
      file.id
    end

    view = fn id -> out(:get, "/view?id=" <> id, guest) end
    md = put.("Памятка.md", "# Да <script>alert(1)</script>")
    page = view.(md)
    assert page.status == 200
    # The text itself is only data of the page.
    assert page.resp_body =~ Base.encode64("# Да <script>alert(1)</script>")
    refute page.resp_body =~ "alert(1)"
    for word <- ["История", "/drive", "Мария"], do: refute(page.resp_body =~ word)
    assert page.resp_body =~ ~s(data-content="/content") and page.resp_body =~ "data-write"
    refute hd(get_resp_header(page, "content-security-policy")) =~ "img-src"

    photo = put.("фото.png", png)
    page = view.(photo)
    assert page.resp_body =~ ~s(src="/content?id=#{photo}&amp;version=1")
    assert hd(get_resp_header(page, "content-security-policy")) =~ "img-src 'self'"
    shown = out(:get, "/content?id=#{photo}&version=1", guest)
    assert {shown.status, get_resp_header(shown, "content-type")} == {200, ["image/png"]}
    assert shown.resp_body == png

    # What it is decides, not the name. No page and no script of a file runs at our address.
    html = "<html><script>alert(1)</script>"

    for name <- ["страница.png", "рисунок.jpg"] do
      id = put.(name, html)
      assert view.(id).resp_body =~ "не картинка"
      assert out(:get, "/content?id=#{id}&version=1", guest).status == 404
    end

    list = out(:get, "/?folder=" <> ctx.open, guest).resp_body

    for name <- ["a.html", "a.svg", "a.tiff", "a.zip", "без имени"] do
      id = put.(name, html)
      assert %{status: 422} = page = view.(id)
      assert page.resp_body =~ "можно скачать"
      assert out(:get, "/content?id=#{id}&version=1", guest).status == 404
      assert ["application/octet-stream"] = get_resp_header(download(guest, id), "content-type")
    end

    assert list =~ ~s(href="/view?id=#{md}") and list =~ ~s(href="/view?id=#{photo}")

    # Closed files answer like those that never were.
    closed = ctx.t["тайна.txt"]
    missing = String.duplicate("0", 32)
    assert plain(view.(closed)) == plain(view.(missing))
    assert view.(closed).status == 404

    for id <- [closed, missing],
        do: assert(out(:get, "/content?id=#{id}&version=1", guest).status == 404)

    for query <- ["", "id[]=1", "id=x&version=x"],
        path <- ~w(/view /content),
        do: assert(out(:get, "#{path}?#{query}", guest).status in [404, 422])
  end

  test "a text is saved from its page, and nothing is lost when somebody was faster", ctx do
    guest = guest("olga")
    {:ok, %{id: id}} = D.upload(ctx.d, ctx.s, ctx.open, "Памятка.md", "one")

    save = &save_text/4
    assert %{"version" => 2} == json(save.(guest, id, 1, "two"))
    assert %{"version" => 2} == json(save.(guest, id, 1, "two"))
    assert {:ok, %{bytes: "two"}} = D.download(ctx.d, ctx.s, id)

    assert [%{event: "edit", actor: %{name: "Ольга Ким"}, name: "Памятка.md"} | _] =
             Firm.journal()

    # Somebody was faster. In a folder of theirs the person goes on in the copy.
    {:ok, _} = D.upload_version(ctx.d, ctx.s, id, 2, "of the company")

    assert %{"copy" => copy, "name" => "Памятка_Клиент_" <> _, "version" => 1} =
             json(save.(guest, id, 2, "three"))

    assert download(guest, copy).resp_body == "three"

    # With the right on this file alone they see no copy, and learn that there is one.
    :ok = D.revoke(ctx.d, ctx.s, ctx.open, ctx.olga.account)
    :ok = D.grant(ctx.d, ctx.s, id, ctx.olga.account, :write)
    assert %{"version" => 2, "kept" => true} == json(save.(guest, id, 2, "four"))
    {:ok, all} = D.list(ctx.d, ctx.s, ctx.open)
    assert Enum.count(all, &(&1.name =~ "Памятка_Клиент_")) == 2

    # A picture that came too late goes the same way in parts.
    late = %{"file" => id, "version" => 2, "size" => 4, "beside" => "1"}

    ask = fn step, q, body ->
      json(out(:post, "/upload#{step}?" <> URI.encode_query(q), guest, body))
    end

    assert %{"reason" => "conflict"} = ask.("", Map.delete(late, "beside"), "")
    assert %{"id" => upload} = ask.("", late, "")
    ask.("/chunk", %{"id" => upload, "offset" => 0}, "late")
    assert %{"version" => 2, "kept" => true} == ask.("/finish", Map.put(late, "id", upload), "")
    assert %{"reason" => "conflict"} = ask.("", %{late | "version" => 3}, "")

    # Only reading, another person, too much, no session, no text.
    :ok = D.grant(ctx.d, ctx.s, id, ctx.olga.account, :read)
    assert save.(guest, id, 3, "five").status == 403
    refute out(:get, "/view?id=" <> id, guest).resp_body =~ "data-write"
    assert save.(guest("vera"), id, 3, "five").status == 404
    :ok = D.grant(ctx.d, ctx.s, id, ctx.olga.account, :write)
    assert %{status: 413} = big = save.(guest, id, 3, :binary.copy("x", 2 * 1_048_576 + 1))
    assert json(big)["error"] =~ "размер"
    assert %{status: 403} = signed_out = save.(nil, id, 3, "five")
    assert json(signed_out)["reason"] == "signed_out"
    assert save.(guest, id, 3, <<255>>).status == 422

    # Without space they read on, and what was typed before is still taken.
    quota(1)
    page = out(:get, "/view?id=" <> id, guest).resp_body
    assert page =~ "Место для ваших файлов закончилось"
    refute page =~ "data-write"
    assert %{"version" => 4} == json(save.(guest, id, 3, "five"))
  end

  ## Outside

  defp opts, do: Site.init(%{origin: @out, docs: "https://docs.test"})

  defp out(method, path, cookie \\ nil, body \\ "", headers \\ []) do
    conn = conn(method, @out <> path, body)
    headers = if cookie, do: [{"cookie", cookie} | headers], else: headers
    headers = if method == :post, do: [{"origin", @out} | headers], else: headers
    conn = Enum.reduce(headers, conn, fn {k, v}, c -> put_req_header(c, k, v) end)
    conn |> Map.put(:remote_ip, Process.get(:address, {127, 0, 0, 1})) |> Site.call(opts())
  end

  defp enter(login, pass, cookie \\ nil, address \\ {127, 0, 0, 1}) do
    Process.put(:address, address)
    out(:post, "/login", cookie, URI.encode_query(%{"login" => login, "password" => pass}))
  after
    Process.delete(:address)
  end

  defp quota(bytes) do
    clients = DB.clients_schema!(PerimetrBase.Repo) <> ".clients"
    DB.run(PerimetrBase.Repo, "UPDATE #{clients} SET quota=$1", [bytes])
  end

  # The tests before this one have left uploads of other companies in the same database.
  defp count_uploads(ctx) do
    sql = """
    SELECT count(*) AS n FROM perimetr_drive.uploads WHERE workspace_id=$1 AND NOT published
    """

    [%{"n" => n}] = Firm.rows(sql, [Firm.web(ctx.maria).workspace])
    n
  end

  defp address(n), do: {203, 0, 113, n}

  defp cookies(login) do
    for cookie <- get_resp_header(enter(login, Firm.password()), "set-cookie"),
        do: cookie |> String.split(";") |> hd()
  end

  defp guest(login), do: Enum.find(cookies(login), &(&1 =~ "PerimetrGuest"))
  defp browser(login), do: Enum.find(cookies(login), &(&1 =~ "PerimetrBrowser"))
  defp plain(answer), do: Regex.replace(~r/nonce="[^"]+"/, answer.resp_body, "")

  defp download(guest, id) do
    [address] = get_resp_header(out(:get, "/download?id=" <> id, guest), "location")
    out(:get, address, guest)
  end

  defp upload(guest, folder, name, data) do
    query = %{"folder" => folder, "name" => name, "size" => byte_size(data)}

    %{"id" => id, "block" => block} =
      json(out(:post, "/upload?" <> URI.encode_query(query), guest))

    for at <- 0..(byte_size(data) - 1)//block do
      part = binary_part(data, at, min(block, byte_size(data) - at))
      chunk = URI.encode_query(%{"id" => id, "offset" => at})
      assert out(:post, "/upload/chunk?" <> chunk, guest, part).status == 200
    end

    answer = out(:post, "/upload/finish?" <> URI.encode_query(Map.put(query, "id", id)), guest)
    {answer.status, json(answer)["id"]}
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)
end
