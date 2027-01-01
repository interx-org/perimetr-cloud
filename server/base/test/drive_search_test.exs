Code.require_file("cloud/office_fixtures.exs", __DIR__)

defmodule PerimetrBase.DriveSearchTest do
  # Words inside of documents: the queue, the rights and what people see.
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn
  import PerimetrCloud.OfficeFixtures, only: [package: 3]
  alias PerimetrBase.{DB, DatabaseConfig, Drive, DriveSearch, I18n, Locale, Repo, Router}
  alias PerimetrCloud.Office.Text
  alias PerimetrDrive, as: D

  if System.get_env("BASE_DRIVE_QA") != "1", do: @moduletag(:skip)
  @moduletag :tmp_dir
  @moduletag timeout: 180_000
  @home "http://127.0.0.1:47631"

  defmodule Reader do
    @moduledoc "The real one, except for files that a test calls special."
    def limit, do: Text.limit()
    def all_kinds, do: Text.all_kinds()

    def kinds do
      case Application.get_env(:perimetr_base, :no_kinds, []) do
        :raise -> raise "broken"
        gone -> Text.all_kinds() -- gone
      end
    end

    def read(ext, data) do
      send(:search_test, {:read, data})

      case data do
        "hang" <> _ -> Process.sleep(:infinity)
        "kill" <> _ -> Process.exit(self(), :kill)
        "raise" <> rest -> raise "broken" <> rest
        "again" <> _ -> {:error, :failed}
        "locked" <> _ -> {:error, :protected}
        "%PDF-scan" -> {:ok, ""}
        # No text file, so its words are not known before they are read.
        "%PDF-\xFF" <> text -> {:ok, text}
        _ -> Text.read(ext, data)
      end
    end
  end

  setup %{tmp_dir: dir} do
    Process.register(self(), :search_test)
    File.chmod!(dir, 0o700)
    schema = "qa_test_" <> random(16)
    code = random(32)
    File.write!(Path.join(dir, "setup.code"), code <> "\n")
    File.chmod!(Path.join(dir, "setup.code"), 0o600)
    cloud = Application.get_env(:perimetr_base, :cloud)
    Application.put_env(:perimetr_base, :cloud, Keyword.put(cloud, :text, Reader))
    Application.put_env(:perimetr_base, :drive_search, pause: 50, again: 0)

    on_exit(fn ->
      Application.put_env(:perimetr_base, :cloud, cloud)
      for key <- [:drive_search, :no_kinds], do: Application.delete_env(:perimetr_base, key)
      {:ok, repo} = Repo.start_link(qa_schema: DatabaseConfig.schema!(false, schema))

      for part <-
            ~w(_clients _search _computers _structure _personnel _positions _catalog _org) ++ [""],
          do: DB.run(Repo, "DROP SCHEMA IF EXISTS #{schema}#{part} CASCADE")

      Supervisor.stop(repo)
    end)

    ctx = %{dir: dir, schema: schema, pass: random(32)}
    boot(ctx)
    owner = %{"code" => code, "organization" => "Компания", "name" => "Владелец"}
    save(get("/"), "/setup", Map.merge(owner, %{"login" => "root", "password" => ctx.pass}))
    admin = sign_in("root", ctx.pass)
    save(admin, "/offices", %{"name" => "Home"})

    for login <- ~w(worker reader) do
      person = %{"name" => "person-" <> login, "login" => login, "role" => "employee"}

      save(
        admin,
        "/employees",
        Map.merge(person, %{"office_ids" => ["1"], "password" => ctx.pass})
      )
    end

    ctx = Map.merge(ctx, people(ctx)) |> Map.put(:admin, admin)
    {:ok, root} = D.create_folder(Drive.handle(), ctx.s, nil, "Общая")
    {:ok, folder} = D.create_folder(Drive.handle(), ctx.s, root.id, "Договоры 2026")
    Map.merge(ctx, %{root: root.id, folder: folder.id})
  end

  defp boot(ctx),
    do: start_supervised!({PerimetrBase, dir: ctx.dir, http: false, qa_schema: ctx.schema})

  defp people(ctx) do
    [worker, reader] = for login <- ~w(worker reader), do: sign_in(login, ctx.pass)
    [s, r] = for page <- [worker, reader], do: session(page)
    %{worker: worker, reader: reader, s: s, r: r}
  end

  defp session(page) do
    {:ok, %{session: session}} = Drive.context(get_session(page, "sid"))
    session
  end

  ## Finding

  test "a document is found by forms of its words, by their beginning and by a number", t do
    file = put(t, "Скан 17.docx", word("Договор аренды с ООО «Василёк», счёт INV-2026/0042."))
    other = put(t, "Письмо.txt", "Договорились о встрече. Аренда зала. Kira sözleşmesi")
    settled(t)

    for q <- ["договоры аренды", "АРЕНДОЙ", "василек", "Василёк", "васил", "0042"],
        do: assert(file in ids(t.s, q), q)

    for q <- ["INV-2026/0042", "inv-2026/00", "счета"], do: assert(ids(t.s, q) == [file], q)

    for q <- ["sözleşmeleri", "SÖZLEŞME", "sozlesme", "встречи"],
        do: assert(ids(t.s, q) == [other], q)

    # The dictionary leaves a letter of these endings behind.
    bill = put(t, "3.txt", "Araç faturası ödendi, kitabı verildi")
    settled(t)

    for q <- ~w(fatura faturalar faturasının FATURASI kitap kitaplar),
        do: assert(ids(t.s, q) == [bill], q)

    for q <- ~w(sözleşmesi sözleşmesinin sözleşmeler), do: assert(ids(t.s, q) == [other], q)

    for q <- ["договор собака", "026/0042", "2026/0043"], do: assert(ids(t.s, q) == [], q)
  end

  test "names count as before, together with the words inside", t do
    file = put(t, "Ромашка_акт-5.txt", "оплата услуг")
    settled(t)

    for q <- ["ромашк", "машка", "АКТ-5", "ромашка оплаты", "_акт-", "5.tx"],
        do: assert(ids(t.s, q) == [file], q)

    assert ids(t.s, "договоры 2026") == [t.folder]
    assert ids(t.s, "%") == []
    # A new name counts at once and does not read the file again.
    flush()
    d = Drive.handle()
    {:ok, node} = D.stat(d, t.s, file)
    path = &["Договоры 2026", &1]
    tag = %{match: D.etag(node)}

    {:ok, _} =
      D.path(d, t.s, t.root, path.("Ромашка_акт-5.txt"), {:move, path.("Лютик.txt")}, tag)

    assert ids(t.s, "ромашка") == []
    assert ids(t.s, "лютик оплата") == [file]
    refute_receive {:read, _}, 300
  end

  test "the best matches come first, in pages, with their number", t do
    far = put(t, "1.txt", "договор " <> String.duplicate("иное слово ", 300) <> "аренда")
    near = put(t, "2.txt", "о договоре аренды")
    named = put(t, "Договор аренды.txt", "пусто")
    settled(t)
    assert ids(t.s, "договор аренды") == [named, near, far]

    for n <- 1..60, do: put(t, "много #{n}.txt", "повтор")
    settled(t)
    assert {:ok, %{total: 60, items: first}} = find(t.s, "повтор")
    assert {:ok, %{total: 60, items: second}} = find(t.s, "повтор", 2)
    assert {length(first), length(second)} == {50, 10}
    assert Enum.uniq_by(first ++ second, & &1.id) |> length() == 60
    assert {:ok, %{items: []}} = find(t.s, "повтор", 3)

    for page <- [0, -1, 1000, "1"],
        do: assert({:error, :invalid_input} = find(t.s, "повтор", page))
  end

  test "words of one question may stand in different parts of a long document", t do
    long = "начало " <> String.duplicate("заполнитель ", 9000) <> " конец"
    file = put(t, "длинный.txt", long)
    settled(t)
    assert ids(t.s, "начало конец") == [file]
    assert %{"n" => n} = one("SELECT count(*) AS n FROM #{t.schema}_search.texts")
    assert n > 5
  end

  test "a file above one megabyte is read from its blocks", t do
    data = String.duplicate("слово ", 200_000) <> " последнее"
    total = byte_size(data)
    target = {:new, t.folder, "большой.txt"}
    {:ok, %{id: id}} = D.begin_upload(Drive.handle(), t.s, target, total)

    for at <- 0..(total - 1)//D.block_size(),
        do:
          {:ok, _} =
            D.chunk(
              Drive.handle(),
              t.s,
              id,
              at,
              binary_part(data, at, min(D.block_size(), total - at))
            )

    {:ok, %{id: file}} = D.publish(Drive.handle(), t.s, target, total, id)
    settled(t)
    assert ids(t.s, "последнего") == [file]
  end

  ## Versions

  test "an old text is not found from the moment of the new version", t do
    file = put(t, "черновик.docx", word("секретное прошлое"))
    settled(t)
    assert ids(t.s, "секретное") == [file]

    paused(t, fn ->
      {:ok, _} = D.upload_version(Drive.handle(), t.s, file, 1, word("открытое настоящее"))
      assert ids(t.s, "секретное") == []
      assert {:ok, %{waiting: 1}} = find(t.s, "черновик")
      # The older version is not read any more, only the newest one.
      {:ok, _} = D.upload_version(Drive.handle(), t.s, file, 2, word("третье"))
    end)

    settled(t)
    assert ids(t.s, "третье") == [file]
    for q <- ["секретное", "открытое"], do: assert(ids(t.s, q) == [])
    # Restoring the first version makes it the current text again.
    {:ok, _} = D.restore(Drive.handle(), t.s, file, 1, 3)
    settled(t)
    assert ids(t.s, "секретное") == [file]
    assert ids(t.s, "третье") == []
    assert %{"n" => 1} = one("SELECT count(*) AS n FROM #{t.schema}_search.texts")
  end

  ## Rights

  test "a closed document shows in nothing, access counts at once in both directions", t do
    file = put(t, "Тайна.docx", word("пароль от сейфа"))
    settled(t)
    nothing = {:ok, %{total: 0, waiting: 0, items: []}}
    grant = %{"root" => t.root, "target" => "3", "role" => "read"}

    seen = fn -> {find(t.r, "сейфа"), find(t.r, "тайна"), find(t.r, "договоры")} end
    assert seen.() == {nothing, nothing, nothing}
    page = get("/drive?q=" <> URI.encode_www_form("сейфа"), t.reader).resp_body
    for secret <- ["Тайна", "пароль от", file, "Общая"], do: refute(page =~ secret)

    save(t.worker, "/drive/grant", grant)
    assert ids(t.r, "сейфа") == [file]
    save(t.worker, "/drive/revoke", grant)
    assert seen.() == {nothing, nothing, nothing}

    save(t.worker, "/drive/grant", grant)
    save(t.admin, "/employees/3/status", %{"active" => "0"})
    assert find(t.r, "сейфа") == {:error, :unauthorized}
    # A password of a network drive opens one folder only and no search.
    assert {:error, :unauthorized} =
             find("dav:" <> t.root <> ":" <> String.duplicate("x", 43), "сейфа")
  end

  test "the bin hides a document and gives it back without reading it again", t do
    file = put(t, "акт.docx", word("выполненные работы"))
    settled(t)
    flush()
    d = Drive.handle()
    {:ok, _} = D.trash(d, t.s, file, 1)
    assert {:ok, %{total: 0}} = find(t.s, "работы")
    {:ok, _} = D.undelete(d, t.s, file)
    assert ids(t.s, "работы") == [file]

    {:ok, _} = D.trash(d, t.s, t.folder, nil)
    assert {:ok, %{total: 0, waiting: 0}} = find(t.s, "работы")
    {:ok, _} = D.undelete(d, t.s, t.folder)
    assert ids(t.s, "работы") == [file]
    refute_receive {:read, _}, 300
  end

  ## The queue

  test "a file that cannot be read stops nobody and can still be opened", t do
    Application.put_env(:perimetr_base, :drive_search, pause: 50, time: 1_000, again: 0)
    bad = for x <- ~w(hang kill raise again locked), do: {x, put(t, x <> ".doc", x <> " data")}
    broken = put(t, "повреждён.docx", "PK\x03\x04 broken")
    scan = put(t, "скан.pdf", "%PDF-scan")
    good = put(t, "целый.docx", word("живой текст"))
    assert eventually(fn -> ids(t.s, "живой") == [good] end)
    settled(t)

    for {name, id} <- bad ++ [{"повреждён", broken}, {"скан", scan}] do
      assert {:ok, %{items: [%{id: ^id, state: state, snippet: []}], waiting: 0}} =
               find(t.s, name)

      assert state ==
               %{"locked" => :protected, "скан" => :empty}[name] || state == :failed

      assert {:ok, %{bytes: _}} = D.download(Drive.handle(), t.s, id)
    end

    # Three attempts for what may have been bad luck, one for the rest.
    counts = Enum.frequencies(all_read())
    assert counts["raise data"] == 3 and counts["kill data"] == 3 and counts["hang data"] == 3
    assert counts["again data"] == 3 and counts["locked data"] == 1
    assert counts["PK\x03\x04 broken"] == 1 and counts["%PDF-scan"] == 1
    # The service itself has not noticed.
    assert Process.alive?(Process.whereis(PerimetrBase.Gate))

    # A new version gets new attempts.
    {:ok, _} = D.upload_version(Drive.handle(), t.s, elem(hd(bad), 1), 1, word("починен"))
    settled(t)
    assert ids(t.s, "починен") == [elem(hd(bad), 1)]
  end

  test "the journal never tells what is in a document", t do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        put(t, "a.doc", "raise секрет")
        settled(t)
      end)

    assert log =~ "reading a document failed (RuntimeError)"
    for secret <- ["секрет", "broken", "a.doc"], do: refute(log =~ secret)
  end

  test "a queue that breaks does not take the site with it", t do
    site = Process.whereis(PerimetrBase.Endpoint)
    Application.put_env(:perimetr_base, :no_kinds, :raise)
    file = put(t, "a.txt", String.duplicate("слово ", 1000) <> "последнее")
    Process.sleep(300)
    assert Process.whereis(PerimetrBase.Endpoint) == site
    assert ids(t.s, "a.txt") == [file]

    # The database is away for a moment, or a table is.
    Application.delete_env(:perimetr_base, :no_kinds)
    DB.run(Repo, "ALTER TABLE #{t.schema}_search.files RENAME TO gone")
    Process.sleep(300)
    DB.run(Repo, "ALTER TABLE #{t.schema}_search.gone RENAME TO files")
    settled(t)
    assert ids(t.s, "последние") == [file]
    assert Process.whereis(PerimetrBase.Endpoint) == site
  end

  test "files for the engine wait for it, the others do not", t do
    Application.put_env(:perimetr_base, :no_kinds, ~w(doc xls ppt pdf))
    pdf = put(t, "a.pdf", "%PDF-\xFFсчёт на оплату")
    file = put(t, "b.txt", "оплата получена")
    assert eventually(fn -> ids(t.s, "оплата") == [file] end)
    assert eventually(fn -> match?({:ok, %{waiting: 1}}, find(t.s, "оплата")) end)
    assert ids(t.s, "оплата") == [file]
    Application.delete_env(:perimetr_base, :no_kinds)
    assert eventually(fn -> Enum.sort(ids(t.s, "оплата")) == Enum.sort([file, pdf]) end)
  end

  test "pictures and archives are not read, a file above the limit neither", t do
    put(t, "фото.png", "\x89PNG")
    put(t, "без имени", "x")

    paused(t, fn ->
      # A version of that size without its bytes.
      size = Text.limit() + 1
      big = put(t, "огромный.txt", "x")
      {:ok, %{workspace: w}} = Drive.context(get_session(t.worker, "sid"))

      for {sql, args} <- [
            {"INSERT INTO perimetr_drive.uploads(workspace_id,id,account_id,anchor,target,total,received,published) VALUES ($1,'big','2',$2,'t',$3,$3,true)",
             [w, big, size]},
            {"INSERT INTO perimetr_drive.versions(workspace_id,file_id,version,upload_id,object_size) VALUES ($1,$2,2,'big',$3)",
             [w, big, size]},
            {"UPDATE perimetr_drive.nodes SET head=2 WHERE workspace_id=$1 AND id=$2", [w, big]}
          ],
          do: 1 = DB.run(Repo, sql, args)
    end)

    settled(t)
    assert {:ok, %{items: [%{state: :large}]}} = find(t.s, "огромный")
    assert {:ok, %{waiting: 0, items: [%{state: nil}]}} = find(t.s, "фото")
    refute_receive {:read, _}, 200
  end

  test "while the disk is nearly full nothing is written", t do
    on_exit(fn -> Application.delete_env(:perimetr_base, :drive_reserve) end)

    file =
      ExUnit.CaptureLog.with_log(fn ->
        file =
          paused(t, fn ->
            file = put(t, "место.txt", "тесно")
            Application.put_env(:perimetr_base, :drive_reserve, Integer.pow(2, 60))
            file
          end)

        Process.sleep(400)
        assert %{"n" => 0} = one("SELECT count(*) AS n FROM #{t.schema}_search.texts")
        Application.delete_env(:perimetr_base, :drive_reserve)
        settled(t)
        file
      end)
      |> elem(0)

    assert ids(t.s, "тесная") == [file]
  end

  ## Start, update and copies

  test "files from before the update are read once, after a restart nothing again", t do
    file = put(t, "старый.docx", word("давний документ"))
    settled(t)
    stop_supervised!(PerimetrBase)
    offline(t, "DROP SCHEMA #{t.schema}_search CASCADE")
    flush()
    boot(t)
    t = Map.merge(t, people(t))
    settled(t)
    assert ids(t.s, "давнего") == [file]
    assert length(all_read()) == 1

    stop_supervised!(PerimetrBase)
    boot(t)
    t = Map.merge(t, people(t))
    refute_receive {:read, _}, 500
    assert ids(t.s, "давнего") == [file]
  end

  test "stored words of another build, or none after a move, are made anew", t do
    file = put(t, "a.txt", "содержимое")
    settled(t)

    for sql <- [
          "UPDATE #{t.schema}_search.installation SET schema_digest='other'",
          # What a dump without these rows leaves.
          "TRUNCATE #{t.schema}_search.installation, #{t.schema}_search.files, #{t.schema}_search.texts"
        ] do
      stop_supervised!(PerimetrBase)
      offline(t, sql)
      boot(t)
      t = Map.merge(t, people(t))
      settled(t)
      assert ids(t.s, "содержимым") == [file]
    end
  end

  test "the previous build may have worked in between", t do
    file = put(t, "a.txt", "первая")
    settled(t)
    stop_supervised!(PerimetrBase)
    # It knows nothing of the stored words and leaves no note about its versions.
    offline(
      t,
      "INSERT INTO perimetr_drive.versions(workspace_id,file_id,version,payload) SELECT workspace_id,id,2,'вторая'::bytea FROM perimetr_drive.nodes WHERE id='#{file}'"
    )

    offline(t, "UPDATE perimetr_drive.nodes SET head=2 WHERE id='#{file}'")
    boot(t)
    t = Map.merge(t, people(t))
    settled(t)
    assert ids(t.s, "вторая") == [file]
    assert ids(t.s, "первая") == []
  end

  ## What people see

  test "the page shows the folder and the words, and nothing of a document is markup", t do
    file = put(t, "Письмо.txt", "до <script>alert(1)</script> & договор аренды <img src=x> после")
    put(t, "скан.pdf", "%PDF-scan")
    settled(t)
    body = get("/drive?q=" <> URI.encode_www_form("договоры script"), t.worker).resp_body

    assert body =~
             "&lt;<mark>script</mark>&gt;alert(1)&lt;/<mark>script</mark>&gt; &amp; <mark>договор</mark> аренды &lt;img src=x&gt;"

    refute body =~ "<script>alert"
    refute body =~ "<img"
    assert body =~ ~s(href="/drive/download?id=#{file}")
    assert body =~ ~s(<a href="/drive?folder=#{t.folder}">Общая / Договоры 2026</a>)

    for {code, _} <- Locale.languages() do
      page = post(t.worker, "/language", %{"locale" => code, "return_to" => "/drive"})
      body = get("/drive?q=" <> URI.encode_www_form("скан"), page).resp_body

      Locale.with_locale({code, code}, fn ->
        assert body =~ escaped(I18n.t("drive.no_text"))
        assert body =~ escaped(I18n.t("drive.found", %{"count" => 1}))
      end)
    end

    empty = get("/drive?q=" <> URI.encode_www_form("нетакогослова"), t.worker).resp_body
    assert empty =~ escaped(I18n.t("drive.not_found"))
    assert get("/drive?q=x&page=0", t.worker).status == 422
    assert get("/drive?q=x&page=abc", t.worker).status == 422
  end

  test "the page of results leads to the next one", t do
    for n <- 1..51, do: put(t, "#{n}.txt", "повтор")
    settled(t)
    q = URI.encode_www_form("повтор")
    first = get("/drive?q=" <> q, t.worker).resp_body
    assert first =~ ~s(href="/drive?page=2&amp;q=#{q}")
    second = get("/drive?page=2&q=" <> q, t.worker).resp_body
    assert length(Regex.scan(~r/class="contact"/, second)) == 1
    refute second =~ "page=3"
  end

  test "the desktop program asks the same with its token", t do
    file = put(t, "акт.docx", word("договор аренды <b>"))
    settled(t)
    login = %{"login" => "worker", "password" => t.pass, "device" => "Mac"}
    token = app("/app/login", login, []) |> json() |> Map.fetch!("token")
    bearer = [{"authorization", "Bearer " <> token}]

    assert %{"total" => 1, "waiting" => 0, "items" => [item]} =
             json(app("/app/search", %{"q" => "договоры аренды"}, bearer))

    assert item == %{
             "id" => file,
             "kind" => "file",
             "name" => "акт.docx",
             "version" => 1,
             "path" => ["Общая", "Договоры 2026", "акт.docx"],
             "state" => "done",
             "snippet" => [["договор", true], [" ", false], ["аренды", true], [" <b>", false]]
           }

    assert json(app("/app/search", %{"q" => "договоры", "page" => 2}, bearer))["items"] == []

    for bad <- [
          %{},
          %{"q" => ""},
          %{"q" => 5},
          %{"q" => "x", "page" => 0},
          %{"q" => "x", "y" => 1}
        ],
        do: assert(app("/app/search", bad, bearer).status == 422)

    assert app("/app/search", %{"q" => "x"}, []).status == 401

    # A shared folder has the label that the program shows and that its path needs.
    save(t.worker, "/drive/grant", %{"root" => t.root, "target" => "3", "role" => "read"})
    token = app("/app/login", %{login | "login" => "reader"}, []) |> json() |> Map.fetch!("token")
    found = json(app("/app/search", %{"q" => "аренда"}, [{"authorization", "Bearer " <> token}]))
    assert [%{"path" => ["Общая (person-worker)", "Договоры 2026", "акт.docx"]}] = found["items"]
  end

  ## Helpers

  defp word(text),
    do: package("word/document.xml", "<w:p><w:t>#{escaped(text)}</w:t></w:p>", [])

  defp put(t, name, bytes) do
    {:ok, %{id: id}} = D.upload(Drive.handle(), t.s, t.folder, name, bytes)
    id
  end

  defp find(session, q, page \\ 1), do: DriveSearch.find(session, q, page)

  defp ids(session, q) do
    {:ok, %{items: items, total: total}} = find(session, q)
    assert total == length(items) or total > 50
    Enum.map(items, & &1.id)
  end

  # Until nothing waits any more.
  defp settled(t) do
    done = fn ->
      {:ok, %{waiting: waiting}} = find(t.s, "x")
      waiting == 0
    end

    assert eventually(done, 600)
  end

  # The queue stands still while `work` runs.
  defp paused(_, work) do
    Application.put_env(:perimetr_base, :no_kinds, Text.all_kinds())
    Process.sleep(300)
    result = work.()
    Application.delete_env(:perimetr_base, :no_kinds)
    result
  end

  defp eventually(check, left \\ 200) do
    cond do
      check.() -> true
      left == 0 -> false
      true -> Process.sleep(50) && eventually(check, left - 1)
    end
  end

  defp flush do
    all_read()
    :ok
  end

  defp all_read do
    receive do
      {:read, data} -> [data | all_read()]
    after
      0 -> []
    end
  end

  defp one(sql), do: DB.one(Repo, sql)

  defp offline(t, sql) do
    {:ok, repo} = Repo.start_link(qa_schema: DatabaseConfig.schema!(false, t.schema))
    DB.run(Repo, sql)
    Supervisor.stop(repo)
  end

  defp random(n), do: Base.encode16(:crypto.strong_rand_bytes(n), case: :lower)
  defp escaped(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  defp app(path, params, headers) do
    conn = conn(:post, @home <> path, Jason.encode!(params))
    headers = [{"origin", @home}, {"content-type", "application/json"} | headers]
    Enum.reduce(headers, conn, fn {k, v}, c -> put_req_header(c, k, v) end) |> Router.call([])
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)

  defp sign_in(login, password),
    do: get("/", post(get("/"), "/login", %{"login" => login, "password" => password}))

  defp get(path, session \\ nil) do
    conn(:get, @home <> path)
    |> then(&if(session, do: recycle_cookies(&1, session), else: &1))
    |> Router.call([])
  end

  defp post(page, path, params) do
    [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, page.resp_body)
    body = Plug.Conn.Query.encode(Map.put(params, "_csrf_token", csrf))

    conn(:post, @home <> path, body)
    |> recycle_cookies(page)
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> Router.call([])
  end

  defp save(page, path, params), do: assert(post(page, path, params).status == 303)
end
