defmodule PerimetrBase.DriveLimitsTest do
  # What people see when a folder or the disk of the server is full.
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn
  alias PerimetrBase.{DB, DatabaseConfig, Drive, DriveDocs, I18n, Locale, Repo, Router}
  alias PerimetrDrive, as: D

  if System.get_env("BASE_DRIVE_QA") != "1", do: @moduletag(:skip)
  @moduletag :tmp_dir
  @moduletag timeout: 180_000
  @lockinfo ~s(<D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>)

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    schema = "qa_test_" <> random(16)
    code = random(32)
    File.write!(Path.join(dir, "setup.code"), code <> "\n")
    File.chmod!(Path.join(dir, "setup.code"), 0o600)
    previous = System.get_env("CLOUD_DOCS_ORIGIN")
    System.put_env("CLOUD_DOCS_ORIGIN", "https://10.0.0.9:8443")

    on_exit(fn ->
      if previous,
        do: System.put_env("CLOUD_DOCS_ORIGIN", previous),
        else: System.delete_env("CLOUD_DOCS_ORIGIN")

      {:ok, repo} = Repo.start_link(qa_schema: DatabaseConfig.schema!(false, schema))
      for part <- ~w(_structure _personnel _positions _catalog _org), do: drop(schema <> part)
      drop(schema)
      Supervisor.stop(repo)
    end)

    start_supervised!({PerimetrBase, dir: dir, http: false, qa_schema: schema})
    pass = random(32)

    owner = %{"code" => code, "organization" => "Компания", "name" => "Владелец"}
    save(get("/"), "/setup", Map.merge(owner, %{"login" => "root", "password" => pass}))
    admin = sign_in("root", pass)
    save(admin, "/offices", %{"name" => "Home"})

    for login <- ~w(worker reader) do
      person = %{"name" => "person-" <> login, "login" => login, "role" => "employee"}
      save(admin, "/employees", Map.merge(person, %{"office_ids" => ["1"], "password" => pass}))
    end

    worker = sign_in("worker", pass)
    {:ok, ctx} = Drive.context(get_session(worker, "sid"))
    d = Drive.handle()
    {:ok, root} = D.create_folder(d, ctx.session, nil, "Shared")
    {:ok, folder} = D.create_folder(d, ctx.session, root.id, "full")
    {:ok, file} = D.upload(d, ctx.session, folder.id, "word.docx", document("one"))

    %{
      d: d,
      s: ctx.session,
      drive: ctx,
      pass: pass,
      worker: worker,
      root: root.id,
      folder: folder.id,
      doc: file,
      dav: dav_client(worker, root.id)
    }
  end

  test "WebDAV answers 507 for a new entry in a full folder and still takes versions", t do
    fill(t, t.folder, 1998)

    # One free place and two clients at once.
    race =
      for name <- ["full/a", "full/b"],
          do: Task.async(fn -> t.dav.("PUT", name, "x", [{"if-none-match", "*"}]).status end)

    assert race |> Task.await_many(20_000) |> Enum.sort() == [201, 507]
    assert t.dav.("PUT", "outside", "new", []).status == 201
    [tag] = get_resp_header(t.dav.("HEAD", "outside", "", []), "etag")

    refused = [
      t.dav.("PUT", "full/late", "x", []),
      t.dav.("MKCOL", "full/late", "", []),
      t.dav.("LOCK", "full/late", @lockinfo, []),
      t.dav.("MOVE", "outside", "", [{"destination", url("/dav/full/late")}, {"if-match", tag}])
    ]

    for reply <- refused do
      assert reply.status == 507
      assert reply.resp_body =~ ~s(<P:folder-limit xmlns:P="urn:perimetr:drive">2000<)
      refute reply.resp_body =~ "sufficient-disk-space"
    end

    assert t.dav.("COPY", "outside", "", [{"destination", url("/dav/full/late")}]).status == 405
    [tag] = get_resp_header(t.dav.("HEAD", "full/word.docx", "", []), "etag")
    assert t.dav.("PUT", "full/word.docx", "two", [{"if-match", tag}]).status == 204
    assert t.dav.("GET", "full/word.docx", "", []).resp_body == "two"

    headers = [{"destination", url("/dav/moved")}]
    assert t.dav.("MOVE", "full/word.docx", "", headers).status == 201
    assert t.dav.("PUT", "full/late", "x", []).status == 201
  end

  test "a folder over the limit opens by WebDAV and in the browser until it is sorted out", t do
    fill(t, t.folder, 2004)
    list = t.dav.("PROPFIND", "full/", "", [{"depth", "1"}])
    assert list.status == 207
    assert length(Regex.scan(~r/<D:response>/, list.resp_body)) == 2006
    assert list.resp_body =~ "/dav/full/word.docx"

    seen = pages("/drive?folder=" <> t.folder, t.worker)
    assert length(seen) == 2005
    assert Enum.uniq(seen) == seen

    move = &t.dav.("MOVE", "full/fill-#{&1}", "", [{"destination", url("/dav/fill-#{&1}")}])
    assert t.dav.("MKCOL", "full/late", "", []).status == 507
    for n <- 1..6, do: assert(move.(n).status == 201)
    assert t.dav.("MKCOL", "full/late", "", []).status == 201
    assert t.dav.("MKCOL", "full/later", "", []).status == 507
  end

  test "the browser names the reason in every language, for each way to add an entry", t do
    {:ok, gone} = D.upload(t.d, t.s, t.folder, "gone", "x")
    {:ok, _} = D.trash(t.d, t.s, gone.id, 1)
    fill(t, t.folder, 1999)
    transfer = %{"parent" => t.folder, "name" => "big", "size" => "2000000", "op" => "start"}

    for {code, _} <- Locale.languages() do
      page = get("/drive?folder=" <> t.folder, language(t.worker, code))

      text =
        Locale.with_locale({code, code}, fn ->
          I18n.t("drive.folder_full", %{"limit" => 2000})
        end)

      assert text =~ "2000"

      for {path, params} <- [
            {"/drive/folder", %{"parent" => t.folder, "name" => "late"}},
            {"/drive/undelete", %{"id" => gone.id}}
          ] do
        reply = post(page, path, params)
        assert reply.status == 507
        assert reply.resp_body =~ escaped(text)
      end

      reply = upload(page, t.folder, "late", "x")
      assert reply.status == 507
      assert reply.resp_body =~ escaped(text)
      reply = post(page, "/drive/transfer", transfer)
      assert reply.status == 507
      assert Jason.decode!(reply.resp_body) == %{"error" => text}
    end
  end

  test "edits of a document in a full folder are published, a conflict copy goes one up", t do
    fill(t, t.folder, 1999)
    {:ok, cap} = DriveDocs.issue(t.drive, t.doc.id, 1)
    save = %{expected: 1, data: document("two")}

    # The journal tells the save, but not whose it is and of which file.
    on_exit(fn -> Logger.delete_module_level(DriveDocs) end)
    Logger.put_module_level(DriveDocs, :notice)
    fun = fn -> assert {:ok, %{version: 2}} = DriveDocs.call(:save, cap, save) end
    log = ExUnit.CaptureLog.capture_log(fun)
    assert log =~ "[notice] Docs: document saved, docx, version 2\n"
    for secret <- ["word", "worker", "person-", cap, t.doc.id], do: refute(log =~ secret)

    {:ok, _} = D.upload_version(t.d, t.s, t.doc.id, 2, document("outside"))
    data = document("three")
    begin = %{expected: 2, total: byte_size(data), request_id: random(32)}
    assert {:ok, %{upload: id}} = DriveDocs.call(:recovery_begin, cap, begin)
    assert {:ok, _} = DriveDocs.call(:recovery_chunk, cap, %{upload: id, offset: 0, data: data})
    finish = %{upload: id, expected: 2, total: byte_size(data)}
    assert {:ok, %{id: copy, version: 1}} = DriveDocs.call(:recovery_finish, cap, finish)
    assert {:ok, %{bytes: ^data}} = D.download(t.d, t.s, copy)
    root = t.root
    assert {:ok, %{parent_id: ^root}} = D.stat(t.d, t.s, copy)
    assert {:ok, %{version: 3}} = D.stat(t.d, t.s, t.doc.id)
  end

  test "a full disk refuses new data everywhere, keeps the old and takes new again", t do
    {:ok, gone} = D.upload(t.d, t.s, t.root, "gone", "x")
    {:ok, _} = D.trash(t.d, t.s, gone.id, 1)
    {:ok, cap} = DriveDocs.issue(t.drive, t.doc.id, 1)
    [tag] = get_resp_header(t.dav.("HEAD", "full/word.docx", "", []), "etag")
    rows = "SELECT (SELECT count(*) FROM perimetr_drive.uploads WHERE workspace_id=$1) AS u,"
    rows = rows <> "(SELECT count(*) FROM perimetr_drive.nodes WHERE workspace_id=$1) AS n"
    before = DB.one(Repo, rows, [t.drive.workspace])

    disk(:full)

    for reply <- [
          t.dav.("PUT", "new", "x", []),
          t.dav.("PUT", "full/word.docx", "two", [{"if-match", tag}]),
          t.dav.("MKCOL", "new", "", []),
          t.dav.("LOCK", "new", @lockinfo, [])
        ] do
      assert reply.status == 507
      assert reply.resp_body =~ "<D:sufficient-disk-space/>"
    end

    for {code, _} <- Locale.languages() do
      page = get("/drive?folder=" <> t.root, language(t.worker, code))
      text = Locale.with_locale({code, code}, fn -> I18n.t("drive.no_space") end)

      for reply <- [
            post(page, "/drive/folder", %{"parent" => t.root, "name" => "new"}),
            upload(page, t.root, "new", "x")
          ] do
        assert reply.status == 507
        assert reply.resp_body =~ escaped(text)
      end

      start = %{"parent" => t.root, "name" => "new", "size" => "2000000", "op" => "start"}
      reply = post(page, "/drive/transfer", start)
      assert reply.status == 507
      assert Jason.decode!(reply.resp_body) == %{"error" => text}
    end

    save = %{expected: 1, data: document("two")}
    assert {:error, :no_space} = DriveDocs.call(:save, cap, save)
    assert {:error, :no_space} = DriveDocs.call(:begin, cap, %{expected: 1, total: 9})

    # Everything that was there can be read, listed and moved. Nothing new remains.
    assert t.dav.("GET", "full/word.docx", "", []).resp_body == document("one")
    assert t.dav.("PROPFIND", "", "", [{"depth", "1"}]).status == 207
    assert get("/drive/history?id=" <> t.doc.id, t.worker).status == 200
    assert DB.one(Repo, rows, [t.drive.workspace]) == before
    save(t.worker, "/drive/undelete", %{"id" => gone.id})

    disk(:free)
    assert t.dav.("PUT", "new", "x", []).status == 201
    assert t.dav.("PUT", "full/word.docx", "two", [{"if-match", tag}]).status == 204
    assert t.dav.("GET", "full/word.docx", "", []).resp_body == "two"
  end

  test "a transfer that fails half way leaves nothing behind on a full disk", t do
    uploads = "SELECT count(*) AS n FROM perimetr_drive.uploads WHERE workspace_id=$1"
    block = :binary.copy("x", D.block_size())
    root = t.root
    target = {:dav, root, ["big"], %{none: "*"}}

    # The disk fills up between two blocks.
    {:ok, %{id: id}} = D.begin_upload(t.d, t.s, {:new, root, "web"}, 3 * D.block_size())
    {:ok, next} = D.chunk(t.d, t.s, id, 0, block)
    disk(:full)
    assert {:error, :no_space} = D.chunk(t.d, t.s, id, next, block)
    disk(:free)
    assert {:ok, _} = D.chunk(t.d, t.s, id, next, block)
    assert %{"n" => 1} = DB.one(Repo, uploads, [t.drive.workspace])

    # WebDAV never resumes, so its blocks must not wait for their expiry.
    length = [{"content-length", to_string(byte_size(block) + 9)}]
    assert t.dav.("PUT", "cut", block, length).status == 409
    assert %{"n" => 1} = DB.one(Repo, uploads, [t.drive.workspace])
    assert {:error, :unauthorized} = D.begin_upload(t.d, "dav:x", target, nil)
  end

  test "PostgreSQL without space rolls back completely and the answer says why", t do
    inject = fn table, condition ->
      Repo.query!("""
      CREATE FUNCTION no_space() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
        RAISE EXCEPTION 'could not extend file' USING ERRCODE='53100'; END $$
      """)

      Repo.query!(
        "CREATE TRIGGER no_space AFTER INSERT ON #{table} FOR EACH ROW WHEN (#{condition}) EXECUTE FUNCTION no_space()"
      )
    end

    remove = fn -> Repo.query!("DROP FUNCTION no_space() CASCADE") end

    # The last statement of a publication fails after the version was written.
    inject.("audit", "NEW.event LIKE 'drive.edit.%'")
    {:ok, cap} = DriveDocs.issue(t.drive, t.doc.id, 1)
    save = %{expected: 1, data: document("two")}
    assert {:error, :no_space} = DriveDocs.call(:save, cap, save)
    assert {:ok, [%{version: 1}]} = D.versions(t.d, t.s, t.doc.id)
    assert {:ok, %{version: 1}} = D.download(t.d, t.s, t.doc.id)
    remove.()
    assert {:ok, %{version: 2}} = DriveDocs.call(:save, cap, save)

    # Pages outside the Drive tell it too.
    inject.("sessions", "true")
    reply = post(get("/"), "/login", %{"login" => "worker", "password" => t.pass})
    assert reply.status == 507
    assert reply.resp_body == I18n.t("drive.no_space")
    remove.()
  end

  ## Helpers

  # The free space that the Drive sees, without touching the real disk.
  defp disk(state) do
    if state == :full,
      do: Application.put_env(:perimetr_base, :drive_reserve, Integer.pow(2, 60)),
      else: Application.delete_env(:perimetr_base, :drive_reserve)

    on_exit(fn -> Application.delete_env(:perimetr_base, :drive_reserve) end)
  end

  # Direct rows: no interface creates more than the limit.
  defp fill(t, folder, count) do
    %{num_rows: ^count} =
      Repo.query!(
        """
        INSERT INTO perimetr_drive.nodes(workspace_id,id,root_id,parent_id,name,name_key,content_key)
        SELECT $1, md5(random()::text || n), $2, $3, 'fill-' || n, 'fill-' || n, ''
        FROM generate_series(1,$4::int) n
        """,
        [t.drive.workspace, t.root, folder, count]
      )
  end

  # Every entry of a folder, page by page, as a person follows the link.
  defp pages(path, session) do
    page = get(path, session)
    assert page.status == 200
    ids = Regex.scan(~r/class="contact"><a href="\/drive[^"]*=([0-9a-f]{32})"/, page.resp_body)
    ids = for [_, id] <- ids, do: id

    case Regex.run(~r/href="(\/drive\?after=[^"]+)"/, page.resp_body) do
      [_, next] -> ids ++ pages(String.replace(next, "&amp;", "&"), session)
      nil -> ids
    end
  end

  defp document(text), do: <<"PK", 3, 4, text::binary>>
  defp random(n), do: Base.encode16(:crypto.strong_rand_bytes(n), case: :lower)
  defp drop(schema), do: DB.run(Repo, "DROP SCHEMA IF EXISTS #{schema} CASCADE")
  defp url(path), do: "http://127.0.0.1:47631" <> path
  defp escaped(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  defp sign_in(login, password),
    do: get("/", post(get("/"), "/login", %{"login" => login, "password" => password}))

  defp language(session, code) do
    chosen = post(session, "/language", %{"locale" => code, "return_to" => "/drive"})
    get("/drive", chosen)
  end

  defp get(path, session \\ nil), do: request(:get, path, session, %{})
  defp save(session, path, params), do: assert(post(session, path, params).status == 303)

  defp csrf(session) do
    [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, session.resp_body)
    csrf
  end

  defp post(session, path, params),
    do: request(:post, path, session, Map.put(params, "_csrf_token", csrf(session)))

  defp request(method, path, session, params) do
    conn = conn(method, url(path), Plug.Conn.Query.encode(params))
    conn = if session, do: recycle_cookies(conn, session), else: conn

    conn
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> Router.call([])
  end

  defp upload(session, parent, name, data) do
    field = &"--qa\r\nContent-Disposition: form-data; name=\"#{&1}\"\r\n\r\n#{&2}\r\n"
    file = "form-data; name=\"file\"; filename=\"#{name}\"\r\nContent-Type: text/plain"

    body =
      field.("_csrf_token", csrf(session)) <>
        field.("parent", parent) <>
        "--qa\r\nContent-Disposition: #{file}\r\n\r\n#{data}\r\n--qa--\r\n"

    conn(:post, url("/drive/upload"), body)
    |> recycle_cookies(session)
    |> put_req_header("content-length", to_string(byte_size(body)))
    |> put_req_header("content-type", "multipart/form-data; boundary=qa")
    |> Router.call([])
  end

  defp dav_client(session, root) do
    page = post(session, "/drive/device", %{"root" => root})
    [_, secret] = Regex.run(~r/<code id="device-password">([\w-]+)<\/code>/, page.resp_body)
    auth = "Basic " <> Base.encode64(root <> ":" <> secret)

    fn method, path, body, headers ->
      conn(method, url("/dav/" <> path), body)
      |> put_req_header("authorization", auth)
      |> then(fn c -> Enum.reduce(headers, c, fn {k, v}, c -> put_req_header(c, k, v) end) end)
      |> Router.call([])
      |> Map.put(:req_headers, [])
    end
  end
end
