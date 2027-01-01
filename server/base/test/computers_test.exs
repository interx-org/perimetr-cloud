defmodule PerimetrBase.ComputersTest do
  # The desktop program: one sign-in per computer, all folders, the same rights.
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn
  alias PerimetrBase.{DB, DatabaseConfig, Drive, DriveDocs, DrivePages, Repo, Router}
  alias PerimetrDrive, as: D

  @moduletag :tmp_dir
  @moduletag :drive_qa
  if System.get_env("BASE_DRIVE_QA") != "1", do: @moduletag(:skip)

  @home "http://127.0.0.1:47631"
  @day 86_400

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    schema = "qa_test_" <> random(16)
    provision(dir)
    ctx = %{dir: dir, schema: schema, pass: random(32)}
    boot(ctx)
    on_exit(fn -> cleanup(schema) end)
    Map.merge(ctx, organization(ctx))
  end

  ## Signing in

  test "an employee signs in with login and password and sees own and shared folders", ctx do
    assert %{status: 200} = answer = login("reader", ctx.pass, "Мой Mac")
    assert get_resp_header(answer, "set-cookie") == []
    assert get_resp_header(answer, "cache-control") == ["no-store"]
    assert %{"token" => token, "account" => "3", "name" => "person-reader"} = json(answer)
    assert token =~ ~r/\A[A-Za-z0-9_-]{43}\z/
    refute inspect(rows("SELECT * FROM #{ctx.schema}_computers.computers")) =~ token

    save(ctx.reader, "/drive/folder", %{"name" => "Личное"})
    assert folders(token) == ["Личное", "Проекты (person-worker)"]
    assert folders(app("worker", ctx)) == ["Проекты"]
    assert dav(token, "PROPFIND", "", "", [{"depth", "0"}]).status == 207
    assert dav(token, "PROPFIND", "", "", [{"depth", "infinity"}]).status == 403
    assert dav(token, "OPTIONS", "", "").status == 200
    # The office directory is not a sign-in: nobody else sees the private folder.
    refute "Личное (person-reader)" in folders(app("worker", ctx))
  end

  test "a wrong password, the owner and a malformed request get no token", ctx do
    for {name, pass} <- [{"reader", random(32)}, {"nobody", ctx.pass}, {"reader", "short"}],
        do: assert(%{status: 401} = login(name, pass))

    assert json(login("reader", random(32))) == %{"error" => "credentials"}
    assert %{status: 403} = owner = login("root", ctx.pass)
    assert json(owner) == %{"error" => "no_drive"}

    body = %{"login" => "reader", "password" => ctx.pass, "device" => "Mac"}
    assert app_post("/app/login", Map.delete(body, "device")).status == 400
    assert app_post("/app/login", %{body | "device" => %{}}).status == 400
    assert app_post("/app/login", %{body | "device" => " \n"}).status == 400
    assert app_post("/app/login", body, [{"origin", "http://evil.invalid"}]).status == 403
    assert app_post("/app/login", body, [{"origin", nil}]).status == 403
    # A form of another site can only send these types, and never this one.
    for type <- ["text/plain", "application/x-www-form-urlencoded", nil],
        do: assert(app_post("/app/login", body, [{"content-type", type}]).status == 415)

    assert app_post("/app/login", %{body | "device" => String.duplicate("x", 9000)}).status == 413
    assert conn(:get, @home <> "/app/login") |> Router.call([]) |> Map.fetch!(:status) == 405
    outside = conn(:post, "http://outside.invalid/app/login", "{}") |> Router.call([])
    assert outside.status == 403
    assert rows("SELECT * FROM #{ctx.schema}_computers.computers") == []
  end

  test "wrong passwords of the program and of the browser share one limit", ctx do
    # The setup has already spent three attempts of this minute.
    codes = for _ <- 1..20, do: login("reader", "wrong password").status
    assert Enum.uniq(codes) == [401, 429]
    assert %{status: 429} = last = login("reader", ctx.pass)
    assert json(last) == %{"error" => "throttle"}
    assert get_resp_header(last, "retry-after") == ["60"]
    credentials = %{"login" => "reader", "password" => ctx.pass}
    assert post(get("/"), "/login", credentials).status == 429
  end

  ## Files

  test "files of every folder go through the same rights", ctx do
    token = app("reader", ctx)
    path = "Проекты (person-worker)/"
    assert dav(token, "GET", path <> "a.docx").resp_body == ctx.document
    listing = dav(token, "PROPFIND", path, "", [{"depth", "1"}]).resp_body
    assert listing =~ "<D:href>/dav/" <> encode(path <> "a.docx") <> "</D:href>"

    create = [{"if-none-match", "*"}]
    assert dav(token, "PUT", path <> "b.txt", "one", create).status == 201
    assert dav(token, "PUT", path <> "b.txt", "two", create).status == 412
    [tag] = get_resp_header(dav(token, "HEAD", path <> "b.txt"), "etag")
    assert dav(token, "PUT", path <> "b.txt", "two", [{"if-match", tag}]).status == 204
    assert dav(token, "MKCOL", path <> "sub").status == 201

    move = &dav(token, "MOVE", path <> "b.txt", "", [{"destination", @home <> "/dav/" <> &1}])
    assert move.(encode(path <> "sub/c.txt")).status == 201
    assert dav(token, "GET", path <> "sub/c.txt").resp_body == "two"

    # Read only.
    save(ctx.worker, "/drive/grant", %{ctx.grant | "role" => "read"})
    assert dav(token, "GET", path <> "sub/c.txt").status == 200
    assert dav(token, "PUT", path <> "d.txt", "x", create).status == 403
    assert dav(token, "MKCOL", path <> "more").status == 403

    # A Mac opens a file again that it has read. It gets all of it, whatever the time says.
    later = [{"if-modified-since", "Fri, 01 Jan 2100 00:00:00 GMT"}]
    answer = dav(token, "GET", path <> "sub/c.txt", "", later)
    assert {answer.status, answer.resp_body} == {200, "two"}
    answer = dav(token, "HEAD", path <> "sub/c.txt", "", later)
    assert {answer.status, answer.resp_body} == {200, ""}
    assert [_] = get_resp_header(answer, "etag")
    # A time is no reason to change or remove anything, and the other header is for that.
    [tag] = get_resp_header(answer, "etag")

    for method <- ~w(PUT DELETE),
        do:
          assert(
            dav(token, method, path <> "sub/c.txt", "", [{"if-match", tag} | later]).status == 412
          )

    for method <- ~w(GET HEAD DELETE),
        do:
          assert(
            dav(token, method, path <> "sub/c.txt", "", [
              {"if-unmodified-since", "Fri, 01 Jan 2100 00:00:00 GMT"}
            ]).status == 412
          )

    # A revoked folder is gone at once, the computer stays signed in.
    save(ctx.worker, "/drive/revoke", ctx.grant)
    assert folders(token) == []
    assert dav(token, "GET", path <> "sub/c.txt").status == 404
  end

  test "the top level holds folders only", ctx do
    token = app("reader", ctx)
    assert dav(token, "PUT", "a.txt", "x", [{"if-none-match", "*"}]).status == 403
    assert dav(token, "MKCOL", "Новая папка").status == 201
    assert dav(token, "MKCOL", "новая папка").status == 405
    assert dav(token, "PUT", "Новая папка/a.txt", "x", [{"if-none-match", "*"}]).status == 201
    assert "Новая папка" in folders(token)
    assert folders(app("worker", ctx)) == ["Проекты"]

    # A folder never moves into another person's folder or disappears by itself.
    for target <- ["Проекты (person-worker)/a.txt", "a.txt"] do
      headers = [{"destination", "/dav/" <> encode(target)}]
      assert dav(token, "MOVE", "Новая папка/a.txt", "", headers).status == 403
    end

    assert dav(token, "DELETE", "Новая папка").status == 403
    assert dav(token, "DELETE", "").status == 403
    assert dav(token, "GET", "").status == 403
    assert dav(token, "GET", "Нет такой/a.txt").status == 404
  end

  test "equal folder names of different people stay apart", ctx do
    # An own folder can carry any name, also the one a shared folder would get.
    for name <- ["Проекты", "Проекты (person-worker)"],
        do: save(ctx.reader, "/drive/folder", %{"name" => name})

    token = app("reader", ctx)
    suffix = binary_part(ctx.root, 0, 8)
    shared = "Проекты (person-worker #{suffix})"
    assert folders(token) == Enum.sort(["Проекты", "Проекты (person-worker)", shared])
    assert dav(token, "GET", shared <> "/a.docx").status == 200
    assert dav(token, "GET", "Проекты/a.docx").status == 404
    assert dav(token, "GET", "Проекты (person-worker)/a.docx").status == 404
  end

  test "a long folder name still fits with the name of its owner", ctx do
    long = String.duplicate("ж", 127)
    save(ctx.worker, "/drive/folder", %{"name" => long})
    [root] = rows("SELECT id FROM perimetr_drive.nodes WHERE name='#{long}'")
    save(ctx.worker, "/drive/grant", %{ctx.grant | "root" => root["id"]})
    token = app("reader", ctx)
    [label] = folders(token) |> Enum.filter(&String.starts_with?(&1, "ж"))
    assert byte_size(label) <= 255 and label =~ ~r/ \(person-worker\)\z/
    assert dav(token, "PROPFIND", label, "", [{"depth", "1"}]).status == 207
  end

  ## Two computers

  test "two computers of one person work at the same time and leave one by one", ctx do
    first = app("reader", ctx, "Mac")
    second = app("reader", ctx, "Office PC")
    assert first != second
    assert folders(first) == folders(second)
    assert app_post("/app/logout", %{}, bearer(first)).status == 200
    assert dav(first, "PROPFIND", "", "", [{"depth", "1"}]).status == 401
    assert app_post("/app/logout", %{}, bearer(first)).status == 401
    assert folders(second) != []
    # Signing out in the browser is a session of its own.
    save(ctx.reader, "/logout", %{})
    assert folders(second) != []
  end

  test "a computer is listed by name and last use, and signs out from the page", ctx do
    first = app("reader", ctx, "Рабочий <Mac>")
    second = app("reader", ctx, "Дом")
    other = app("worker", ctx, "Чужой")

    page = get("/computers", ctx.reader).resp_body
    assert page =~ "Рабочий &lt;Mac&gt;" and page =~ "Дом"
    refute page =~ "Чужой"
    assert page =~ Calendar.strftime(DateTime.utc_now(), "%Y-%m-%d")
    for token <- [first, second], do: refute(page =~ token)
    assert get("/", ctx.reader).resp_body =~ ~s(href="/computers")

    id = fn name ->
      [row] = rows("SELECT id FROM #{ctx.schema}_computers.computers WHERE name='#{name}'")
      row["id"]
    end

    assert post(ctx.reader, "/computers/#{id.("Чужой")}", %{}).status == 404
    assert request(:post, "/computers/#{id.("Дом")}", ctx.reader).status == 403
    save(ctx.reader, "/computers/#{id.("Дом")}", %{})
    assert dav(second, "OPTIONS", "", "").status == 401
    assert folders(first) != []

    page = get("/computers", ctx.admin).resp_body
    assert page =~ "Чужой" and page =~ "person-worker" and page =~ "person-reader"
    save(ctx.admin, "/computers/#{id.("Чужой")}", %{})
    assert dav(other, "OPTIONS", "", "").status == 401
    assert get("/computers").status == 303
    audit = Enum.map(rows("SELECT event FROM audit"), & &1["event"])
    assert "computer.login" in audit and "computer.revoke" in audit
    assert get("/audit", ctx.admin).resp_body =~ "<code>computer.revoke</code>"
  end

  ## Documents and versions

  test "documents, history and rollback use the same sign-in", ctx do
    docs(ctx)
    token = app("reader", ctx)
    file = %{"id" => ctx.doc, "expected" => 1}
    assert app_post("/app/docs", file).status == 401
    assert app_post("/app/docs", file, bearer(random(16) <> "xxxxxxxxxxx")).status == 401
    assert %{status: 200} = opened = app_post("/app/docs", file, bearer(token))
    assert %{"origin" => "https://10.0.0.9:8443", "cap" => cap} = json(opened)

    assert {:ok, %{user: "3", edit: true, name: "a.docx"}} = DriveDocs.call(:check, cap)
    assert {:ok, %{version: 1}} = DriveDocs.call(:opened, cap)
    new = <<"PK", 3, 4, "new">>
    assert {:ok, %{version: 2}} = DriveDocs.call(:save, cap, %{expected: 1, data: new})

    assert app_post("/app/docs", file, bearer(token)).status == 409
    assert app_post("/app/docs", %{file | "expected" => "2"}, bearer(token)).status == 422
    assert app_post("/app/docs", Map.put(file, "more", 1), bearer(token)).status == 422

    history = json(app_post("/app/versions", %{"id" => ctx.doc}, bearer(token)))
    assert %{"head" => 2, "write" => true, "point" => %{"version" => 1}} = history

    assert [%{"version" => 2, "author" => "person-reader"}, %{"version" => 1}] =
             history["versions"]

    back = %{"id" => ctx.doc, "source" => 1, "expected" => 2}
    assert %{status: 409} = busy = app_post("/app/rollback", back, bearer(token))
    assert json(busy) == %{"error" => "editing", "names" => ["person-reader"]}
    DriveDocs.call(:release, cap)
    assert json(app_post("/app/rollback", back, bearer(token))) == %{"version" => 3}
    path = "Проекты (person-worker)/a.docx"
    assert dav(token, "GET", path).resp_body == ctx.document
    assert app_post("/app/rollback", %{back | "source" => 9}, bearer(token)).status == 422

    # A browser cookie opens nothing here, and the token nothing in the browser.
    cookie = conn(:post, @home <> "/app/versions", Jason.encode!(%{"id" => ctx.doc}))
    cookie = cookie |> recycle_cookies(ctx.reader) |> own() |> Router.call([])
    assert cookie.status == 401
    page = conn(:get, @home <> "/drive") |> put_req_header("authorization", "Bearer " <> token)
    assert Router.call(page, []).status == 403
  end

  ## Pages of files in the window of the program

  test "a page opens once for one file, and nothing else of the site opens", ctx do
    files = files(ctx)
    token = app("reader", ctx)
    assert app_post("/app/page", %{"id" => files["a.md"]}).status == 401
    assert app_post("/app/page", %{"id" => ctx.doc}, bearer(token)).status == 422
    assert app_post("/app/page", %{"id" => random(16)}, bearer(token)).status == 404
    assert app_post("/app/page", %{"id" => "x"}, bearer(token)).status == 404
    more = %{"id" => files["a.md"], "more" => 1}
    assert app_post("/app/page", more, bearer(token)).status == 422
    # A browser session issues nothing here.
    cookie = conn(:post, @home <> "/app/page", Jason.encode!(%{"id" => files["a.md"]}))
    assert (cookie |> recycle_cookies(ctx.reader) |> own() |> Router.call([])).status == 401

    cap = grant(token, files["a.md"])
    assert cap =~ ~r/\A[A-Za-z0-9_-]{43}\z/
    refute cap == token
    assert redeem(cap, [{"origin", "http://evil.invalid"}]).status == 403
    assert redeem(cap, [{"origin", nil}]).status == 403
    assert redeem(cap, [{"content-type", "application/json"}]).status == 415
    assert redeem(token).status == 403

    opened = redeem(cap)
    assert opened.status == 303
    assert get_resp_header(opened, "location") == ["/drive/open?id=" <> files["a.md"]]
    assert redeem(cap).status == 403
    set = Enum.join(get_resp_header(opened, "set-cookie"), "\n")
    assert set =~ "HttpOnly" and set =~ "SameSite=Strict" and set =~ "path=/drive;"
    for secret <- [token, cap], do: refute(set =~ secret)

    page = window(opened, :get, "/drive/open?id=" <> files["a.md"])
    assert page.status == 200
    assert page.resp_body =~ Base.encode64("# one\n")
    refute page.resp_body =~ token
    # The rest of the site does not know this window, and no other file opens.
    id = files["a.md"]

    for path <- ["", "?folder=" <> ctx.root, "/history?id=" <> id, "/download?id=" <> id],
        do: assert(window(page, :get, "/drive" <> path).status == 403)

    assert window(page, :get, "/").resp_body =~ ~s(action="/login")
    assert window(page, :get, "/computers").status == 303

    for name <- ["b.txt", "1.jpg"],
        do: assert(window(page, :get, "/drive/open?id=" <> files[name]).status == 404)

    denied = write(page, files["b.txt"], 1, "taken")
    assert denied.status == 404
    # The key of the window is no sign-in of the program.
    [_, key] = Regex.run(~r/_perimetr_page[^=]*=([\w-]{43})/, set)
    assert dav(key, "OPTIONS", "", "").status == 401
    assert app_post("/app/page", %{"id" => files["a.md"]}, bearer(key)).status == 401
    # A copied address without the cookie opens nothing.
    assert get("/drive/open?id=" <> files["a.md"]).status == 403
  end

  test "a page saves, follows a copy and moves only to pictures beside it", ctx do
    files = files(ctx)
    token = app("reader", ctx)
    path = "Проекты (person-worker)/"

    text = open_page(token, files["a.md"])
    assert text.resp_body =~ "header, footer, .file-head a { display: none }"
    saved = write(text, files["a.md"], 1, "# two\n")
    assert json(saved) == %{"version" => 2}
    assert dav(token, "GET", path <> "a.md").resp_body == "# two\n"
    # Somebody else was faster: the window goes on in the copy.
    assert %{"copy" => copy} = json(write(text, files["a.md"], 1, "# mine\n"))
    assert json(write(text, copy, 1, "# mine again\n")) == %{"version" => 2}
    assert window(text, :get, "/drive/open?id=" <> copy).status == 200
    assert get("/drive/open?id=" <> files["a.md"], ctx.worker).resp_body =~ "<header>"

    one = open_page(token, files["1.jpg"])
    assert one.resp_body =~ ~s(rel="next" href="/drive/open?id=#{files["2.png"]}")
    image = window(one, :get, "/drive/content?version=1&id=" <> files["1.jpg"])
    assert image.status == 200 and get_resp_header(image, "content-type") == ["image/jpeg"]
    # Opening another file has ended the page before it.
    assert write(text, files["a.md"], 2, "late").status == 403
    assert window(one, :get, "/drive/open?id=" <> files["a.md"]).status == 404
    # Two steps are taken one by one, each offered by the page before it.
    assert window(one, :get, "/drive/open?id=" <> files["3.jpg"]).status == 404
    assert window(one, :get, "/drive/open?id=" <> files["2.png"]).status == 200
    assert window(one, :get, "/drive/open?id=" <> files["3.jpg"]).status == 200
  end

  test "a grant ends after a minute and with the next one", ctx do
    files = files(ctx)
    token = app("reader", ctx)
    first = grant(token, files["a.md"])
    second = grant(token, files["b.txt"])
    assert redeem(first).status == 403

    :sys.replace_state(DrivePages, fn s ->
      %{s | grants: Map.new(s.grants, fn {k, g} -> {k, %{g | until: g.until - 61}} end)}
    end)

    assert redeem(second).status == 403
    # Another computer of the same person has a window of its own.
    mine = open_page(token, files["a.md"])
    open_page(app("reader", ctx, "Office PC"), files["a.md"])
    assert write(mine, files["a.md"], 1, "# kept\n").status == 200
    refute inspect(:sys.get_status(DrivePages), limit: :infinity) =~ token
  end

  test "rights are asked again for an open page", ctx do
    files = files(ctx)
    token = app("reader", ctx)
    page = open_page(token, files["1.jpg"])
    save(ctx.worker, "/drive/grant", %{ctx.grant | "role" => "read"})
    assert write(page, files["1.jpg"], 1, "x").status == 403
    assert window(page, :get, "/drive/open?id=" <> files["2.png"]).status == 200
    save(ctx.worker, "/drive/revoke", ctx.grant)
    assert window(page, :get, "/drive/open?id=" <> files["2.png"]).status == 404
    assert window(page, :get, "/drive/content?version=1&id=" <> files["1.jpg"]).status == 404
    assert app_post("/app/page", %{"id" => files["a.md"]}, bearer(token)).status == 404
  end

  ## The end of access

  for change <- ~w(own_password reset block office role page logout)a do
    test "#{change} ends files, an open document and the computer at once", ctx do
      docs(ctx)
      token = app("reader", ctx)
      other = app("worker", ctx)
      opened = app_post("/app/docs", %{"id" => ctx.doc, "expected" => 1}, bearer(token))
      %{"cap" => cap} = json(opened)
      assert {:ok, _} = DriveDocs.call(:check, cap)
      files = files(ctx)
      page = open_page(token, files["a.md"])
      pending = grant(token, files["a.md"])

      revoke(unquote(change), ctx, token)
      assert write(page, files["a.md"], 1, "late").status == 403
      assert window(page, :get, "/drive/open?id=" <> files["a.md"]).status == 403
      assert redeem(pending).status == 403
      assert dav(token, "PROPFIND", "", "", [{"depth", "1"}]).status == 401
      assert dav(token, "GET", "Проекты (person-worker)/a.docx").status == 401
      assert app_post("/app/versions", %{"id" => ctx.doc}, bearer(token)).status == 401
      assert {:error, _} = DriveDocs.call(:check, cap)
      assert {:error, _} = DriveDocs.call(:save, cap, %{expected: 1, data: ctx.document})

      # Giving the rights back does not bring the computer back.
      give_back(unquote(change), ctx)
      assert dav(token, "PROPFIND", "", "", [{"depth", "1"}]).status == 401
      assert write(page, files["a.md"], 1, "late").status == 403
      assert folders(other) == ["Проекты"]
    end
  end

  test "an ordinary edit of the employee card keeps the computer signed in", ctx do
    token = app("reader", ctx)
    card = Map.merge(staff("reader", ["1"], nil), %{"mobile" => "+7 900 000-00-00"})
    save(ctx.admin, "/employees/3", card)
    assert folders(token) != []
  end

  test "a transfer in progress stops when the computer is signed out", ctx do
    token = app("reader", ctx)
    {:ok, %{session: session}} = Drive.context({:app, token})
    target = {:dav, ctx.root, ["big.bin"], %{none: "*"}}
    {:ok, %{id: id}} = D.begin_upload(Drive.handle(), session, target, 5)
    revoke(:page, ctx, token)
    chunk = D.chunk(Drive.handle(), session, id, 0, "12345", ctx.root)
    assert chunk == {:error, :unauthorized}
  end

  ## Time

  test "a used computer stays for good, a forgotten one leaves after thirty days", ctx do
    token = app("reader", ctx)
    table = "#{ctx.schema}_computers.computers"
    age = &DB.run(Repo, "UPDATE #{table} SET used = used - $1, created = created - $1", [&1])

    # Every use counts, not only the sign-in.
    for _ <- 1..3 do
      1 = age.(29 * @day)
      assert folders(token) != []
    end

    # The browser session keeps its eight hours.
    [%{"left" => left}] = rows("SELECT max(expires) AS left FROM sessions")
    assert_in_delta left - System.system_time(:second), 28_800, 60

    1 = age.(30 * @day)
    assert dav(token, "PROPFIND", "", "", [{"depth", "1"}]).status == 401
    # The next sign-in removes the forgotten row.
    app("reader", ctx)
    assert [%{"n" => 1}] = rows("SELECT count(*) AS n FROM #{table}")
  end

  test "frequent requests do not write the last use every time", ctx do
    token = app("reader", ctx)
    table = "#{ctx.schema}_computers.computers"
    DB.run(Repo, "UPDATE #{table} SET used = used - 60")
    used = rows("SELECT used FROM #{table}")
    folders(token)
    assert rows("SELECT used FROM #{table}") == used
  end

  ## Restart, restore, upgrade

  test "a restart of the server keeps the computers, a restored copy does not", ctx do
    kept = app("reader", ctx)
    gone = app("worker", ctx)
    app_post("/app/logout", %{}, bearer(gone))
    stop_supervised!(PerimetrBase)
    boot(ctx)
    assert folders(kept) != []
    assert dav(gone, "OPTIONS", "", "").status == 401

    stop_supervised!(PerimetrBase)
    code = provision(ctx.dir)
    File.touch!(Path.join(ctx.dir, "RESTORE"))
    boot(ctx)
    assert rows("SELECT * FROM #{ctx.schema}_computers.computers") == []
    assert dav(kept, "OPTIONS", "", "").status == 401
    pass = random(32)
    save(get("/"), "/recover", %{"code" => code, "password" => pass})
    admin = sign_in("root", pass)
    save(admin, "/employees/3/password", %{"password" => ctx.pass})
    save(admin, "/employees/3/status", %{"active" => "1"})
    assert dav(kept, "OPTIONS", "", "").status == 401
    assert %{status: 200} = login("reader", ctx.pass)
  end

  test "an earlier installation gains the table and keeps its data and WebDAV pairs", ctx do
    pair = pair(ctx.reader, ctx.root)
    assert pair.("GET", "a.docx").resp_body == ctx.document
    DB.run(Repo, "DROP SCHEMA #{ctx.schema}_computers CASCADE")
    before = rows("SELECT * FROM users ORDER BY id")
    stop_supervised!(PerimetrBase)
    boot(ctx)
    assert rows("SELECT * FROM users ORDER BY id") == before
    assert pair.("GET", "a.docx").resp_body == ctx.document
    token = app("reader", ctx)
    assert folders(token) == ["Проекты (person-worker)"]
    # The pair still opens exactly its folder and ends on its own.
    assert pair.("PROPFIND", "").resp_body =~ "/dav/a.docx"
    app_post("/app/logout", %{}, bearer(token))
    assert pair.("GET", "a.docx").status == 200
  end

  test "a changed table definition stops the start", ctx do
    DB.run(
      Repo,
      "ALTER TABLE #{ctx.schema}_computers.computers DROP CONSTRAINT computers_digest_key"
    )

    stop_supervised!(PerimetrBase)
    assert {:error, _} = start_supervised(child(ctx))
  end

  ## Helpers

  defp revoke(:own_password, ctx, _) do
    save(ctx.reader, "/password", %{"current_password" => ctx.pass, "password" => random(32)})
  end

  defp revoke(:reset, ctx, _),
    do: save(ctx.admin, "/employees/3/password", %{"password" => random(32)})

  defp revoke(:block, ctx, _), do: save(ctx.admin, "/employees/3/status", %{"active" => "0"})
  defp revoke(:office, ctx, _), do: save(ctx.admin, "/employees/3", staff("reader", ["2"], nil))

  defp revoke(:role, ctx, _) do
    save(ctx.admin, "/employees/3", %{staff("reader", ["1"], nil) | "role" => "manager"})
  end

  defp revoke(:page, ctx, _) do
    [%{"id" => id}] = rows("SELECT id FROM #{ctx.schema}_computers.computers WHERE user_id=3")
    save(ctx.reader, "/computers/#{id}", %{})
  end

  defp revoke(:logout, _, token),
    do: assert(app_post("/app/logout", %{}, bearer(token)).status == 200)

  defp give_back(:block, ctx), do: save(ctx.admin, "/employees/3/status", %{"active" => "1"})

  defp give_back(change, ctx) when change in [:office, :role] do
    save(ctx.admin, "/employees/3", staff("reader", ["1"], nil))
  end

  defp give_back(_, _), do: :ok

  defp organization(ctx) do
    admin = initialize(ctx)
    for name <- ["Север", "Юг"], do: save(admin, "/offices", %{"name" => name})
    for name <- ~w(worker reader), do: save(admin, "/employees", staff(name, ["1"], ctx.pass))
    worker = sign_in("worker", ctx.pass)
    reader = sign_in("reader", ctx.pass)
    save(worker, "/drive/folder", %{"name" => "Проекты"})
    [_, root] = Regex.run(~r/\/drive\?folder=([0-9a-f]{32})"/, get("/drive", worker).resp_body)
    grant = %{"root" => root, "target" => "3", "role" => "write"}
    save(worker, "/drive/grant", grant)
    document = <<"PK", 3, 4, "old">>
    {:ok, %{session: session}} = Drive.context(get_session(worker, "sid"))
    {:ok, file} = D.upload(Drive.handle(), session, root, "a.docx", document)

    %{
      admin: admin,
      worker: worker,
      reader: reader,
      root: root,
      grant: grant,
      doc: file.id,
      document: document
    }
  end

  defp docs(ctx) do
    System.put_env("CLOUD_DOCS_ORIGIN", "https://10.0.0.9:8443")
    on_exit(fn -> System.delete_env("CLOUD_DOCS_ORIGIN") end)
    start_supervised!(DriveDocs)
    ctx
  end

  # Synthetic files of the kinds that have a page, by name.
  defp files(ctx) do
    {:ok, %{session: session}} = Drive.context(get_session(ctx.worker, "sid"))
    jpeg = <<0xFF, 0xD8, 0xFF, 0xC0, 17::16, 8, 2::16, 3::16, 3, 0::72, 0xFF, 0xD9>>
    png = <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", 3::32, 2::32, 8, 6, 0::24, 0::32>>

    for {name, bytes} <- [
          {"a.md", "# one\n"},
          {"b.txt", "text"},
          {"1.jpg", jpeg},
          {"2.png", png},
          {"3.jpg", jpeg}
        ],
        into: %{} do
      {:ok, file} = D.upload(Drive.handle(), session, ctx.root, name, bytes)
      {name, file.id}
    end
  end

  defp grant(token, id) do
    answer = app_post("/app/page", %{"id" => id}, bearer(token))
    assert answer.status == 200
    assert get_resp_header(answer, "set-cookie") == []
    json(answer)["cap"]
  end

  # The form that the window of the program sends.
  defp redeem(cap, headers \\ []) do
    form = [{"content-type", "application/x-www-form-urlencoded"}]
    app_post("/app/open", {:form, %{"cap" => cap}}, form ++ headers)
  end

  defp open_page(token, id) do
    page = token |> grant(id) |> redeem() |> window(:get, "/drive/open?id=" <> id)
    assert page.status == 200
    page
  end

  defp window(before, method, path) do
    conn(method, @home <> path) |> recycle_cookies(before) |> Router.call([])
  end

  defp write(page, id, version, bytes) do
    csrf = Regex.run(~r/data-csrf="([^"]+)"/, page.resp_body) |> List.last()

    for {k, v} <- [
          {"content-type", "application/octet-stream"},
          {"x-csrf-token", csrf},
          {"file-id", id},
          {"file-version", to_string(version)},
          {"file-page", random(16)}
        ],
        reduce: conn(:post, @home <> "/drive/content", bytes) |> recycle_cookies(page) do
      conn -> put_req_header(conn, k, v)
    end
    |> Router.call([])
  end

  defp app(name, ctx, device \\ "Mac"), do: json(login(name, ctx.pass, device))["token"]

  defp login(name, password, device \\ "Mac"),
    do: app_post("/app/login", %{"login" => name, "password" => password, "device" => device})

  defp bearer(token), do: [{"authorization", "Bearer " <> token}]

  defp own(conn) do
    conn |> put_req_header("origin", @home) |> put_req_header("content-type", "application/json")
  end

  defp app_post(path, body, headers \\ []) do
    body =
      case body do
        {:form, fields} -> Plug.Conn.Query.encode(fields)
        fields -> Jason.encode!(fields)
      end

    conn(:post, @home <> path, body)
    |> own()
    |> then(
      &Enum.reduce(headers, &1, fn
        {name, nil}, conn -> delete_req_header(conn, name)
        {name, value}, conn -> put_req_header(conn, name, value)
      end)
    )
    |> Router.call([])
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)
  defp encode(path), do: URI.encode(path, &(&1 == ?/ or URI.char_unreserved?(&1)))

  defp dav(token, method, path, body \\ "", headers \\ []) do
    conn(method, @home <> "/dav/" <> encode(path), body)
    |> then(
      &Enum.reduce(bearer(token) ++ headers, &1, fn {k, v}, c -> put_req_header(c, k, v) end)
    )
    |> Router.call([])
  end

  defp folders(token) do
    answer = dav(token, "PROPFIND", "", "", [{"depth", "1"}])
    assert answer.status == 207
    [_ | names] = Regex.scan(~r/<D:displayname>(.*?)<\/D:displayname>/, answer.resp_body)
    names |> Enum.map(&List.last/1) |> Enum.sort()
  end

  defp pair(session, root) do
    page = post(session, "/drive/device", %{"root" => root})
    [_, secret] = Regex.run(~r/<code id="device-password">([\w-]+)<\/code>/, page.resp_body)
    auth = "Basic " <> Base.encode64(root <> ":" <> secret)

    fn method, path ->
      conn(method, @home <> "/dav/" <> path)
      |> put_req_header("authorization", auth)
      |> put_req_header("depth", "1")
      |> Router.call([])
    end
  end

  defp child(ctx), do: {PerimetrBase, dir: ctx.dir, http: false, qa_schema: ctx.schema}
  defp boot(ctx), do: start_supervised!(child(ctx))
  defp rows(sql), do: DB.rows(Repo, sql)
  defp random(bytes), do: Base.encode16(:crypto.strong_rand_bytes(bytes), case: :lower)

  defp provision(dir) do
    code = random(32)
    File.write!(Path.join(dir, "setup.code"), code <> "\n")
    File.chmod!(Path.join(dir, "setup.code"), 0o600)
    code
  end

  defp initialize(ctx) do
    owner = %{
      "code" => String.trim(File.read!(Path.join(ctx.dir, "setup.code"))),
      "organization" => "Компания",
      "name" => "Владелец",
      "login" => "root",
      "password" => ctx.pass
    }

    save(get("/"), "/setup", owner)
    sign_in("root", ctx.pass)
  end

  defp staff(login, offices, password) do
    staff = %{
      "name" => "person-" <> login,
      "login" => login,
      "role" => "employee",
      "office_ids" => offices
    }

    if password, do: Map.put(staff, "password", password), else: staff
  end

  defp sign_in(login, password),
    do: get("/", post(get("/"), "/login", %{"login" => login, "password" => password}))

  defp get(path, session \\ nil), do: request(:get, path, session)
  defp save(session, path, params), do: assert(post(session, path, params).status == 303)

  defp post(session, path, params) do
    [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, session.resp_body)
    request(:post, path, session, Map.put(params, "_csrf_token", csrf))
  end

  defp request(method, path, session, params \\ %{}) do
    conn = conn(method, @home <> path, Plug.Conn.Query.encode(params))
    conn = if session, do: recycle_cookies(conn, session), else: conn

    conn
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> Router.call([])
  end

  defp cleanup(schema) do
    schema = DatabaseConfig.schema!(false, schema)
    {:ok, repo} = Repo.start_link(qa_schema: schema)

    for part <- ~w(_clients _computers _structure _personnel _positions _catalog _org) ++ [""],
        do: DB.run(Repo, "DROP SCHEMA IF EXISTS #{schema}#{part} CASCADE")

    Supervisor.stop(repo)
  end
end
