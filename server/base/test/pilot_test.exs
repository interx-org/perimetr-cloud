Code.require_file("cloud/office_fixtures.exs", __DIR__)

Code.require_file("support/firm.exs", __DIR__)

defmodule PerimetrBase.PilotTest do
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn
  alias PerimetrBase.{DB, DatabaseConfig, Firm, Repo, Router, Storage}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    schema = test_schema()
    ctx = %{dir: dir, code: provision(dir), pass: random(), schema: schema}
    boot(ctx)
    on_exit(fn -> cleanup(schema) end)
    ctx
  end

  test "browser language, override and reset survive real router requests", ctx do
    for {code, _} <- PerimetrBase.Locale.languages() do
      first =
        conn(:get, url("/")) |> put_req_header("accept-language", "#{code}-XX") |> Router.call([])

      assert first.status == 200
      assert first.resp_body =~ ~s(<html lang="#{code}")
      assert first.resp_body =~ localized(code, "setup.title")
    end

    page = get("/")
    assert request(:post, url("/language"), page, %{"locale" => "ar"}).status == 403
    assert post(page, "/language", %{"locale" => "bad"}).status == 400
    switch = post(page, "/language", %{"locale" => "ar", "return_to" => "//example.org"})
    assert switch.status == 303
    assert get_resp_header(switch, "location") == ["/"]
    arabic = get("/", switch)
    assert arabic.resp_body =~ ~s(<html lang="ar" dir="rtl">)
    reset = post(arabic, "/language", %{"locale" => "auto"})
    assert reset.status == 303

    auto =
      conn(:get, url("/"))
      |> recycle_cookies(reset)
      |> put_req_header("accept-language", "fr-CA")
      |> Router.call([])

    assert auto.resp_body =~ ~s(<html lang="fr")
    admin = initialize(ctx)

    for {code, _} <- PerimetrBase.Locale.languages() do
      pref =
        post(admin, "/language", %{
          "locale" => code,
          "return_to" => "/manage",
          "catalog" => "staff"
        })

      assert get_resp_header(pref, "location") == ["/manage?catalog=staff"]
      manage = get("/manage?catalog=staff", pref)
      assert manage.status == 200
      assert manage.resp_body =~ ~s(<html lang="#{code}")
      assert manage.resp_body =~ localized(code, "tab.staff")
      assert get("/", manage).resp_body =~ localized(code, "nav.contacts")
    end
  end

  defp localized(code, key) do
    File.read!("priv/i18n/#{code}.json")
    |> Jason.decode!()
    |> Map.fetch!(key)
    |> Phoenix.HTML.html_escape()
    |> Phoenix.HTML.safe_to_string()
  end

  test "cloud onboarding describes the organization and file module", ctx do
    setup = get("/")
    assert setup.resp_body =~ "<title>Периметр Облако</title>"
    assert setup.resp_body =~ "Периметр <span>Облако</span>"
    assert setup.resp_body =~ "Создайте файловое облако для организации"
    assert setup.resp_body =~ "Диск входит в бесплатную версию"

    # The first page promises files only where the Drive is on.
    {shown, hidden} =
      if System.get_env("BASE_DRIVE_QA") == "1",
        do: {"setup.drive", "setup.directory"},
        else: {"setup.directory", "setup.drive"}

    assert setup.resp_body =~ localized("ru", shown)
    refute setup.resp_body =~ localized("ru", hidden)

    refute setup.resp_body =~ ~r/баз[ау]/iu
    assert setup.resp_body =~ "<button>Создать облако</button>"
    assert post(setup, "/setup", owner(ctx)).status == 303
    assert get("/").resp_body =~ "Вход в облако"
  end

  test "the pilot uses PostgreSQL and a private test schema", ctx do
    assert Repo.__adapter__() == Ecto.Adapters.Postgres

    assert [%{"db" => "perimetr_base_qa", "namespace" => schema}] =
             rows("SELECT current_database() AS db, current_schema() AS namespace")

    assert schema == ctx.schema
  end

  test "incidental requests preserve the setup form token", ctx do
    page = get("/")
    icon = get("/favicon.ico", page)
    [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, page.resp_body)

    assert request(:post, url("/setup"), icon, Map.put(owner(ctx), "_csrf_token", csrf)).status ==
             303

    assert [%{"role" => "owner"}] = rows("SELECT role FROM users")
  end

  test "a setup race commits exactly one owner and consumes the code", ctx do
    first = get("/")
    assert first.resp_body =~ ~s(action="/setup")
    post(first, "/setup", %{owner(ctx) | "code" => random()})
    assert rows("SELECT id FROM users") == []

    statuses =
      [first, get("/"), get("/"), get("/")]
      |> Enum.with_index()
      |> Task.async_stream(
        fn {page, index} ->
          post(page, "/setup", %{owner(ctx) | "login" => "owner#{index}"}).status
        end,
        max_concurrency: 4,
        timeout: 15_000
      )
      |> Enum.sort()

    assert statuses == [ok: 303, ok: 403, ok: 403, ok: 403]
    assert [%{"id" => 1, "role" => "owner"}] = rows("SELECT id, role FROM users")

    drive = if System.get_env("BASE_DRIVE_QA") == "1", do: ["drive.qa.initialized"], else: []

    clients = if drive == [], do: [], else: ["clients.initialized"]

    assert Enum.map(rows("SELECT event FROM audit ORDER BY id"), & &1["event"]) ==
             drive ++
               ~w(positions.initialized personnel.initialized structure.initialized) ++
               clients ++ ["owner.setup"]

    assert [%{"count" => 1}] = rows("SELECT count(*) FROM used_codes")
    refute File.exists?(Path.join(ctx.dir, "setup.code"))
    assert post(get("/"), "/setup", owner(ctx)).status == 403
    assert [%{"role" => "owner"}] = rows("SELECT role FROM users")
    assert get("/").resp_body =~ ~s(action="/login")
  end

  test "only loopback, signed sessions, CSRF, expiry and logout", ctx do
    assert %{status: 200, resp_body: "ok"} = get("/health")
    assert request(:get, "http://outside.invalid/").status == 403
    assert request(:get, "http://localhost:47631/health").status == 200
    page = get("/")
    assert request(:post, url("/setup"), page, owner(ctx)).status == 403
    other = get("/")
    [_, token] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, other.resp_body)

    assert request(:post, url("/setup"), page, Map.put(owner(ctx), "_csrf_token", token)).status ==
             403

    assert post(page, "/setup", owner(ctx)).status == 303
    login = get("/")
    [cookie] = get_resp_header(login, "set-cookie")
    assert cookie =~ "HttpOnly"
    assert cookie =~ "SameSite=Strict"
    assert get_resp_header(login, "content-security-policy") |> hd() =~ "default-src 'none'"
    admin = sign_in("root", ctx.pass)
    assert get("/manage", admin).status == 200
    assert post(admin, "/logout", %{}).status == 303
    assert logged_out?(admin)
    assert post(admin, "/organization", %{"name" => "Запрещено"}).status == 403
    admin = sign_in("root", ctx.pass)
    1 = DB.run(Repo, "UPDATE sessions SET expires = 0")
    assert logged_out?(admin)
  end

  test "inline saves acknowledge commits, distinguish errors and keep normal forms", ctx do
    admin = initialize(ctx)
    page = get("/manage", admin)
    [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, page.resp_body)

    submit = fn name, token ->
      body = Plug.Conn.Query.encode(%{"name" => name, "_csrf_token" => token})

      conn(:post, url("/offices"), body)
      |> recycle_cookies(page)
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> put_req_header("accept", "application/json")
      |> Router.call([])
    end

    saved = submit.("Север", csrf)
    assert saved.status == 200
    assert Jason.decode!(saved.resp_body) == %{"id" => "1", "saved" => true}
    assert get_resp_header(saved, "location") == []
    assert submit.("Север", csrf).status == 422
    assert submit.("Юг", random()).status == 403
    assert [%{"name" => "Север"}] = rows("SELECT name FROM offices")
    assert page.resp_body =~ "role=\"status\""
    [csp] = get_resp_header(page, "content-security-policy")
    assert csp =~ "connect-src 'self'"
    assert csp =~ "script-src 'nonce-"
    refute csp =~ "unsafe-inline"
    assert post(page, "/offices", %{"name" => "Запад"}).status == 303
    assert post(admin, "/logout", %{}).status == 303
    assert submit.("Юг", csrf).status == 403
  end

  test "staff tab shows department and prefills only a new owner's staff card", ctx do
    admin = initialize(ctx)
    save(admin, "/departments", %{"name" => "Логистика"})
    save(admin, "/departments", %{"name" => "Продажи"})
    pass = random()
    save(admin, "/employees", Map.put(staff("testuser", [], pass), "department_id", "1"))
    page = get("/manage?catalog=staff", admin).resp_body
    assert page =~ ~s(id="select-staff" checked)
    assert page =~ ~s(data-department="1")
    assert page =~ ~s(id="tab-staff")
    assert page =~ "person-testuser"
    new = get("/employees/new?department_id=2", admin).resp_body
    assert new =~ ~s(value="2" selected>Продажи)
    assert get("/employees/new?department_id=999", admin).status == 400
    existing = get("/employees/2?department_id=2", admin).resp_body
    assert existing =~ ~s(value="1" selected>Логистика)
    user = sign_in("testuser", pass)
    assert get("/manage?catalog=staff", user).status == 403
    assert get("/employees/new?department_id=2", user).status == 403
  end

  test "owner can delete unused entries but stale or unconfirmed requests cannot", ctx do
    admin = initialize(ctx)
    page = get("/manage", admin)
    assert String.contains?(page.resp_body, ~s(phx-submit="save-catalog"))
    assert String.contains?(page.resp_body, "data-phx-session=")
    assert page.resp_body =~ ~s(role="tablist")
    assert length(Regex.scan(~r/role="tabpanel"/, page.resp_body)) == 6
    assert page.resp_body =~ ~s(id="select-entities" checked)
    selected = get("/manage?catalog=offices", admin).resp_body
    assert selected =~ ~s(id="select-offices" checked)
    refute selected =~ ~s(id="select-entities" checked)

    for {table, event} <- [
          {"entities", "entity"},
          {"offices", "office"},
          {"departments", "department"}
        ] do
      save(admin, "/#{table}", %{"name" => "Тест"})
      path = "/#{table}/1/delete"
      assert request(:post, url(path), admin, %{"confirm" => "yes"}).status == 403
      post(admin, path, %{"original" => "Тест"})
      post(admin, path, %{"original" => "Не то", "confirm" => "yes"})
      assert [%{"id" => 1}] = rows("SELECT id FROM #{table}")
      delete = %{"original" => "Тест", "confirm" => "yes"}
      assert post(admin, path, delete).status == 303
      assert rows("SELECT id FROM #{table}") == []
      assert [%{"target" => 1}] = rows("SELECT target FROM audit WHERE event = '#{event}.delete'")
      save(admin, "/#{table}", %{"name" => "Тест"})
      post(admin, path, delete)
      assert [%{"id" => id}] = rows("SELECT id FROM #{table}")
      assert id > 1
    end
  end

  test "catalog deletion protects all references, including blocked staff, and checks role",
       ctx do
    admin = initialize(ctx)
    save(admin, "/entities", %{"name" => "Тест"})
    save(admin, "/offices", %{"name" => "Тест", "entity_id" => "1"})
    save(admin, "/departments", %{"name" => "Тест"})
    pass = random()
    save(admin, "/employees", Map.put(staff("other", ["1"], pass), "department_id", "1"))
    other = sign_in("other", pass)
    delete = %{"original" => "Тест", "confirm" => "yes"}
    assert post(other, "/offices/1/delete", delete).status == 403
    save(admin, "/employees/2/status", %{"active" => "0"})

    for table <- ~w(entities offices departments) do
      denied = post(admin, "/#{table}/1/delete", delete)
      assert get("/manage", denied).resp_body =~ "Нельзя удалить"
      assert [%{"id" => 1}] = rows("SELECT id FROM #{table}")
    end

    assert rows("SELECT id FROM audit WHERE event LIKE '%.delete'") == []
    assert [%{"office_id" => 1}] = rows("SELECT office_id FROM memberships")
  end

  test "fallback cannot overwrite an office after its entity changes", ctx do
    admin = initialize(ctx)
    save(admin, "/entities", %{"name" => "Компания"})
    save(admin, "/offices", %{"name" => "Север", "entity_id" => "1"})

    save(admin, "/offices/1", %{
      "name" => "Север",
      "original" => "Север",
      "old_entity" => "",
      "entity_id" => ""
    })

    assert [%{"entity_id" => 1}] = rows("SELECT entity_id FROM offices")
  end

  test "owner profile is private, versioned, audited and survives reopening v1", ctx do
    admin = initialize(ctx)
    path = "/manage?catalog=organization"
    page = get(path, admin)
    assert page.resp_body =~ ~s(id="select-organization" checked)
    assert page.resp_body =~ ~s(phx-submit="organization")
    assert page.resp_body =~ ~s(name="version" value="1")
    assert page.resp_body =~ ~s(value="Компания")
    assert page.resp_body =~ "Администраторы"
    core = rows("SELECT version, schema_digest FROM settings")
    table = "#{ctx.schema}_org.profile"

    profile = %{
      "name" => "Новая",
      "version" => "1",
      "activity" => "<b>Склад</b>",
      "site" => "https://test.invalid",
      "domain" => "test.invalid",
      "phone" => "+7 000 123-45-67",
      "email" => "private@test.invalid",
      "country" => "Россия",
      "timezone" => "Europe/Moscow",
      "language" => "ru",
      "currency" => "RUB",
      "working_days" => ["1", "4"],
      "work_start" => "09:00",
      "work_end" => "17:30"
    }

    assert request(:post, url("/organization"), page, profile).status == 403
    save(page, "/organization", %{profile | "site" => "javascript:alert(1)"})
    save(page, "/organization", Map.delete(profile, "version"))
    assert [%{"version" => 1}] = rows("SELECT version FROM #{table}")
    assert [%{"organization" => "Компания"}] = rows("SELECT organization FROM settings")
    saved = post(page, "/organization", profile)
    assert get_resp_header(saved, "location") == [path]
    stale = post(page, "/organization", %{profile | "name" => "Старая", "email" => ""})
    assert get(path, stale).resp_body =~ "изменилась"
    assert [%{"organization" => "Новая"}] = rows("SELECT organization FROM settings")
    assert [%{"version" => 2, "metadata" => metadata}] = rows("SELECT * FROM #{table}")
    assert metadata == Map.drop(profile, ~w(name version))

    assert [%{"actor" => 1, "target" => 1}] =
             rows("SELECT actor,target FROM audit WHERE event = 'organization.profile.update'")

    for role <- ~w(manager employee) do
      pass = random()
      save(admin, "/employees", %{staff(role, [], pass) | "role" => role})
      viewer = sign_in(role, pass)
      assert get(path, viewer).status == 403
      assert post(viewer, "/organization", %{profile | "version" => "2"}).status == 403
      refute viewer.resp_body =~ "test.invalid"
      refute viewer.resp_body =~ "Склад"
    end

    stop_supervised!(PerimetrBase)
    boot(ctx)
    assert rows("SELECT version, schema_digest FROM settings") == core
    admin = sign_in("root", ctx.pass)
    html = get(path, admin).resp_body
    assert html =~ "private@test.invalid"
    assert html =~ "&lt;b&gt;Склад&lt;/b&gt;"
    assert html =~ ~s(name="version" value="2")
    audit = get("/audit", admin).resp_body
    for value <- ["test.invalid", "Новая", "Склад", profile["phone"]], do: refute(audit =~ value)
  end

  test "two edits with the same version commit one complete profile and one event", ctx do
    admin = initialize(ctx)
    [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, admin.resp_body)

    submit = fn value ->
      body =
        Plug.Conn.Query.encode(%{
          "_csrf_token" => csrf,
          "version" => "1",
          "name" => value,
          "activity" => value,
          "role" => "manager"
        })

      conn(:post, url("/organization"), body)
      |> recycle_cookies(admin)
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> put_req_header("accept", "application/json")
      |> Router.call([])
    end

    assert submit.(" ").status == 422

    results =
      ["Первый", "Второй"]
      |> Task.async_stream(fn value -> submit.(value).status end)
      |> Enum.sort()

    assert results == [ok: 200, ok: 409]

    assert [%{"version" => 2, "organization" => name, "metadata" => data}] =
             rows(
               "SELECT p.version, s.organization, p.metadata FROM settings s CROSS JOIN #{ctx.schema}_org.profile p"
             )

    assert data["activity"] == name
    refute Map.has_key?(data, "role")
    assert [%{"role" => "owner"}] = rows("SELECT role FROM users WHERE id = 1")

    assert [%{"count" => 1}] =
             rows("SELECT count(*) FROM audit WHERE event = 'organization.profile.update'")

    DB.run(Repo, "DROP SCHEMA #{ctx.schema}_org CASCADE")
    stop_supervised!(PerimetrBase)
    assert {:error, _} = start_supervised(child(ctx))
    inspect_schema(ctx)
    assert [] == rows("SELECT 1 FROM pg_namespace WHERE nspname = '#{ctx.schema}_org'")
  end

  test "an initialized v1 database gains only the profile schema after core verification", ctx do
    initialize(ctx)
    settings = rows("SELECT * FROM settings")
    DB.run(Repo, "DROP SCHEMA #{ctx.schema}_org CASCADE")
    stop_supervised!(PerimetrBase)
    boot(ctx)
    assert rows("SELECT * FROM settings") == settings
    assert [%{"version" => 1}] = rows("SELECT version FROM #{ctx.schema}_org.profile")
    assert get("/manage", sign_in("root", ctx.pass)).resp_body =~ ~s(value="Компания")
    DB.run(Repo, "DROP SCHEMA #{ctx.schema}_org CASCADE")
    DB.run(Repo, "UPDATE settings SET schema_digest = 'invalid'")
    stop_supervised!(PerimetrBase)
    assert {:error, _} = start_supervised(child(ctx))
    inspect_schema(ctx)
    assert [] == rows("SELECT 1 FROM pg_namespace WHERE nspname = '#{ctx.schema}_org'")
  end

  test "profile definition drift fails before session purge or recovery", ctx do
    initialize(ctx)
    DB.run(Repo, "ALTER TABLE #{ctx.schema}_org.profile ADD COLUMN unexpected text")
    stop_supervised!(PerimetrBase)
    marker = Path.join(ctx.dir, "RESTORE")
    File.touch!(marker)
    assert {:error, _} = start_supervised(child(ctx))
    inspect_schema(ctx)
    assert File.exists?(marker)
    assert [%{"count" => 1}] = rows("SELECT count(*) FROM sessions")
  end

  test "missing profile row is never silently reseeded", ctx do
    1 = DB.run(Repo, "DELETE FROM #{ctx.schema}_org.profile")
    stop_supervised!(PerimetrBase)
    assert {:error, _} = start_supervised(child(ctx))
    inspect_schema(ctx)
    assert [] == rows("SELECT * FROM #{ctx.schema}_org.profile")
  end

  test "noncanonical private metadata stops reopening", ctx do
    DB.run(Repo, ~s(UPDATE #{ctx.schema}_org.profile SET metadata = '{"name":"duplicate"}'))
    stop_supervised!(PerimetrBase)
    assert {:error, _} = start_supervised(child(ctx))
  end

  test "organization, separate entity, office, department and escaped HTML", ctx do
    admin = initialize(ctx)
    save(admin, "/organization", %{"name" => "Новая", "version" => "1"})
    save(admin, "/entities", %{"name" => "ООО Один"})
    save(admin, "/entities/1", %{"name" => "ООО Два"})
    save(admin, "/offices", %{"name" => "Центр", "entity_id" => "1"})
    save(admin, "/offices/1", %{"name" => "Север", "entity_id" => "1"})
    save(admin, "/departments", %{"name" => "Склад"})
    save(admin, "/departments/1", %{"name" => "<em>Сбыт</em>"})
    page = get("/manage", admin).resp_body

    for name <- ["Новая", "ООО Два", "Север", "&lt;em&gt;Сбыт&lt;/em&gt;"] do
      assert page =~ name
    end

    refute page =~ "<em>Сбыт</em>"
    assert [%{"entity_id" => 1}] = rows("SELECT entity_id FROM offices")
    assert get("/audit", admin).resp_body =~ "department.update"
  end

  test "directory filtering, phone flags, membership, role and access revocation", ctx do
    admin = initialize(ctx)
    for name <- ["Юг", "Запад", "Восток"], do: save(admin, "/offices", %{"name" => name})
    save(admin, "/departments", %{"name" => "Поддержка"})
    pass = random()

    peer =
      Map.merge(staff("peer", ["2"], pass), %{
        "work_phone" => "111-222",
        "mobile" => "333-444",
        "work_visible" => "1",
        "department_id" => "1",
        "job_title" => "Мастер",
        "email" => "peer@example.invalid"
      })

    user = staff("user", ["1", "2"], pass)
    save(admin, "/employees", user)
    save(admin, "/employees", peer)
    save(admin, "/employees", staff("far", ["3"], pass))
    assert get("/employees/new", admin).resp_body =~ ~s(name="office_ids[]")
    editor = get("/employees/2", admin).resp_body
    assert editor =~ ~s(action="/employees/2/password")
    assert editor =~ ~s(action="/employees/2/status")
    assert editor =~ "отзывает его доступ к общим папкам"
    assert editor =~ ~s(data-confirm="Блокировка)
    refute editor =~ pass
    member = sign_in("user", pass)
    page = member.resp_body

    for visible <- [
          "person-user",
          "person-peer",
          "111-222",
          "Поддержка",
          "Мастер",
          "peer@example.invalid"
        ],
        do: assert(page =~ visible)

    for hidden <- ["person-far", "333-444", "/manage"], do: refute(page =~ hidden)
    refute get("/?q=333-444", member).resp_body =~ "person-peer"
    refute get("/?q=peer", member).resp_body =~ "person-user"

    for path <- ["/audit", "/manage", "/employees/3", "/employees/new"],
        do: assert(get(path, member).status == 403)

    assert post(member, "/employees/3", peer).status == 403
    assert post(member, "/employees/2/status", %{"active" => "0"}).status == 403

    save(admin, "/employees/2", %{user | "office_ids" => ["1"]})
    assert logged_out?(member)
    member = sign_in("user", pass)
    refute member.resp_body =~ "person-peer"
    save(admin, "/employees/2", %{user | "role" => "manager"})
    assert logged_out?(member)
    manager = sign_in("user", pass)
    assert manager.resp_body =~ "person-far"
    refute manager.resp_body =~ "333-444"
    assert post(manager, "/employees/3/password", %{"password" => random()}).status == 403

    save(
      admin,
      "/employees/3",
      peer |> Map.delete("work_visible") |> Map.put("mobile_visible", "1")
    )

    updated = get("/", manager).resp_body
    assert updated =~ "333-444"
    refute updated =~ "111-222"
    save(admin, "/employees/3/status", %{"active" => "0"})
    refute get("/", manager).resp_body =~ "person-peer"
    save(admin, "/employees/2/status", %{"active" => "0"})
    assert logged_out?(manager)
    blocked_editor = get("/employees/2", admin).resp_body
    assert blocked_editor =~ "доступ к общим папкам"
    assert blocked_editor =~ "выдаётся заново"
  end

  test "invalid membership rolls back, owner immutable, password changes revoke every session",
       ctx do
    admin = initialize(ctx)
    pass = random()
    save(admin, "/employees", staff("one", [], pass))
    save(admin, "/employees", staff("two", [], pass))
    [first, second] = rows("SELECT password_hash FROM users WHERE id <> 1 ORDER BY id")
    refute first == second
    assert byte_size(first["password_hash"]) == 96
    a = sign_in("one", pass)
    b = sign_in("one", pass)
    refute a.resp_body =~ "person-two"
    post(admin, "/employees/2", staff("changed", ["999"], pass))
    post(admin, "/employees/1", staff("changed", [], pass))
    post(admin, "/employees/1/status", %{"active" => "0"})
    post(admin, "/employees/1/password", %{"password" => random()})
    post(admin, "/employees", Map.put(staff("fake", [], pass), "role", "owner"))

    assert [%{"login" => "root"}, %{"login" => "one"}, %{"login" => "two"}] =
             rows("SELECT login FROM users ORDER BY id")

    assert get("/manage", admin).status == 200
    assert get("/password", a).resp_body =~ ~s(name="current_password")
    next = random()
    save(a, "/password", %{"current_password" => pass, "password" => next})
    assert logged_out?(a) and logged_out?(b)
    c = sign_in("one", next)
    save(admin, "/employees/2/password", %{"password" => random()})
    assert logged_out?(c)
    audit = get("/audit", admin).resp_body
    for secret <- [ctx.code, ctx.pass, pass, next], do: refute(audit =~ secret)
  end

  test "restore gates durably even without a code, rejects reuse and wipes staff credentials",
       ctx do
    admin = initialize(ctx)
    pass = random()
    save(admin, "/positions", %{"name" => "Tester"})

    save(
      admin,
      "/employees",
      Map.merge(staff("one", [], pass), %{
        "position_id" => "1",
        "position_ack" => ["1:1"],
        "details" => %{"personnel_number" => "000712"}
      })
    )

    assert inline(admin, "/offices", %{
             "name" => "Office",
             "details" => %{"manager_id" => "2", "city" => "PrivateCity"}
           }).status == 200

    assert inline(admin, "/positions/1", %{
             "name" => "Renamed",
             "catalog_version" => "1",
             "details" => %{"status" => "archived"}
           }).status == 200

    member = sign_in("one", pass)
    stop_supervised!(PerimetrBase)
    boot(ctx)
    assert logged_out?(admin) and logged_out?(member)
    admin = sign_in("root", ctx.pass)
    stop_supervised!(PerimetrBase)
    marker = Path.join(ctx.dir, "RESTORE")
    File.write!(marker, "")
    boot(ctx)
    refute File.exists?(marker)
    assert get("/", admin).resp_body =~ ~s(action="/recover")
    assert post(get("/"), "/login", %{"login" => "root", "password" => ctx.pass}).status == 403

    assert [%{"active" => 0, "password_hash" => nil}] =
             rows("SELECT active, password_hash FROM users WHERE role <> 'owner'")

    stop_supervised!(PerimetrBase)
    provision(ctx.dir, ctx.code)
    boot(ctx)
    post(get("/"), "/recover", %{"code" => ctx.code, "password" => random()})
    assert get("/").resp_body =~ ~s(action="/recover")
    stop_supervised!(PerimetrBase)
    code = provision(ctx.dir)
    boot(ctx)
    post(get("/"), "/recover", %{"code" => code, "password" => ctx.pass})
    assert get("/").resp_body =~ ~s(action="/recover")
    replacement = random()
    save(get("/"), "/recover", %{"code" => code, "password" => replacement})
    refute File.exists?(Path.join(ctx.dir, "setup.code"))
    assert denied?("root", ctx.pass)
    owner = sign_in("root", replacement)

    assert [%{"position_id" => 1, "snapshot" => "Tester", "assigned_version" => 1}] =
             rows("SELECT * FROM #{ctx.schema}_positions.staff")

    assert [%{"job_title" => "Tester", "active" => 0, "role" => "employee"}] =
             rows("SELECT job_title,active,role FROM users WHERE id=2")

    assert get("/employees/2", owner).resp_body =~ ~s(value="000712")
    assert get("/manage?catalog=offices&edit=1", owner).resp_body =~ "PrivateCity"
    assert [%{"manager_id" => 2}] = rows("SELECT manager_id FROM #{ctx.schema}_catalog.offices")
    assert rows("SELECT * FROM memberships") == []
    save(owner, "/employees/2/status", %{"active" => "1"})
    assert [%{"active" => 0}] = rows("SELECT active FROM users WHERE id = 2")
    assert denied?("one", pass)
    fresh = random()
    save(owner, "/employees/2/password", %{"password" => fresh})
    save(owner, "/employees/2/status", %{"active" => "1"})
    assert denied?("one", pass)
    assert sign_in("one", fresh).status == 200
  end

  test "login is throttled across browsers", ctx do
    initialize(ctx)
    for _ <- 1..20, do: post(get("/"), "/login", %{"login" => "unknown", "password" => random()})
    assert post(get("/"), "/login", %{"login" => "root", "password" => ctx.pass}).status == 429
  end

  test "storage preflight rejects unsafe directories and missing installation codes", ctx do
    dir = Path.join(ctx.dir, "empty")
    File.mkdir!(dir)
    File.chmod!(dir, 0o755)
    assert_raise RuntimeError, fn -> Storage.prepare!(dir) end
    File.chmod!(dir, 0o700)
    stop_supervised!(PerimetrBase)
    fresh = %{ctx | dir: dir, schema: test_schema()}
    assert {:error, _} = start_supervised(child(fresh))
    File.write!(Path.join(dir, "setup.code"), random())
    assert {:error, _} = start_supervised(child(fresh))
    File.touch!(Path.join(dir, "RESTORE"))
    provision(dir)
    assert {:error, _} = start_supervised(child(fresh))
    inspect_schema(ctx)

    assert nil ==
             DB.one(Repo, "SELECT nspname FROM pg_namespace WHERE nspname = $1", [fresh.schema])
  end

  test "concurrent bootstraps install exactly one schema and settings row", ctx do
    stop_supervised!(PerimetrBase)
    fresh = %{ctx | schema: test_schema()}
    inspect_schema(fresh)
    on_exit(fn -> cleanup(fresh.schema) end)
    storage = Storage.prepare!(fresh.dir)

    results =
      1..2
      |> Task.async_stream(fn _ -> Storage.open!(storage) end,
        max_concurrency: 2,
        timeout: 15_000
      )
      |> Enum.to_list()

    assert results == [ok: :ok, ok: :ok]

    assert [%{"id" => 1, "version" => 1, "phase" => "setup"}] =
             rows("SELECT id, version, phase FROM settings")

    assert rows("SELECT id FROM users") == []
  end

  test "a concurrent login cannot leave a session after blocking", ctx do
    admin = initialize(ctx)
    pass = random()
    save(admin, "/employees", staff("race", [], pass))
    login = get("/")
    block = Task.async(fn -> post(admin, "/employees/2/status", %{"active" => "0"}) end)
    reply = post(login, "/login", %{"login" => "race", "password" => pass})
    assert Task.await(block, 15_000).status == 303
    assert reply.status == 303
    assert [%{"active" => 0}] = rows("SELECT active FROM users WHERE id = 2")
    assert [] = rows("SELECT digest FROM sessions WHERE user_id = 2")
    assert logged_out?(reply)
  end

  test "restart before setup keeps the installation usable", ctx do
    stop_supervised!(PerimetrBase)
    boot(ctx)
    initialize(ctx)
    assert [%{"version" => 1, "phase" => "active"}] = rows("SELECT version, phase FROM settings")
  end

  test "simultaneous catalog inserts allocate distinct IDs and stale edits lose", ctx do
    admin = initialize(ctx)

    tasks =
      1..4
      |> Task.async_stream(fn i ->
        post(admin, "/entities", %{"name" => "entity#{i}"}).status
      end)
      |> Enum.to_list()

    assert tasks == List.duplicate({:ok, 303}, 4)
    assert [%{"count" => 4}] = rows("SELECT count(DISTINCT id) FROM entities")
    [%{"name" => original}] = rows("SELECT name FROM entities WHERE id = 1")

    edits =
      1..2
      |> Task.async_stream(fn i ->
        post(admin, "/entities/1", %{"name" => "edit#{i}", "original" => original}).status
      end)
      |> Enum.to_list()

    assert edits == [ok: 303, ok: 303]
    assert [%{"count" => 1}] = rows("SELECT count(*) FROM audit WHERE event = 'entity.update'")
  end

  test "unknown schema version preserves the restore request", ctx do
    admin = initialize(ctx)
    1 = DB.run(Repo, "UPDATE settings SET version = 2")
    assert post(admin, "/organization", %{"name" => "changed"}).status == 503
    stop_supervised!(PerimetrBase)
    marker = Path.join(ctx.dir, "RESTORE")
    File.touch!(marker)
    assert {:error, _} = start_supervised(child(ctx))
    assert File.exists?(marker)
    inspect_schema(ctx)

    assert [%{"version" => 2, "phase" => "active", "organization" => "Компания"}] =
             rows("SELECT version, phase, organization FROM settings")

    assert [%{"count" => 1}] = rows("SELECT count(*) FROM sessions")
    assert [] = rows("SELECT id FROM audit WHERE event = 'restore.gate'")
  end

  test "schema drift stops startup without recreating data", ctx do
    initialize(ctx)
    DB.run(Repo, "DROP TABLE memberships")
    stop_supervised!(PerimetrBase)
    assert {:error, _} = start_supervised(child(ctx))
    inspect_schema(ctx)
    assert [%{"login" => "root"}] = rows("SELECT login FROM users")
    assert [%{"missing" => true}] = rows("SELECT to_regclass('memberships') IS NULL AS missing")
  end

  test "a missing index stops restart even when tables and version are intact", ctx do
    initialize(ctx)
    DB.run(Repo, "DROP INDEX memberships_by_office")
    stop_supervised!(PerimetrBase)
    assert {:error, _} = start_supervised(child(ctx))
    inspect_schema(ctx)
    assert [%{"count" => 1}] = rows("SELECT count(*) FROM sessions")
  end

  test "private catalogs require owner and CSRF, survive legacy renames and reopen", ctx do
    admin = initialize(ctx)
    core = rows("SELECT * FROM settings")
    profile = rows("SELECT * FROM #{ctx.schema}_org.profile")
    schema = "#{ctx.schema}_catalog"
    pass = random()
    save(admin, "/employees", staff("worker", [], pass))
    save(admin, "/employees", %{staff("manager", [], pass) | "role" => "manager"})
    viewers = [sign_in("worker", pass), sign_in("manager", pass)]

    for {kind, details, private} <- [
          {"entities",
           %{
             "entity_type" => "ip",
             "full_name" => "<ИП>",
             "inn" => "010203040506",
             "manager_id" => "2",
             "accountant_id" => "3",
             "bank_1" => "PrivateBank",
             "bank_2" => "OtherBank",
             "account_1" => "00000000000000000001"
           }, "PrivateBank"},
          {"offices", %{"site_type" => "shop", "address" => "PrivateStreet", "manager_id" => "2"},
           "PrivateStreet"},
          {"departments",
           %{
             "responsibilities" => "PrivateTasks",
             "deputy_id" => "2",
             "manager_id" => "3",
             "office_ids" => ["1"],
             "entity_ids" => ["1"]
           }, "PrivateTasks"}
        ] do
      path = "/#{kind}"
      fields = %{"name" => kind, "details" => details}
      fields = if kind == "offices", do: Map.put(fields, "entity_id", "1"), else: fields
      assert request(:post, url(path), admin, fields).status == 403
      assert inline(admin, path, fields).status == 200
      edit = Map.merge(fields, %{"catalog_version" => "1", "details" => %{"phone" => "+12345"}})

      for viewer <- viewers do
        assert get("/manage?catalog=#{kind}&edit=1", viewer).status == 403
        assert inline(viewer, path, fields).status == 403
        assert inline(viewer, path <> "/1", edit).status == 403

        assert inline(viewer, path <> "/1/delete", %{"original" => kind, "confirm" => "yes"}).status ==
                 403
      end

      assert inline(admin, path <> "/1", fields).status == 409
      assert inline(admin, path <> "/1", edit).status == 200
      assert inline(admin, path <> "/1", edit).status == 409

      assert inline(admin, path <> "/1/delete", %{
               "original" => kind,
               "confirm" => "yes",
               "catalog_version" => "1"
             }).status == 409

      assert inline(admin, path <> "/1", %{"name" => kind <> " renamed"}).status == 200

      assert [%{"version" => 3, "manager_id" => manager, "metadata" => %{"phone" => "+12345"}}] =
               rows("SELECT * FROM #{schema}.#{kind}")

      assert to_string(manager) == details["manager_id"]

      for who <- [admin | viewers] do
        refute get("/", who).resp_body =~ private
        refute get("/?q=" <> private, who).resp_body =~ "<article"
      end

      refute get("/audit", admin).resp_body =~ private
    end

    assert [%{"entity_id" => 1}] = rows("SELECT entity_id FROM offices")
    assert rows("SELECT * FROM memberships") == []
    assert [%{"accountant_id" => 3}] = rows("SELECT accountant_id FROM #{schema}.entities")
    assert [%{"deputy_id" => 2}] = rows("SELECT deputy_id FROM #{schema}.departments")

    for table <- ~w(department_offices department_entities) do
      assert [%{"source_id" => 1, "target_id" => 1}] = rows("SELECT * FROM #{schema}.#{table}")
    end

    assert [%{"role" => "employee", "department_id" => nil}] =
             rows("SELECT role,department_id FROM users WHERE id=2")

    save(admin, "/employees/2/status", %{"active" => "0"})
    stop_supervised!(PerimetrBase)
    boot(ctx)
    assert rows("SELECT * FROM settings") == core
    assert rows("SELECT * FROM #{ctx.schema}_org.profile") == profile
    owner = sign_in("root", ctx.pass)

    for {kind, value} <- [
          {"entities", "OtherBank"},
          {"offices", "PrivateStreet"},
          {"departments", "PrivateTasks"}
        ] do
      page = get("/manage?catalog=#{kind}&edit=1", owner).resp_body
      assert page =~ value
      assert page =~ ~s(name="catalog_version" value="3")
      assert page =~ kind <> " renamed"
      assert page =~ "Дополнительные сведения"
    end

    assert get("/manage?catalog=entities&edit=1", owner).resp_body =~ "&lt;ИП&gt;"
  end

  test "links protect every target and invalid references or cycles roll back atomically", ctx do
    owner = initialize(ctx)

    for k <- ~w(entities offices departments), n <- 1..3 do
      assert inline(owner, "/#{k}", %{"name" => "r#{n}"}).status == 200
    end

    update = fn path, n, version, details ->
      inline(owner, "/#{path}/#{n}", %{
        "name" => "r#{n}",
        "catalog_version" => to_string(version),
        "details" => details
      }).status
    end

    assert update.("offices", 1, 1, %{"entity_ids" => ["1", "2"]}) == 200

    assert update.("departments", 1, 1, %{
             "office_ids" => ["1", "2"],
             "entity_ids" => ["2", "3"],
             "parent_id" => "2"
           }) == 200

    assert update.("departments", 2, 1, %{"parent_id" => "3"}) == 200

    for details <- [
          %{"parent_id" => "1"},
          %{"parent_id" => "3"},
          %{"parent_id" => "99"},
          %{"office_ids" => ["1", "99"]},
          %{"entity_ids" => ["99"]},
          %{"deputy_id" => "99"}
        ] do
      assert update.("departments", 3, 1, details) == 422
    end

    assert update.("entities", 1, 1, %{"accountant_id" => "99"}) == 422
    assert update.("offices", 1, 2, %{"manager_id" => "99"}) == 422

    assert [%{"version" => 1, "parent_id" => nil}] =
             rows("SELECT * FROM #{ctx.schema}_catalog.departments WHERE id=3")

    assert [%{"count" => 2}] = rows("SELECT count(*) FROM audit WHERE event='department.update'")

    for {kind, n, version} <- [
          {"entities", 1, 1},
          {"entities", 3, 1},
          {"offices", 2, 1},
          {"departments", 2, 2},
          {"departments", 3, 1}
        ] do
      assert inline(owner, "/#{kind}/#{n}/delete", %{
               "confirm" => "yes",
               "original" => "r#{n}",
               "catalog_version" => to_string(version)
             }).status == 409
    end

    assert update.("departments", 1, 2, %{"office_ids" => [""], "parent_id" => ""}) == 200

    assert inline(owner, "/offices/2/delete", %{
             "confirm" => "yes",
             "original" => "r2",
             "catalog_version" => "1"
           }).status == 200

    stop_supervised!(PerimetrBase)
    boot(ctx)
  end

  test "competing private edits commit one version, reject invalid input and protect deletion",
       ctx do
    owner = initialize(ctx)
    assert inline(owner, "/entities", %{"name" => "One"}).status == 200

    write = fn details ->
      inline(owner, "/entities/1", %{
        "name" => "One",
        "catalog_version" => "1",
        "details" => details
      })
    end

    bad = write.(%{"account_1" => "PrivateInvalid"})
    assert bad.status == 422
    refute bad.resp_body =~ "PrivateInvalid"

    fallback =
      post(owner, "/entities/1", %{
        "name" => "One",
        "catalog_version" => "1",
        "details" => %{"account_1" => "PrivateInvalid"}
      })

    assert get_resp_header(fallback, "location") == ["/manage?catalog=entities&edit=1"]
    refute get("/manage?catalog=entities&edit=1", fallback).resp_body =~ "PrivateInvalid"
    assert write.(%{"role" => "manager"}).status == 422

    results =
      ["First", "Second"]
      |> Task.async_stream(fn v ->
        write.(%{"full_name" => v, "bank_1" => v, "status" => "archived"}).status
      end)
      |> Enum.sort()

    assert results == [ok: 200, ok: 409]

    assert [%{"version" => 2, "metadata" => data}] =
             rows("SELECT * FROM #{ctx.schema}_catalog.entities")

    assert data["full_name"] in ~w(First Second)
    assert data["bank_1"] == data["full_name"]
    assert [%{"count" => 1}] = rows("SELECT count(*) FROM audit WHERE event='entity.update'")
    delete = %{"confirm" => "yes", "original" => "One"}
    assert inline(owner, "/entities/1/delete", delete).status == 409

    assert inline(owner, "/entities/1/delete", Map.put(delete, "catalog_version", "2")).status ==
             200

    assert rows("SELECT * FROM #{ctx.schema}_catalog.entities") == []
  end

  test "upgrade attaches existing IDs and primary without modifying v1 or ORG-01", ctx do
    initialize(ctx)
    DB.run(Repo, "DROP SCHEMA #{ctx.schema}_catalog CASCADE")
    DB.run(Repo, "INSERT INTO entities(name) VALUES ('Старое')")
    DB.run(Repo, "INSERT INTO offices(name,entity_id) VALUES ('Север',1)")
    DB.run(Repo, "INSERT INTO departments(name) VALUES ('Склад')")
    DB.audit(Repo, 1, "entity.create", 1)
    settings = rows("SELECT * FROM settings")
    profile = rows("SELECT * FROM #{ctx.schema}_org.profile")
    stop_supervised!(PerimetrBase)
    boot(ctx)
    assert rows("SELECT * FROM settings") == settings
    assert rows("SELECT * FROM #{ctx.schema}_org.profile") == profile
    owner = sign_in("root", ctx.pass)

    for k <- ~w(entities offices departments) do
      assert [%{"id" => 1, "version" => 1, "metadata" => %{}}] =
               rows("SELECT * FROM #{ctx.schema}_catalog.#{k}")
    end

    page = get("/manage?catalog=offices&edit=1", owner).resp_body
    assert page =~ ~s(value="1" selected>Старое)
    assert page =~ "Склад"
    assert inline(owner, "/offices/1", %{"name" => "Другой"}).status == 200
    assert [%{"entity_id" => 1}] = rows("SELECT entity_id FROM offices")
  end

  for {what, sql} <- [
        {"drift", "ALTER TABLE NAMESPACE.entities ADD COLUMN unexpected text"},
        {"missing companion", "DROP SCHEMA NAMESPACE CASCADE"},
        {"missing row", "DELETE FROM NAMESPACE.entities"},
        {"missing installation", "DELETE FROM NAMESPACE.installation"},
        {"wrong digest", "UPDATE NAMESPACE.installation SET schema_digest='wrong'"},
        {"invalid metadata", "UPDATE NAMESPACE.entities SET metadata='{\"extra\":1}'"},
        {"cycle", "UPDATE NAMESPACE.departments SET parent_id=3-id"}
      ] do
    test "catalog #{what} stops reopen before session purge or restore", ctx do
      owner = initialize(ctx)

      assert inline(owner, "/entities", %{
               "name" => "One",
               "details" => %{"bank_1" => "PrivateBank"}
             }).status == 200

      for name <- ~w(One Two), do: save(owner, "/departments", %{"name" => name})

      DB.run(
        Repo,
        String.replace(unquote(sql), "NAMESPACE", ctx.schema <> "_catalog", global: false)
      )

      stop_supervised!(PerimetrBase)
      marker = Path.join(ctx.dir, "RESTORE")
      File.touch!(marker)
      assert {:error, _} = start_supervised(child(ctx))
      inspect_schema(ctx)
      assert File.exists?(marker)
      assert [%{"count" => 1}] = rows("SELECT count(*) FROM sessions")
      assert [%{"phase" => "active"}] = rows("SELECT phase FROM settings")
    end
  end

  test "position templates are private, escaped, versioned, and never accept rights", ctx do
    owner = initialize(ctx)
    path = "/manage?catalog=positions&edit=1"

    new = %{
      "name" => "Мастер",
      "details" => %{
        "category" => "PrivateGroup",
        "responsibilities" => "PrivateTasks",
        "instruction" => "<script>PrivateText</script>\nТекст",
        "proposals" => ["all_contacts"]
      }
    }

    assert request(:post, url("/positions"), owner, new).status == 403
    assert inline(owner, "/positions", Map.put(new, "role", "manager")).status == 422
    assert inline(owner, "/positions", new).status == 200
    assert inline(owner, "/positions", new).status == 422
    edit = Map.put(new, "catalog_version", "1")
    remove = %{"confirm" => "yes", "original" => "Мастер", "catalog_version" => "1"}

    for role <- ~w(employee manager) do
      pass = random()
      save(owner, "/employees", %{staff(role, [], pass) | "role" => role})
      viewer = sign_in(role, pass)
      assert get(path, viewer).status == 403

      for {route, params} <- [
            {"/positions", new},
            {"/positions/1", edit},
            {"/positions/1/delete", remove},
            {"/employees/2", %{"position_id" => "1", "role" => "manager"}}
          ] do
        assert inline(viewer, route, params).status == 403
      end

      refute get("/", viewer).resp_body =~ "Private"
      refute get("/?q=Private", viewer).resp_body =~ "<article"
    end

    html = get(path, owner).resp_body
    assert html =~ ~s(id="select-positions" checked)
    assert html =~ "&lt;script&gt;PrivateText&lt;/script&gt;"
    assert html =~ "PrivateTasks"
    assert html =~ "PrivateGroup"
    bad = put_in(edit, ["details", "proposals"], ["PrivateDraft"])
    assert inline(owner, "/positions/1", bad).status == 422
    fallback = post(owner, "/positions/1", bad)
    assert get_resp_header(fallback, "location") == [path]
    refute get(path, fallback).resp_body =~ "PrivateDraft"
    assert inline(owner, "/positions/1", Map.put(edit, "record", "2")).status == 409
    assert inline(owner, "/positions/1", %{"name" => "No version"}).status == 409
    assert inline(owner, "/positions/1", new).status == 409

    assert [ok: 200, ok: 409] =
             1..2
             |> Task.async_stream(fn _ -> inline(owner, "/positions/1", edit).status end)
             |> Enum.sort()

    assert inline(owner, "/positions/1/delete", remove).status == 409

    assert inline(owner, "/positions/1/delete", %{
             remove
             | "catalog_version" => "2",
               "confirm" => "no"
           }).status == 422

    assert inline(owner, "/positions/1/delete", %{remove | "catalog_version" => "2"}).status ==
             200

    assert [
             %{"event" => "position.create"},
             %{"event" => "position.update"},
             %{"event" => "position.delete"}
           ] =
             rows(
               "SELECT event FROM audit WHERE event LIKE 'position.%' AND actor=1 AND target=1 ORDER BY id"
             )

    refute get("/audit", owner).resp_body =~ "Private"
    assert inline(owner, "/positions", new).status == 200
    assert [%{"id" => 2}] = rows("SELECT id FROM #{ctx.schema}_positions.positions")
  end

  test "assignment requires current review and staff version, snapshots titles and preserves rights",
       ctx do
    owner = initialize(ctx)
    schema = ctx.schema <> "_positions"
    save(owner, "/offices", %{"name" => "HQ"})
    save(owner, "/departments", %{"name" => "Ops"})
    pass = random()

    person =
      Map.merge(staff("worker", ["1"], pass), %{"department_id" => "1", "job_title" => "Manual"})

    save(owner, "/employees", person)
    save(owner, "/employees", staff("outside", [], pass))
    member = sign_in("worker", pass)

    save(owner, "/positions", %{"name" => "Lead", "details" => %{"proposals" => ["all_contacts"]}})

    pick = Map.merge(person, %{"position_id" => "1", "staff_version" => "1"})
    assert inline(owner, "/employees/2", pick).status == 422
    assert inline(owner, "/employees/2", Map.put(pick, "staff_id", "3")).status == 409
    reviewed = Map.put(pick, "position_ack", ["1:1"])
    assert inline(owner, "/employees/2", Map.delete(reviewed, "staff_version")).status == 409
    assert inline(owner, "/employees/2", %{reviewed | "role" => "owner"}).status == 422
    assert inline(owner, "/employees/2", %{reviewed | "position_id" => "99"}).status == 409

    assert inline(owner, "/employees/2", Map.put(reviewed, "permissions", ["all_contacts"])).status ==
             422

    assert [%{"job_title" => "Manual"}] = rows("SELECT job_title FROM users WHERE id=2")
    refute logged_out?(member)
    # Omitted office and department controls on a position selection must
    # not silently clear existing memberships.
    assert inline(owner, "/employees/2", Map.drop(reviewed, ~w(office_ids department_id))).status ==
             200

    assert [%{"office_id" => 1, "user_id" => 2}] = rows("SELECT * FROM memberships")
    assert [%{"department_id" => 1}] = rows("SELECT department_id FROM users WHERE id=2")
    assert logged_out?(member)
    assert inline(owner, "/employees/2", %{reviewed | "role" => "manager"}).status == 409
    assert inline(owner, "/employees/2", person).status == 409
    member = sign_in("worker", pass)
    refute member.resp_body =~ "person-outside"
    assert member.resp_body =~ "Lead"

    assert inline(owner, "/positions/1", %{"name" => "New", "catalog_version" => "1"}).status ==
             200

    assert inline(owner, "/employees/3", Map.merge(reviewed, %{"login" => "outside"})).status ==
             409

    assert inline(owner, "/positions/1", %{
             "name" => "New",
             "catalog_version" => "2",
             "details" => %{"status" => "archived"}
           }).status == 200

    assert inline(
             owner,
             "/employees/3",
             Map.merge(reviewed, %{"login" => "outside", "position_ack" => ["1:3"]})
           ).status == 409

    assert get("/", member).resp_body =~ "Lead"
    refute get("/employees/new", owner).resp_body =~ ">New</option>"

    keep =
      Map.merge(person, %{
        "position_id" => "keep",
        "staff_version" => "2",
        "email" => "one@test.invalid"
      })

    assert inline(owner, "/employees/2", keep).status == 200

    assert [
             %{
               "job_title" => "Lead",
               "role" => "employee",
               "department_id" => 1,
               "email" => "one@test.invalid"
             }
           ] = rows("SELECT * FROM users WHERE id=2")

    assert [%{"office_id" => 1, "user_id" => 2}] = rows("SELECT * FROM memberships")

    assert [%{"position_id" => 1, "snapshot" => "Lead", "assigned_version" => 1}] =
             rows("SELECT * FROM #{schema}.staff WHERE user_id=2")

    remove = %{"confirm" => "yes", "original" => "New", "catalog_version" => "3"}
    assert inline(owner, "/positions/1/delete", remove).status == 409
    save(owner, "/employees/2/status", %{"active" => "0"})
    assert inline(owner, "/positions/1/delete", remove).status == 409
    assert inline(owner, "/employees/2", %{keep | "staff_version" => "3"}).status == 409

    assert inline(owner, "/employees/2", %{keep | "staff_version" => "4", "position_id" => ""}).status ==
             200

    assert [%{"event" => "position.assign"}, %{"event" => "position.unlink"}] =
             rows(
               "SELECT event FROM audit WHERE actor=1 AND target=2 AND event LIKE 'position.%' ORDER BY id"
             )

    assert [%{"job_title" => "Manual", "active" => 0}] = rows("SELECT * FROM users WHERE id=2")
    assert inline(owner, "/positions/1/delete", remove).status == 200
    stop_supervised!(PerimetrBase)
    boot(ctx)

    assert [%{"position_id" => nil}] =
             rows("SELECT position_id FROM #{schema}.staff WHERE user_id=2")
  end

  test "cleanup removes only the generated test namespace and its own companions", ctx do
    first = rows("SELECT * FROM #{ctx.schema}_positions.installation")
    assert [_] = first
    other = %{ctx | schema: test_schema()}
    stop_supervised!(PerimetrBase)
    boot(other)

    try do
      assert [_] = rows("SELECT * FROM #{other.schema}_positions.installation")
    after
      stop_supervised!(PerimetrBase)
      cleanup(other.schema)
    end

    boot(ctx)
    assert first == rows("SELECT * FROM #{ctx.schema}_positions.installation")

    for suffix <- ["", "_org", "_catalog", "_positions", "_personnel", "_structure"] do
      assert [] ==
               DB.rows(Repo, "SELECT 1 FROM pg_namespace WHERE nspname=$1", [
                 other.schema <> suffix
               ])
    end
  end

  test "upgrade and reopen leave manual matches unlinked and preserve every prior digest", ctx do
    owner = initialize(ctx)
    schema = ctx.schema <> "_positions"
    save(owner, "/offices", %{"name" => "HQ"})

    save(
      owner,
      "/employees",
      staff("worker", ["1"], random())
      |> Map.merge(%{"job_title" => "Match", "role" => "manager"})
    )

    state = fn ->
      for table <- [
            "settings",
            ctx.schema <> "_org.profile",
            ctx.schema <> "_catalog.installation",
            "users",
            "memberships"
          ],
          do: rows("SELECT * FROM #{table} ORDER BY 1")
    end

    before = state.()
    DB.run(Repo, "DROP SCHEMA #{schema} CASCADE")
    1 = DB.run(Repo, "DELETE FROM audit WHERE event='positions.initialized'")
    stop_supervised!(PerimetrBase)
    boot(ctx)
    assert state.() == before
    owner = sign_in("root", ctx.pass)

    save(owner, "/positions", %{
      "name" => "Match",
      "details" => %{"instruction" => "Private\nText"}
    })

    stop_supervised!(PerimetrBase)
    boot(ctx)
    assert before == state.()
    assert [%{"position_id" => nil, "snapshot" => nil}] = rows("SELECT * FROM #{schema}.staff")

    assert [%{"metadata" => %{"instruction" => "Private\nText"}}] =
             rows("SELECT * FROM #{schema}.positions")

    assert [%{"count" => 1}] =
             rows("SELECT count(*) FROM audit WHERE event='positions.initialized'")

    assert [%{"path" => ctx.schema}] == rows("SELECT current_setting('search_path') AS path")
  end

  for {what, sql} <- [
        {"definition drift", "ALTER TABLE NAMESPACE.positions ADD COLUMN extra text"},
        {"missing schema", "DROP SCHEMA NAMESPACE CASCADE"},
        {"missing marker", "DELETE FROM audit WHERE event='positions.initialized'"},
        {"duplicate marker",
         "INSERT INTO audit (utc,event) SELECT utc,event FROM audit WHERE event='positions.initialized'"},
        {"lost template history", "DELETE FROM audit WHERE event='position.create'"},
        {"missing installation", "DELETE FROM NAMESPACE.installation"},
        {"bad digest", "UPDATE NAMESPACE.installation SET schema_digest='wrong'"},
        {"noncanonical data",
         ~s(UPDATE NAMESPACE.positions SET metadata='{"proposals":["owner"]}')},
        {"lost assignment event", "DELETE FROM audit WHERE event='position.assign'"},
        {"missing staff record", "DELETE FROM NAMESPACE.staff"},
        {"snapshot mismatch", "UPDATE NAMESPACE.staff SET snapshot='changed'"},
        {"future assignment", "UPDATE NAMESPACE.staff SET assigned_version=2"}
      ] do
    test "position #{what} blocks purge and restore", ctx do
      owner = initialize(ctx)
      save(owner, "/positions", %{"name" => "QA"})

      assert inline(
               owner,
               "/employees",
               Map.merge(staff("worker", [], random()), %{
                 "position_id" => "1",
                 "position_ack" => ["1:1"]
               })
             ).status == 200

      DB.run(Repo, String.replace(unquote(sql), "NAMESPACE", ctx.schema <> "_positions"))
      stop_supervised!(PerimetrBase)
      marker = Path.join(ctx.dir, "RESTORE")
      File.touch!(marker)
      assert {:error, _} = start_supervised(child(ctx))
      inspect_schema(ctx)
      assert File.exists?(marker)
      assert [%{"count" => 1}] = rows("SELECT count(*) FROM sessions")
      assert [%{"phase" => "active"}] = rows("SELECT phase FROM settings")

      assert [%{"active" => 1, "present" => true}] =
               rows("SELECT active,password_hash IS NOT NULL AS present FROM users WHERE id=2")
    end
  end

  @personnel %{
    "surname" => "Тестова",
    "given_name" => "Алёна",
    "patronymic" => "Игоревна",
    "birth_date" => "1988-02-29",
    "personnel_number" => "000742",
    "extension" => "00913",
    "telegram" => "@privateChat",
    "whatsapp" => "+70012398765",
    "max" => "MaxPrivate",
    "hire_date" => "2010-05-04",
    "termination_date" => "2021-12-01",
    "work_schedule" => "NightShift"
  }

  test "personnel is confined to the current owner's individual editor", ctx do
    owner = initialize(ctx)
    pass = random()
    employee = Map.put(staff("tester", [], pass), "details", @personnel)
    assert request(:post, url("/employees"), owner, employee).status == 403
    result = inline(owner, "/employees", employee)
    assert result.status == 200
    assert Jason.decode!(result.resp_body) == %{"id" => "2", "saved" => true}
    save(owner, "/employees", Map.put(staff("chief", [], pass), "role", "manager"))
    card = get("/employees/2", owner).resp_body
    assert card =~ ~s(value="person-tester")

    for {key, value} <- @personnel do
      assert card =~ ~s(name="details[#{key}]")
      assert card =~ ~s(value="#{value}")
    end

    for path <- ["/manage?catalog=staff", "/audit", "/employees/3", "/employees/new"] do
      body = get(path, owner).resp_body
      for value <- Map.values(@personnel), do: refute(body =~ value)
    end

    employee_view = sign_in("tester", pass)
    manager_view = sign_in("chief", pass)

    for viewer <- [owner, employee_view, manager_view] do
      contacts = get("/", viewer).resp_body
      assert contacts =~ "person-tester"
      for value <- Map.values(@personnel), do: refute(contacts =~ value)
      refute get("/?q=NightShi", viewer).resp_body =~ "person-tester"

      if viewer != owner do
        assert get("/employees/2", viewer).status == 403
        assert get("/employees/new", viewer).status == 403

        assert inline(viewer, "/employees/2", Map.put(employee, "staff_version", "1")).status ==
                 403

        assert inline(viewer, "/employees", employee).status == 403
      end
    end

    save(owner, "/logout", %{})
    assert inline(owner, "/employees/2", employee).status == 403
    stop_supervised!(PerimetrBase)
    boot(ctx)
    assert get("/employees/2", sign_in("root", ctx.pass)).resp_body =~ "NightShift"

    assert [%{"metadata" => @personnel}] =
             rows("SELECT metadata FROM #{ctx.schema}_personnel.staff WHERE user_id=2")
  end

  test "private-only saves preserve access, snapshots and memberships and share staff version",
       ctx do
    owner = initialize(ctx)
    save(owner, "/positions", %{"name" => "Agent"})
    save(owner, "/departments", %{"name" => "Ops"})
    save(owner, "/offices", %{"name" => "Warehouse"})
    pass = random()

    person =
      Map.merge(staff("agent", ["1"], pass), %{
        "role" => "manager",
        "department_id" => "1",
        "work_visible" => "1",
        "mobile_visible" => "1",
        "email" => "qa@test.invalid",
        "position_id" => "1",
        "position_ack" => ["1:1"],
        "details" => @personnel
      })

    assert inline(owner, "/employees", person).status == 200
    viewer = sign_in("agent", pass)
    before = rows("SELECT * FROM users WHERE id=2")

    edit =
      Map.take(person, ~w(name role login))
      |> Map.merge(%{
        "staff_version" => "1",
        "details" => %{"work_schedule" => "DayShift"}
      })

    assert inline(owner, "/employees/2", edit).status == 200
    assert inline(owner, "/employees/2", %{edit | "role" => "employee"}).status == 409
    stale = post(owner, "/employees/2", put_in(edit, ["details", "work_schedule"], "StaleShift"))
    assert stale.status == 409
    assert stale.resp_body =~ ~s(name="staff_version" value="1")
    assert stale.resp_body =~ ~s(value="StaleShift")
    refute get("/employees/2", owner).resp_body =~ "StaleShift"
    refute logged_out?(viewer)
    assert before == rows("SELECT * FROM users WHERE id=2")
    assert [%{"office_id" => 1, "user_id" => 2}] = rows("SELECT * FROM memberships")

    assert [%{"version" => 2, "position_id" => 1, "snapshot" => "Agent"}] =
             rows("SELECT * FROM #{ctx.schema}_positions.staff")

    save(owner, "/employees/2/status", %{"active" => "0"})
    assert inline(owner, "/employees/2", %{edit | "staff_version" => "2"}).status == 409

    assert inline(owner, "/employees/2", %{
             edit
             | "staff_version" => "3",
               "details" => %{"max" => ""}
           }).status == 200

    assert [%{"active" => 0, "role" => "manager"}] = rows("SELECT * FROM users WHERE id=2")
    expected = Map.delete(%{@personnel | "work_schedule" => "DayShift"}, "max")

    assert [%{"metadata" => ^expected}] =
             rows("SELECT metadata FROM #{ctx.schema}_personnel.staff")
  end

  test "unlinked edits require a version with details and legacy omissions preserve data", ctx do
    owner = initialize(ctx)
    person = staff("person", [], random())
    assert inline(owner, "/employees", Map.put(person, "details", @personnel)).status == 200
    edit = Map.put(person, "name", "New Display")
    assert inline(owner, "/employees/2", Map.put(edit, "details", %{"max" => ""})).status == 409

    for bad <- [
          "value",
          %{"unknown" => "x"},
          %{"surname" => ["a"]},
          %{"max" => %{"x" => "y"}},
          %{"hire_date" => "2022-01-01"},
          %{"birth_date" => "2019-02-29"}
        ] do
      assert inline(
               owner,
               "/employees/2",
               Map.merge(edit, %{"staff_version" => "1", "details" => bad})
             ).status == 422
    end

    assert [%{"name" => "person-person"}] = rows("SELECT name FROM users WHERE id=2")
    assert inline(owner, "/employees/2", edit).status == 200

    assert [%{"metadata" => @personnel}] =
             rows("SELECT metadata FROM #{ctx.schema}_personnel.staff")

    assert [%{"version" => 2}] = rows("SELECT version FROM #{ctx.schema}_positions.staff")
  end

  test "duplicate numbers include blocked staff and fallback preserves a safe correction draft",
       ctx do
    owner = initialize(ctx)
    save(owner, "/employees", Map.put(staff("first", [], random()), "details", @personnel))
    save(owner, "/employees/2/status", %{"active" => "0"})
    pass = random()

    second =
      Map.put(staff("second", [], pass), "details", %{@personnel | "telegram" => "<draft>"})

    assert inline(owner, "/employees", second).status == 422
    retry = post(owner, "/employees", second)
    assert retry.status == 422
    assert get_resp_header(retry, "location") == []
    assert retry.resp_body =~ "Табельный номер"
    assert retry.resp_body =~ ~r/<details[^>]+id="personnel-details"[^>]*open/
    assert retry.resp_body =~ "&lt;draft&gt;"
    assert retry.resp_body =~ ~s(value="person-second")
    refute retry.resp_body =~ pass
    refute retry.resp_body =~ "<draft>"
    assert [%{"count" => 2}] = rows("SELECT count(*) FROM users")
    corrected = put_in(second, ["details", "personnel_number"], "742")
    result = post(retry, "/employees", corrected)
    assert get_resp_header(result, "location") == ["/employees/3"]
    assert get("/employees/3", result).resp_body =~ "&lt;draft&gt;"
    assert inline(owner, "/employees/3", Map.put(second, "staff_version", "1")).status == 422
  end

  test "racing personnel number claims and staff edits commit only one complete change", ctx do
    owner = initialize(ctx)

    race = fn requests ->
      requests
      |> Task.async_stream(fn {path, params} -> inline(owner, path, params).status end,
        timeout: 15_000
      )
      |> Enum.map(fn {:ok, status} -> status end)
      |> Enum.sort()
    end

    for login <- ["alpha", "bravo"], do: save(owner, "/employees", staff(login, [], random()))

    claims =
      for {login, id} <- [{"alpha", 2}, {"bravo", 3}] do
        {"/employees/#{id}",
         %{
           "name" => "person-" <> login,
           "login" => login,
           "role" => "employee",
           "staff_version" => "1",
           "details" => %{"personnel_number" => "000112"}
         }}
      end

    assert race.(claims) == [200, 422]
    schema = ctx.schema <> "_personnel"

    assert [%{"user_id" => winner}] =
             rows(
               "SELECT user_id FROM #{schema}.staff WHERE metadata->>'personnel_number'='000112'"
             )

    {path, params} = Enum.at(claims, winner - 2)

    changes =
      for shift <- ["Evening", "Morning"] do
        {path,
         %{
           params
           | "staff_version" => "2",
             "details" => %{"work_schedule" => shift, "max" => shift}
         }}
      end

    assert race.(changes) == [200, 409]

    assert [
             %{
               "metadata" => %{
                 "personnel_number" => "000112",
                 "work_schedule" => shift,
                 "max" => shift
               }
             }
           ] =
             rows("SELECT metadata FROM #{schema}.staff WHERE user_id=#{winner}")

    assert shift in ["Evening", "Morning"]
    assert [%{"count" => 2}] = rows("SELECT count(*) FROM audit WHERE event='employee.update'")
  end

  test "an orphan personnel namespace blocks fresh installation without consuming setup", ctx do
    stop_supervised!(PerimetrBase)
    fresh = %{ctx | schema: test_schema()}
    inspect_schema(fresh)
    schema = DatabaseConfig.schema!(false, fresh.schema)
    DB.run(Repo, "CREATE SCHEMA #{schema}_personnel")

    try do
      storage = Storage.prepare!(fresh.dir)

      assert_raise RuntimeError, "missing or invalid personnel installation", fn ->
        Storage.open!(storage)
      end

      assert File.exists?(storage.code)
      assert [] == DB.rows(Repo, "SELECT 1 FROM pg_namespace WHERE nspname=$1", [schema])
    after
      DB.run(Repo, "DROP SCHEMA #{schema}_personnel")
    end
  end

  test "personnel upgrade seeds empty details for every nonowner without splitting names", ctx do
    owner = initialize(ctx)
    save(owner, "/employees", Map.put(staff("old", [], random()), "name", "One Two Three"))
    save(owner, "/employees", staff("active", [], random()))
    save(owner, "/employees/2/status", %{"active" => "0"})
    schema = ctx.schema <> "_personnel"

    state = fn ->
      for table <- [
            "settings",
            "users",
            "#{ctx.schema}_org.profile",
            "#{ctx.schema}_catalog.installation",
            "#{ctx.schema}_positions.installation",
            "#{ctx.schema}_positions.staff"
          ],
          do: rows("SELECT * FROM #{table} ORDER BY 1")
    end

    before = state.()
    DB.run(Repo, "DROP SCHEMA #{schema} CASCADE")
    1 = DB.run(Repo, "DELETE FROM audit WHERE event='personnel.initialized'")

    for _ <- 1..2 do
      stop_supervised!(PerimetrBase)
      boot(ctx)
      assert state.() == before

      assert [%{"user_id" => 2, "metadata" => %{}}, %{"user_id" => 3, "metadata" => %{}}] ==
               rows("SELECT * FROM #{schema}.staff ORDER BY user_id")

      assert [%{"count" => 1}] =
               rows("SELECT count(*) FROM audit WHERE event='personnel.initialized'")

      assert [%{"path" => ctx.schema}] == rows("SELECT current_setting('search_path') AS path")
    end
  end

  for {what, sql} <- [
        {"missing schema", "DROP SCHEMA NAMESPACE CASCADE"},
        {"missing marker", "DELETE FROM audit WHERE event='personnel.initialized'"},
        {"duplicate marker",
         "INSERT INTO audit (utc,event) SELECT utc,event FROM audit WHERE event='personnel.initialized'"},
        {"definition drift", "ALTER TABLE NAMESPACE.staff ADD COLUMN extra text"},
        {"missing installation", "DELETE FROM NAMESPACE.installation"},
        {"bad digest", "UPDATE NAMESPACE.installation SET schema_digest='wrong'"},
        {"missing staff", "DELETE FROM NAMESPACE.staff"},
        {"missing unique index", "DROP INDEX NAMESPACE.personnel_number"},
        {"incorrect marker", "UPDATE audit SET actor=1 WHERE event='personnel.initialized'"},
        {"noncanonical data", ~s(UPDATE NAMESPACE.staff SET metadata='{"surname":" space "}')},
        {"invalid date", ~s(UPDATE NAMESPACE.staff SET metadata='{"hire_date":"2026-02-29"}')},
        {"unknown key", ~s(UPDATE NAMESPACE.staff SET metadata='{"role":"owner"}')}
      ] do
    test "personnel #{what} blocks purge and recovery", ctx do
      owner = initialize(ctx)
      save(owner, "/employees", staff("worker", [], random()))
      DB.run(Repo, String.replace(unquote(sql), "NAMESPACE", ctx.schema <> "_personnel"))
      stop_supervised!(PerimetrBase)
      marker = Path.join(ctx.dir, "RESTORE")
      File.touch!(marker)
      assert {:error, _} = start_supervised(child(ctx))
      inspect_schema(ctx)
      assert File.exists?(marker)
      assert [%{"count" => 1}] = rows("SELECT count(*) FROM sessions")
      assert [%{"phase" => "active"}] = rows("SELECT phase FROM settings")

      assert [%{"active" => 1, "present" => true}] =
               rows("SELECT active,password_hash IS NOT NULL AS present FROM users WHERE id=2")
    end
  end

  @links %{
    "entity_id" => "1",
    "primary_office_id" => "1",
    "extra_department_ids" => ["", "2"],
    "supervisor_id" => "1"
  }

  defp structure_catalogs(owner) do
    for {kind, name} <- [
          {"entities", "PrivateEntity"},
          {"offices", "Home"},
          {"offices", "Remote"},
          {"departments", "Main"},
          {"departments", "PrivateExtra"}
        ] do
      save(owner, "/#{kind}", %{"name" => name})
    end
  end

  defp structure_edit(login, version, links) do
    %{
      "name" => "person-" <> login,
      "role" => "employee",
      "login" => login,
      "staff_version" => version,
      "structure" => links
    }
  end

  test "structure edits share the staff revision and leave private, contact and access state intact",
       ctx do
    owner = initialize(ctx)
    structure_catalogs(owner)
    pass = random()

    person =
      Map.merge(staff("worker", ["1"], pass), %{
        "job_title" => "Manual",
        "department_id" => "1",
        "work_visible" => "1",
        "work_phone" => "12345",
        "details" => @personnel
      })

    save(owner, "/employees", person)
    save(owner, "/employees", Map.put(staff("chief", ["2"], pass), "role", "manager"))
    worker = sign_in("worker", pass)
    chief = sign_in("chief", pass)
    before = rows("SELECT * FROM users ORDER BY id")
    sessions = rows("SELECT * FROM sessions ORDER BY digest")
    edit = structure_edit("worker", "1", %{@links | "supervisor_id" => "3"})
    path = "/employees/2"

    for viewer <- [worker, chief] do
      assert get(path, viewer).status == 403
      assert inline(viewer, path, edit).status == 403
    end

    assert request(:post, url(path), owner, edit).status == 403
    assert inline(owner, path, Map.delete(edit, "staff_version")).status == 409
    assert inline(owner, path, edit).status == 200
    assert inline(owner, path, edit).status == 409
    assert before == rows("SELECT * FROM users ORDER BY id")
    assert sessions == rows("SELECT * FROM sessions ORDER BY digest")

    assert [%{"metadata" => @personnel}] =
             rows("SELECT metadata FROM #{ctx.schema}_personnel.staff WHERE user_id=2")

    assert [%{"version" => 2}] =
             rows("SELECT version FROM #{ctx.schema}_positions.staff WHERE user_id=2")

    assert [%{"entity_id" => 1, "primary_office_id" => 1, "supervisor_id" => 3}] =
             rows("SELECT * FROM #{ctx.schema}_structure.staff WHERE user_id=2")

    assert [%{"user_id" => 2, "department_id" => 2}] =
             rows("SELECT * FROM #{ctx.schema}_structure.extra_departments")

    refute get("/", worker).resp_body =~ "person-chief"

    for viewer <- [owner, worker, chief], value <- ["PrivateEntity", "PrivateExtra"] do
      refute get("/", viewer).resp_body =~ value
      refute get("/?q=#{value}", viewer).resp_body =~ "person-worker"
      refute get("/audit", owner).resp_body =~ value
    end

    assert [%{"event" => "employee.update", "actor" => 1, "target" => 2}] =
             rows("SELECT * FROM audit ORDER BY id DESC LIMIT 1")

    assert get(path, owner).resp_body =~ ~s(name="structure[supervisor_id]")
    save(owner, "/logout", %{})
    assert inline(owner, path, %{edit | "staff_version" => "2"}).status == 403
  end

  test "structure never adds offices and native correction keeps drafts without credentials",
       ctx do
    owner = initialize(ctx)
    structure_catalogs(owner)
    pass = random()

    bad =
      Map.merge(staff("worker", ["2"], pass), %{
        "department_id" => "1",
        "structure" => @links,
        "details" => %{"telegram" => "<hidden-draft>"}
      })

    retry = post(owner, "/employees", bad)
    assert retry.status == 422
    assert get_resp_header(retry, "location") == []
    assert retry.resp_body =~ "основной офис"
    assert retry.resp_body =~ ~r/id="structure-details"[^>]*open/
    assert retry.resp_body =~ "&lt;hidden-draft&gt;"
    assert retry.resp_body =~ ~r/name="structure\[extra_department_ids\]\[\]" value="2" checked/
    refute retry.resp_body =~ pass
    refute retry.resp_body =~ "data-phx-session"
    refute inspect(retry.resp_headers) =~ "hidden-draft"
    assert [] == rows("SELECT * FROM memberships")
    assert [%{"id" => 1}] = rows("SELECT id FROM users")
    assert post(retry, "/employees", %{bad | "office_ids" => ["1"]}).status == 303

    path = "/employees/2"
    edit = structure_edit("worker", "1", @links)

    for changes <- [
          "bad",
          %{"grant" => "manager"},
          %{"entity_id" => ["1"]},
          %{"supervisor_id" => %{"id" => "1"}},
          %{"supervisor_id" => "2"},
          %{"supervisor_id" => "999"},
          %{"primary_office_id" => "2"},
          %{"entity_id" => "999"},
          %{"extra_department_ids" => ["999"]},
          %{"extra_department_ids" => ["1"]},
          %{"extra_department_ids" => ["2", "2"]}
        ] do
      assert inline(owner, path, %{edit | "structure" => changes, "name" => "Rejected"}).status ==
               422
    end

    legacy = staff("worker", ["1"], pass) |> Map.put("department_id", "1")
    conflict = inline(owner, path, %{legacy | "office_ids" => ["2"]})
    assert conflict.status == 422
    assert conflict.resp_body =~ "основной офис"
    unchecked = post(owner, path, Map.delete(legacy, "office_ids"))
    assert unchecked.status == 422
    assert unchecked.resp_body =~ "основной офис"
    refute unchecked.resp_body =~ ~r/name="office_ids\[\]" value="1" checked/
    assert inline(owner, path, %{legacy | "department_id" => "2"}).status == 422
    assert [%{"user_id" => 2, "office_id" => 1}] == rows("SELECT * FROM memberships")
    assert inline(owner, path, legacy).status == 200

    assert [%{"entity_id" => 1, "primary_office_id" => 1, "supervisor_id" => 1}] =
             rows("SELECT * FROM #{ctx.schema}_structure.staff")

    assert [%{"department_id" => 2}] =
             rows("SELECT * FROM #{ctx.schema}_structure.extra_departments")

    stale = post(owner, path, edit)
    assert stale.status == 409
    assert stale.resp_body =~ ~s(name="staff_version" value="1")
    clear = %{"primary_office_id" => "", "extra_department_ids" => [""]}

    assert inline(
             owner,
             path,
             Map.merge(
               structure_edit("worker", "2", clear),
               %{"offices_present" => "1", "department_id" => "2"}
             )
           ).status == 200

    assert [] == rows("SELECT * FROM memberships")
    assert [] == rows("SELECT * FROM #{ctx.schema}_structure.extra_departments")

    assert [%{"entity_id" => 1, "primary_office_id" => nil, "supervisor_id" => 1}] =
             rows("SELECT * FROM #{ctx.schema}_structure.staff")

    move =
      structure_edit("worker", "3", %{
        "primary_office_id" => "2",
        "entity_id" => "",
        "supervisor_id" => ""
      })

    assert inline(owner, path, Map.put(move, "office_ids", ["2"])).status == 200
    assert [%{"office_id" => 2}] = rows("SELECT * FROM memberships")

    assert [%{"entity_id" => nil, "primary_office_id" => 2, "supervisor_id" => nil}] =
             rows("SELECT * FROM #{ctx.schema}_structure.staff")

    assert inline(owner, "/entities/1/delete", %{
             "original" => "PrivateEntity",
             "confirm" => "yes"
           }).status == 200
  end

  test "archived and blocked targets can be retained but never newly linked, even across recovery",
       ctx do
    owner = initialize(ctx)
    structure_catalogs(owner)
    save(owner, "/positions", %{"name" => "Snapshot"})
    save(owner, "/employees", staff("chief", [], random()))
    links = %{@links | "supervisor_id" => "2"}

    save(
      owner,
      "/employees",
      Map.merge(
        staff("worker", ["1"], random()),
        %{"structure" => links, "position_id" => "1", "position_ack" => ["1:1"]}
      )
    )

    save(owner, "/employees", staff("other", ["1"], random()))

    for {kind, name} <- [{"entities", "PrivateEntity"}, {"offices", "Home"}] do
      save(owner, "/#{kind}/1", %{
        "name" => name,
        "catalog_version" => "1",
        "details" => %{"status" => "archived"}
      })
    end

    for id <- [2, 3], do: save(owner, "/employees/#{id}/status", %{"active" => "0"})

    for key <- ~w(supervisor_id primary_office_id entity_id) do
      assert inline(owner, "/employees/4", structure_edit("other", "1", Map.take(links, [key]))).status ==
               422
    end

    assert inline(owner, "/employees/3", structure_edit("worker", "2", links)).status == 200

    assert [%{"position_id" => 1, "snapshot" => "Snapshot"}] =
             rows("SELECT * FROM #{ctx.schema}_positions.staff WHERE user_id=3")

    for {path, name, version} <- [
          {"/entities/1", "PrivateEntity", "2"},
          {"/offices/1", "Home", "2"},
          {"/departments/2", "PrivateExtra", "1"}
        ] do
      assert inline(owner, path <> "/delete", %{
               "confirm" => "yes",
               "original" => name,
               "catalog_version" => version
             }).status == 409
    end

    state = fn ->
      for table <- ["staff", "extra_departments"],
          do: rows("SELECT * FROM #{ctx.schema}_structure.#{table} ORDER BY user_id")
    end

    before = state.()
    stop_supervised!(PerimetrBase)
    boot(ctx)
    assert state.() == before
    stop_supervised!(PerimetrBase)
    code = provision(ctx.dir)
    File.touch!(Path.join(ctx.dir, "RESTORE"))
    boot(ctx)
    assert state.() == before
    replacement = random()
    save(get("/"), "/recover", %{"code" => code, "password" => replacement})
    owner = sign_in("root", replacement)
    card = get("/employees/3", owner).resp_body
    assert card =~ "В архиве"
    assert card =~ "Заблокирован"
    assert inline(owner, "/employees/3", structure_edit("worker", "3", links)).status == 200
    assert state.() == before

    assert [] ==
             rows("SELECT id FROM users WHERE id<>1 AND (active<>0 OR password_hash IS NOT NULL)")
  end

  test "serialized competing structure writes prevent stale edits and supervisor cycles", ctx do
    owner = initialize(ctx)
    for login <- ~w(alpha bravo delta), do: save(owner, "/employees", staff(login, [], random()))

    race = fn edits ->
      edits
      |> Task.async_stream(fn {id, edit} -> inline(owner, "/employees/#{id}", edit).status end,
        timeout: 15_000
      )
      |> Enum.map(fn {:ok, status} -> status end)
      |> Enum.sort()
    end

    edge = fn login, id -> structure_edit(login, "1", %{"supervisor_id" => id}) end
    assert [200, 409] == race.([{4, edge.("delta", "1")}, {4, edge.("delta", "2")}])
    assert [200, 422] == race.([{2, edge.("alpha", "3")}, {3, edge.("bravo", "2")}])

    assert [%{"count" => 2}] =
             rows(
               "SELECT count(*) FROM #{ctx.schema}_structure.staff WHERE supervisor_id IS NOT NULL"
             )

    assert [%{"count" => 2}] = rows("SELECT count(*) FROM audit WHERE event='employee.update'")
  end

  test "structure upgrade seeds only blank nonowner records and retains every earlier installation",
       ctx do
    owner = initialize(ctx)
    structure_catalogs(owner)

    for login <- ~w(active blocked),
        do:
          save(
            owner,
            "/employees",
            Map.merge(staff(login, ["1"], random()), %{
              "department_id" => "1",
              "job_title" => "Manual"
            })
          )

    save(owner, "/employees/3/status", %{"active" => "0"})
    schema = ctx.schema <> "_structure"

    state = fn ->
      for table <- [
            "settings",
            "users",
            "memberships",
            "#{ctx.schema}_org.profile",
            "#{ctx.schema}_catalog.installation",
            "#{ctx.schema}_positions.installation",
            "#{ctx.schema}_positions.staff",
            "#{ctx.schema}_personnel.installation",
            "#{ctx.schema}_personnel.staff"
          ],
          do: rows("SELECT * FROM #{table} ORDER BY 1")
    end

    before = state.()
    DB.run(Repo, "DROP SCHEMA #{schema} CASCADE")
    1 = DB.run(Repo, "DELETE FROM audit WHERE event='structure.initialized'")

    for _ <- 1..2 do
      stop_supervised!(PerimetrBase)
      boot(ctx)
      assert before == state.()
      assert [%{"path" => ctx.schema}] == rows("SELECT current_setting('search_path') AS path")

      assert [%{"actor" => nil, "target" => nil}] ==
               rows("SELECT actor,target FROM audit WHERE event='structure.initialized'")

      assert [] == rows("SELECT * FROM #{schema}.extra_departments")

      assert [2, 3] ==
               Enum.map(rows("SELECT * FROM #{schema}.staff ORDER BY user_id"), fn row ->
                 assert %{"entity_id" => nil, "primary_office_id" => nil, "supervisor_id" => nil} =
                          row

                 row["user_id"]
               end)
    end
  end

  test "orphan structure namespace blocks first boot before the setup code can be used", ctx do
    stop_supervised!(PerimetrBase)
    fresh = %{ctx | schema: test_schema()}
    inspect_schema(fresh)
    schema = DatabaseConfig.schema!(false, fresh.schema)
    DB.run(Repo, "CREATE SCHEMA #{schema}_structure")

    try do
      storage = Storage.prepare!(fresh.dir)

      assert_raise RuntimeError, "missing or invalid structure installation", fn ->
        Storage.open!(storage)
      end

      assert File.exists?(storage.code)
      assert [] == DB.rows(Repo, "SELECT 1 FROM pg_namespace WHERE nspname=$1", [schema])
    after
      DB.run(Repo, "DROP SCHEMA #{schema}_structure")
    end
  end

  for {what, sql} <- [
        {"missing schema", "DROP SCHEMA NAMESPACE CASCADE"},
        {"missing marker", "DELETE FROM audit WHERE event='structure.initialized'"},
        {"duplicate marker",
         "INSERT INTO audit (utc,event) SELECT utc,event FROM audit WHERE event='structure.initialized'"},
        {"incorrect marker", "UPDATE audit SET target=1 WHERE event='structure.initialized'"},
        {"invalid marker time", "UPDATE audit SET utc='' WHERE event='structure.initialized'"},
        {"missing installation", "DELETE FROM NAMESPACE.installation"},
        {"bad digest", "UPDATE NAMESPACE.installation SET schema_digest='wrong'"},
        {"definition drift", "ALTER TABLE NAMESPACE.extra_departments ADD COLUMN extra text"},
        {"missing staff", "DELETE FROM NAMESPACE.staff WHERE user_id=2"},
        {"nonmember office", "UPDATE NAMESPACE.staff SET primary_office_id=1 WHERE user_id=2"},
        {"duplicate primary department", "INSERT INTO NAMESPACE.extra_departments VALUES (2,1)"},
        {"cycle", "UPDATE NAMESPACE.staff SET supervisor_id=5-user_id"}
      ] do
    test "structure #{what} blocks session purge and recovery", ctx do
      owner = initialize(ctx)
      save(owner, "/offices", %{"name" => "HQ"})
      save(owner, "/departments", %{"name" => "Main"})

      for login <- ~w(alpha bravo),
          do: save(owner, "/employees", Map.put(staff(login, [], random()), "department_id", "1"))

      DB.run(Repo, String.replace(unquote(sql), "NAMESPACE", ctx.schema <> "_structure"))
      stop_supervised!(PerimetrBase)
      marker = Path.join(ctx.dir, "RESTORE")
      File.touch!(marker)
      assert {:error, _} = start_supervised(child(ctx))
      inspect_schema(ctx)
      assert File.exists?(marker)
      assert [%{"count" => 1}] = rows("SELECT count(*) FROM sessions")
      assert [%{"phase" => "active"}] = rows("SELECT phase FROM settings")

      assert [%{"active" => 1, "present" => true}] =
               rows("SELECT active,password_hash IS NOT NULL AS present FROM users WHERE id=2")
    end
  end

  defp inline(session, path, params) do
    [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, session.resp_body)

    conn(:post, url(path), Plug.Conn.Query.encode(Map.put(params, "_csrf_token", csrf)))
    |> recycle_cookies(session)
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> put_req_header("accept", "application/json")
    |> Router.call([])
  end

  defp child(ctx), do: {PerimetrBase, dir: ctx.dir, http: false, qa_schema: ctx.schema}
  defp boot(ctx), do: start_supervised!(child(ctx))
  defp inspect_schema(ctx), do: start_supervised!({Repo, qa_schema: ctx.schema})

  defp cleanup(schema) do
    schema = DatabaseConfig.schema!(false, schema)
    {:ok, repo} = Repo.start_link(qa_schema: schema)

    try do
      DB.run(Repo, "DROP SCHEMA IF EXISTS #{schema}_clients CASCADE")
      DB.run(Repo, "DROP SCHEMA IF EXISTS #{schema}_computers CASCADE")
      DB.run(Repo, "DROP SCHEMA IF EXISTS #{schema}_structure CASCADE")
      DB.run(Repo, "DROP SCHEMA IF EXISTS #{schema}_personnel CASCADE")
      DB.run(Repo, "DROP SCHEMA IF EXISTS #{schema}_positions CASCADE")
      DB.run(Repo, "DROP SCHEMA IF EXISTS #{schema}_catalog CASCADE")
      DB.run(Repo, "DROP SCHEMA IF EXISTS #{schema}_org CASCADE")
      DB.run(Repo, "DROP SCHEMA #{schema} CASCADE")
    after
      Supervisor.stop(repo)
    end
  end

  defp random, do: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  defp test_schema, do: "qa_test_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  defp provision(dir, code \\ random()) do
    File.write!(Path.join(dir, "setup.code"), code <> "\n")
    File.chmod!(Path.join(dir, "setup.code"), 0o600)
    code
  end

  defp rows(sql), do: DB.rows(Repo, sql)

  defp owner(ctx),
    do: %{
      "code" => ctx.code,
      "organization" => "Компания",
      "name" => "Владелец",
      "login" => "root",
      "password" => ctx.pass
    }

  defp staff(login, ids, pass),
    do: %{
      "name" => "person-" <> login,
      "login" => login,
      "role" => "employee",
      "office_ids" => ids,
      "password" => pass
    }

  defp initialize(ctx) do
    save(get("/"), "/setup", owner(ctx))
    sign_in("root", ctx.pass)
  end

  defp sign_in(login, password) do
    page = get("/", post(get("/"), "/login", %{"login" => login, "password" => password}))
    assert page.resp_body =~ ~s(action="/logout")
    page
  end

  defp denied?(login, password) do
    logged_out?(post(get("/"), "/login", %{"login" => login, "password" => password}))
  end

  defp logged_out?(session), do: get("/", session).resp_body =~ ~s(action="/login")
  defp url(path), do: "http://127.0.0.1:47631" <> path
  defp get(path, session \\ nil), do: request(:get, url(path), session)
  defp save(session, path, params), do: assert(post(session, path, params).status == 303)

  defp post(session, path, params) do
    [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, session.resp_body)
    request(:post, url(path), session, Map.put(params, "_csrf_token", csrf))
  end

  defp request(method, url, session \\ nil, params \\ %{}) do
    conn = conn(method, url, Plug.Conn.Query.encode(params))
    conn = if session, do: recycle_cookies(conn, session), else: conn

    conn
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> Router.call([])
  end

  if System.get_env("BASE_DRIVE_QA") == "1" do
    @lockinfo ~s(<D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>)

    @tag :drive_qa
    test "language preference keeps the employee session and exact folder names", ctx do
      {_, worker, _, _} = shared_folder(ctx, ["1"])
      save(worker, "/drive/folder", %{"name" => "Сотрудники"})

      for {code, _} <- PerimetrBase.Locale.languages() do
        pref = post(worker, "/language", %{"locale" => code, "return_to" => "/drive"})
        assert get_resp_header(pref, "location") == ["/drive"]
        page = get("/drive", pref)
        assert page.status == 200
        assert page.resp_body =~ localized(code, "drive.search")
        assert page.resp_body =~ "Сотрудники"
      end
    end

    # Use small, in-memory OOXML packages in the database tests. The optional
    # full path below additionally exercises both native conversions and HTTP.
    defp synthetic_document(field, value) do
      rel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
      package = "http://schemas.openxmlformats.org/package/2006/relationships"
      sheet = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
      mime = "application/vnd.openxmlformats-officedocument."

      {main, suffix, extra, files} =
        case field do
          "p1" ->
            {"word/document.xml", "wordprocessingml.document", "",
             [
               {~c"word/document.xml",
                """
                <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>
                <w:p><w:r><w:t>#{value}</w:t></w:r></w:p></w:body></w:document>
                """}
             ]}

          "A1" ->
            {"xl/workbook.xml", "spreadsheetml.sheet",
             ~s(<Override PartName="/xl/worksheets/sheet1.xml" ContentType="#{mime}spreadsheetml.worksheet+xml"/>),
             [
               {~c"xl/workbook.xml",
                ~s(<workbook xmlns="#{sheet}" xmlns:r="#{rel}"><sheets><sheet name="Test" sheetId="1" r:id="rId1"/></sheets></workbook>)},
               {~c"xl/_rels/workbook.xml.rels",
                ~s(<Relationships xmlns="#{package}"><Relationship Id="rId1" Type="#{rel}/worksheet" Target="worksheets/sheet1.xml"/></Relationships>)},
               {~c"xl/worksheets/sheet1.xml",
                ~s(<worksheet xmlns="#{sheet}"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>#{value}</t></is></c></row></sheetData></worksheet>)}
             ]}
        end

      common = [
        {~c"[Content_Types].xml",
         """
         <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
         <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
         <Default Extension="xml" ContentType="application/xml"/>
         <Override PartName="/#{main}" ContentType="#{mime}#{suffix}.main+xml"/>#{extra}</Types>
         """},
        {~c"_rels/.rels",
         ~s(<Relationships xmlns="#{package}"><Relationship Id="rId1" Type="#{rel}/officeDocument" Target="#{main}"/></Relationships>)}
      ]

      {:ok, {_, bytes}} = :zip.create(~c"synthetic.zip", common ++ files, [:memory])
      bytes
    end

    if System.get_env("CLOUD_EDITOR_PORT") do
      @tag :drive_qa
      @tag timeout: 360_000
      test "physical browser edit and reopen through the launcher", ctx do
        alias PerimetrBase.Drive
        {_, worker, writer, grant} = shared_folder(ctx, ["1"])
        {:ok, owner} = Drive.context(get_session(worker, "sid"))

        for {name, field} <- [{"doc.docx", "p1"}, {"book.xlsx", "A1"}] do
          original = synthetic_document(field, "before")

          {:ok, file} =
            PerimetrDrive.upload(Drive.handle(), owner.session, grant["root"], name, original)

          p = %{"id" => file.id, "expected" => "1"}
          page = post(writer, "/drive/edit", p)
          assert page.status == 200
          assert page.resp_body =~ ~s(id="drive-editor")
          assert page.resp_body =~ ~s(name="#{field}")
          assert page.resp_body =~ "before"
          assert page.resp_body =~ "ONLYOFFICE Docs Community"
          assert page.resp_body =~ ~s(action="/drive/save")
          refute hd(get_resp_header(page, "content-security-policy")) =~ "unsafe-"
          [_, ticket] = Regex.run(~r/name="ticket" value="([a-zA-Z0-9_-]+)"/, page.resp_body)
          edit = Map.merge(p, %{"ticket" => ticket, field => "after & more"})
          response = post(page, "/drive/save", edit)
          assert response.status == 303
          assert get_resp_header(response, "location") == ["/drive/history?id=" <> file.id]
          assert post(page, "/drive/save", edit).status == 409
          reopened = post(writer, "/drive/edit", %{p | "expected" => "2"})
          assert reopened.status == 200
          assert reopened.resp_body =~ "after &amp; more"

          assert {:ok, %{bytes: ^original}} =
                   PerimetrDrive.download(Drive.handle(), owner.session, file.id, 1)
        end
      end
    end

    @tag :drive_qa
    test "browser edits bind writer, session, version and DAV lock and preserve history", ctx do
      alias PerimetrBase.{Drive, DriveEditor}
      alias PerimetrDrive, as: D
      {admin, worker, writer, grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      {:ok, editor} = Drive.context(get_session(writer, "sid"))
      second = sign_in("reader", ctx.pass)
      {:ok, other_session} = Drive.context(get_session(second, "sid"))
      d = Drive.handle()
      dav = dav_client(worker, grant["root"])

      for {name, field} <- [{"word.DOCX", "p1"}, {"sheet.xlsx", "A1"}] do
        old = synthetic_document(field, "before")
        new = synthetic_document(field, "after")
        {:ok, file} = D.upload(d, owner.session, grant["root"], name, old)
        id = file.id
        p = %{"id" => id, "expected" => "1"}
        history = "/drive/history?id=" <> id
        assert get(history, writer).resp_body =~ ~s(action="/drive/edit")
        assert get("/drive/edit", writer).status == 404
        assert request(:post, url("/drive/edit"), writer, p).status == 403
        assert post(admin, "/drive/edit", p).status == 403
        assert post(writer, "/drive/edit", Map.put(p, "url", "file")).status == 422
        assert post(writer, "/drive/edit", %{p | "expected" => "2"}).status == 409
        values = %{field => "after"}

        engine = fn
          _, ^old, nil ->
            {:ok, [[field, "before"]]}

          _, ^old, ^values ->
            refute Repo.in_transaction?()
            {:ok, new}
        end

        assert {:ok, _, _, ticket} = DriveEditor.open(editor, id, 1, engine)
        assert {:error, :forbidden} = DriveEditor.save(owner, id, 1, ticket, values, engine)

        assert {:error, :forbidden} =
                 DriveEditor.save(other_session, id, 1, ticket, values, engine)

        assert {:error, :unavailable} =
                 DriveEditor.save(editor, id, 1, ticket, values, fn _, _, _ -> {:ok, old} end)

        assert {:error, :unavailable} =
                 DriveEditor.save(editor, id, 1, ticket, values, fn _, _, _ ->
                   {:error, :unavailable}
                 end)

        assert post(writer, "/drive/save", Map.merge(p, %{"ticket" => ticket, "url" => "file"})).status ==
                 422

        assert {:error, :forbidden} =
                 DriveEditor.save(editor, id, 1, ticket <> "x", values, engine)

        assert request(:post, url("/drive/save"), writer, Map.merge(p, values)).status == 403
        assert post(writer, "/drive/save", Map.merge(p, values)).status == 422
        assert post(writer, "/drive/save", Map.put(p, "ticket", ticket)).status == 422
        [lock] = get_resp_header(dav.("LOCK", name, @lockinfo, []), "lock-token")
        assert {:error, :locked} = DriveEditor.save(editor, id, 1, ticket, values, engine)
        assert dav.("UNLOCK", name, "", [{"lock-token", lock}]).status == 204
        save(worker, "/drive/grant", %{grant | "role" => "read"})
        refute get(history, writer).resp_body =~ ~s(action="/drive/edit")
        assert post(writer, "/drive/edit", p).status == 403
        assert {:error, :forbidden} = DriveEditor.save(editor, id, 1, ticket, values, engine)
        save(worker, "/drive/grant", grant)
        assert {:ok, %{version: 2}} = DriveEditor.save(editor, id, 1, ticket, values, engine)
        assert {:error, :conflict} = DriveEditor.save(editor, id, 1, ticket, values, engine)
        assert {:ok, %{bytes: ^old}} = D.download(d, owner.session, id, 1)
        assert {:ok, %{bytes: ^new}} = D.download(d, owner.session, id, :latest)
        assert get(history, worker).resp_body =~ "person-reader"

        assert {:ok, _, _, next} =
                 DriveEditor.open(editor, id, 2, fn _, ^new, nil -> {:ok, [[field, "after"]]} end)

        revoke = fn _, ^new, _ ->
          save(worker, "/drive/revoke", grant)
          {:ok, old}
        end

        assert {:error, :not_found} =
                 DriveEditor.save(editor, id, 2, next, %{field => "before"}, revoke)

        save(worker, "/drive/grant", grant)
        assert {:ok, %{version: 2}} = D.open_file(d, owner.session, id, :latest)

        replace = fn _, ^new, _ ->
          assert {:ok, %{version: 3}} = D.upload_version(d, owner.session, id, 2, "concurrent")
          {:ok, old}
        end

        assert {:error, :conflict} =
                 DriveEditor.save(editor, id, 2, next, %{field => "before"}, replace)

        assert {:ok, %{version: 3, bytes: "concurrent"}} =
                 D.download(d, owner.session, id, :latest)
      end

      assert [%{"count" => 2}] =
               rows(
                 "SELECT count(*) FROM audit WHERE event LIKE 'drive.edit.%' AND actor=3 AND target=2"
               )
    end

    # Blocks are Base64 text in these tests and raw bytes in the service.
    defp enable_docs(ctx) do
      previous = System.get_env("CLOUD_DOCS_ORIGIN")

      on_exit(fn ->
        if previous,
          do: System.put_env("CLOUD_DOCS_ORIGIN", previous),
          else: System.delete_env("CLOUD_DOCS_ORIGIN")
      end)

      stop_supervised!(PerimetrBase)
      System.put_env("CLOUD_DOCS_ORIGIN", "https://10.0.0.9:8443")
      boot(ctx)

      fn op, cap, extra ->
        fields =
          Map.new(extra, fn
            {"data", data} -> {:data, Base.decode64!(data)}
            {key, value} -> {String.to_existing_atom(key), value}
          end)

        reply =
          case PerimetrBase.DriveDocs.call(String.to_existing_atom(op), cap, fields) do
            {:ok, %{data: data} = reply} -> %{reply | data: Base.encode64(data)}
            {:ok, reply} -> reply
            {:error, reason} -> %{error: reason}
          end

        reply |> Map.put(:ok, not is_map_key(reply, :error)) |> Jason.encode!() |> Jason.decode!()
      end
    end

    # Somebody from outside has a page of their own, see the tests of the outside site.
    defp docs_cap({:guest, guest}, file, version) do
      {:ok, cap} = PerimetrBase.DriveDocs.issue(guest, file.id, version)
      cap
    end

    defp docs_cap(session, file, version) do
      page = post(session, "/drive/docs", %{"id" => file.id, "expected" => to_string(version)})
      assert page.status == 200
      [policy] = get_resp_header(page, "content-security-policy")
      assert policy =~ "form-action https://10.0.0.9:8443;"
      refute policy =~ "'self'"
      refute policy =~ "unsafe-"
      [_, nonce] = Regex.run(~r/script-src 'nonce-([\w-]+)'/, policy)
      assert page.resp_body =~ ~s(<script nonce="#{nonce}">)
      assert page.resp_body =~ ~s(<form method="post" action="https://10.0.0.9:8443/start">)
      assert [[_, cap]] = Regex.scan(~r/name="cap" value="([\w-]{43})"/, page.resp_body)
      assert length(Regex.scan(~r/ name="/, page.resp_body)) == 1
      cap
    end

    # The page of a file, and what its script sends.
    defp file_page(session, id) do
      page = get("/drive/open?id=" <> id, session)
      attr = fn name -> Regex.run(~r/ data-#{name}="([^"]*)"/, page.resp_body) end

      with 200 <- page.status, [_, encoding] <- attr.("encoding") do
        [_, data] =
          Regex.run(~r|<script type="text/plain" id="file-data">([^<]*)</script>|, page.resp_body)

        [_, version] = attr.("version")
        [_, mark] = attr.("page")
        write = page.resp_body =~ " data-write"
        assert page.resp_body =~ "readonly" != write

        %{
          page: page,
          id: id,
          data: Base.decode64!(data),
          encoding: encoding,
          write: write,
          version: version,
          mark: mark
        }
      else
        _ -> page
      end
    end

    defp file_save(session, %{id: id, version: version, mark: mark}, data, headers \\ []) do
      [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, session.resp_body)

      [
        {"content-type", "application/octet-stream"},
        {"x-csrf-token", csrf},
        {"file-id", id},
        {"file-version", to_string(version)},
        {"file-page", mark}
      ]
      |> Map.new()
      |> Map.merge(Map.new(headers))
      |> Enum.reduce(conn(:post, url("/drive/content"), data) |> recycle_cookies(session), fn
        {_, nil}, c -> c
        {k, v}, c -> put_req_header(c, k, v)
      end)
      |> Router.call([])
      |> then(&{&1.status, if(&1.resp_body =~ ~r/^\{/, do: Jason.decode!(&1.resp_body))})
    end

    @tag :drive_qa
    test "Markdown and text open on a page of their own, byte by byte", ctx do
      alias PerimetrDrive, as: D
      {admin, worker, reader, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = PerimetrBase.Drive.context(get_session(worker, "sid"))
      d = PerimetrBase.Drive.handle()
      up = fn name, data -> elem(D.upload(d, owner.session, root, name, data), 1).id end
      text = <<0xFEFF::utf8, "# Привет\r\n</script><script>alert(1)</script>\rend\n">>
      id = up.("Заметка & Co.MD", text)
      txt = up.("empty.txt", "")
      bin = up.("a.bin", "x")

      folder = get("/drive?folder=" <> root, worker).resp_body
      for i <- [id, txt], do: assert(folder =~ ~s(<a class="button" href="/drive/open?id=#{i}">))
      refute folder =~ "/drive/open?id=" <> bin
      # The download stays where it was.
      assert folder =~ ~s(<a href="/drive/download?id=#{id}" download>)

      assert %{data: ^text, encoding: "utf-8", write: true, version: "1", page: page} =
               file_page(worker, id)

      assert get_resp_header(page, "cache-control") == ["private, no-store"]
      [policy] = get_resp_header(page, "content-security-policy")
      assert policy =~ "default-src 'none'" and policy =~ "connect-src 'self'"
      refute policy =~ "img-src"
      refute policy =~ "unsafe"
      assert page.resp_body =~ "Заметка &amp; Co.MD"
      refute page.resp_body =~ "alert(1)"
      assert page.resp_body =~ ~s(id="file-preview")
      assert %{data: "", write: true, page: page} = file_page(worker, txt)
      refute page.resp_body =~ ~s(id="file-preview")

      # Another encoding is only read, and the reason is there.
      old = up.("old.txt", <<0xCF, 0xF0, 0xE8>>)
      wide = up.("wide.md", <<0xFF, 0xFE, ?a, 0>>)
      assert %{encoding: "windows-1251", write: false, page: page} = file_page(worker, old)
      assert page.resp_body =~ "не в кодировке UTF-8"
      assert %{encoding: "utf-16le", write: false} = file_page(worker, wide)

      # The limit, in a file that has several blocks.
      dav = dav_client(worker, root)
      full = :binary.copy("я", 1_048_576)

      [most, more] =
        for {name, data} <- [{"most.md", full}, {"more.md", full <> "x"}] do
          put = dav.("PUT", name, data, [{"content-length", to_string(byte_size(data))}])
          [_, id] = Regex.run(~r/^"([0-9a-f]{32})-1"$/, hd(get_resp_header(put, "etag")))
          id
        end

      assert %{data: ^full, write: true} = file_page(worker, most)
      large = get("/drive/open?id=" <> more, worker)
      assert large.status == 200
      assert large.resp_body =~ "больше 2 МБ"
      assert large.resp_body =~ "/drive/download?id=" <> more
      refute large.resp_body =~ "<textarea"

      # Nobody else, nothing else.
      for {i, status} <- [{bin, 422}, {root, 404}, {"bad", 404}, {String.duplicate("0", 32), 404}],
          do: assert(get("/drive/open?id=" <> i, worker).status == status)

      assert get("/drive/open", worker).status == 404
      assert get("/drive/open?id=" <> id, admin).status == 403
      assert get("/drive/open?id=" <> id).status == 403

      save(worker, "/drive/grant", %{grant | "role" => "read"})
      assert %{data: ^text, write: false, page: page} = file_page(reader, id)
      assert page.resp_body =~ "права на изменение нет"

      for {code, _} <- PerimetrBase.Locale.languages() do
        back = %{"locale" => code, "return_to" => "/drive/open?id=" <> id}
        pref = post(reader, "/language", back)
        assert get_resp_header(pref, "location") == ["/drive/open?id=" <> id]
        page = get("/drive/open?id=" <> id, pref).resp_body
        assert page =~ localized(code, "file.read_only")
        assert page =~ ~s(dir="#{if code == "ar", do: "rtl", else: "ltr"}")
      end

      save(worker, "/drive/revoke", grant)
      assert get("/drive/open?id=" <> id, reader).status == 404
    end

    @tag :drive_qa
    test "a page saves a text as versions, with the rights of this moment", ctx do
      alias PerimetrDrive, as: D
      {_, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = PerimetrBase.Drive.context(get_session(worker, "sid"))
      d = PerimetrBase.Drive.handle()
      {:ok, %{id: id}} = D.upload(d, owner.session, root, "a.md", "one")
      bytes = fn id, v -> elem(D.download(d, owner.session, id, v), 1).bytes end
      p = file_page(writer, id)

      assert file_save(writer, p, "two", [{"x-csrf-token", "bad"}]) == {403, nil}
      assert {422, _} = file_save(writer, p, "two", [{"content-type", "text/plain"}])
      assert {422, _} = file_save(writer, p, "two", [{"file-page", "x"}])

      for v <- ~w(0 -1 1x 2147483647),
          do: assert({422, _} = file_save(writer, %{p | version: v}, "two"))

      assert {422, _} = file_save(writer, p, <<0xFF>>)
      assert {413, _} = file_save(writer, p, :binary.copy("x", 2_097_153))
      assert {404, _} = file_save(writer, %{p | id: String.duplicate("0", 32)}, "two")
      assert {200, %{"version" => 1}} = file_save(writer, p, "one")
      assert bytes.(id, :latest) == "one"

      assert {200, %{"version" => 2} = reply} = file_save(writer, p, "two")
      refute reply["copy"]
      # The answer was lost, so the page sends the same again.
      assert {200, %{"version" => 2}} = file_save(writer, p, "two")
      big = :binary.copy("я", 1_048_576)
      assert {200, %{"version" => 3}} = file_save(writer, %{p | version: 2}, big)
      assert bytes.(id, 2) == "two"
      assert %{data: ^big, version: "3"} = file_page(writer, id)
      assert {200, %{"version" => 4}} = file_save(writer, %{p | version: 3}, "")

      # The versions have an author, and the start of the work is a point of return.
      versions = Jason.decode!(post(writer, "/drive/versions", %{"id" => id}).resp_body)
      assert versions["point"]["version"] == 1
      assert [%{"version" => 4, "author" => "person-reader"} | _] = versions["versions"]

      dav = dav_client(worker, root)
      [lock] = get_resp_header(dav.("LOCK", "a.md", @lockinfo, []), "lock-token")
      assert {423, %{"error" => _}} = file_save(writer, %{p | version: 4}, "locked")
      assert dav.("UNLOCK", "a.md", "", [{"lock-token", lock}]).status == 204

      # A page that is already open loses its rights at once.
      save(worker, "/drive/grant", %{grant | "role" => "read"})
      assert {403, _} = file_save(writer, %{p | version: 4}, "late")
      save(worker, "/drive/revoke", grant)
      assert {404, _} = file_save(writer, %{p | version: 4}, "late")
      assert bytes.(id, :latest) == ""
    end

    @tag :drive_qa
    test "the text of the slower person becomes a copy beside the file", ctx do
      alias PerimetrDrive, as: D
      {_, worker, writer, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = PerimetrBase.Drive.context(get_session(worker, "sid"))
      d = PerimetrBase.Drive.handle()
      {:ok, %{id: id}} = D.upload(d, owner.session, root, "a.md", "one")
      [a, b] = for who <- [worker, writer], do: file_page(who, id)
      assert {200, %{"version" => 2}} = file_save(worker, a, "first")

      assert {200, %{"copy" => copy, "name" => name, "version" => 1}} =
               file_save(writer, b, "second")

      assert name =~ ~r/\Aa_Сотрудник_\d{4}-\d\d-\d\d_\d\d-\d\d-\d\d\.md\z/
      # The same once more is the same copy.
      assert {200, %{"copy" => ^copy}} = file_save(writer, b, "second")
      assert {:ok, %{bytes: "first", version: 2}} = D.download(d, owner.session, id)
      assert {:ok, %{bytes: "second", version: 1}} = D.download(d, owner.session, copy)
      assert {:ok, [_, _]} = D.list(d, owner.session, root)

      # The work goes on in the copy.
      assert {200, %{"version" => 2}} = file_save(writer, %{b | id: copy, version: 1}, "third")
      # Both wrote the same: nothing to keep apart.
      assert {200, %{"version" => 2} = same} = file_save(writer, b, "first")
      refute same["copy"]
    end

    @tag :drive_qa
    test "the many saves of one page are one entry of the history", ctx do
      alias PerimetrDrive, as: D
      {_, worker, writer, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = PerimetrBase.Drive.context(get_session(worker, "sid"))
      {:ok, %{id: id}} = D.upload(PerimetrBase.Drive.handle(), owner.session, root, "a.md", "0")
      [a, b] = for who <- [worker, writer], do: file_page(who, id)
      for v <- 1..4, do: {200, _} = file_save(worker, %{a | version: v}, "a#{v}")
      for v <- 5..6, do: {200, _} = file_save(writer, %{b | version: v}, "b#{v}")
      # One slot of ten minutes for all of them, whenever this runs.
      Repo.query!("UPDATE audit SET utc='2026-01-01T10:05:00Z' WHERE event LIKE 'drive.page.%'")

      shown = fn ->
        page = get("/drive/history?id=" <> id, worker).resp_body
        listed = for [_, v] <- Regex.scan(~r/&amp;version=(\d+)"/, page), do: String.to_integer(v)
        json = Jason.decode!(post(worker, "/drive/versions", %{"id" => id}).resp_body)
        assert Enum.sort(for(v <- json["versions"], do: v["version"])) == listed
        listed
      end

      assert shown.() == [1, 5, 7]
      all = get("/drive/history?id=#{id}&all=1", worker).resp_body
      assert length(Regex.scan(~r/&amp;version=\d+"/, all)) == 7
      # Ten minutes later is another entry.
      Repo.query!(
        "UPDATE audit SET utc='2026-01-01T10:10:00Z' WHERE event LIKE 'drive.page.%' AND target > 3"
      )

      assert shown.() == [1, 3, 5, 7]
      # What is not shown can still be brought back.
      back = %{"id" => id, "source" => "2", "expected" => "7", "confirmed" => "1"}
      assert Jason.decode!(post(worker, "/drive/rollback", back).resp_body) == %{"version" => 8}
    end

    @tag :drive_qa
    test "pictures: view, neighbours, save, and the rights of this moment", ctx do
      alias PerimetrDrive, as: D

      jpeg = fn text ->
        <<0xFF, 0xD8, 0xFF, 0xC0, 17::16, 8, 30::16, 40::16, 3, 0::72, 0xFF, 0xDA, 2::16>> <>
          text <> <<0xFF, 0xD9>>
      end

      head = <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", 4::32, 3::32, 0::72>>
      png = head <> <<0::32, "IDAT", 0::32, 0::32, "IEND", 0xAE426082::32>>
      {admin, worker, reader, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = PerimetrBase.Drive.context(get_session(worker, "sid"))
      d = PerimetrBase.Drive.handle()
      up = fn name, data -> elem(D.upload(d, owner.session, root, name, data), 1).id end

      [ten, two, one] =
        for n <- ["IMG_10.JPG", "img_2.jpeg", "img_1.png"],
            do: up.(n, if(n =~ "png", do: png, else: jpeg.(n)))

      for i <- 1..60, do: up.("other #{i}.txt", "x")
      fake = up.("z.png", "<svg onload=alert(1)>")
      open = fn who, id -> get("/drive/open?id=" <> id, who) end
      show = fn who, id, v -> get("/drive/content?id=#{id}&version=#{v}", who) end

      assert get("/drive?q=img_", worker).resp_body =~
               ~s(<a class="button" href="/drive/open?id=#{two}">)

      page = open.(worker, two)
      assert page.status == 200
      [policy] = get_resp_header(page, "content-security-policy")
      assert String.ends_with?(policy, "; img-src 'self'")
      refute policy =~ "unsafe" or policy =~ "data:" or policy =~ "blob:"
      assert page.resp_body =~ ~s(src="/drive/content?id=#{two}&amp;version=1")
      assert page.resp_body =~ ~s(data-type="image/jpeg")
      assert page.resp_body =~ ~s(data-tool="save")
      # By name, and numbers as numbers.
      assert page.resp_body =~ ~s(rel="prev" href="/drive/open?id=#{one}")
      assert page.resp_body =~ ~s(rel="next" href="/drive/open?id=#{ten}")
      refute open.(worker, one).resp_body =~ ~s(rel="prev")
      rtl = get("/drive/open?id=" <> two, post(worker, "/language", %{"locale" => "ar"}))
      assert rtl.resp_body =~ ~r/rel="prev"[^>]*>→</

      shown = show.(worker, two, 1)
      assert {shown.status, shown.resp_body} == {200, jpeg.("img_2.jpeg")}
      assert get_resp_header(shown, "content-type") == ["image/jpeg"]
      assert get_resp_header(shown, "cache-control") == ["private, no-store"]
      assert get_resp_header(shown, "x-content-type-options") == ["nosniff"]
      assert hd(get_resp_header(show.(worker, one, 1), "content-type")) == "image/png"

      # The name promises a picture, the content is none.
      assert open.(worker, fake).resp_body =~ "не картинка"
      refute open.(worker, fake).resp_body =~ "<img"
      text = up.("a.txt", "x")

      for {id, v, status} <- [
            {fake, 1, 422},
            {text, 1, 422},
            {two, 2, 404},
            {two, 0, 422},
            {two, "x", 422},
            {root, 1, 404}
          ],
          do: assert(show.(worker, id, v).status == status)

      assert show.(admin, two, 1).status == 403
      assert get("/drive/content?id=#{two}&version=1").status == 403

      # A save is a version of its own, also right after another one.
      mark = String.duplicate("a", 32)
      p = %{id: two, version: 1, mark: mark}

      for bad <- [jpeg.("x") <> "x", binary_part(png, 0, 40), "x", ""],
          do: assert({422, _} = file_save(worker, p, bad))

      assert {200, %{"version" => 2}} = file_save(worker, p, jpeg.("new"))
      assert {200, %{"version" => 3}} = file_save(worker, %{p | version: 2}, png)
      history = get("/drive/history?id=" <> two, worker).resp_body
      assert length(Regex.scan(~r/&amp;version=\d+"/, history)) == 3
      assert get_resp_header(show.(worker, two, 3), "content-type") == ["image/png"]
      assert {200, %{"copy" => copy}} = file_save(reader, p, jpeg.("late"))
      assert show.(reader, copy, 1).resp_body == jpeg.("late")

      # The original comes back byte by byte.
      back = %{"id" => two, "source" => "1", "expected" => "3", "confirmed" => "1"}
      assert %{"version" => 4} = Jason.decode!(post(worker, "/drive/rollback", back).resp_body)
      assert show.(worker, two, 4).resp_body == jpeg.("img_2.jpeg")

      save(worker, "/drive/grant", %{grant | "role" => "read"})
      page = open.(reader, two).resp_body
      assert page =~ ~s(data-tool="in") and page =~ "права на изменение нет"
      refute page =~ ~s(data-tool="save") or page =~ " data-write"
      assert {403, %{"error" => "Только чтение" <> _}} = file_save(reader, %{p | version: 4}, png)
      assert show.(reader, two, 4).status == 200
      save(worker, "/drive/revoke", grant)
      for c <- [open.(reader, two), show.(reader, two, 4)], do: assert(c.status == 404)
      assert {404, _} = file_save(reader, %{p | version: 4}, png)
    end

    @tag :drive_qa
    test "DocsAPI capabilities follow rights, versions, locks and attribution", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {admin, worker, writer, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      dav = dav_client(worker, root)
      [old, new, last] = for text <- ~w(old new last), do: <<"PK", 3, 4, text::binary>>
      {:ok, file} = D.upload(d, owner.session, root, "word.docx", old)
      {:ok, pdf} = D.upload(d, owner.session, root, "a.pdf", "%PDF-")
      {:ok, _} = D.upload(d, owner.session, root, "slides.pptx", old)
      {:ok, text} = D.upload(d, owner.session, root, "a.txt", "text")
      save = &%{"expected" => &1, "data" => Base.encode64(&2)}
      error = &%{"ok" => false, "error" => &1}

      folder = get("/drive?folder=" <> root, writer).resp_body
      assert length(Regex.scan(~r|action="/drive/docs"|, folder)) == 3
      assert length(Regex.scan(~r|action="/drive/preview"|, folder)) == 2
      refute folder =~ ~s(action="/drive/edit")
      assert get("/drive/history?id=" <> file.id, writer).resp_body =~ ~s(action="/drive/docs")

      p = %{"id" => file.id, "expected" => "1"}
      assert request(:post, url("/drive/docs"), writer, p).status == 403
      assert get("/drive/docs", writer).status == 404
      assert post(admin, "/drive/docs", p).status == 403
      assert post(writer, "/drive/docs", Map.put(p, "url", "file")).status == 422
      assert post(writer, "/drive/docs", %{p | "expected" => "2"}).status == 409
      for id <- [text.id, root, "bad"], do: assert(docs_status(writer, id) == 422)
      assert docs_status(writer, String.duplicate("0", 32)) == 404

      data = :binary.copy("x", 1_048_577)
      big = dav.("PUT", "big.docx", data, [{"content-length", to_string(byte_size(data))}])
      [_, big] = Regex.run(~r/^"([0-9a-f]{32})-1"$/, hd(get_resp_header(big, "etag")))
      assert docs_status(writer, big) == 200

      cap = docs_cap(writer, file, 1)
      owner_cap = docs_cap(worker, file, 1)

      info = %{
        "ok" => true,
        "id" => file.id,
        "version" => 1,
        "name" => "word.docx",
        "user" => "3",
        "label" => "person-reader",
        "own" => "person-reader",
        "role" => "Сотрудник",
        "external" => false,
        "client" => nil,
        "edit" => true,
        "lang" => "ru"
      }

      assert rpc.("check", cap, %{}) == info
      assert rpc.("open", cap, %{}) == Map.put(info, "data", Base.encode64(old))

      # Each type is saved with its own signature only.
      paper = docs_cap(worker, pdf, 1)
      assert %{"edit" => true, "data" => "JVBERi0="} = rpc.("open", paper, %{})
      assert rpc.("save", paper, save.(1, new)) == error.("unsupported")
      assert rpc.("save", cap, save.(1, "%PDF-1")) == error.("unsupported")
      assert rpc.("save", paper, save.(1, "%PDF-1")) == %{"ok" => true, "version" => 2}
      assert {:ok, %{bytes: "%PDF-1"}} = D.download(d, owner.session, pdf.id, 2)

      [lock] = get_resp_header(dav.("LOCK", "word.docx", @lockinfo, []), "lock-token")
      for c <- [cap, owner_cap], do: assert(rpc.("save", c, save.(1, new)) == error.("locked"))
      assert dav.("UNLOCK", "word.docx", "", [{"lock-token", lock}]).status == 204

      # Both open sessions advance together. A repeated save remains stale.
      assert rpc.("save", cap, save.(2, new)) == error.("conflict")
      assert rpc.("save", cap, save.(1, new)) == %{"ok" => true, "version" => 2}
      assert rpc.("save", cap, save.(1, last)) == error.("conflict")
      assert %{"version" => 2, "user" => "2"} = rpc.("check", owner_cap, %{})
      assert rpc.("save", owner_cap, save.(2, last)) == %{"ok" => true, "version" => 3}
      assert %{"version" => 3} = rpc.("check", cap, %{})
      assert {:ok, %{bytes: ^old}} = D.download(d, owner.session, file.id, 1)
      assert {:ok, %{bytes: ^last}} = D.download(d, owner.session, file.id, :latest)

      assert [%{"actor" => 3, "target" => 2}, %{"actor" => 2, "target" => 3}] =
               rows(
                 "SELECT actor,target FROM audit WHERE event LIKE 'drive.edit.%.#{file.id}' ORDER BY id"
               )

      # A version from outside the editor invalidates every open capability.
      assert {:ok, %{version: 4}} = D.upload_version(d, owner.session, file.id, 3, new)
      for op <- ~w(open check), do: assert(rpc.(op, cap, %{}) == error.("conflict"))
      assert rpc.("save", owner_cap, save.(4, last)) == error.("conflict")
    end

    @tag :drive_qa
    test "DocsAPI makes one new file from a version of an old format", ctx do
      alias PerimetrBase.{Drive, DriveDocs}
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      {:ok, old} = D.upload(d, owner.session, root, "Отчёт.doc", "old")
      new = <<"PK", 3, 4, "new">>
      error = &%{"ok" => false, "error" => &1}
      convert = &rpc.("convert", &1, %{"data" => Base.encode64(new)})
      names = fn -> for {:ok, l} <- [D.list(d, owner.session, root)], n <- l, do: n.name end

      # Opening it is reading. Nothing is made by that.
      cap = docs_cap(writer, old, 1)
      other = docs_cap(worker, old, 1)
      assert %{"edit" => false} = rpc.("check", cap, %{})

      assert rpc.("save", cap, %{"expected" => 1, "data" => Base.encode64(new)}) ==
               error.("forbidden")

      assert rpc.("converted", cap, %{}) == %{"ok" => true, "write" => true, "copy" => nil}
      assert rpc.("follow", cap, %{}) == error.("not_found")
      assert rpc.("convert", cap, %{"data" => Base.encode64("%PDF-")}) == error.("unsupported")
      assert names.() == ["Отчёт.doc"]

      # Both people at once get the same file.
      [a, b] =
        [cap, other] |> Enum.map(&Task.async(fn -> convert.(&1) end)) |> Task.await_many(30_000)

      assert %{"ok" => true, "name" => "Отчёт.docx", "id" => id} = a
      assert %{"id" => ^id} = b
      assert Enum.sort([a["made"], b["made"]]) == [false, true]
      assert Enum.sort(names.()) == ["Отчёт.doc", "Отчёт.docx"]
      copy = %{"id" => id, "name" => "Отчёт.docx"}
      assert rpc.("converted", cap, %{}) == %{"ok" => true, "write" => true, "copy" => copy}
      assert %{"ok" => true, "cap" => next} = rpc.("follow", cap, %{})
      assert %{"edit" => true, "id" => ^id, "user" => "3"} = rpc.("check", next, %{})
      assert {:ok, %{bytes: ^new}} = D.download(d, owner.session, id)
      assert {:ok, %{version: 1, bytes: "old"}} = D.download(d, owner.session, old.id)
      maker = if a["made"], do: 3, else: 2

      assert [%{"actor" => ^maker}] =
               rows("SELECT actor FROM audit WHERE event LIKE 'drive.edit.%.#{id}'")

      # The rights to it are those of the folder, no more.
      assert {:ok, {%{root_id: ^root}, :write}} =
               D.rights(d, elem(Drive.context(get_session(writer, "sid")), 1).session, id)

      # Other formats have no such way.
      for op <- ~w(converted follow), do: assert(rpc.(op, next, %{}) == error.("conflict"))
      assert convert.(next) == error.("conflict")

      # A deleted file is made again, and a taken name stays with its file.
      assert {:ok, _} = D.trash(d, owner.session, id, 1)
      assert %{"copy" => nil} = rpc.("converted", cap, %{})
      {:ok, taken} = D.upload(d, owner.session, root, "отчёт.DOCX", "taken")

      assert %{"made" => true, "name" => "Отчёт_Сотрудник_" <> _, "id" => second} =
               convert.(cap)

      assert {:ok, %{version: 1, bytes: "taken"}} = D.download(d, owner.session, taken.id)

      # The new version of the old file has no copy yet, the old grant is stale.
      {:ok, _} = D.upload_version(d, owner.session, old.id, 1, "newer")
      assert convert.(cap) == error.("conflict")
      cap = docs_cap(writer, old, 2)
      assert %{"copy" => nil} = rpc.("converted", cap, %{})
      assert %{"made" => true, "id" => third} = convert.(cap)
      refute third in [id, second]

      # A reader sees the old file and learns that nothing can be made. A right that
      # is lost after the check is missing in the publication.
      {:ok, _} = D.trash(d, owner.session, third, 1)
      save(worker, "/drive/grant", %{grant | "role" => "read"})
      assert rpc.("converted", cap, %{}) == %{"ok" => true, "write" => false, "copy" => nil}
      before = names.()
      assert convert.(cap) == error.("forbidden")
      save(worker, "/drive/revoke", grant)
      assert convert.(cap) == error.("not_found")
      assert rpc.("converted", cap, %{}) == error.("not_found")
      assert names.() == before
      assert DriveDocs.call(:origin, cap) == {:error, :invalid_input}
    end

    @tag :drive_qa
    test "DocsAPI moves large files in blocks and publishes them atomically", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      dav = dav_client(worker, root)
      error = &%{"ok" => false, "error" => &1}
      block = D.block_size()
      old = <<"PK", 3, 4>> <> :binary.copy("o", block)
      new = <<"PK", 3, 4>> <> :binary.copy("n", 2 * block)
      total = byte_size(new)

      put = dav.("PUT", "big.docx", old, [{"content-length", to_string(byte_size(old))}])
      [_, id] = Regex.run(~r/^"([0-9a-f]{32})-1"$/, hd(get_resp_header(put, "etag")))
      cap = docs_cap(writer, %{id: id}, 1)
      owner_cap = docs_cap(worker, %{id: id}, 1)

      read = fn cap, size ->
        for offset <- 0..(size - 1)//block, into: "" do
          assert %{"ok" => true, "data" => data} = rpc.("read", cap, %{"offset" => offset})
          Base.decode64!(data)
        end
      end

      more = %{"size" => byte_size(old), "shown" => false}
      assert rpc.("info", cap, %{}) == Map.merge(rpc.("check", cap, %{}), more)

      assert rpc.("open", cap, %{}) == error.("too_large")
      assert read.(cap, byte_size(old)) == old
      assert rpc.("read", cap, %{"offset" => byte_size(old)}) == error.("invalid_input")

      start = %{"expected" => 1, "total" => total}
      assert rpc.("begin", cap, %{start | "expected" => 2}) == error.("conflict")
      assert rpc.("begin", cap, %{start | "total" => D.max_size() + 1}) == error.("too_large")
      assert %{"ok" => true, "upload" => replaced} = rpc.("begin", cap, start)
      assert %{"ok" => true, "upload" => upload} = rpc.("begin", cap, start)
      assert upload =~ ~r/\A[0-9a-f]{32}\z/ and upload != replaced
      {:ok, actor} = Drive.context(get_session(writer, "sid"))
      target = {:version, id, 1}
      assert {:ok, %{id: ordinary}} = D.begin_upload(d, actor.session, target, total, :resume)
      refute ordinary in [upload, replaced]

      assert {:error, :not_found} =
               D.chunk(d, actor.session, upload, 0, binary_part(new, 0, block))

      assert {:error, :not_found} = D.publish(d, actor.session, target, total, upload)

      chunk = fn cap, upload, offset, count ->
        data = Base.encode64(binary_part(new, offset, count))
        rpc.("chunk", cap, %{"upload" => upload, "offset" => offset, "data" => data})
      end

      finish = Map.put(start, "upload", upload)
      # Only the owning capability can discard an unpublished editor transfer.
      assert chunk.(cap, upload, 0, block) == %{"ok" => true, "offset" => block}
      assert rpc.("abandon", owner_cap, finish) == error.("conflict")
      assert rpc.("abandon", cap, %{finish | "upload" => ordinary}) == error.("conflict")
      assert rpc.("abandon", cap, %{finish | "expected" => 2}) == error.("conflict")
      assert rpc.("abandon", cap, finish) == %{"ok" => true}
      assert rpc.("finish", cap, finish) == error.("conflict")
      assert rows("SELECT 1 FROM perimetr_drive.uploads WHERE id='#{upload}'") == []
      assert rows("SELECT 1 FROM perimetr_drive.chunks WHERE upload_id='#{upload}'") == []
      assert {:ok, %{id: ^ordinary}} = D.begin_upload(d, actor.session, target, total, :resume)
      assert %{"upload" => upload} = rpc.("begin", cap, start)
      finish = Map.put(start, "upload", upload)
      assert chunk.(cap, replaced, 0, block) == error.("conflict")
      assert chunk.(owner_cap, upload, 0, block) == error.("conflict")
      assert chunk.(cap, upload, 0, 4) == error.("invalid_input")
      assert chunk.(cap, upload, 0, block) == %{"ok" => true, "offset" => block}
      assert chunk.(cap, upload, 0, block) == error.("conflict")
      assert rpc.("finish", cap, finish) == error.("conflict")

      save(worker, "/drive/grant", %{grant | "role" => "read"})
      assert rpc.("begin", cap, start) == error.("forbidden")
      assert chunk.(cap, upload, block, block) == error.("forbidden")
      assert rpc.("finish", cap, finish) == error.("forbidden")
      assert %{"ok" => true} = rpc.("read", cap, %{"offset" => 0})
      save(worker, "/drive/grant", grant)

      assert chunk.(cap, upload, block, block) == %{"ok" => true, "offset" => 2 * block}
      assert chunk.(cap, upload, 2 * block, 4) == %{"ok" => true, "offset" => total}
      assert rpc.("finish", owner_cap, finish) == error.("conflict")

      for {k, v} <- [{"total", total - 1}, {"expected", 2}, {"upload", replaced}],
          do: assert(rpc.("finish", cap, %{finish | k => v}) == error.("conflict"))

      [lock] = get_resp_header(dav.("LOCK", "big.docx", @lockinfo, []), "lock-token")
      assert rpc.("finish", cap, finish) == error.("locked")
      assert dav.("UNLOCK", "big.docx", "", [{"lock-token", lock}]).status == 204
      assert %{"version" => 1} = rpc.("check", owner_cap, %{})
      assert rows("SELECT 1 FROM audit WHERE event LIKE 'drive.edit.%'") == []

      assert rpc.("finish", cap, finish) == %{"ok" => true, "version" => 2}
      assert rpc.("abandon", cap, finish) == error.("conflict")
      assert rpc.("finish", cap, finish) == error.("conflict")
      for c <- [cap, owner_cap], do: assert(%{"version" => 2} = rpc.("check", c, %{}))
      assert %{"size" => ^total} = rpc.("info", owner_cap, %{})
      assert read.(owner_cap, total) == new
      assert {:ok, %{size: size}} = D.open_file(d, owner.session, id, 1)
      assert size == byte_size(old)

      assert [%{"actor" => 3, "target" => 2}] =
               rows("SELECT actor,target FROM audit WHERE event LIKE 'drive.edit.%'")

      # A single-block upload uses the inline path. Another save strands it.
      small = <<"PK", 3, 4, "small">>
      start = %{"expected" => 2, "total" => byte_size(small)}
      assert %{"upload" => stale} = rpc.("begin", owner_cap, start)
      assert %{"upload" => upload} = rpc.("begin", cap, start)
      data = %{"upload" => upload, "offset" => 0, "data" => Base.encode64(small)}
      assert %{"ok" => true} = rpc.("chunk", cap, data)
      assert %{"version" => 3} = rpc.("finish", cap, Map.put(start, "upload", upload))
      assert rpc.("chunk", owner_cap, %{data | "upload" => stale}) == error.("conflict")
      assert {:ok, %{version: 3, bytes: ^small}} = D.download(d, owner.session, id)

      {:ok, pdf} = D.upload(d, owner.session, root, "a.pdf", "%PDF-")
      paper = docs_cap(worker, pdf, 1)
      assert %{"ok" => true, "data" => "JVBERi0="} = rpc.("read", paper, %{"offset" => 0})
      start = %{"expected" => 1, "total" => byte_size(small)}
      assert %{"upload" => upload} = rpc.("begin", paper, start)
      data = %{"upload" => upload, "offset" => 0, "data" => Base.encode64(small)}
      assert rpc.("chunk", paper, data) == error.("unsupported")

      assert %{"ok" => true} =
               rpc.("chunk", paper, %{data | "data" => Base.encode64("%PDF-news")})

      save(worker, "/drive/grant", %{grant | "role" => "read"})
      view = docs_cap(writer, pdf, 1)
      assert %{"edit" => false} = rpc.("check", view, %{})
      assert rpc.("begin", view, %{"expected" => 1, "total" => 4}) == error.("forbidden")
    end

    @tag :drive_qa
    test "DocsAPI rechecks a contributing peer inside the publication transaction", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      error = &%{"ok" => false, "error" => &1}
      [old, new, last] = for text <- ~w(old new last), do: <<"PK", 3, 4, text::binary>>
      {:ok, file} = D.upload(d, owner.session, root, "pair.docx", old)
      {:ok, other} = D.upload(d, owner.session, root, "other.docx", old)
      owner_cap = docs_cap(worker, file, 1)
      peer = docs_cap(writer, file, 1)
      elsewhere = docs_cap(writer, other, 1)
      save(worker, "/drive/grant", %{grant | "role" => "read"})
      view = docs_cap(writer, file, 1)
      save(worker, "/drive/grant", grant)

      stage = fn version, bytes ->
        start = %{"expected" => version, "total" => byte_size(bytes)}
        assert %{"ok" => true, "upload" => upload} = rpc.("begin", owner_cap, start)
        data = %{"upload" => upload, "offset" => 0, "data" => Base.encode64(bytes)}
        assert %{"ok" => true} = rpc.("chunk", owner_cap, data)
        Map.put(start, "upload", upload)
      end

      audit = fn ->
        rows("SELECT actor,target FROM audit WHERE event LIKE 'drive.edit.%' ORDER BY id")
      end

      staged = fn finish ->
        rows("SELECT id FROM perimetr_drive.uploads WHERE id='#{finish["upload"]}'") != []
      end

      finish = stage.(1, new)
      both = Map.put(finish, "peer", peer)

      for bad <- [nil, "", 1, [peer], %{"cap" => peer}, peer <> "x", peer <> "\n"],
          do:
            assert(rpc.("finish", owner_cap, %{both | "peer" => bad}) == error.("invalid_input"))

      # Well formed, but unknown, not distinct, not editable or for another file.
      for bad <- [PerimetrBase.Password.token(), owner_cap, view, elsewhere],
          do: assert(rpc.("finish", owner_cap, %{both | "peer" => bad}) == error.("forbidden"))

      # No other operation may appear to have checked a peer.
      assert rpc.("abandon", owner_cap, both) == error.("invalid_input")

      # Hold the staged row. Publication stops at its seal, after every earlier
      # check. The peer then loses write access before publication can continue.
      {:ok, task} =
        Repo.transaction(fn ->
          assert [_] =
                   rows(
                     "SELECT id FROM perimetr_drive.uploads WHERE id='#{finish["upload"]}' FOR UPDATE"
                   )

          task = Task.async(fn -> rpc.("finish", owner_cap, both) end)

          assert Enum.any?(1..200, fn _ ->
                   Process.sleep(25)

                   rows(
                     "SELECT 1 FROM pg_locks WHERE NOT granted AND pg_backend_pid()=ANY(pg_blocking_pids(pid))"
                   ) != []
                 end)

          assert 1 ==
                   DB.run(
                     Repo,
                     "UPDATE perimetr_drive.grants SET access_level='read' WHERE workspace_id=$1 AND root_id=$2 AND account_id='3'",
                     [ctx.schema <> "_1", root]
                   )

          task
        end)

      assert Task.await(task, 20_000) == error.("forbidden")
      assert {:ok, [%{version: 1}]} = D.versions(d, owner.session, file.id)
      assert {:ok, %{version: 1, bytes: ^old}} = D.download(d, owner.session, file.id)
      assert audit.() == []
      assert staged.(finish)

      # The same upload is published once both can write again.
      save(worker, "/drive/grant", grant)
      assert rpc.("finish", owner_cap, both) == %{"ok" => true, "version" => 2}
      assert {:ok, %{version: 2, bytes: ^new}} = D.download(d, owner.session, file.id)
      assert audit.() == [%{"actor" => 2, "target" => 2}]
      for c <- [owner_cap, peer], do: assert(%{"version" => 2} = rpc.("check", c, %{}))

      # A peer without a session is refused. A single writer needs no peer.
      finish = stage.(2, last)
      assert post(writer, "/logout", %{}).status == 303
      assert rpc.("finish", owner_cap, Map.put(finish, "peer", peer)) == error.("forbidden")
      assert staged.(finish)
      assert rpc.("finish", owner_cap, finish) == %{"ok" => true, "version" => 3}
    end

    @tag :drive_qa
    test "DocsAPI release frees slots after real opens and never invalidates a peer", ctx do
      alias PerimetrBase.{Drive, DriveDocs}
      rpc = enable_docs(ctx)
      {_, worker, _, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))

      {:ok, file} =
        PerimetrDrive.upload(Drive.handle(), owner.session, root, "release.docx", <<"PK", 3, 4>>)

      keep = docs_cap(worker, file, 1)

      for _ <- 1..55 do
        cap = docs_cap(worker, file, 1)
        assert %{"ok" => true} = rpc.("info", cap, %{})
        assert %{"ok" => true} = rpc.("release", cap, %{})
        assert %{"ok" => false, "error" => "forbidden"} = rpc.("check", cap, %{})
      end

      assert %{"ok" => true} = rpc.("check", keep, %{})
      assert map_size(:sys.get_state(DriveDocs).caps) == 1
    end

    @tag :drive_qa
    test "DocsAPI capabilities renew only on successful use and end with the session", ctx do
      alias PerimetrBase.{Drive, DriveDocs}
      rpc = enable_docs(ctx)
      {_, worker, _, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))

      {:ok, file} =
        PerimetrDrive.upload(Drive.handle(), owner.session, root, "a.docx", <<"PK", 3, 4>>)

      cap = docs_cap(worker, file, 1)

      left = fn ->
        [entry] = Map.values(:sys.get_state(DriveDocs).caps)
        entry.expires - System.monotonic_time(:second)
      end

      shorten = fn ->
        :sys.replace_state(DriveDocs, fn state ->
          soon = System.monotonic_time(:second) + 60
          %{state | caps: Map.new(state.caps, fn {k, e} -> {k, %{e | expires: soon}} end)}
        end)
      end

      assert left.() in 1100..1200

      for {op, extra} <- [{"check", %{}}, {"info", %{}}, {"read", %{"offset" => 0}}] do
        shorten.()
        assert %{"ok" => true} = rpc.(op, cap, extra)
        assert left.() in 1100..1200
      end

      shorten.()
      assert %{"ok" => false} = rpc.("begin", cap, %{"expected" => 9, "total" => 4})
      assert left.() <= 60

      # An active capability never outlives the account session.
      assert %{"ok" => true} = rpc.("check", cap, %{})
      DB.run(Repo, "UPDATE sessions SET expires=0")
      assert rpc.("check", cap, %{}) == %{"ok" => false, "error" => "forbidden"}
    end

    @tag :drive_qa
    test "DocsAPI capabilities end with rights, renames, logout, expiry and restart", ctx do
      alias PerimetrBase.{Drive, DriveDocs}
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      dav = dav_client(worker, root)
      bytes = <<"PK", 3, 4>>
      {:ok, file} = D.upload(Drive.handle(), owner.session, root, "word.docx", bytes)
      save = %{"expected" => 1, "data" => Base.encode64(bytes)}
      error = &%{"ok" => false, "error" => &1}
      cap = docs_cap(writer, file, 1)

      save(worker, "/drive/grant", %{grant | "role" => "read"})
      assert %{"ok" => true, "edit" => false} = rpc.("check", cap, %{})
      assert rpc.("save", cap, save) == error.("forbidden")
      view = docs_cap(writer, file, 1)
      save(worker, "/drive/grant", grant)
      assert %{"edit" => true} = rpc.("check", cap, %{})
      assert %{"edit" => false} = rpc.("check", view, %{})
      assert rpc.("save", view, save) == error.("forbidden")

      save(worker, "/drive/revoke", grant)
      for op <- ~w(open check), do: assert(rpc.(op, cap, %{}) == error.("not_found"))
      assert rpc.("save", cap, save) == error.("not_found")
      save(worker, "/drive/grant", grant)

      move = [{"destination", url("/dav/renamed.docx")}]
      assert dav.("MOVE", "word.docx", "", move).status == 201
      assert rpc.("save", cap, save) == error.("conflict")

      cap = docs_cap(writer, file, 1)
      assert %{"name" => "renamed.docx"} = rpc.("check", cap, %{})
      assert post(writer, "/logout", %{}).status == 303
      assert rpc.("save", cap, save) == error.("forbidden")

      cap = docs_cap(worker, file, 1)

      :sys.replace_state(DriveDocs, fn state ->
        now = System.monotonic_time(:second)
        %{state | caps: Map.new(state.caps, fn {k, e} -> {k, %{e | expires: now}} end)}
      end)

      assert rpc.("check", cap, %{}) == error.("forbidden")

      cap = docs_cap(worker, file, 1)
      stop_supervised!(PerimetrBase)
      boot(ctx)
      assert rpc.("check", cap, %{}) == error.("forbidden")
      {:ok, owner} = Drive.context(get_session(sign_in("worker", ctx.pass), "sid"))
      assert {:ok, %{version: 1}} = D.open_file(Drive.handle(), owner.session, file.id)
    end

    defp recover(rpc, cap, expected, bytes) do
      start = %{"expected" => expected, "total" => byte_size(bytes)}

      with %{"upload" => upload} <- rpc.("recovery_begin", cap, start),
           data = %{"upload" => upload, "offset" => 0, "data" => Base.encode64(bytes)},
           %{"ok" => true} <- rpc.("recovery_chunk", cap, data),
           do: rpc.("recovery_finish", cap, Map.put(start, "upload", upload))
    end

    # Who has written a copy is in its history. The name says nobody, see Drive.role/1.
    defp assert_conflict_name(actual, stem) do
      prefix = stem <> "_Сотрудник_"
      assert String.starts_with?(actual, prefix)

      assert String.replace_prefix(actual, prefix, "") =~
               ~r/^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}(_[0-9]+)?[.]docx$/
    end

    defp recovery_copies(ctx) do
      rows(
        "SELECT id,name FROM perimetr_drive.nodes WHERE workspace_id='#{ctx.schema}_1' AND name ~ '_Сотрудник_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}' ORDER BY name"
      )
    end

    @tag :drive_qa
    test "DocsAPI recovery adds a copy beside a renamed, moved or replaced original", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      dav = dav_client(worker, root)
      error = &%{"ok" => false, "error" => &1}
      [old, edit, other] = for text <- ~w(old edit other), do: <<"PK", 3, 4, text::binary>>
      {:ok, file} = D.upload(d, owner.session, root, "word.docx", old)
      cap = docs_cap(writer, file, 1)
      save = %{"expected" => 1, "data" => Base.encode64(edit)}

      move = fn from, to ->
        dav.("MOVE", from, "", [{"destination", url("/dav/" <> to)}]).status
      end

      # Without a conflict the ordinary save is the only way to publish.
      assert recover(rpc, cap, 1, edit) == error.("conflict")
      assert recovery_copies(ctx) == []

      assert move.("word.docx", "renamed.DOCX") == 201
      reply = recover(rpc, cap, 1, edit)
      assert %{"id" => copy, "name" => filename2966} = reply
      assert_conflict_name(filename2966, "word")
      assert reply == %{"ok" => true, "version" => 1, "id" => copy, "name" => reply["name"]}
      assert copy != file.id
      assert {:ok, %{parent_id: ^root}} = D.stat(d, owner.session, copy)
      assert {:ok, %{bytes: ^edit}} = D.download(d, owner.session, copy)

      # The capability stays pinned to the original and strict elsewhere.
      for op <- ~w(check info open), do: assert(rpc.(op, cap, %{}) == error.("conflict"))
      assert rpc.("save", cap, save) == error.("conflict")
      assert rpc.("begin", cap, %{"expected" => 1, "total" => 4}) == error.("conflict")

      assert %{"name" => filename2977} = recover(rpc, cap, 1, edit)
      assert_conflict_name(filename2977, "word")
      assert {:ok, %{version: 1, bytes: ^edit}} = D.download(d, owner.session, copy)

      assert dav.("MKCOL", "sub/", "", []).status == 201
      assert move.("renamed.DOCX", "sub/renamed.DOCX") == 201
      {:ok, %{parent_id: sub}} = D.stat(d, owner.session, file.id)
      assert %{"id" => moved, "name" => filename2983} = recover(rpc, cap, 1, edit)
      assert_conflict_name(filename2983, "word")
      assert {:ok, %{parent_id: ^sub}} = D.stat(d, owner.session, moved)

      # Back at the original name and place, only the head has changed.
      assert move.("sub/renamed.DOCX", "word.docx") == 201
      assert {:ok, %{version: 2}} = D.upload_version(d, owner.session, file.id, 1, other)
      assert %{"id" => last, "name" => filename2989} = recover(rpc, cap, 1, edit)
      assert_conflict_name(filename2989, "word")

      assert {:ok, [%{version: 1}, %{version: 2}]} = D.versions(d, owner.session, file.id)
      assert {:ok, %{bytes: ^old}} = D.download(d, owner.session, file.id, 1)
      assert {:ok, %{bytes: ^other}} = D.download(d, owner.session, file.id)

      for id <- [copy, moved, last] do
        event = "drive.edit.#{ctx.schema}_1.#{id}"

        assert [%{"actor" => 3, "target" => 1}] =
                 rows("SELECT actor,target FROM audit WHERE event='#{event}'")
      end

      assert rows("SELECT 1 FROM audit WHERE event LIKE 'drive.edit.%.#{file.id}'") == []

      # A copy is an ordinary file with its own capabilities.
      fresh = docs_cap(writer, %{id: last}, 1)
      assert %{"id" => ^last, "version" => 1, "edit" => true} = rpc.("check", fresh, %{})
    end

    @tag :drive_qa
    test "DocsAPI recovery keeps blocks private, follows late moves and refuses replay", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      {:ok, actor} = Drive.context(get_session(writer, "sid"))
      d = Drive.handle()
      dav = dav_client(worker, root)
      error = &%{"ok" => false, "error" => &1}
      block = D.block_size()
      bytes = <<"PK", 3, 4>> <> :binary.copy("n", block)
      total = byte_size(bytes)
      {:ok, file} = D.upload(d, owner.session, root, "big.docx", <<"PK", 3, 4>>)
      cap = docs_cap(writer, file, 1)
      owner_cap = docs_cap(worker, file, 1)
      {:ok, _} = D.upload_version(d, owner.session, file.id, 1, <<"PK", 3, 4, "other">>)

      start = %{"expected" => 1, "total" => total}
      too_large = %{start | "total" => D.max_size() + 1}
      assert rpc.("recovery_begin", cap, too_large) == error.("too_large")

      for v <- [0, 2, 3] do
        assert rpc.("recovery_begin", cap, %{start | "expected" => v}) == error.("conflict")
      end

      assert %{"upload" => replaced} = rpc.("recovery_begin", cap, start)
      assert %{"ok" => true, "upload" => upload} = reply = rpc.("recovery_begin", cap, start)
      assert map_size(reply) == 2 and upload =~ ~r/\A[0-9a-f]{32}\z/ and upload != replaced
      finish = Map.put(start, "upload", upload)

      chunk = fn cap, upload, offset, count ->
        data = Base.encode64(binary_part(bytes, offset, count))
        rpc.("recovery_chunk", cap, %{"upload" => upload, "offset" => offset, "data" => data})
      end

      assert chunk.(cap, replaced, 0, block) == error.("conflict")
      assert chunk.(owner_cap, upload, 0, block) == error.("conflict")
      assert chunk.(cap, upload, 0, 4) == error.("invalid_input")
      assert chunk.(cap, upload, 0, block) == %{"ok" => true, "offset" => block}
      assert chunk.(cap, upload, 0, block) == error.("conflict")
      assert rpc.("recovery_finish", cap, finish) == error.("conflict")
      assert chunk.(cap, upload, block, 4) == %{"ok" => true, "offset" => total}

      # Neither the web scope, a DAV scope nor an ordinary save sees the blocks.
      target = {:beside, file}
      first = binary_part(bytes, 0, block)

      editor = PerimetrBase.DriveEditor.docs_handle(file)

      for handle <- [d, editor],
          do: assert({:error, :not_found} = D.chunk(handle, actor.session, upload, 0, first))

      assert {:error, :not_found} = D.publish(d, actor.session, target, total, upload)
      # The adapter for ordinary saves cannot create files at all.
      assert {:error, :unavailable} = D.publish(editor, actor.session, target, total, upload)

      assert [%{"scope" => scope}] =
               rows("SELECT scope FROM perimetr_drive.uploads WHERE id='#{upload}'")

      assert is_binary(scope) and not D.Input.node_id?(scope)
      refute get("/drive?folder=" <> root, writer).resp_body =~ "big_Сотрудник_"
      refute dav.("PROPFIND", "", "", [{"depth", "1"}]).resp_body =~ "big_Сотрудник_"
      assert get("/drive/download?id=" <> upload, writer).status == 404
      assert rpc.("finish", cap, finish) == error.("conflict")
      assert rpc.("recovery_finish", owner_cap, finish) == error.("conflict")

      for {k, v} <- [{"total", total - 1}, {"expected", 2}, {"upload", replaced}],
          do: assert(rpc.("recovery_finish", cap, %{finish | k => v}) == error.("conflict"))

      # The destination folder must be writable at publication.
      [lock] = get_resp_header(dav.("LOCK", "", @lockinfo, []), "lock-token")
      assert rpc.("recovery_finish", cap, finish) == error.("locked")
      assert dav.("UNLOCK", "", "", [{"lock-token", lock}]).status == 204

      # A move and a taken name after the last block need no second transfer.
      assert dav.("MKCOL", "sub/", "", []).status == 201
      destination = [{"destination", url("/dav/sub/late.docx")}]
      assert dav.("MOVE", "big.docx", "", destination).status == 201
      {:ok, %{parent_id: sub}} = D.stat(d, owner.session, file.id)

      {:ok, taken} =
        D.upload(d, owner.session, sub, "big_Сотрудник_2000-01-01_00-00-00.docx", "keep")

      # Two identical requests publish once.
      results =
        1..2
        |> Task.async_stream(fn _ -> rpc.("recovery_finish", cap, finish) end, timeout: 30_000)
        |> Enum.map(fn {:ok, reply} -> reply end)

      assert [%{"id" => copy, "version" => 1, "name" => filename3098}] =
               Enum.filter(results, & &1["ok"])

      assert_conflict_name(filename3098, "big")

      assert error.("conflict") in results
      assert rpc.("recovery_finish", cap, finish) == error.("conflict")
      assert chunk.(cap, upload, 0, block) == error.("conflict")
      assert length(recovery_copies(ctx)) == 2
      assert {:ok, %{bytes: "keep", version: 1}} = D.download(d, owner.session, taken.id)
      assert {:ok, %{size: ^total, parent_id: ^sub}} = D.open_file(d, owner.session, copy)
      assert {:ok, ^first} = D.read_chunk(d, owner.session, copy, 1, 0, block)
      assert {:ok, %{version: 2}} = D.open_file(d, owner.session, file.id)
    end

    @tag :drive_qa
    test "DocsAPI recovery ends with revoked rights, type changes, deletion and logout", ctx do
      alias PerimetrBase.{Drive, DriveRecovery}
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      {:ok, actor} = Drive.context(get_session(writer, "sid"))
      d = Drive.handle()
      dav = dav_client(worker, root)
      error = &%{"ok" => false, "error" => &1}
      bytes = <<"PK", 3, 4>>
      {:ok, file} = D.upload(d, owner.session, root, "word.docx", bytes)
      cap = docs_cap(writer, file, 1)
      {:ok, _} = D.upload_version(d, owner.session, file.id, 1, bytes <> "other")

      start = %{"expected" => 1, "total" => 4}
      assert %{"upload" => upload} = rpc.("recovery_begin", cap, start)
      chunk = %{"upload" => upload, "offset" => 0, "data" => Base.encode64(bytes)}
      finish = Map.put(start, "upload", upload)

      denied = fn cap, reason ->
        for {op, extra} <- [
              {"recovery_begin", start},
              {"recovery_chunk", chunk},
              {"recovery_finish", finish}
            ],
            do: assert(rpc.(op, cap, extra) == error.(reason))
      end

      # Publication itself refuses, even without the check that precedes it.
      publish = fn ->
        D.publish(DriveRecovery.handle(), actor.session, {:beside, file}, 4, upload)
      end

      save(worker, "/drive/grant", %{grant | "role" => "read"})
      denied.(cap, "forbidden")
      view = docs_cap(writer, file, 2)
      save(worker, "/drive/revoke", grant)
      denied.(cap, "not_found")
      save(worker, "/drive/grant", grant)
      denied.(view, "forbidden")
      assert rpc.("recovery_chunk", cap, chunk) == %{"ok" => true, "offset" => 4}

      save(worker, "/drive/grant", %{grant | "role" => "read"})
      denied.(cap, "forbidden")
      assert publish.() == {:error, :forbidden}
      save(worker, "/drive/revoke", grant)
      denied.(cap, "not_found")
      assert publish.() == {:error, :not_found}
      save(worker, "/drive/grant", grant)

      move = fn from, to ->
        dav.("MOVE", from, "", [{"destination", url("/dav/" <> to)}]).status
      end

      assert move.("word.docx", "word.xlsx") == 201
      assert rpc.("recovery_begin", cap, start) == error.("conflict")
      assert rpc.("recovery_finish", cap, finish) == error.("conflict")
      assert move.("word.xlsx", "word.docx") == 201

      # A new file under the old name is not the original.
      {:ok, _} = D.trash(d, owner.session, file.id, 2)
      {:ok, replacement} = D.upload(d, owner.session, root, "word.docx", bytes)
      denied.(cap, "not_found")
      assert publish.() == {:error, :not_found}
      assert recovery_copies(ctx) == []

      cap = docs_cap(writer, replacement, 1)
      {:ok, _} = D.upload_version(d, owner.session, replacement.id, 1, bytes <> "other")
      assert %{"ok" => true} = rpc.("recovery_begin", cap, start)
      assert post(writer, "/logout", %{}).status == 303
      denied.(cap, "forbidden")
      sign_in("reader", ctx.pass)
      denied.(cap, "forbidden")
      assert recovery_copies(ctx) == []
      assert rows("SELECT 1 FROM audit WHERE event LIKE 'drive.edit.%'") == []
    end

    @tag :drive_qa
    test "DocsAPI recovery serves a stale peer but never repeats a published save", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      error = &%{"ok" => false, "error" => &1}
      [old, mine, peer] = for text <- ~w(old mine peer), do: <<"PK", 3, 4, text::binary>>
      {:ok, file} = D.upload(d, owner.session, root, "word.docx", old)
      cap = docs_cap(writer, file, 1)
      owner_cap = docs_cap(worker, file, 1)
      save = &%{"expected" => &1, "data" => Base.encode64(&2)}

      assert rpc.("save", cap, save.(1, mine)) == %{"ok" => true, "version" => 2}
      # The writer's edit is the head. Its old version cannot be replayed.
      for v <- 1..3, do: assert(recover(rpc, cap, v, mine) == error.("conflict"))

      # The peer's capability moved to version 2 while its editor held version 1.
      assert %{"version" => 2} = rpc.("check", owner_cap, %{})
      assert rpc.("save", owner_cap, save.(1, peer)) == error.("conflict")
      assert recover(rpc, owner_cap, 2, peer) == error.("conflict")
      assert %{"id" => copy, "version" => 1} = recover(rpc, owner_cap, 1, peer)
      assert {:ok, %{bytes: ^peer}} = D.download(d, owner.session, copy)
      assert {:ok, %{version: 2, bytes: ^mine}} = D.download(d, owner.session, file.id)

      assert {:ok, %{version: 3}} = D.upload_version(d, owner.session, file.id, 2, old)
      assert recover(rpc, cap, 1, mine) == error.("conflict")
      assert %{"name" => filename3219} = recover(rpc, cap, 2, mine)
      assert_conflict_name(filename3219, "word")
      assert length(recovery_copies(ctx)) == 2
    end

    @tag :drive_qa
    test "DocsAPI recovery outlives a distinct save and publishes once per request", ctx do
      alias PerimetrBase.{Drive, DriveDocs}
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      dav = dav_client(worker, root)
      error = &%{"ok" => false, "error" => &1}
      put = &%{"expected" => &1, "data" => Base.encode64(&2)}
      [old, mine, peer, next] = for t <- ~w(old mine peer next), do: <<"PK", 3, 4, t::binary>>
      {:ok, file} = D.upload(d, owner.session, root, "word.docx", old)
      cap = docs_cap(writer, file, 1)
      owner_cap = docs_cap(worker, file, 1)

      move = fn from, to ->
        [from, to] =
          for path <- [from, to],
              do: URI.encode(path, &(&1 == ?/ or URI.char_unreserved?(&1)))

        dav.("MOVE", from, "", [{"destination", url("/dav/" <> to)}]).status
      end

      # Stage a complete recovery and return the arguments of its finish.
      stage = fn expected, bytes, extra ->
        start = %{"expected" => expected, "total" => byte_size(bytes)}
        reply = rpc.("recovery_begin", cap, Map.merge(start, extra))
        assert %{"ok" => true, "upload" => upload} = reply
        data = %{"upload" => upload, "offset" => 0, "data" => Base.encode64(bytes)}
        assert %{"ok" => true} = rpc.("recovery_chunk", cap, data)
        Map.put(start, "upload", upload)
      end

      # The recovery holds edits of version 1. The save adds others to version 2.
      assert rpc.("save", owner_cap, put.(1, peer)) == %{"ok" => true, "version" => 2}
      early = random()
      finish = stage.(1, mine, %{"request_id" => early})
      assert rpc.("save", cap, put.(2, next)) == %{"ok" => true, "version" => 3}

      # Recover even if the caller lost the old upload handle before a distinct save.
      retry = Map.put(Map.delete(finish, "upload"), "request_id", early)
      assert %{"ok" => true, "upload" => replacement} = rpc.("recovery_begin", cap, retry)
      assert replacement != finish["upload"]

      assert %{"ok" => true} =
               rpc.("recovery_chunk", cap, %{
                 "upload" => replacement,
                 "offset" => 0,
                 "data" => Base.encode64(mine)
               })

      finish = %{finish | "upload" => replacement}

      assert %{"ok" => true, "id" => first, "name" => filename3277} =
               rpc.("recovery_finish", cap, finish)

      assert_conflict_name(filename3277, "word")

      assert {:ok, %{bytes: ^mine}} = D.download(d, owner.session, first)
      assert {:ok, %{version: 3, bytes: ^next}} = D.download(d, owner.session, file.id)
      assert rpc.("recovery_finish", cap, finish) == error.("conflict")
      begin = Map.delete(finish, "upload")
      assert rpc.("recovery_begin", cap, begin) == error.("conflict")

      # A recovery of the version just saved is still dropped.
      assert move.("word.docx", "aside.docx") == 201
      finish = stage.(3, mine, %{})
      assert move.("aside.docx", "word.docx") == 201
      assert rpc.("save", cap, put.(3, peer)) == %{"ok" => true, "version" => 4}
      assert rpc.("recovery_finish", cap, finish) == error.("conflict")

      assert rpc.("save", owner_cap, put.(4, next)) == %{"ok" => true, "version" => 5}
      request = random()
      begin = %{"expected" => 4, "total" => byte_size(mine), "request_id" => request}

      for bad <- [
            nil,
            "",
            1,
            [request],
            String.duplicate("A", 64),
            String.duplicate("g", 64),
            binary_part(request, 0, 63),
            request <> "0",
            request <> "\n"
          ] do
        reply = rpc.("recovery_begin", cap, %{begin | "request_id" => bad})
        assert reply == error.("invalid_input")
      end

      # The gateway loses this reply and repeats the whole recovery.
      finish = stage.(4, mine, %{"request_id" => request})
      reply = rpc.("recovery_finish", cap, finish)
      assert %{"id" => copy, "name" => filename3315} = reply
      assert_conflict_name(filename3315, "word")
      assert reply == %{"ok" => true, "version" => 1, "id" => copy, "name" => reply["name"]}
      assert rpc.("recovery_begin", cap, begin) == reply
      assert rpc.("save", cap, put.(5, old)) == %{"ok" => true, "version" => 6}

      stored = fn ->
        {recovery_copies(ctx),
         rows(
           "SELECT id FROM perimetr_drive.uploads WHERE workspace_id='#{ctx.schema}_1' ORDER BY id"
         ),
         rows(
           "SELECT id FROM audit WHERE starts_with(event,'drive.edit.#{ctx.schema}_1.') ORDER BY id"
         )}
      end

      before = stored.()
      assert rpc.("recovery_begin", cap, begin) == reply
      assert dav.("MKCOL", "sub/", "", []).status == 201
      assert move.("word.docx", "sub/moved.docx") == 201
      for _ <- 1..2, do: assert(rpc.("recovery_begin", cap, begin) == reply)
      assert rpc.("recovery_finish", cap, finish) == error.("conflict")
      # A receipt belongs to one grant.
      assert rpc.("recovery_begin", owner_cap, begin) == error.("conflict")
      assert stored.() == before
      assert length(recovery_copies(ctx)) == 2

      copy_audit = fn ->
        rows(
          "SELECT actor,target FROM audit WHERE event='drive.edit.#{ctx.schema}_1.#{copy}' ORDER BY id"
        )
      end

      assert copy_audit.() == [%{"actor" => 3, "target" => 1}]

      # Every replay needs the current rights and the copy under its own name.
      save(worker, "/drive/grant", %{grant | "role" => "read"})
      assert rpc.("recovery_begin", cap, begin) == error.("forbidden")
      save(worker, "/drive/revoke", grant)
      assert rpc.("recovery_begin", cap, begin) == error.("not_found")
      save(worker, "/drive/grant", grant)
      assert rpc.("recovery_begin", cap, begin) == reply
      assert move.(filename3315, "kept.docx") == 201
      assert rpc.("recovery_begin", cap, begin) == error.("conflict")
      assert move.("kept.docx", filename3315) == 201

      # The same request for another version is another recovery. A replay does
      # not disturb its upload.
      finish = stage.(6, next, %{"request_id" => request})
      assert rpc.("recovery_begin", cap, begin) == reply

      assert %{"ok" => true, "id" => other, "name" => filename3365} =
               rpc.("recovery_finish", cap, finish)

      assert_conflict_name(filename3365, "word")

      assert other != copy

      receipts = fn change ->
        :sys.replace_state(DriveDocs, fn state ->
          caps = Map.new(state.caps, fn {k, e} -> {k, %{e | receipts: change.(e.receipts)}} end)
          %{state | caps: caps}
        end)
      end

      # An unknown commit result repeats only while its upload is still staged.
      [spent, rolled_back] = [random(), random()]
      staged = stage.(6, mine, %{})

      for {id, sent} <- [{spent, finish}, {rolled_back, staged}] do
        outcome = {:uncertain, sent["upload"], sent["total"]}
        receipts.(&Map.put(&1, {id, 6}, outcome))
      end

      begin_six = %{begin | "expected" => 6}

      assert rpc.("recovery_begin", cap, %{begin_six | "request_id" => spent}) ==
               error.("conflict")

      assert %{"ok" => true, "upload" => upload} =
               rpc.("recovery_begin", cap, %{begin_six | "request_id" => rolled_back})

      assert upload != staged["upload"]
      assert rpc.("recovery_finish", cap, staged) == error.("conflict")

      # A full grant refuses new requests and forgets none.
      receipts.(fn known ->
        for n <- 1..(64 - map_size(known)),
            into: known,
            do: {{"spare #{n}", 1}, {:published, %{}}}
      end)

      assert rpc.("recovery_begin", cap, %{begin_six | "request_id" => random()}) ==
               error.("busy")

      assert rpc.("recovery_begin", cap, begin) == reply
      unkeyed = Map.delete(begin_six, "request_id")
      assert %{"ok" => true, "upload" => _} = rpc.("recovery_begin", cap, unkeyed)

      # A deleted copy is neither shown nor published again.
      {:ok, _} = D.trash(d, owner.session, copy, 1)
      assert rpc.("recovery_begin", cap, begin) == error.("not_found")
      assert length(recovery_copies(ctx)) == 3
      assert copy_audit.() == [%{"actor" => 3, "target" => 1}]
    end

    # Stage every block and return the arguments of the matching finish.
    defp stage_docs(rpc, cap, expected, bytes, prefix \\ "", extra \\ %{}) do
      total = byte_size(bytes)
      start = %{"expected" => expected, "total" => total}
      reply = rpc.(prefix <> "begin", cap, Map.merge(start, extra))
      assert %{"ok" => true, "upload" => upload} = reply
      common = Map.put(Map.take(extra, ["peer"]), "upload", upload)

      for offset <- 0..(total - 1)//1_048_576 do
        part = binary_part(bytes, offset, min(1_048_576, total - offset))
        data = Map.merge(common, %{"offset" => offset, "data" => Base.encode64(part)})
        next = offset + byte_size(part)
        assert rpc.(prefix <> "chunk", cap, data) == %{"ok" => true, "offset" => next}
      end

      Map.merge(start, common)
    end

    defp docs_receipts(ctx, file) do
      rows(
        "SELECT event,actor,target FROM audit WHERE starts_with(event,'drive.docs.receipt.#{ctx.schema}_1.#{file.id}.') ORDER BY id"
      )
    end

    defp docs_edits(ctx, id) do
      rows(
        "SELECT actor,target FROM audit WHERE event='drive.edit.#{ctx.schema}_1.#{id}' ORDER BY id"
      )
    end

    # Call inside a transaction. True once another backend waits for this one.
    defp await_blocked do
      Enum.any?(1..200, fn _ ->
        Process.sleep(25)

        rows(
          "SELECT 1 FROM pg_locks WHERE NOT granted AND pg_backend_pid()=ANY(pg_blocking_pids(pid))"
        ) != []
      end)
    end

    @tag :drive_qa
    test "DocsAPI outcome confirms a lost finish after rename and replacement exactly once",
         ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      dav = dav_client(worker, root)
      error = &%{"ok" => false, "error" => &1}
      done = %{"ok" => true, "state" => "committed", "version" => 2}
      [old, small, other] = for t <- ~w(old small other), do: <<"PK", 3, 4, t::binary>>
      large = <<"PK", 3, 4>> <> :binary.copy("n", D.block_size())
      {:ok, unrelated} = D.upload(d, owner.session, root, "unrelated.docx", old)
      elsewhere = docs_cap(writer, unrelated, 1)

      # Inline and block storage, each published alone and with a peer.
      for {name, bytes, mixed} <- [
            {"small.docx", small, false},
            {"small-pair.docx", small, true},
            {"large.docx", large, false},
            {"large-pair.docx", large, true}
          ] do
        {:ok, file} = D.upload(d, owner.session, root, name, old)
        cap = docs_cap(writer, file, 1)
        owner_cap = docs_cap(worker, file, 1)
        finish = stage_docs(rpc, cap, 1, bytes)
        ask = Map.take(finish, ["upload", "expected"])
        assert rpc.("outcome", cap, ask) == %{"ok" => true, "state" => "staged"}
        assert docs_receipts(ctx, file) == []

        # The gateway never sees this reply.
        sent = if mixed, do: Map.put(finish, "peer", owner_cap), else: finish
        assert rpc.("finish", cap, sent) == %{"ok" => true, "version" => 2}
        assert rpc.("outcome", cap, ask) == done

        moved = [{"destination", url("/dav/renamed-" <> name)}]
        assert dav.("MOVE", name, "", moved).status == 201
        assert rpc.("outcome", cap, ask) == done
        assert {:ok, %{version: 3}} = D.upload_version(d, owner.session, file.id, 2, other)
        for _ <- 1..2, do: assert(rpc.("outcome", cap, ask) == done)

        # The answer grants nothing. The new name and head stay out of reach.
        for op <- ~w(check info open), do: assert(rpc.(op, cap, %{}) == error.("conflict"))
        assert rpc.("finish", cap, sent) == error.("conflict")

        # Another author, file, version or upload has no such receipt.
        assert rpc.("outcome", owner_cap, ask) == error.("conflict")
        assert rpc.("outcome", elsewhere, ask) == error.("conflict")
        assert rpc.("outcome", cap, %{ask | "expected" => 2}) == error.("conflict")
        unknown = %{ask | "upload" => String.duplicate("0", 32)}
        assert rpc.("outcome", cap, unknown) == error.("conflict")

        for bad <- [
              %{ask | "upload" => "u"},
              %{ask | "upload" => 1},
              %{ask | "expected" => 0},
              %{ask | "expected" => "1"},
              Map.delete(ask, "expected"),
              Map.put(ask, "peer", owner_cap)
            ],
            do: assert(rpc.("outcome", cap, bad) == error.("invalid_input"))

        # Current write rights to the original are needed every time.
        save(worker, "/drive/grant", %{grant | "role" => "read"})
        assert rpc.("outcome", cap, ask) == error.("forbidden")
        view = docs_cap(writer, file, 3)
        save(worker, "/drive/revoke", grant)
        assert rpc.("outcome", cap, ask) == error.("not_found")
        save(worker, "/drive/grant", grant)
        assert rpc.("outcome", view, ask) == error.("forbidden")
        assert rpc.("outcome", cap, ask) == done

        assert {:ok, versions} = D.versions(d, owner.session, file.id)
        assert Enum.map(versions, & &1.version) == [1, 2, 3]
        assert Enum.at(versions, 1).size == byte_size(bytes)
        assert {:ok, %{bytes: ^other}} = D.download(d, owner.session, file.id)
        event = "drive.docs.receipt.#{ctx.schema}_1.#{file.id}.#{finish["upload"]}"
        assert docs_receipts(ctx, file) == [%{"event" => event, "actor" => 3, "target" => 2}]
        assert docs_edits(ctx, file.id) == [%{"actor" => 3, "target" => 2}]
      end
    end

    @tag :drive_qa
    test "DocsAPI outcome is staged only for a complete upload of the same grant", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      {:ok, actor} = Drive.context(get_session(writer, "sid"))
      d = Drive.handle()
      dav = dav_client(worker, root)
      error = &%{"ok" => false, "error" => &1}
      staged = %{"ok" => true, "state" => "staged"}
      [old, new, other] = for t <- ~w(old new other), do: <<"PK", 3, 4, t::binary>>
      large = <<"PK", 3, 4>> <> :binary.copy("n", D.block_size())
      {:ok, file} = D.upload(d, owner.session, root, "word.docx", old)
      cap = docs_cap(writer, file, 1)
      twin = docs_cap(writer, file, 1)
      owner_cap = docs_cap(worker, file, 1)
      ask = &Map.take(&1, ["upload", "expected"])

      move = fn from, to ->
        dav.("MOVE", from, "", [{"destination", url("/dav/" <> to)}]).status
      end

      # An incomplete transfer is neither committed nor ready to publish.
      total = byte_size(large)
      begin = rpc.("begin", cap, %{"expected" => 1, "total" => total})
      assert %{"ok" => true, "upload" => upload} = begin
      partial = %{"upload" => upload, "expected" => 1}
      assert rpc.("outcome", cap, partial) == error.("conflict")
      first = Base.encode64(binary_part(large, 0, D.block_size()))
      chunk = %{"upload" => upload, "offset" => 0, "data" => first}
      assert %{"ok" => true} = rpc.("chunk", cap, chunk)
      assert rpc.("outcome", cap, partial) == error.("conflict")

      finish = stage_docs(rpc, cap, 1, large)
      assert rpc.("outcome", cap, partial) == error.("conflict")
      assert rpc.("outcome", cap, ask.(finish)) == staged

      # The same account holds the bytes, but this other grant does not.
      for c <- [twin, owner_cap],
          do: assert(rpc.("outcome", c, ask.(finish)) == error.("conflict"))

      assert rpc.("outcome", cap, %{ask.(finish) | "expected" => 2}) == error.("conflict")
      target = {:version, file.id, 1}
      assert {:ok, %{id: ordinary}} = D.begin_upload(d, actor.session, target, total, :resume)

      assert rpc.("outcome", cap, %{ask.(finish) | "upload" => ordinary}) ==
               error.("conflict")

      # The answer waits for the workspace lock and reads what that lock protected.
      sealed = &"UPDATE perimetr_drive.uploads SET published=#{&1} WHERE id='#{finish["upload"]}'"

      {:ok, task} =
        Repo.transaction(fn ->
          query = fn sql, args -> Repo.query!(sql, args, log: false) end
          :ok = PerimetrDrive.Postgres.lock(query, ctx.schema <> "_1")
          task = Task.async(fn -> rpc.("outcome", cap, ask.(finish)) end)
          assert await_blocked()
          assert DB.run(Repo, sealed.(true)) == 1
          task
        end)

      assert Task.await(task, 20_000) == error.("conflict")
      assert DB.run(Repo, sealed.(false)) == 1
      assert rpc.("outcome", cap, ask.(finish)) == staged

      # A rename blocks publication, but this upload is still known unpublished.
      assert move.("word.docx", "renamed.docx") == 201
      assert rpc.("outcome", cap, ask.(finish)) == staged
      assert rpc.("finish", cap, finish) == error.("conflict")
      assert move.("renamed.docx", "word.docx") == 201
      assert rpc.("abandon", cap, finish) == %{"ok" => true}
      assert rpc.("outcome", cap, ask.(finish)) == error.("conflict")

      finish = stage_docs(rpc, cap, 1, new)
      assert rpc.("outcome", cap, ask.(finish)) == staged

      assert 1 ==
               DB.run(
                 Repo,
                 "UPDATE perimetr_drive.uploads SET expires=clock_timestamp()-interval '1 second' WHERE id='#{finish["upload"]}'"
               )

      assert rpc.("outcome", cap, ask.(finish)) == error.("conflict")

      # Another save spends the head. An inline save itself leaves no receipt.
      finish = stage_docs(rpc, cap, 1, new)
      put = %{"expected" => 1, "data" => Base.encode64(other)}
      assert rpc.("save", owner_cap, put) == %{"ok" => true, "version" => 2}
      assert rpc.("outcome", cap, ask.(finish)) == error.("conflict")
      assert docs_receipts(ctx, file) == []

      # A foreign head at the expected version is never taken for this upload.
      finish = stage_docs(rpc, cap, 2, new)
      assert {:ok, %{version: 3}} = D.upload_version(d, owner.session, file.id, 2, other)
      assert rpc.("outcome", cap, ask.(finish)) == staged
      assert rpc.("finish", cap, finish) == error.("conflict")
      assert {:ok, %{version: 3, bytes: ^other}} = D.download(d, owner.session, file.id)
      assert docs_receipts(ctx, file) == []
      assert docs_edits(ctx, file.id) == [%{"actor" => 2, "target" => 2}]

      assert post(writer, "/logout", %{}).status == 303
      assert rpc.("outcome", cap, ask.(finish)) == error.("forbidden")
      sign_in("reader", ctx.pass)
      assert rpc.("outcome", cap, ask.(finish)) == error.("forbidden")
    end

    @tag :drive_qa
    test "DocsAPI outcome repairs a lost advance only at the exact published descriptor", ctx do
      alias PerimetrBase.{Drive, DriveDocs}
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      dav = dav_client(worker, root)
      error = &%{"ok" => false, "error" => &1}
      done = %{"ok" => true, "state" => "committed", "version" => 2}
      [old, new, next] = for t <- ~w(old new next), do: <<"PK", 3, 4, t::binary>>

      # The transaction commits, but no capability learns about it.
      lost = fn name ->
        {:ok, file} = D.upload(d, owner.session, root, name, old)
        [cap, twin] = for _ <- 1..2, do: docs_cap(writer, file, 1)
        peer = docs_cap(worker, file, 1)
        finish = Map.put(stage_docs(rpc, cap, 1, new), "peer", peer)
        before = :sys.get_state(DriveDocs).caps
        assert rpc.("finish", cap, finish) == %{"ok" => true, "version" => 2}
        :sys.replace_state(DriveDocs, &%{&1 | caps: before})
        for c <- [cap, twin, peer], do: assert(rpc.("check", c, %{}) == error.("conflict"))
        {file, cap, twin, peer, Map.take(finish, ["upload", "expected"])}
      end

      pinned = fn file ->
        for {_, %{file: %{id: id} = known}} <- :sys.get_state(DriveDocs).caps,
            id == file.id,
            uniq: true,
            do: known
      end

      move = fn from, to ->
        dav.("MOVE", from, "", [{"destination", url("/dav/" <> to)}]).status
      end

      {file, cap, twin, peer, ask} = lost.("same.docx")
      # A grant that did not hold the upload learns the fact and moves nothing.
      assert rpc.("outcome", twin, ask) == done
      assert pinned.(file) == [file]
      assert rpc.("outcome", cap, ask) == done
      assert pinned.(file) == [%{file | version: 2}]
      for c <- [cap, twin, peer], do: assert(%{"version" => 2} = rpc.("check", c, %{}))
      assert rpc.("outcome", cap, ask) == done
      # The published edits are in the head and cannot become a copy.
      assert recover(rpc, cap, 1, new) == error.("conflict")
      finish = stage_docs(rpc, cap, 2, next)
      assert rpc.("finish", cap, finish) == %{"ok" => true, "version" => 3}

      assert [%{"actor" => 3, "target" => 2}, %{"actor" => 3, "target" => 3}] =
               docs_receipts(ctx, file)

      assert length(docs_edits(ctx, file.id)) == 2

      # Another name or folder is not the published descriptor.
      {file, cap, _, peer, ask} = lost.("name.docx")
      assert dav.("MKCOL", "sub/", "", []).status == 201

      for place <- ["other.docx", "sub/name.docx"] do
        assert move.("name.docx", place) == 201
        assert rpc.("outcome", cap, ask) == done
        assert pinned.(file) == [file]
        for c <- [cap, peer], do: assert(rpc.("check", c, %{}) == error.("conflict"))
        assert move.(place, "name.docx") == 201
      end

      assert rpc.("outcome", cap, ask) == done
      assert pinned.(file) == [%{file | version: 2}]
      assert length(docs_receipts(ctx, file)) == 1

      # A later foreign head is never adopted.
      {file, cap, _, peer, ask} = lost.("head.docx")
      assert {:ok, %{version: 3}} = D.upload_version(d, owner.session, file.id, 2, next)
      assert rpc.("outcome", cap, ask) == done
      assert pinned.(file) == [file]

      for c <- [cap, peer], v <- 1..3 do
        put = %{"expected" => v, "data" => Base.encode64(new)}
        assert rpc.("save", c, put) == error.("conflict")
      end

      assert {:ok, %{version: 3, bytes: ^next}} = D.download(d, owner.session, file.id)
      assert length(docs_receipts(ctx, file)) == 1
      assert docs_edits(ctx, file.id) == [%{"actor" => 3, "target" => 2}]

      # The proof is a floor for the publisher alone. Its published edits cannot
      # become a copy and the foreign head is not its own. Later edits can.
      for v <- [1, 3, 4], do: assert(recover(rpc, cap, v, new) == error.("conflict"))
      assert recover(rpc, peer, 2, next) == error.("conflict")
      assert recovery_copies(ctx) == []
      assert %{"name" => filename3742} = recover(rpc, cap, 2, next)
      assert_conflict_name(filename3742, "head")
      assert %{"name" => filename3743} = recover(rpc, peer, 1, old)
      assert_conflict_name(filename3743, "head")

      # The gateway may stage a recovery before it asks for the outcome.
      {file, cap, twin, peer, ask} = lost.("late.docx")
      grant = fn cap -> :sys.get_state(DriveDocs).caps[PerimetrBase.Password.digest(cap)] end
      assert move.("late.docx", "later.docx") == 201

      stale =
        for {c, extra} <- [{cap, %{}}, {peer, %{"peer" => cap}}] do
          extra = Map.put(extra, "request_id", random())
          {c, extra, stage_docs(rpc, c, 1, new, "recovery_", extra)}
        end

      assert rpc.("outcome", twin, ask) == done
      assert %{base: 1} = grant.(twin)
      assert %{base: 1, upload: %{}, recovery: %{}} = grant.(cap)
      for _ <- 1..2, do: assert(rpc.("outcome", cap, ask) == done)
      assert %{base: 2, upload: nil, recovery: nil} = grant.(cap)
      for c <- [twin, peer], do: assert(%{base: 1} = grant.(c))
      assert pinned.(file) == [file]

      for {c, extra, finish} <- stale do
        assert rpc.("recovery_finish", c, finish) == error.("conflict")
        begin = Map.merge(Map.delete(finish, "upload"), extra)
        assert rpc.("recovery_begin", c, begin) == error.("conflict")
      end

      for {c, v} <- [{cap, 1}, {cap, 3}, {twin, 2}, {peer, 2}],
          do: assert(recover(rpc, c, v, new) == error.("conflict"))

      spent = Map.put(ask, "total", byte_size(new))
      for op <- ~w(finish abandon), do: assert(rpc.(op, cap, spent) == error.("conflict"))

      for c <- [cap, twin, peer], v <- 1..3 do
        put = %{"expected" => v, "data" => Base.encode64(next)}
        assert rpc.("save", c, put) == error.("conflict")
        begin = %{"expected" => v, "total" => byte_size(next)}
        assert rpc.("begin", c, begin) == error.("conflict")
      end

      refute Enum.any?(recovery_copies(ctx), &(&1["name"] =~ "late_"))

      # Edits that started from the published version, alone and with a peer.
      assert %{"id" => copy, "name" => filename3786} = recover(rpc, cap, 2, next)
      assert_conflict_name(filename3786, "late")
      assert {:ok, %{bytes: ^next}} = D.download(d, owner.session, copy)
      finish = stage_docs(rpc, cap, 2, next, "recovery_", %{"peer" => peer})

      assert %{"name" => filename3790} =
               rpc.("recovery_finish", cap, finish)

      assert_conflict_name(filename3790, "late")

      # Back at the exact descriptor the grants advance. Staged later edits stay.
      finish = stage_docs(rpc, cap, 2, next, "recovery_")
      assert move.("later.docx", "late.docx") == 201
      assert rpc.("outcome", twin, ask) == done
      assert pinned.(file) == [file]
      assert rpc.("outcome", cap, ask) == done
      assert pinned.(file) == [%{file | version: 2}]
      assert move.("late.docx", "later.docx") == 201

      assert %{"name" => filename3802} =
               rpc.("recovery_finish", cap, finish)

      assert_conflict_name(filename3802, "late")

      assert {:ok, [%{version: 1}, %{version: 2}]} = D.versions(d, owner.session, file.id)
      assert length(docs_receipts(ctx, file)) == 1
      assert docs_edits(ctx, file.id) == [%{"actor" => 3, "target" => 2}]
    end

    @tag :drive_qa
    test "DocsAPI mixed recovery binds staging and retries to one exact peer", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      dav = dav_client(worker, root)
      error = &%{"ok" => false, "error" => &1}
      [old, mixed, other] = for t <- ~w(old mixed other), do: <<"PK", 3, 4, t::binary>>
      {:ok, file} = D.upload(d, owner.session, root, "pair.docx", old)
      {:ok, unrelated} = D.upload(d, owner.session, root, "unrelated.docx", old)
      cap = docs_cap(writer, file, 1)
      peer = docs_cap(worker, file, 1)
      twin = docs_cap(worker, file, 1)
      elsewhere = docs_cap(worker, unrelated, 1)
      save(worker, "/drive/grant", %{grant | "role" => "read"})
      view = docs_cap(writer, file, 1)
      save(worker, "/drive/grant", grant)
      assert {:ok, %{version: 2}} = D.upload_version(d, owner.session, file.id, 1, other)
      # The same original, but not the descriptor the submitter holds.
      late = docs_cap(worker, file, 2)

      request = random()
      start = %{"expected" => 1, "total" => byte_size(mixed)}
      begin = Map.merge(start, %{"request_id" => request, "peer" => peer})

      for bad <- [PerimetrBase.Password.token(), cap, view, elsewhere, late],
          do: assert(rpc.("recovery_begin", cap, %{begin | "peer" => bad}) == error.("forbidden"))

      assert %{"ok" => true, "upload" => upload} = rpc.("recovery_begin", cap, begin)

      chunk = %{
        "upload" => upload,
        "offset" => 0,
        "data" => Base.encode64(mixed),
        "peer" => peer
      }

      finish = Map.merge(start, %{"upload" => upload, "peer" => peer})

      for {op, params} <- [
            {"recovery_begin", begin},
            {"recovery_chunk", chunk},
            {"recovery_finish", finish}
          ],
          bad <- [nil, "", 1, [peer], peer <> "x", peer <> "\n"],
          do: assert(rpc.(op, cap, %{params | "peer" => bad}) == error.("invalid_input"))

      # Neither the submitter alone nor another valid grant may continue.
      refused = fn op, params ->
        assert rpc.(op, cap, Map.delete(params, "peer")) == error.("forbidden")

        for bad <- [twin, late, view, elsewhere, cap],
            do: assert(rpc.(op, cap, %{params | "peer" => bad}) == error.("forbidden"))
      end

      refused.("recovery_begin", begin)
      refused.("recovery_chunk", chunk)
      assert rpc.("recovery_chunk", cap, chunk) == %{"ok" => true, "offset" => start["total"]}
      refused.("recovery_finish", finish)
      assert rpc.("recovery_finish", peer, %{finish | "peer" => cap}) == error.("conflict")
      assert recovery_copies(ctx) == []

      # Follow the current folder but retain the name opened by the author.
      assert dav.("MKCOL", "sub/", "", []).status == 201
      moved = [{"destination", url("/dav/sub/moved.docx")}]
      assert dav.("MOVE", "pair.docx", "", moved).status == 201
      {:ok, %{parent_id: sub}} = D.stat(d, owner.session, file.id)
      reply = rpc.("recovery_finish", cap, finish)
      assert %{"ok" => true, "id" => copy, "name" => filename3881} = reply
      assert_conflict_name(filename3881, "pair")
      assert {:ok, %{parent_id: ^sub}} = D.stat(d, owner.session, copy)
      assert {:ok, %{bytes: ^mixed}} = D.download(d, owner.session, copy)

      # A lost reply is repeated to the same pair only and publishes nothing.
      assert rpc.("recovery_finish", cap, finish) == error.("conflict")
      for _ <- 1..2, do: assert(rpc.("recovery_begin", cap, begin) == reply)
      refused.("recovery_begin", begin)
      assert [%{"id" => ^copy}] = recovery_copies(ctx)
      assert docs_edits(ctx, copy) == [%{"actor" => 3, "target" => 1}]
      assert docs_edits(ctx, file.id) == []
      assert {:ok, [%{version: 1}, %{version: 2}]} = D.versions(d, owner.session, file.id)
      for c <- [cap, peer], do: assert(rpc.("check", c, %{}) == error.("conflict"))

      # A single author needs no peer and cannot add one to a finished request.
      single = Map.put(start, "request_id", random())
      extra = Map.take(single, ["request_id"])
      alone = stage_docs(rpc, cap, 1, mixed, "recovery_", extra)

      assert rpc.("recovery_begin", cap, Map.put(single, "peer", peer)) ==
               error.("forbidden")

      assert %{"ok" => true, "name" => filename3903} =
               reply = rpc.("recovery_finish", cap, alone)

      assert_conflict_name(filename3903, "pair")

      assert rpc.("recovery_begin", cap, Map.put(single, "peer", peer)) ==
               error.("forbidden")

      assert rpc.("recovery_begin", cap, single) == reply

      # A released peer ends the mixed request, even its replay.
      assert rpc.("release", peer, %{}) == %{"ok" => true}
      assert rpc.("recovery_begin", cap, begin) == error.("forbidden")
      refused.("recovery_begin", begin)
      assert length(recovery_copies(ctx)) == 2

      # A normal save by either author spends the mixed stages of that version on
      # both grants. Other authors and older versions keep theirs.
      move = fn from, to ->
        dav.("MOVE", from, "", [{"destination", url("/dav/" <> to)}]).status
      end

      put = &%{"expected" => &1, "data" => Base.encode64(&2)}

      for {stem, submitter_saves} <- [{"first", true}, {"second", false}] do
        name = stem <> ".docx"
        {:ok, file} = D.upload(d, owner.session, root, name, old)
        cap = docs_cap(writer, file, 1)
        peer = docs_cap(worker, file, 1)
        outsider = docs_cap(worker, file, 1)
        [saver, idle] = if submitter_saves, do: [cap, peer], else: [peer, cap]

        assert move.(name, "aside.docx") == 201

        stages =
          for {c, p} <- [{cap, peer}, {peer, cap}] do
            extra = %{"request_id" => random(), "peer" => p}
            {c, extra, stage_docs(rpc, c, 1, mixed, "recovery_", extra)}
          end

        alone = stage_docs(rpc, outsider, 1, mixed, "recovery_")
        assert move.("aside.docx", name) == 201
        assert rpc.("save", saver, put.(1, other)) == %{"ok" => true, "version" => 2}

        for {c, extra, finish} <- stages do
          assert rpc.("recovery_finish", c, finish) == error.("conflict")

          chunk = %{
            "upload" => finish["upload"],
            "offset" => 0,
            "data" => Base.encode64(mixed),
            "peer" => extra["peer"]
          }

          assert rpc.("recovery_chunk", c, chunk) == error.("conflict")
          begin = Map.merge(Map.delete(finish, "upload"), extra)
          assert rpc.("recovery_begin", c, begin) == error.("conflict")
          assert rpc.("recovery_begin", c, Map.delete(begin, "peer")) == error.("forbidden")
          fresh = %{begin | "request_id" => random()}
          assert rpc.("recovery_begin", c, fresh) == error.("conflict")
        end

        assert length(recovery_copies(ctx)) == if(submitter_saves, do: 2, else: 4)

        assert %{"ok" => true, "name" => filename3965} = rpc.("recovery_finish", outsider, alone)
        assert_conflict_name(filename3965, stem)

        # The mixed edits of version 2 outlive distinct saves of both authors.
        assert rpc.("save", outsider, put.(2, old)) == %{"ok" => true, "version" => 3}
        extra = %{"request_id" => random(), "peer" => peer}
        older = stage_docs(rpc, cap, 2, mixed, "recovery_", extra)
        assert rpc.("save", saver, put.(3, other)) == %{"ok" => true, "version" => 4}
        assert rpc.("save", idle, put.(4, old)) == %{"ok" => true, "version" => 5}
        again = stage_docs(rpc, cap, 2, mixed, "recovery_", extra)
        assert rpc.("recovery_finish", cap, older) == error.("conflict")

        assert %{"ok" => true, "id" => copy, "name" => filename3977} =
                 rpc.("recovery_finish", cap, again)

        assert_conflict_name(filename3977, stem)

        assert {:ok, %{bytes: ^mixed}} = D.download(d, owner.session, copy)
        assert {:ok, %{version: 5, bytes: ^old}} = D.download(d, owner.session, file.id)
      end
    end

    @tag :drive_qa
    test "DocsAPI mixed recovery rechecks both authors inside the copy transaction", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      error = &%{"ok" => false, "error" => &1}
      [old, mixed, other] = for t <- ~w(old mixed other), do: <<"PK", 3, 4, t::binary>>
      {:ok, file} = D.upload(d, owner.session, root, "pair.docx", old)
      owner_cap = docs_cap(worker, file, 1)
      peer = docs_cap(writer, file, 1)
      assert {:ok, %{version: 2}} = D.upload_version(d, owner.session, file.id, 1, other)
      start = %{"expected" => 1, "total" => byte_size(mixed), "peer" => peer}

      uploads = fn ->
        rows(
          "SELECT id,received FROM perimetr_drive.uploads WHERE workspace_id='#{ctx.schema}_1' ORDER BY id"
        )
      end

      # Losing write access stops the peer at every step and changes nothing.
      denied = fn op, params ->
        before = uploads.()
        save(worker, "/drive/grant", %{grant | "role" => "read"})
        assert rpc.(op, owner_cap, params) == error.("forbidden")
        save(worker, "/drive/revoke", grant)
        assert rpc.(op, owner_cap, params) == error.("forbidden")
        assert uploads.() == before
        save(worker, "/drive/grant", grant)
      end

      denied.("recovery_begin", start)
      assert %{"ok" => true, "upload" => upload} = rpc.("recovery_begin", owner_cap, start)

      chunk = %{
        "upload" => upload,
        "offset" => 0,
        "data" => Base.encode64(mixed),
        "peer" => peer
      }

      denied.("recovery_chunk", chunk)
      assert %{"ok" => true} = rpc.("recovery_chunk", owner_cap, chunk)
      finish = Map.put(start, "upload", upload)
      denied.("recovery_finish", finish)
      assert rpc.("recovery_finish", owner_cap, Map.delete(finish, "peer")) == error.("forbidden")
      assert recovery_copies(ctx) == []

      # Publication waits at its seal, after every check that precedes it. The
      # peer loses write access before the copy can commit.
      {:ok, task} =
        Repo.transaction(fn ->
          assert [_] =
                   rows("SELECT id FROM perimetr_drive.uploads WHERE id='#{upload}' FOR UPDATE")

          task = Task.async(fn -> rpc.("recovery_finish", owner_cap, finish) end)
          assert await_blocked()

          assert 1 ==
                   DB.run(
                     Repo,
                     "UPDATE perimetr_drive.grants SET access_level='read' WHERE workspace_id=$1 AND root_id=$2 AND account_id='3'",
                     [ctx.schema <> "_1", root]
                   )

          task
        end)

      assert Task.await(task, 20_000) == error.("forbidden")
      assert recovery_copies(ctx) == []
      assert rows("SELECT 1 FROM audit WHERE event LIKE 'drive.edit.%'") == []
      assert [%{"id" => ^upload}] = uploads.()

      # The same staged bytes are published once when both can write again.
      save(worker, "/drive/grant", grant)
      reply = rpc.("recovery_finish", owner_cap, finish)
      assert %{"ok" => true, "id" => copy, "version" => 1} = reply
      assert rpc.("recovery_finish", owner_cap, finish) == error.("conflict")
      assert [%{"id" => ^copy}] = recovery_copies(ctx)
      assert docs_edits(ctx, copy) == [%{"actor" => 2, "target" => 1}]

      # The submitter's own rights still count. A valid peer does not replace them.
      reverse = stage_docs(rpc, peer, 1, mixed, "recovery_", %{"peer" => owner_cap})
      save(worker, "/drive/grant", %{grant | "role" => "read"})
      assert rpc.("recovery_finish", peer, reverse) == error.("forbidden")
      save(worker, "/drive/revoke", grant)
      assert rpc.("recovery_finish", peer, reverse) == error.("not_found")
      save(worker, "/drive/grant", grant)

      # A peer without its session cannot authorize a stage that it began.
      finish = stage_docs(rpc, owner_cap, 1, mixed, "recovery_", %{"peer" => peer})
      assert post(writer, "/logout", %{}).status == 303
      sign_in("reader", ctx.pass)
      assert rpc.("recovery_finish", owner_cap, finish) == error.("forbidden")
      assert rpc.("recovery_finish", owner_cap, Map.delete(finish, "peer")) == error.("forbidden")
      assert rpc.("recovery_finish", peer, reverse) == error.("forbidden")
      assert length(recovery_copies(ctx)) == 1
      assert {:ok, %{version: 2, bytes: ^other}} = D.download(d, owner.session, file.id)
    end

    # Begin after a restart, stage one block and return the arguments of its finish.
    defp stage_restart(rpc, cap, begin, bytes) do
      reply = rpc.("restart_begin", cap, begin)
      assert %{"ok" => true, "upload" => upload} = reply
      assert map_size(reply) == 2
      common = Map.put(Map.take(begin, ["peer"]), "upload", upload)
      data = Map.merge(common, %{"offset" => 0, "data" => Base.encode64(bytes)})
      assert rpc.("recovery_chunk", cap, data) == %{"ok" => true, "offset" => byte_size(bytes)}
      Map.merge(common, Map.take(begin, ["expected", "total"]))
    end

    defp restart_params(name, expected, bytes, extra \\ %{}) do
      Map.merge(
        %{
          "expected" => expected,
          "original_name" => name,
          "total" => byte_size(bytes),
          "request_id" => random()
        },
        extra
      )
    end

    defp recovery_receipts(ctx, file) do
      rows(
        "SELECT event,actor,target FROM audit WHERE starts_with(event,'drive.docs.recovery.#{ctx.schema}_1.#{file.id}.') ORDER BY id"
      )
    end

    @tag :drive_qa
    test "DocsAPI restart copies beside an unchanged, replaced or renamed original", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      error = &%{"ok" => false, "error" => &1}
      [old, edit, other] = for t <- ~w(old edit other), do: <<"PK", 3, 4, t::binary>>
      {:ok, file} = D.upload(d, owner.session, root, "word.docx", old)
      cap = docs_cap(writer, file, 1)
      begin = restart_params("word.docx", 1, edit)

      paths = ["../word.docx", "a/word.docx", "a\\word.docx", " word.docx", "word.docx\n"]

      for {key, bads} <- [
            {"request_id", [random() <> "0", random() <> "\n", String.duplicate("A", 64)]},
            {"original_name", ["word", "word.odt" | paths]},
            {"original_upload", ["u", String.duplicate("A", 32), random()]},
            {"expected", [0, -1, "1", 1.0]},
            {"total", [0, "4"]},
            {"peer", [cap <> "x"]}
          ],
          bad <- [nil, "" | bads] do
        reply = rpc.("restart_begin", cap, Map.put(begin, key, bad))
        assert reply == error.("invalid_input")
      end

      for key <- Map.keys(begin) do
        reply = rpc.("restart_begin", cap, Map.delete(begin, key))
        assert reply == error.("invalid_input")
      end

      # A future version and another type are refused. So is ordinary recovery
      # while the original is unchanged.
      assert rpc.("restart_begin", cap, %{begin | "expected" => 2}) == error.("conflict")

      assert rpc.("restart_begin", cap, %{begin | "original_name" => "word.xlsx"}) ==
               error.("conflict")

      assert recover(rpc, cap, 1, edit) == error.("conflict")
      assert recovery_copies(ctx) == []

      # The same head still gets a copy, never a new version.
      finish = stage_restart(rpc, cap, begin, edit)
      assert recovery_receipts(ctx, file) == []
      reply = rpc.("recovery_finish", cap, finish)
      assert %{"ok" => true, "version" => 1, "id" => copy, "name" => name} = reply
      assert_conflict_name(name, "word")
      assert {:ok, %{version: 1, bytes: ^old}} = D.download(d, owner.session, file.id)
      assert {:ok, %{version: 1, bytes: ^edit}} = D.download(d, owner.session, copy)
      assert {:ok, %{parent_id: ^root}} = D.stat(d, owner.session, copy)
      assert docs_edits(ctx, copy) == [%{"actor" => 3, "target" => 1}]
      assert docs_edits(ctx, file.id) == []
      assert rpc.("recovery_finish", cap, finish) == error.("conflict")

      event =
        "drive.docs.recovery.#{ctx.schema}_1.#{file.id}.1.#{begin["request_id"]}.3.none.#{copy}"

      assert recovery_receipts(ctx, file) == [%{"event" => event, "actor" => 3, "target" => 1}]

      # Changed head and name. The copy keeps the name the author had opened.
      dav = dav_client(worker, root)
      assert {:ok, %{version: 2}} = D.upload_version(d, owner.session, file.id, 1, other)
      moved = [{"destination", url("/dav/renamed.docx")}]
      assert dav.("MOVE", "word.docx", "", moved).status == 201
      stale = restart_params("word.docx", 1, edit)
      # A grant that is not on the current file cannot restart anything.
      assert rpc.("restart_begin", cap, stale) == error.("conflict")
      cap = docs_cap(writer, file, 2)
      finish = stage_restart(rpc, cap, stale, edit)

      assert %{"ok" => true, "id" => second, "name" => name} =
               rpc.("recovery_finish", cap, finish)

      assert_conflict_name(name, "word")
      assert second != copy
      assert {:ok, [%{version: 1}, %{version: 2}]} = D.versions(d, owner.session, file.id)
      assert {:ok, %{version: 2, bytes: ^other}} = D.download(d, owner.session, file.id)

      # The first receipt still answers after the head and the name have changed.
      assert rpc.("restart_begin", cap, begin) == reply
      assert length(recovery_copies(ctx)) == 2
    end

    @tag :drive_qa
    test "DocsAPI restart replays a lost commit after grants and Base are gone", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      error = &%{"ok" => false, "error" => &1}
      [old, edit, other] = for t <- ~w(old edit other), do: <<"PK", 3, 4, t::binary>>
      {:ok, file} = D.upload(d, owner.session, root, "word.docx", old)
      cap = docs_cap(writer, file, 1)
      {:ok, _} = D.upload_version(d, owner.session, file.id, 1, other)

      # An ordinary keyed recovery commits. The gateway dies before the reply.
      request = %{"request_id" => random()}
      finish = stage_docs(rpc, cap, 1, edit, "recovery_", request)
      reply = rpc.("recovery_finish", cap, finish)
      assert %{"ok" => true, "id" => copy} = reply
      assert [%{"actor" => 3, "target" => 1}] = recovery_receipts(ctx, file)
      assert rpc.("release", cap, %{}) == %{"ok" => true}

      cap = docs_cap(writer, file, 2)
      begin = restart_params("word.docx", 1, edit, request)
      uploads = "SELECT id FROM perimetr_drive.uploads WHERE workspace_id='#{ctx.schema}_1'"
      before = rows(uploads)
      for _ <- 1..2, do: assert(rpc.("restart_begin", cap, begin) == reply)
      assert rows(uploads) == before

      # The ordinary operation neither replays to a new grant nor copies again.
      name = "aside.docx"
      dav = dav_client(worker, root)

      move = fn from, to ->
        dav.("MOVE", from, "", [{"destination", url("/dav/" <> to)}]).status
      end

      fresh = %{"expected" => 2, "total" => byte_size(edit), "request_id" => random()}
      finish = stage_restart(rpc, cap, Map.put(fresh, "original_name", "word.docx"), edit)
      assert %{"ok" => true} = rpc.("recovery_finish", cap, finish)
      assert rpc.("release", cap, %{}) == %{"ok" => true}
      cap = docs_cap(writer, file, 2)
      assert move.("word.docx", name) == 201
      assert rpc.("recovery_begin", cap, fresh) == error.("conflict")
      assert length(recovery_copies(ctx)) == 2
      assert move.(name, "word.docx") == 201

      # Rights are needed for every replay. Restoring them restores the answer.
      save(worker, "/drive/grant", %{grant | "role" => "read"})
      assert rpc.("restart_begin", cap, begin) == error.("forbidden")
      view = docs_cap(writer, file, 2)
      save(worker, "/drive/revoke", grant)
      assert rpc.("restart_begin", cap, begin) == error.("not_found")
      save(worker, "/drive/grant", grant)
      assert rpc.("restart_begin", view, begin) == error.("forbidden")
      assert rpc.("restart_begin", cap, begin) == reply

      # Only the database survives a restart of Base itself.
      stop_supervised!(PerimetrBase)
      boot(ctx)
      assert rpc.("restart_begin", cap, begin) == error.("forbidden")
      worker = sign_in("worker", ctx.pass)
      writer = sign_in("reader", ctx.pass)
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      cap = docs_cap(writer, file, 2)
      assert rpc.("restart_begin", cap, begin) == reply

      # The copy is reported under its current name and never published again.
      dav = dav_client(worker, root)
      to = [{"destination", url("/dav/kept.docx")}]
      from = URI.encode(reply["name"], &URI.char_unreserved?/1)
      assert dav.("MOVE", from, "", to).status == 201
      assert rpc.("restart_begin", cap, begin) == %{reply | "name" => "kept.docx"}
      {:ok, _} = D.trash(d, owner.session, copy, 1)
      assert rpc.("restart_begin", cap, begin) == error.("not_found")
      assert docs_edits(ctx, copy) == [%{"actor" => 3, "target" => 1}]
      assert length(recovery_receipts(ctx, file)) == 2
      assert {:ok, %{version: 2, bytes: ^other}} = D.download(d, owner.session, file.id)
    end

    @tag :drive_qa
    test "DocsAPI restart binds a mixed request to both original authors", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      error = &%{"ok" => false, "error" => &1}
      [old, mixed] = for t <- ~w(old mixed), do: <<"PK", 3, 4, t::binary>>
      {:ok, file} = D.upload(d, owner.session, root, "pair.docx", old)
      {:ok, unrelated} = D.upload(d, owner.session, root, "unrelated.docx", old)
      cap = docs_cap(worker, file, 1)
      peer = docs_cap(writer, file, 1)
      twin = docs_cap(worker, file, 1)
      elsewhere = docs_cap(writer, unrelated, 1)
      save(worker, "/drive/grant", %{grant | "role" => "read"})
      view = docs_cap(writer, file, 1)
      save(worker, "/drive/grant", grant)
      begin = restart_params("pair.docx", 1, mixed, %{"peer" => peer})

      # The peer is another live author, not a second grant of the submitter.
      for bad <- [PerimetrBase.Password.token(), cap, twin, view, elsewhere],
          do: assert(rpc.("restart_begin", cap, %{begin | "peer" => bad}) == error.("forbidden"))

      finish = stage_restart(rpc, cap, begin, mixed)
      assert rpc.("recovery_finish", cap, Map.delete(finish, "peer")) == error.("forbidden")

      # The peer loses write access after every earlier check of the publication.
      {:ok, task} =
        Repo.transaction(fn ->
          assert [_] =
                   rows(
                     "SELECT id FROM perimetr_drive.uploads WHERE id='#{finish["upload"]}' FOR UPDATE"
                   )

          task = Task.async(fn -> rpc.("recovery_finish", cap, finish) end)
          assert await_blocked()

          assert 1 ==
                   DB.run(
                     Repo,
                     "UPDATE perimetr_drive.grants SET access_level='read' WHERE workspace_id=$1 AND root_id=$2 AND account_id='3'",
                     [ctx.schema <> "_1", root]
                   )

          task
        end)

      assert Task.await(task, 20_000) == error.("forbidden")
      assert rpc.("restart_begin", cap, begin) == error.("forbidden")
      assert recovery_copies(ctx) == []
      assert recovery_receipts(ctx, file) == []
      save(worker, "/drive/grant", grant)

      reply = rpc.("recovery_finish", cap, finish)
      assert %{"ok" => true, "id" => copy, "name" => name} = reply
      assert_conflict_name(name, "pair")
      assert [%{"event" => event, "actor" => 2, "target" => 1}] = recovery_receipts(ctx, file)
      assert String.ends_with?(event, ".#{begin["request_id"]}.2.3.#{copy}")

      # New grants of the same two people replay. Any other set is refused.
      for c <- [cap, peer, twin], do: assert(rpc.("release", c, %{}) == %{"ok" => true})
      cap = docs_cap(worker, file, 1)
      peer = docs_cap(writer, file, 1)
      again = %{begin | "peer" => peer}
      assert rpc.("restart_begin", cap, again) == reply
      assert rpc.("restart_begin", cap, Map.delete(again, "peer")) == error.("forbidden")
      assert rpc.("restart_begin", peer, Map.delete(again, "peer")) == error.("forbidden")
      assert rpc.("restart_begin", peer, %{again | "peer" => cap}) == error.("forbidden")

      save(worker, "/drive/grant", %{grant | "role" => "read"})
      assert rpc.("restart_begin", cap, again) == error.("forbidden")
      save(worker, "/drive/grant", grant)
      assert rpc.("restart_begin", cap, again) == reply
      assert post(writer, "/logout", %{}).status == 303
      assert rpc.("restart_begin", cap, again) == error.("forbidden")
      assert [%{"id" => ^copy}] = recovery_copies(ctx)
      assert {:ok, %{version: 1, bytes: ^old}} = D.download(d, owner.session, file.id)
    end

    @tag :drive_qa
    test "DocsAPI restart publishes once for concurrent retries and committed originals", ctx do
      alias PerimetrBase.{Drive, DriveDocs}
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      error = &%{"ok" => false, "error" => &1}
      [old, edit, other] = for t <- ~w(old edit other), do: <<"PK", 3, 4, t::binary>>
      {:ok, file} = D.upload(d, owner.session, root, "word.docx", old)

      # Two grants stage the same request before either publishes it.
      begin = restart_params("word.docx", 1, edit)

      stages =
        for _ <- 1..2 do
          cap = docs_cap(writer, file, 1)
          {cap, stage_restart(rpc, cap, begin, edit)}
        end

      results =
        stages
        |> Task.async_stream(fn {c, finish} -> rpc.("recovery_finish", c, finish) end,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, reply} -> reply end)

      assert [%{"id" => copy} = reply] = Enum.filter(results, & &1["ok"])
      assert error.("conflict") in results
      for {c, _} <- stages, do: assert(rpc.("restart_begin", c, begin) == reply)
      assert [%{"id" => ^copy}] = recovery_copies(ctx)
      assert length(recovery_receipts(ctx, file)) == 1

      # An unrelated author, version or request is another recovery.
      owner_cap = docs_cap(worker, file, 1)
      assert %{"ok" => true, "upload" => _} = rpc.("restart_begin", owner_cap, begin)
      [{cap, _} | _] = stages
      next = %{begin | "request_id" => random()}
      assert %{"ok" => true, "upload" => _} = rpc.("restart_begin", cap, next)

      # An unknown commit result is settled by the receipt, on the same grant.
      {:ok, _} = D.upload_version(d, owner.session, file.id, 1, other)
      extra = %{"request_id" => random()}
      finish = stage_docs(rpc, cap, 1, edit, "recovery_", extra)
      done = rpc.("recovery_finish", cap, finish)
      assert %{"ok" => true} = done
      lost = {:uncertain, finish["upload"], finish["total"]}

      :sys.replace_state(DriveDocs, fn state ->
        key = PerimetrBase.Password.digest(cap)
        put_in(state.caps[key].receipts[{extra["request_id"], 1}], lost)
      end)

      ordinary = Map.merge(Map.take(finish, ["expected", "total"]), extra)
      for _ <- 1..2, do: assert(rpc.("recovery_begin", cap, ordinary) == done)
      assert length(recovery_copies(ctx)) == 2

      # A normal finish committed before the crash needs no copy.
      {:ok, saved} = D.upload(d, owner.session, root, "saved.docx", old)
      cap = docs_cap(writer, saved, 1)
      finish = stage_docs(rpc, cap, 1, edit)
      upload = %{"original_upload" => finish["upload"]}
      begin = restart_params("saved.docx", 1, edit, upload)
      staged = stage_restart(rpc, cap, begin, edit)
      assert rpc.("finish", cap, finish) == %{"ok" => true, "version" => 2}
      # That save also dropped the staged copy of the same grant.
      assert rpc.("recovery_finish", cap, staged) == error.("conflict")
      assert rpc.("release", cap, %{}) == %{"ok" => true}
      committed = %{"ok" => true, "state" => "committed", "version" => 2}
      cap = docs_cap(writer, saved, 2)
      assert rpc.("restart_begin", cap, begin) == committed
      {:ok, _} = D.upload_version(d, owner.session, saved.id, 2, other)
      cap = docs_cap(writer, saved, 3)
      assert rpc.("restart_begin", cap, begin) == committed

      # Its receipt proves nothing for another author or version.
      owner_cap = docs_cap(worker, saved, 3)
      assert rpc.("restart_begin", owner_cap, begin) == error.("conflict")
      assert rpc.("restart_begin", cap, %{begin | "expected" => 2}) == error.("conflict")

      # An upload without a receipt was not published, so its bytes get a copy.
      missing = %{begin | "original_upload" => String.duplicate("0", 32)}
      finish = stage_restart(rpc, cap, missing, edit)
      assert %{"ok" => true} = rpc.("recovery_finish", cap, finish)
      assert {:ok, %{version: 3, bytes: ^other}} = D.download(d, owner.session, saved.id)

      # A normal finish on an older grant can still win before the copy commits.
      {:ok, race} = D.upload(d, owner.session, root, "race.docx", old)
      [first, second] = for _ <- 1..2, do: docs_cap(writer, race, 1)
      finish = stage_docs(rpc, first, 1, edit)
      upload = %{"original_upload" => finish["upload"]}
      begin = restart_params("race.docx", 1, edit, upload)
      staged = stage_restart(rpc, second, begin, edit)
      assert rpc.("finish", first, finish) == %{"ok" => true, "version" => 2}
      assert rpc.("recovery_finish", second, staged) == error.("conflict")
      assert rpc.("restart_begin", second, begin) == committed
      assert recovery_receipts(ctx, race) == []
      assert length(recovery_copies(ctx)) == 3
    end

    @tag :drive_qa
    test "DocsAPI restart confirms a committed original only to its exact authors", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {admin, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      save(admin, "/employees", staff("third", ["1"], ctx.pass))
      third = sign_in("third", ctx.pass)
      save(worker, "/drive/grant", %{grant | "target" => "4"})
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      conflict = %{"ok" => false, "error" => "conflict"}
      committed = %{"ok" => true, "state" => "committed", "version" => 2}
      [old, edit, other] = for t <- ~w(old edit other), do: <<"PK", 3, 4, t::binary>>

      # The submitter publishes with a peer, alone, or with another own grant.
      for {name, peer, account} <- [
            {"pair.docx", worker, "2"},
            {"alone.docx", nil, "none"},
            {"twin.docx", writer, "none"}
          ] do
        {:ok, file} = D.upload(d, owner.session, root, name, old)
        cap = docs_cap(writer, file, 1)
        peer_cap = peer && docs_cap(peer, file, 1)
        staged = stage_docs(rpc, cap, 1, edit)
        sent = if peer, do: Map.put(staged, "peer", peer_cap), else: staged
        assert rpc.("finish", cap, sent) == %{"ok" => true, "version" => 2}

        for c <- [cap, peer_cap], c != nil, do: assert(rpc.("release", c, %{}) == %{"ok" => true})

        # The original receipt keeps its form. The marker commits beside it.
        event = "drive.docs.receipt.#{ctx.schema}_1.#{file.id}.#{staged["upload"]}"
        assert docs_receipts(ctx, file) == [%{"event" => event, "actor" => 3, "target" => 2}]
        assert docs_edits(ctx, file.id) == [%{"actor" => 3, "target" => 2}]
        marker = "drive.docs.coauthor.#{ctx.schema}_1.#{file.id}.#{staged["upload"]}.#{account}"

        assert rows(
                 "SELECT event,actor,target FROM audit WHERE starts_with(event,'drive.docs.coauthor.#{ctx.schema}_1.#{file.id}.')"
               ) == [%{"event" => marker, "actor" => 3, "target" => 2}]

        begin = restart_params(name, 1, edit, %{"original_upload" => staged["upload"]})

        # The answers are the same at the published head and after a later one.
        for version <- [2, 3] do
          if version == 3,
            do: assert({:ok, _} = D.upload_version(d, owner.session, file.id, 2, other))

          cap = docs_cap(writer, file, version)
          pair = Map.put(begin, "peer", docs_cap(worker, file, version))
          changed = Map.put(begin, "peer", docs_cap(third, file, version))
          {exact, wrong} = if account == "2", do: {pair, begin}, else: {begin, pair}

          for bad <- [wrong, changed],
              do: assert(rpc.("restart_begin", cap, bad) == conflict)

          for _ <- 1..2, do: assert(rpc.("restart_begin", cap, exact) == committed)
        end

        # A receipt without its marker does not tell who the authors were.
        cap = docs_cap(writer, file, 3)
        pair = Map.put(begin, "peer", docs_cap(worker, file, 3))
        assert DB.run(Repo, "DELETE FROM audit WHERE event=$1", [marker]) == 1

        for request <- [begin, pair],
            do: assert(rpc.("restart_begin", cap, request) == conflict)

        assert recovery_receipts(ctx, file) == []
        assert superseded_uploads(ctx, file) == []
      end

      assert recovery_copies(ctx) == []
    end

    defp superseded_uploads(ctx, file) do
      rows(
        "SELECT event,actor,target FROM audit WHERE starts_with(event,'drive.docs.superseded.#{ctx.schema}_1.#{file.id}.') ORDER BY id"
      )
    end

    @tag :drive_qa
    test "DocsAPI restart copy refuses a late finish of its original upload", ctx do
      alias PerimetrBase.{Drive, DriveEditor}
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      {:ok, actor} = Drive.context(get_session(writer, "sid"))
      d = Drive.handle()
      error = &%{"ok" => false, "error" => &1}
      [old, edit, other] = for t <- ~w(old edit other), do: <<"PK", 3, 4, t::binary>>

      marker = fn file, finish ->
        event = "drive.docs.superseded.#{ctx.schema}_1.#{file.id}.#{finish["upload"]}"
        %{"event" => event, "actor" => 3, "target" => finish["expected"]}
      end

      # The original is unchanged, the first grant is live and its upload is staged.
      unpublished = fn cap, file, finish ->
        for _ <- 1..2, do: assert(rpc.("finish", cap, finish) == error.("conflict"))
        assert {:ok, [%{version: 1}]} = D.versions(d, owner.session, file.id)
        assert {:ok, %{version: 1, bytes: ^old}} = D.download(d, owner.session, file.id)
        assert docs_receipts(ctx, file) == []
        assert docs_edits(ctx, file.id) == []
        assert %{"ok" => true, "version" => 1, "edit" => true} = rpc.("check", cap, %{})
        ask = Map.take(finish, ["upload", "expected"])
        assert rpc.("outcome", cap, ask) == %{"ok" => true, "state" => "staged"}
      end

      # The copy commits first.
      {:ok, file} = D.upload(d, owner.session, root, "word.docx", old)
      cap = docs_cap(writer, file, 1)
      late = stage_docs(rpc, cap, 1, edit)
      fresh = docs_cap(writer, file, 1)
      begin = restart_params("word.docx", 1, edit, %{"original_upload" => late["upload"]})
      staged = stage_restart(rpc, fresh, begin, edit)
      # Staging alone refuses nothing.
      assert superseded_uploads(ctx, file) == []
      copy = rpc.("recovery_finish", fresh, staged)
      assert %{"ok" => true, "version" => 1, "id" => id, "name" => _} = copy
      assert id != file.id
      assert superseded_uploads(ctx, file) == [marker.(file, late)]
      unpublished.(cap, file, late)
      for _ <- 1..2, do: assert(rpc.("restart_begin", fresh, begin) == copy)
      assert superseded_uploads(ctx, file) == [marker.(file, late)]
      assert [%{"id" => ^id}] = recovery_copies(ctx)
      assert length(recovery_receipts(ctx, file)) == 1

      # Later edits of the same grant are another upload and still publish.
      next = stage_docs(rpc, cap, 1, other)
      assert rpc.("finish", cap, next) == %{"ok" => true, "version" => 2}
      assert rpc.("restart_begin", fresh, begin) == copy

      # The copy came from an ordinary recovery, which names no upload. Its replay
      # must refuse the late finish too.
      {:ok, file} = D.upload(d, owner.session, root, "replay.docx", old)
      cap = docs_cap(writer, file, 1)
      late = stage_docs(rpc, cap, 1, edit)
      lost = docs_cap(writer, file, 1)
      dav = dav_client(worker, root)

      move = fn from, to ->
        dav.("MOVE", from, "", [{"destination", url("/dav/" <> to)}]).status
      end

      assert move.("replay.docx", "aside.docx") == 201
      request = %{"request_id" => random()}
      copy = rpc.("recovery_finish", lost, stage_docs(rpc, lost, 1, edit, "recovery_", request))
      assert %{"ok" => true, "version" => 1} = copy
      assert move.("aside.docx", "replay.docx") == 201
      assert superseded_uploads(ctx, file) == []
      fresh = docs_cap(writer, file, 1)
      extra = Map.put(request, "original_upload", late["upload"])
      begin = restart_params("replay.docx", 1, edit, extra)
      for _ <- 1..2, do: assert(rpc.("restart_begin", fresh, begin) == copy)
      assert superseded_uploads(ctx, file) == [marker.(file, late)]
      unpublished.(cap, file, late)
      assert rpc.("restart_begin", fresh, begin) == copy
      assert length(recovery_copies(ctx)) == 2

      # The normal finish commits first. It needs neither a copy nor a marker.
      {:ok, file} = D.upload(d, owner.session, root, "normal.docx", old)
      cap = docs_cap(writer, file, 1)
      first = stage_docs(rpc, cap, 1, edit)
      fresh = docs_cap(writer, file, 1)
      begin = restart_params("normal.docx", 1, edit, %{"original_upload" => first["upload"]})
      staged = stage_restart(rpc, fresh, begin, edit)
      assert rpc.("finish", cap, first) == %{"ok" => true, "version" => 2}
      assert rpc.("recovery_finish", fresh, staged) == error.("conflict")
      committed = %{"ok" => true, "state" => "committed", "version" => 2}
      assert rpc.("restart_begin", fresh, begin) == committed
      assert superseded_uploads(ctx, file) == []
      assert recovery_receipts(ctx, file) == []
      assert length(recovery_copies(ctx)) == 2

      # The late finish bypasses the capability process and waits for the workspace
      # lock while the copy is still uncommitted. The database alone must refuse it.
      {:ok, file} = D.upload(d, owner.session, root, "race.docx", old)
      {:ok, {node, :write}} = D.rights(d, actor.session, file.id)
      cap = docs_cap(writer, file, 1)
      late = stage_docs(rpc, cap, 1, edit)
      fresh = docs_cap(writer, file, 1)
      begin = restart_params("race.docx", 1, edit, %{"original_upload" => late["upload"]})
      staged = stage_restart(rpc, fresh, begin, edit)

      {:ok, {recovery, normal}} =
        Repo.transaction(fn ->
          assert [_] =
                   rows(
                     "SELECT id FROM perimetr_drive.uploads WHERE id='#{staged["upload"]}' FOR UPDATE"
                   )

          recovery = Task.async(fn -> rpc.("recovery_finish", fresh, staged) end)
          assert await_blocked()

          normal =
            Task.async(fn ->
              DriveEditor.publish_upload(actor.session, node, late["total"], late["upload"])
            end)

          assert Enum.any?(1..200, fn _ ->
                   Process.sleep(25)
                   rows("SELECT 1 FROM pg_locks WHERE locktype='advisory' AND NOT granted") != []
                 end)

          {recovery, normal}
        end)

      copy = Task.await(recovery, 20_000)
      assert %{"ok" => true, "version" => 1} = copy
      assert Task.await(normal, 20_000) == {:error, :conflict}
      unpublished.(cap, file, late)
      assert rpc.("restart_begin", fresh, begin) == copy
      assert length(recovery_copies(ctx)) == 3
    end

    @tag :drive_qa
    test "DocsAPI restart marker binds the author, file and version of an upload", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      [old, edit] = for t <- ~w(old edit), do: <<"PK", 3, 4, t::binary>>
      {:ok, file} = D.upload(d, owner.session, root, "word.docx", old)
      {:ok, unrelated} = D.upload(d, owner.session, root, "unrelated.docx", old)

      # The second author publishes a copy that names some other upload.
      name_upload = fn version, finish ->
        cap = docs_cap(writer, file, version)
        extra = %{"original_upload" => finish["upload"]}
        begin = restart_params("word.docx", 1, edit, extra)
        staged = stage_restart(rpc, cap, begin, edit)
        assert %{"ok" => true, "version" => 1} = rpc.("recovery_finish", cap, staged)
      end

      # Another author.
      owner_cap = docs_cap(worker, file, 1)
      finish = stage_docs(rpc, owner_cap, 1, edit)
      name_upload.(1, finish)
      assert rpc.("finish", owner_cap, finish) == %{"ok" => true, "version" => 2}

      # Another file.
      cap = docs_cap(writer, unrelated, 1)
      finish = stage_docs(rpc, cap, 1, edit)
      name_upload.(2, finish)
      assert rpc.("finish", cap, finish) == %{"ok" => true, "version" => 2}

      # Another expected version.
      cap = docs_cap(writer, file, 2)
      finish = stage_docs(rpc, cap, 2, edit)
      name_upload.(2, finish)
      assert rpc.("finish", cap, finish) == %{"ok" => true, "version" => 3}

      assert length(superseded_uploads(ctx, file)) == 3
      assert superseded_uploads(ctx, unrelated) == []
      assert length(recovery_copies(ctx)) == 3
    end

    @tag :drive_qa
    test "DocsAPI ordinary recovery refuses a late finish of the upload it names", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      d = Drive.handle()
      dav = dav_client(worker, root)
      error = &%{"ok" => false, "error" => &1}
      [old, edit, other] = for t <- ~w(old edit other), do: <<"PK", 3, 4, t::binary>>

      move = fn from, to ->
        dav.("MOVE", from, "", [{"destination", url("/dav/" <> to)}]).status
      end

      marker = fn file, finish ->
        event = "drive.docs.superseded.#{ctx.schema}_1.#{file.id}.#{finish["upload"]}"
        %{"event" => event, "actor" => 3, "target" => 1}
      end

      {:ok, file} = D.upload(d, owner.session, root, "word.docx", old)
      cap = docs_cap(writer, file, 1)
      owner_cap = docs_cap(worker, file, 1)
      late = stage_docs(rpc, cap, 1, edit)
      foreign = stage_docs(rpc, owner_cap, 1, edit)
      assert move.("word.docx", "aside.docx") == 201

      extra = %{"request_id" => random(), "original_upload" => late["upload"]}
      begin = Map.merge(Map.delete(late, "upload"), extra)
      unnamed = Map.delete(begin, "original_upload")
      forged = %{begin | "original_upload" => foreign["upload"]}

      for bad <- [nil, "", "u", String.duplicate("A", 32), random()] do
        reply = rpc.("recovery_begin", cap, %{begin | "original_upload" => bad})
        assert reply == error.("invalid_input")
      end

      # Without a request there is no receipt that could refuse the upload.
      assert rpc.("recovery_begin", cap, Map.delete(begin, "request_id")) ==
               error.("invalid_input")

      # Only this grant's own upload of exactly this version and size is accepted.
      for bad <- [
            forged,
            %{begin | "original_upload" => String.duplicate("0", 32)},
            %{begin | "total" => begin["total"] + 1},
            %{begin | "expected" => 2}
          ],
          do: assert(rpc.("recovery_begin", cap, bad) == error.("conflict"))

      assert rpc.("recovery_begin", owner_cap, begin) == error.("conflict")

      # Once it has begun, the request stays with that upload.
      staged = stage_docs(rpc, cap, 1, edit, "recovery_", extra)

      for bad <- [forged, unnamed],
          do: assert(rpc.("recovery_begin", cap, bad) == error.("conflict"))

      assert superseded_uploads(ctx, file) == []
      copy = rpc.("recovery_finish", cap, staged)
      assert %{"ok" => true, "version" => 1, "id" => id, "name" => _} = copy
      assert id != file.id
      assert superseded_uploads(ctx, file) == [marker.(file, late)]

      # The descriptor is exact again, so only the marker can refuse the finish.
      assert move.("aside.docx", "word.docx") == 201
      for _ <- 1..2, do: assert(rpc.("finish", cap, late) == error.("conflict"))
      assert {:ok, [%{version: 1}]} = D.versions(d, owner.session, file.id)
      assert {:ok, %{version: 1, bytes: ^old}} = D.download(d, owner.session, file.id)
      assert docs_receipts(ctx, file) == []
      assert docs_edits(ctx, file.id) == []

      # Later edits still publish. The replay stays bound after the grant moved on.
      next = stage_docs(rpc, cap, 1, other)
      assert rpc.("finish", cap, next) == %{"ok" => true, "version" => 2}
      for _ <- 1..2, do: assert(rpc.("recovery_begin", cap, begin) == copy)

      for bad <- [forged, unnamed],
          do: assert(rpc.("recovery_begin", cap, bad) == error.("conflict"))

      assert superseded_uploads(ctx, file) == [marker.(file, late)]
      assert [%{"id" => ^id}] = recovery_copies(ctx)

      # A save through another grant ends the staged upload. Its edits still get a
      # copy, and the request may still name it.
      {:ok, file} = D.upload(d, owner.session, root, "head.docx", old)
      cap = docs_cap(writer, file, 1)
      owner_cap = docs_cap(worker, file, 1)
      late = stage_docs(rpc, cap, 1, edit)
      save = %{"expected" => 1, "data" => Base.encode64(other)}
      assert rpc.("save", owner_cap, save) == %{"ok" => true, "version" => 2}
      assert rpc.("finish", cap, late) == error.("conflict")
      extra = %{"request_id" => random(), "original_upload" => late["upload"]}
      staged = stage_docs(rpc, cap, 1, edit, "recovery_", extra)
      assert %{"ok" => true, "version" => 1} = rpc.("recovery_finish", cap, staged)
      assert superseded_uploads(ctx, file) == [marker.(file, late)]
      assert length(recovery_copies(ctx)) == 2
    end

    defp docs_status(session, id),
      do: post(session, "/drive/docs", %{"id" => id, "expected" => "1"}).status

    @tag :drive_qa
    test "preview rejects concurrent sessions of the same employee and frees killed requests",
         ctx do
      alias PerimetrBase.{Drive, DrivePreview}
      {_, worker, reader, grant} = shared_folder(ctx, ["1"])
      second = sign_in("worker", ctx.pass)
      {:ok, owner} = Drive.context(get_session(worker, "sid"))

      {:ok, n} =
        PerimetrDrive.upload(Drive.handle(), owner.session, grant["root"], "busy.pdf", "pdf")

      parent = self()

      {pid, ref} =
        spawn_monitor(fn ->
          DrivePreview.load(owner.session, n.id, 1, fn _, _ ->
            send(parent, :rendering)

            receive do
              :stop -> {:ok, []}
            end
          end)
        end)

      assert_receive :rendering, 3000
      assert post(second, "/drive/preview", %{"id" => n.id, "expected" => "1"}).status == 429
      {:ok, viewer} = Drive.context(get_session(reader, "sid"))
      assert {:ok, _, []} = DrivePreview.load(viewer.session, n.id, 1, fn _, _ -> {:ok, []} end)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      assert {:ok, _, []} = DrivePreview.load(owner.session, n.id, 1, fn _, _ -> {:ok, []} end)
    end

    @tag :drive_qa
    test "preview is a localized employee POST bound to the current readable file", ctx do
      {admin, worker, reader, grant} = shared_folder(ctx, ["1"])
      root = grant["root"]
      save(worker, "/drive/grant", %{grant | "role" => "read"})
      dav = dav_client(worker, root)

      for name <- ~w(a.DOCX b.xlsx c.pdf d.txt) do
        assert dav.("PUT", name, "private", []).status == 201
      end

      for {code, _} <- PerimetrBase.Locale.languages() do
        pref = post(reader, "/language", %{"locale" => code, "return_to" => "/drive"})
        folder = get("/drive?folder=" <> root, pref)
        assert length(Regex.scan(~r|action="/drive/preview"|, folder.resp_body)) == 3
        assert folder.resp_body =~ "<button>#{localized(code, "drive.preview")}</button>"
        refute hd(get_resp_header(folder, "content-security-policy")) =~ "img-src"
      end

      file = fn name ->
        search = get("/drive?q=" <> name, reader)
        [_, id] = Regex.run(~r|href="/drive/download\?id=([0-9a-f]{32})"|, search.resp_body)
        %{"id" => id, "expected" => "1"}
      end

      path = "/drive/preview"
      p = file.("c.pdf")
      assert post(reader, path, %{p | "id" => String.duplicate("0", 32)}).status == 404
      assert request(:post, url(path), reader, p).status == 403
      assert get(path, reader).status == 404
      assert post(admin, path, p).status == 403
      assert post(reader, path, file.("d.txt")).status == 422
      assert post(reader, path, %{p | "id" => root}).status == 404
      assert post(reader, path, %{p | "id" => "bad"}).status == 422
      assert post(reader, path, Map.delete(p, "expected")).status == 422
      assert post(reader, path, Map.put(p, "port", "1234")).status == 422

      for bad <- ~w(0 -1 2147483648 1.1 1x) do
        assert post(reader, path, %{p | "expected" => bad}).status == 422
      end

      assert post(reader, path, %{p | "expected" => "2"}).status == 409
      save(worker, "/drive/revoke", grant)
      denied = post(reader, path, p)
      assert denied.status == 404
      refute denied.resp_body =~ "private"
      refute hd(get_resp_header(denied, "content-security-policy")) =~ "img-src"
    end

    @tag :drive_qa
    test "preview reads through the last block at 12 MiB and rejects larger or empty files",
         ctx do
      {_, worker, reader, grant} = shared_folder(ctx, ["1"])
      dav = dav_client(worker, grant["root"])
      {:ok, viewer} = PerimetrBase.Drive.context(get_session(reader, "sid"))
      data = :binary.copy("x", 12_582_911) <> "!"

      put = fn name, bytes ->
        response = dav.("PUT", name, bytes, [{"content-length", to_string(byte_size(bytes))}])
        assert response.status == 201
        [tag] = get_resp_header(response, "etag")
        [_, id] = Regex.run(~r/^"([0-9a-f]{32})-1"$/, tag)
        id
      end

      id = put.("limit.xlsx", data)

      assert {:ok, %{id: ^id}, ["page"]} =
               PerimetrBase.DrivePreview.load(viewer.session, id, 1, fn ?X, ^data ->
                 {:ok, ["page"]}
               end)

      for {id, status} <- [{put.("large.pdf", data <> "!"), 413}, {put.("empty.pdf", ""), 422}] do
        assert post(reader, "/drive/preview", %{"id" => id, "expected" => "1"}).status == status
      end
    end

    @tag :drive_qa
    test "preview releases the transaction and discards pages after replacement or revocation",
         ctx do
      alias PerimetrBase.{Drive, DrivePreview}
      {_, worker, reader, grant} = shared_folder(ctx, ["1"])
      save(worker, "/drive/grant", %{grant | "role" => "read"})
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      {:ok, viewer} = Drive.context(get_session(reader, "sid"))
      d = Drive.handle()
      {:ok, n} = PerimetrDrive.upload(d, owner.session, grant["root"], "a.pdf", "old")

      assert {:error, :conflict} =
               DrivePreview.load(viewer.session, n.id, 1, fn ?P, "old" ->
                 refute Repo.in_transaction?()
                 assert {:ok, _} = PerimetrDrive.upload_version(d, owner.session, n.id, 1, "new")
                 {:ok, ["discard"]}
               end)

      assert {:error, :not_found} =
               DrivePreview.load(viewer.session, n.id, 2, fn ?P, "new" ->
                 save(worker, "/drive/revoke", grant)
                 {:ok, ["discard"]}
               end)
    end

    defp shared_folder(ctx, offices) do
      admin = initialize(ctx)
      save(admin, "/offices", %{"name" => "Home"})
      save(admin, "/offices", %{"name" => "Remote"})

      for login <- ~w(worker reader) do
        save(admin, "/employees", staff(login, offices, ctx.pass))
      end

      worker = sign_in("worker", ctx.pass)
      reader = sign_in("reader", ctx.pass)
      save(worker, "/drive/folder", %{"name" => "Shared"})
      page = get("/drive", worker)
      [_, root] = Regex.run(~r/href="\/drive\?folder=([0-9a-f]{32})"/, page.resp_body)
      grant = %{"root" => root, "target" => "3", "role" => "write"}
      save(worker, "/drive/grant", grant)
      {admin, worker, reader, grant}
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

    @tag :drive_qa
    test "people read side by side while changes and revocation still exclude them", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      {_, worker, _, %{"root" => root}} = shared_folder(ctx, ["1"])
      sid = get_session(worker, "sid")
      {:ok, %{session: s, workspace: w}} = Drive.context(sid)
      d = Drive.handle()
      {:ok, file} = D.upload(d, s, root, "read.txt", "one")
      dav = dav_client(worker, root)

      reads = [
        context: fn -> {:ok, _} = Drive.context(sid) end,
        recipients: fn -> {:ok, _} = Drive.recipients(s) end,
        rights: fn -> {:ok, _} = D.rights(d, s, file.id) end,
        stat: fn -> {:ok, _} = D.stat(d, s, file.id) end,
        list: fn -> {:ok, _} = D.list(d, s, root) end,
        search: fn -> {:ok, _} = D.search(d, s, "read") end,
        versions: fn -> {:ok, _} = D.versions(d, s, file.id) end,
        bin: fn -> {:ok, _} = D.bin(d, s) end,
        download: fn -> {:ok, _} = D.download(d, s, file.id) end,
        open_file: fn -> {:ok, _} = D.open_file(d, s, file.id) end,
        read_chunk: fn -> {:ok, "one"} = D.read_chunk(d, s, file.id, 1, 0, 3) end,
        dav_head: fn -> 200 = dav.("HEAD", "read.txt", "", []).status end,
        dav_get: fn -> 200 = dav.("GET", "read.txt", "", []).status end,
        dav_list: fn -> 207 = dav.("PROPFIND", "", "", [{"depth", "1"}]).status end
      ]

      key = "pg_catalog.hashtextextended('#{w}'::text, 73041861::bigint)"
      reader = "SELECT 1 FROM pg_catalog.pg_advisory_xact_lock_shared(#{key})"
      writer = "SELECT 1 FROM pg_catalog.pg_advisory_xact_lock(#{key})"
      settings = &"SELECT 1 FROM settings WHERE id=1 FOR #{&1}"

      # Whether the work finished while another transaction held these locks.
      beside = fn locks, wait, work ->
        {:ok, {task, early}} =
          Repo.transaction(fn ->
            for sql <- locks, do: [_] = rows(sql)
            task = Task.async(work)
            {task, Task.yield(task, wait)}
          end)

        if is_nil(early), do: Task.await(task, 20_000)
        early != nil
      end

      waited =
        for {name, f} <- reads, not beside.([settings.("SHARE"), reader], 1000, f), do: name

      assert waited == []

      # A change of the tree waits for readers, and readers wait for a change.
      change = fn -> {:ok, _} = D.create_folder(d, s, root, "later") end
      refute beside.([reader], 300, change)

      for {name, f} <- reads, name not in [:context, :recipients] do
        refute beside.([writer], 150, f), "#{name} did not wait for a change"
      end

      # Base changes accounts under this lock. Nobody reads with rights it may revoke.
      for {name, f} <- reads do
        refute beside.([settings.("UPDATE")], 150, f), "#{name} did not wait for Base"
      end
    end

    @tag :drive_qa
    test "a steady stream of readers does not hold up a change of accounts", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      {_, worker, _, %{"root" => root}} = shared_folder(ctx, ["1"])
      sid = get_session(worker, "sid")
      {:ok, %{session: s}} = Drive.context(sid)
      stop = :atomics.new(1, [])

      loop = fn loop, n ->
        if :atomics.get(stop, 1) == 1 do
          n
        else
          {:ok, _} = Drive.context(sid)
          {:ok, _} = D.stat(Drive.handle(), s, root)
          loop.(loop, n + 1)
        end
      end

      readers = for _ <- 1..3, do: Task.async(fn -> loop.(loop, 0) end)
      Process.sleep(200)

      times =
        for _ <- 1..100 do
          {us, {:ok, :done}} = :timer.tc(fn -> DB.transaction(fn _, _ -> :done end) end)
          Process.sleep(20)
          div(us, 1000)
        end

      :atomics.put(stop, 1, 1)
      reads = readers |> Task.await_many(20_000) |> Enum.sum()
      assert reads > 20
      assert Enum.max(times) < 1000
    end

    @tag :drive_qa
    test "personal password change revokes the writer's DAV lock and device together", ctx do
      {_, worker, reader, grant} = shared_folder(ctx, ["1"])
      owner = dav_client(worker, grant["root"])
      writer = dav_client(reader, grant["root"])
      assert owner.("LOCK", "other", @lockinfo, []).status == 201
      assert writer.("LOCK", "a.txt", @lockinfo, []).status == 201
      [etag] = get_resp_header(owner.("HEAD", "a.txt", "", []), "etag")
      headers = [{"if-match", etag}]
      assert owner.("PUT", "a.txt", "blocked", headers).status == 423

      save(reader, "/password", %{"current_password" => ctx.pass, "password" => random()})
      assert writer.("GET", "a.txt", "", []).status == 401
      assert owner.("PUT", "a.txt", "version two", headers).status == 204
      assert owner.("GET", "a.txt", "", []).resp_body == "version two"
      assert owner.("PUT", "other", "blocked", []).status == 423
    end

    @tag :drive_qa
    test "admin reset and RESTORE distinguish office IDs from overlapping organization names",
         ctx do
      alias PerimetrDrive.Postgres
      {admin, _, reader, grant} = shared_folder(ctx, ["1"])
      root = grant["root"]
      other_offices = [ctx.schema <> "_2", ctx.schema <> "_12"]
      outside = for suffix <- ~w(_other_1 _2_1 _0 _01 _1x), do: ctx.schema <> suffix
      query = fn sql, args -> Repo.query!(sql, args, log: false) end

      for workspace <- other_offices ++ outside do
        owner = %{workspace_id: workspace, account_id: "2"}
        writer = %{owner | account_id: "3"}
        node = %{id: root, root_id: root, parent_id: nil, name: "Shared", version: nil, link: nil}
        :ok = Postgres.insert(query, owner, node, nil)
        :ok = Postgres.share(query, owner, root, "3", {:grant, :write})
        :ok = Postgres.device(query, writer, root, random())
        :ok = Postgres.lease(query, writer, node, random())
      end

      dav = dav_client(reader, root)
      assert dav.("LOCK", "a.txt", @lockinfo, []).status == 201
      offices = [ctx.schema <> "_1" | other_offices]

      workspaces = fn table ->
        sql = """
        SELECT workspace_id FROM perimetr_drive.#{table}
        WHERE account_id='3' AND workspace_id=ANY($1::text[])
        ORDER BY workspace_id
        """

        DB.rows(Repo, sql, [offices ++ outside])
        |> Enum.map(& &1["workspace_id"])
      end

      replacement = random()
      save(admin, "/employees/3/password", %{"password" => replacement})
      assert dav.("GET", "a.txt", "", []).status == 401
      assert workspaces.("grants") == Enum.sort(offices ++ outside)
      for table <- ~w(devices locks), do: assert(workspaces.(table) == Enum.sort(outside))

      fresh = dav_client(sign_in("reader", replacement), root)
      assert fresh.("LOCK", "a.txt", @lockinfo, []).status == 200
      stop_supervised!(PerimetrBase)
      provision(ctx.dir)
      File.touch!(Path.join(ctx.dir, "RESTORE"))
      boot(ctx)
      for table <- ~w(grants devices locks), do: assert(workspaces.(table) == Enum.sort(outside))
    end

    for {role, login, id} <- [{"root owner", "worker", 2}, {"recipient", "reader", 3}] do
      @tag :drive_qa
      test "switching the #{role}'s primary office revokes access even after return", ctx do
        {admin, worker, reader, grant} = shared_folder(ctx, ["2", "1"])
        root = grant["root"]
        folder = "/drive?folder=" <> root
        dav = dav_client(reader, root)
        assert dav.("LOCK", "a.txt", @lockinfo, []).status == 201
        assert dav.("GET", "a.txt", "", []).status == 200

        primary = fn version, office ->
          edit = structure_edit(unquote(login), version, %{"primary_office_id" => office})
          save(admin, "/employees/#{unquote(id)}", edit)
        end

        primary.("1", "2")
        assert dav.("GET", "a.txt", "", []).status == 401
        assert get(folder, reader).status == 404

        for table <- ~w(grants devices locks) do
          assert [] ==
                   rows(
                     "SELECT 1 FROM perimetr_drive.#{table} WHERE workspace_id='#{ctx.schema}_1'"
                   )
        end

        if unquote(login) == "reader" do
          refute get(folder, worker).resp_body =~ ~s(<option value="3">)
          assert post(worker, "/drive/grant", grant).status == 422
        end

        primary.("2", "")
        assert get(folder, worker).resp_body =~ ~s(<option value="3">)
        assert get(folder, reader).status == 404
        save(worker, "/drive/grant", grant)
        assert get(folder, reader).status == 200
        assert dav.("GET", "a.txt", "", []).status == 401

        fresh = dav_client(reader, root)
        assert fresh.("LOCK", "a.txt", @lockinfo, []).status == 200
        # Making the fallback explicit leaves the effective office unchanged.
        primary.("3", "1")
        assert fresh.("GET", "a.txt", "", []).status == 200
        assert fresh.("PUT", "a.txt", "blocked", []).status == 423
      end
    end

    @tag :drive_qa
    test "adding a lower fallback office revokes the retained office and prevents grants", ctx do
      {admin, worker, reader, grant} = shared_folder(ctx, ["2"])
      folder = "/drive?folder=" <> grant["root"]
      dav = dav_client(reader, grant["root"])
      assert dav.("OPTIONS", "", "", []).status == 200
      save(admin, "/employees/3", staff("reader", ["2", "1"], ctx.pass))
      refute get(folder, worker).resp_body =~ ~s(<option value="3">)
      assert post(worker, "/drive/grant", grant).status == 422

      save(admin, "/employees/3", structure_edit("reader", "2", %{"primary_office_id" => "2"}))
      reader = sign_in("reader", ctx.pass)
      assert get(folder, reader).status == 404
      save(worker, "/drive/grant", grant)
      assert get(folder, reader).status == 200
      assert dav.("OPTIONS", "", "", []).status == 401
    end

    @tag :drive_qa
    test "resume and range across a block, then recycle without restoring devices", ctx do
      {_, worker, reader, %{"root" => root}} = shared_folder(ctx, ["1"])
      page = get("/drive?folder=" <> root, worker)
      [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, page.resp_body)
      start = %{"parent" => root, "name" => "large.bin", "size" => "1048579", "op" => "start"}
      transfer = fn params -> post(page, "/drive/transfer", params) end
      %{"id" => id, "offset" => 0} = Jason.decode!(transfer.(start).resp_body)

      push = fn offset, data, token ->
        conn(:post, url("/drive/chunk"), data)
        |> recycle_cookies(page)
        |> put_req_header("content-type", "application/octet-stream")
        |> put_req_header("x-csrf-token", token)
        |> put_req_header("upload-id", id)
        |> put_req_header("upload-offset", to_string(offset))
        |> Router.call([])
        |> Map.fetch!(:status)
      end

      assert push.(0, "bad", "invalid") == 403
      block = :binary.copy("x", 1_048_576)
      assert push.(0, block, csrf) == 200
      assert push.(0, block, csrf) == 409
      assert %{"id" => ^id, "offset" => 1_048_576} = Jason.decode!(transfer.(start).resp_body)
      assert push.(1_048_576, "end", csrf) == 200
      finish = Map.merge(start, %{"op" => "finish", "upload" => id})
      assert transfer.(finish).status == 200
      folder = get("/drive?folder=" <> root, worker)
      [_, file] = Regex.run(~r/href="\/drive\/download\?id=([0-9a-f]{32})"/, folder.resp_body)

      download = fn method, range ->
        conn(method, url("/drive/download?id=" <> file))
        |> recycle_cookies(page)
        |> put_req_header("range", range)
        |> Router.call([])
      end

      assert %{status: 206, resp_body: "xen"} = download.(:get, "bytes=1048575-1048577")
      assert %{status: 206, resp_body: ""} = head = download.(:head, "bytes=-3")
      assert get_resp_header(head, "content-length") == ["3"]
      assert download.(:get, "bytes=1048579-").status == 416
      assert get("/drive/download?id=" <> file, worker).resp_body == block <> "end"
      dav = dav_client(reader, root)

      assert %{status: 206, resp_body: "end"} =
               dav.("GET", "large.bin", "", [{"range", "bytes=-3"}])

      save(worker, "/drive/trash", %{"id" => root})
      assert get("/drive/bin", worker).resp_body =~ "Shared"
      assert get("/drive/download?id=" <> file, worker).status == 404
      save(worker, "/drive/undelete", %{"id" => root})
      assert get("/drive/download?id=" <> file, reader).status == 404
      assert dav.("HEAD", "large.bin", "", []).status == 401
      assert download.(:get, "bytes=-3").resp_body == "end"
    end

    @tag :drive_qa
    test "DAV temporary save with destination lock appends the streamed version", ctx do
      {_, worker, _, %{"root" => root}} = shared_folder(ctx, ["1"])
      dav = dav_client(worker, root)
      assert dav.("PUT", "doc", "old", []).status == 201
      [lock] = get_resp_header(dav.("LOCK", "doc", @lockinfo, []), "lock-token")
      data = :binary.copy("z", 1_048_576) <> "tail"

      assert dav.("PUT", "tmp", data, [{"content-length", to_string(byte_size(data))}]).status ==
               201

      destination = url("/dav/doc")
      headers = [{"destination", destination}, {"if", "<#{destination}> (#{lock})"}]
      assert dav.("MOVE", "tmp", "", [{"overwrite", "F"} | headers]).status == 412
      assert dav.("MOVE", "tmp", "", headers).status == 204
      assert dav.("GET", "tmp", "", []).status == 404
      assert dav.("GET", "doc", "", [{"range", "bytes=1048575-"}]).resp_body == "ztail"
      assert dav.("UNLOCK", "doc", "", [{"lock-token", lock}]).status == 204
      [tag] = get_resp_header(dav.("HEAD", "doc", "", []), "etag")
      assert dav.("DELETE", "doc", "", [{"if-match", tag}]).status == 204
      assert get("/drive/bin", worker).resp_body =~ "doc"
    end

    defp json(session, path, params, status \\ 200) do
      reply = post(session, path, params)
      assert reply.status == status
      assert ["application/json" <> _] = get_resp_header(reply, "content-type")
      Jason.decode!(reply.resp_body)
    end

    defp stored_document(text), do: <<"PK", 3, 4, text::binary>>

    defp rollback_ctx(ctx) do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {_, worker, writer, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      {:ok, owner} = Drive.context(get_session(worker, "sid"))

      {:ok, file} =
        D.upload(Drive.handle(), owner.session, root, "word.docx", stored_document("one"))

      publish = fn cap, expected, text ->
        data = Base.encode64(stored_document(text))
        assert %{"ok" => true} = rpc.("save", cap, %{"expected" => expected, "data" => data})
      end

      content = fn version ->
        {:ok, %{bytes: bytes}} = D.download(Drive.handle(), owner.session, file.id, version)
        bytes
      end

      %{
        rpc: rpc,
        worker: worker,
        writer: writer,
        grant: grant,
        owner: owner,
        file: file,
        publish: publish,
        content: content
      }
    end

    @tag :drive_qa
    test "DocsAPI opening point stays while autosaves publish, and history tells only stored facts",
         ctx do
      t = rollback_ctx(ctx)
      id = t.file.id
      history = &json(&1, "/drive/versions", Map.merge(%{"id" => id}, &2))

      assert %{"head" => 1, "point" => nil, "write" => true, "before" => nil, "restored" => nil} =
               first = history.(t.worker, %{})

      # An upload stores neither time nor author. Neither is invented.
      assert [%{"version" => 1, "time" => nil, "author" => nil, "coauthors" => []} = row] =
               first["versions"]

      assert row["size"] == byte_size(stored_document("one"))

      cap = docs_cap(t.worker, t.file, 1)
      assert %{"point" => nil} = history.(t.worker, %{})
      assert t.rpc.("opened", cap, %{}) == %{"ok" => true, "version" => 1}
      t.publish.(cap, 1, "two")
      t.publish.(cap, 2, "three")
      # A repeated record of the same session cannot move the point.
      assert t.rpc.("opened", cap, %{}) == %{"ok" => true, "version" => 1}

      # Joining records the version current then, for this person only.
      other = docs_cap(t.writer, t.file, 3)
      assert t.rpc.("opened", other, %{}) == %{"ok" => true, "version" => 3}
      t.publish.(other, 3, "four")
      assert %{"point" => %{"version" => 1, "time" => time}} = mine = history.(t.worker, %{})
      assert {:ok, _, 0} = DateTime.from_iso8601(time)
      assert %{"point" => %{"version" => 3}} = history.(t.writer, %{})

      assert [
               %{"version" => 4, "author" => "person-reader", "time" => <<_::binary>>},
               %{"version" => 3, "author" => "person-worker"},
               %{"version" => 2, "opened" => false},
               %{"version" => 1, "opened" => true, "author" => nil, "time" => nil}
             ] = mine["versions"]

      # Pages go back in time without gaps or repeats.
      Enum.reduce(4..59, nil, fn n, _ -> t.publish.(cap, n, "v#{n}") end)
      page = history.(t.worker, %{})
      assert Enum.map(page["versions"], & &1["version"]) == Enum.to_list(60..11//-1)
      assert %{"before" => 11} = page
      page = history.(t.worker, %{"before" => "11"})
      assert Enum.map(page["versions"], & &1["version"]) == Enum.to_list(10..1//-1)
      assert %{"before" => nil, "point" => %{"version" => 1}} = page

      # A viewer records no point and sees no write action.
      save(t.worker, "/drive/grant", %{t.grant | "role" => "read"})
      view = docs_cap(t.writer, t.file, 60)
      assert t.rpc.("opened", view, %{}) == %{"ok" => false, "error" => "forbidden"}
      assert %{"write" => false} = history.(t.writer, %{})
      save(t.worker, "/drive/revoke", t.grant)
      assert %{"error" => "not_found"} = json(t.writer, "/drive/versions", %{"id" => id}, 404)

      # The same signed session, CSRF token and exact fields as other Drive forms.
      assert request(:post, url("/drive/versions"), t.worker, %{"id" => id}).status == 403
      assert get("/drive/versions?id=" <> id, t.worker).status == 404

      for bad <- [%{"id" => "x"}, %{"id" => id, "x" => "1"}, %{"id" => id, "before" => "0"}],
          do: json(t.worker, "/drive/versions", bad, 422)
    end

    @tag :drive_qa
    test "DocsAPI rollback publishes the opening version again and can be undone", ctx do
      t = rollback_ctx(ctx)
      id = t.file.id
      back = &%{"id" => id, "source" => to_string(&1), "expected" => to_string(&2)}
      cap = docs_cap(t.worker, t.file, 1)
      assert %{"ok" => true} = t.rpc.("opened", cap, %{})
      t.publish.(cap, 1, "two")
      t.publish.(cap, 2, "three")

      # Never under a live editor, not even one's own. The room must close first.
      assert %{"error" => "editing", "names" => ["person-worker"]} =
               json(t.worker, "/drive/rollback", back.(1, 3), 409)

      assert t.content.(:latest) == stored_document("three")
      assert t.rpc.("release", cap, %{}) == %{"ok" => true}

      assert %{"error" => "conflict"} = json(t.worker, "/drive/rollback", back.(1, 2), 409)
      assert t.content.(:latest) == stored_document("three")
      assert %{"version" => 4} = json(t.worker, "/drive/rollback", back.(1, 3))
      assert t.content.(4) == stored_document("one")
      assert t.content.(3) == stored_document("three")

      assert %{
               "head" => 4,
               "restored" => 1,
               "point" => %{"version" => 1},
               "versions" => [top | _]
             } =
               json(t.worker, "/drive/versions", %{"id" => id})

      assert %{
               "version" => 4,
               "restored" => 1,
               "author" => "person-worker",
               "time" => <<_::binary>>
             } =
               top

      # The rollback itself is an ordinary version, so it can be undone.
      assert %{"version" => 5} = json(t.worker, "/drive/rollback", back.(3, 4))
      assert t.content.(:latest) == stored_document("three")

      # An issued grant without an editor blocks nothing, and dies with the old head.
      idle = docs_cap(t.worker, t.file, 5)
      assert %{"version" => 6} = json(t.worker, "/drive/rollback", back.(1, 5))
      assert t.rpc.("opened", idle, %{}) == %{"ok" => false, "error" => "conflict"}
    end

    @tag :drive_qa
    test "DocsAPI rollback names other authors and refuses without write access", ctx do
      alias PerimetrBase.{Drive, Repo}
      alias PerimetrDrive, as: D
      t = rollback_ctx(ctx)
      id = t.file.id
      back = &%{"id" => id, "source" => to_string(&1), "expected" => to_string(&2)}
      cap = docs_cap(t.worker, t.file, 1)
      other = docs_cap(t.writer, t.file, 1)
      for c <- [cap, other], do: assert(%{"ok" => true} = t.rpc.("opened", c, %{}))
      t.publish.(cap, 1, "mine")
      t.publish.(other, 2, "theirs")
      t.rpc.("release", cap, %{})

      assert %{"error" => "editing", "names" => ["person-reader"]} =
               json(t.worker, "/drive/rollback", back.(1, 3), 409)

      t.rpc.("release", other, %{})

      assert json(t.worker, "/drive/rollback", back.(1, 3), 409) ==
               %{"error" => "others", "names" => ["person-reader"], "unknown" => 0}

      # The question is about everyone except the person who asks.
      assert %{"error" => "others", "names" => ["person-worker"]} =
               json(t.writer, "/drive/rollback", back.(1, 3), 409)

      # The confirmation is bound to the head that was shown.
      {:ok, _} = D.upload_version(Drive.handle(), t.owner.session, id, 3, stored_document("late"))
      confirmed = Map.put(back.(1, 3), "confirmed", "1")
      assert %{"error" => "conflict"} = json(t.worker, "/drive/rollback", confirmed, 409)

      # A version without a stored author is reported, never attributed.
      assert json(t.worker, "/drive/rollback", back.(1, 4), 409) ==
               %{"error" => "others", "names" => ["person-reader"], "unknown" => 1}

      assert t.content.(:latest) == stored_document("late")

      save(t.worker, "/drive/grant", %{t.grant | "role" => "read"})
      yes = Map.put(back.(1, 4), "confirmed", "1")
      # Checked on the server, and nothing is said about authors or editors.
      assert json(t.writer, "/drive/rollback", yes, 403) == %{"error" => "forbidden"}
      save(t.worker, "/drive/revoke", t.grant)
      assert json(t.writer, "/drive/rollback", yes, 404) == %{"error" => "not_found"}
      save(t.worker, "/drive/grant", t.grant)

      dav = dav_client(t.worker, t.grant["root"])
      [lock] = get_resp_header(dav.("LOCK", "word.docx", @lockinfo, []), "lock-token")
      assert json(t.worker, "/drive/rollback", yes, 423) == %{"error" => "locked"}
      assert dav.("UNLOCK", "word.docx", "", [{"lock-token", lock}]).status == 204
      assert request(:post, url("/drive/rollback"), t.worker, yes).status == 403

      for bad <- [back.(9, 4), Map.put(yes, "confirmed", "yes"), Map.put(yes, "x", "1")],
          do: assert(post(t.worker, "/drive/rollback", bad).status in [404, 422])

      assert t.content.(:latest) == stored_document("late")
      assert %{"version" => 5} = json(t.worker, "/drive/rollback", yes)
      assert t.content.(:latest) == stored_document("one")

      # Rollback needs no new database right.
      assert [%{"no" => false}] =
               rows(
                 "SELECT has_table_privilege(current_user,'perimetr_drive.versions','UPDATE,DELETE') AS no"
               )
    end

    @tag :drive_qa
    test "DocsAPI rollback names a coauthor whose edits are in another person's version", ctx do
      t = rollback_ctx(ctx)
      cap = docs_cap(t.worker, t.file, 1)
      peer = docs_cap(t.writer, t.file, 1)
      data = stored_document("both")
      total = byte_size(data)
      %{"upload" => u} = t.rpc.("begin", cap, %{"expected" => 1, "total" => total})
      t.rpc.("chunk", cap, %{"upload" => u, "offset" => 0, "data" => Base.encode64(data)})
      finish = %{"upload" => u, "expected" => 1, "total" => total, "peer" => peer}
      assert %{"ok" => true, "version" => 2} = t.rpc.("finish", cap, finish)

      assert %{
               "versions" => [%{"author" => "person-worker", "coauthors" => ["person-reader"]}, _]
             } =
               json(t.worker, "/drive/versions", %{"id" => t.file.id})

      back = %{"id" => t.file.id, "source" => "1", "expected" => "2"}

      assert %{"error" => "others", "names" => ["person-reader"]} =
               json(t.worker, "/drive/rollback", back, 409)
    end

    @tag :drive_qa
    test "browser restore refuses a live editor and asks before replacing the work of others",
         ctx do
      t = rollback_ctx(ctx)
      id = t.file.id
      back = &%{"id" => id, "source" => to_string(&1), "expected" => to_string(&2)}
      restore = &post(&1, "/drive/restore", &2)
      yes = &Map.put(&1, "confirmed", "1")
      cap = docs_cap(t.worker, t.file, 1)
      assert %{"ok" => true} = t.rpc.("opened", cap, %{})
      t.publish.(cap, 1, "two")

      # A confirmation is no way around an open editor.
      for params <- [back.(1, 2), yes.(back.(1, 2))] do
        page = restore.(t.worker, params)
        assert page.status == 409
        assert page.resp_body =~ "person-worker"
        refute page.resp_body =~ ~s(name="confirmed")
      end

      assert t.content.(:latest) == stored_document("two")
      t.rpc.("release", cap, %{})

      other = docs_cap(t.writer, t.file, 2)
      assert %{"ok" => true} = t.rpc.("opened", other, %{})
      t.publish.(other, 2, "theirs")
      t.rpc.("release", other, %{})

      ask = restore.(t.worker, back.(1, 3))
      assert ask.status == 409
      assert ask.resp_body =~ "person-reader"
      refute ask.resp_body =~ "person-worker"
      assert t.content.(:latest) == stored_document("theirs")

      # The question is bound to the head it was asked about.
      assert restore.(t.worker, yes.(back.(1, 2))).status == 409
      assert restore.(t.worker, Map.put(back.(1, 3), "confirmed", "yes")).status == 422
      assert restore.(t.worker, Map.put(back.(1, 3), "x", "1")).status == 422
      assert restore.(t.worker, Map.delete(back.(1, 3), "source")).status == 422
      save(t.worker, "/drive/grant", %{t.grant | "role" => "read"})
      refused = restore.(t.writer, yes.(back.(1, 3)))
      assert refused.status == 403
      refute refused.resp_body =~ "person-"
      save(t.worker, "/drive/grant", t.grant)
      assert t.content.(:latest) == stored_document("theirs")

      # Send exactly what the button on the question page sends.
      [form] = Regex.run(~r/<form[^>]*action="\/drive\/restore".*?<\/form>/s, ask.resp_body)

      fields =
        for [_, k, v] <- Regex.scan(~r/type="hidden" name="(\w+)" value="([^"]*)"/, form),
            k != "_csrf_token",
            into: %{},
            do: {k, v}

      assert fields == yes.(back.(1, 3))
      save(ask, "/drive/restore", fields)
      assert t.content.(4) == stored_document("one")
      assert t.content.(3) == stored_document("theirs")

      assert %{"head" => 4, "restored" => 1} = json(t.worker, "/drive/versions", %{"id" => id})

      # Nobody else's work is involved here, so there is no question.
      own = docs_cap(t.worker, t.file, 4)
      assert %{"ok" => true} = t.rpc.("opened", own, %{})
      t.publish.(own, 4, "mine")
      t.rpc.("release", own, %{})
      save(t.worker, "/drive/restore", back.(4, 5))
      assert t.content.(6) == stored_document("one")
    end

    @tag :drive_qa
    test "employee uploads, Finder locks and writes, browser restores and revokes", ctx do
      admin = initialize(ctx)
      denied_admin = get("/drive", admin)
      assert denied_admin.status == 403
      assert denied_admin.resp_body =~ ~s(<a href="/">На главную</a>)
      refute denied_admin.resp_body =~ ~s(<a href="/drive">)

      anon = get("/drive")
      assert anon.status == 303
      assert get_resp_header(anon, "location") == ["/"]

      save(admin, "/offices", %{"name" => "Север"})
      save(admin, "/offices", %{"name" => "Юг"})

      for {login, ids} <- [{"worker", ["2", "1"]}, {"reader", ["1"]}, {"away", ["2"]}] do
        save(admin, "/employees", staff(login, ids, ctx.pass))
      end

      stale_worker = sign_in("worker", ctx.pass)
      assert get("/drive", stale_worker).status == 200
      stop_supervised!(PerimetrBase)
      boot(ctx)
      after_restart = get("/drive", stale_worker)
      assert after_restart.status == 303
      assert get_resp_header(after_restart, "location") == ["/"]
      assert get("/", after_restart).resp_body =~ ~s(action="/login")
      admin = sign_in("root", ctx.pass)

      worker = sign_in("worker", ctx.pass)
      reader = sign_in("reader", ctx.pass)
      assert worker.resp_body =~ ~s(href="/drive")
      assert request(:post, url("/drive/folder"), worker, %{"name" => "bad"}).status == 403
      save(worker, "/drive/folder", %{"name" => "Архив & QA"})
      page = get("/drive", worker)
      assert page.resp_body =~ "Архив &amp; QA"
      [_, root] = Regex.run(~r/href="\/drive\?folder=([0-9a-f]{32})"/, page.resp_body)
      folder = get("/drive?folder=" <> root, worker)
      [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, folder.resp_body)

      upload = fn data ->
        body =
          "--qa\r\nContent-Disposition: form-data; name=\"_csrf_token\"\r\n\r\n#{csrf}\r\n" <>
            "--qa\r\nContent-Disposition: form-data; name=\"parent\"\r\n\r\n#{root}\r\n" <>
            "--qa\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.txt\"\r\nContent-Type: text/plain\r\n\r\n#{data}\r\n--qa--\r\n"

        conn(:post, url("/drive/upload"), body)
        |> recycle_cookies(folder)
        |> put_req_header("content-length", to_string(byte_size(body)))
        |> put_req_header("content-type", "multipart/form-data; boundary=qa")
        |> Router.call([])
      end

      assert upload.(String.duplicate("x", 1_048_577)).status == 413
      assert upload.("<script>private</script>").status == 303
      search = get("/drive?q=private", worker)
      refute search.resp_body =~ "<script>private"
      [_, file] = Regex.run(~r/href="\/drive\/download\?id=([0-9a-f]{32})"/, search.resp_body)
      download = "/drive/download?id=" <> file
      assert get(download, reader).status == 404
      grant = %{"root" => root, "target" => "3", "role" => "write"}
      assert post(worker, "/drive/grant", %{grant | "target" => "4"}).status == 422
      save(worker, "/drive/grant", grant)
      assert get(download, reader).resp_body == "<script>private</script>"

      dav = dav_client(reader, root)

      assert conn("OPTIONS", url("/dav/")) |> Router.call([]) |> Map.fetch!(:status) == 401
      assert dav.("OPTIONS", "", "", []).status == 200
      assert dav.("COPY", "a.txt", "", []).status == 405
      assert dav.("GET", "a.txt", "", [{"forwarded", "for=example.invalid"}]).status == 403
      assert dav.("PROPFIND", "", "", [{"depth", "infinity"}]).status == 403
      assert dav.("PROPFIND", "", "<!DOCTYPE p><p/>", [{"depth", "1"}]).status == 400

      assert dav.("MOVE", "a.txt", "", [{"destination", "http://outside.invalid/dav/b"}]).status ==
               403

      assert dav.("PUT", "a.txt", "blind", []).status == 412
      assert dav.("PROPFIND", "", "", [{"depth", "1"}]).resp_body =~ "/dav/a.txt"
      assert dav.("HEAD", "", "", []).status == 200
      assert %{status: 200, resp_body: ""} = head = dav.("HEAD", "a.txt", "", [])

      assert get_resp_header(head, "content-length") == [
               to_string(byte_size("<script>private</script>"))
             ]

      [etag] = get_resp_header(head, "etag")
      assert dav.("GET", "a.txt", "", [{"if-none-match", etag}]).status == 304
      assert dav.("GET", "a.txt", "", []).resp_body == "<script>private</script>"

      lock = dav.("LOCK", "a.txt", @lockinfo, [])

      assert lock.status == 200
      [token] = get_resp_header(lock, "lock-token")
      assert dav.("PUT", "a.txt", "blocked", []).status == 423
      assert dav.("DELETE", "a.txt", "", [{"if-match", etag}]).status == 423
      assert dav.("PUT", "a.txt", "version two", [{"if", "(#{token})"}]).status == 204
      assert dav.("UNLOCK", "a.txt", "", [{"lock-token", token}]).status == 204
      assert dav.("PUT", "a.txt", "stale", [{"if-match", ~s("#{file}-1")}]).status == 412
      assert get(download, worker).resp_body == "version two"
      restore = %{"id" => file, "source" => "1", "expected" => "1"}
      # Only an older version can come back. A stale head is a conflict, tested above.
      assert post(worker, "/drive/restore", restore).status == 422
      # Finder stores no author, so the browser asks first.
      restore = %{restore | "expected" => "2"}
      assert post(worker, "/drive/restore", restore).status == 409
      assert get(download, worker).resp_body == "version two"
      save(worker, "/drive/restore", Map.put(restore, "confirmed", "1"))
      assert dav.("GET", "a.txt", "", []).resp_body == "<script>private</script>"
      assert dav.("MKCOL", "sub/", "", []).status == 201
      dated = [{"if-none-match", "*"}, {"x-oc-mtime", "1500000000"}]
      assert %{status: 201} = made = dav.("PUT", "sub/dated", "old", dated)
      assert get_resp_header(made, "x-oc-mtime") == ["accepted"]
      day = "Fri, 14 Jul 2017 02:40:00 GMT"
      assert get_resp_header(dav.("HEAD", "sub/dated", "", []), "last-modified") == [day]
      assert dav.("PROPFIND", "sub/", "", [{"depth", "1"}]).resp_body =~ day
      [tag] = get_resp_header(made, "etag")
      wrong = [{"if-match", tag}, {"x-oc-mtime", "yesterday"}]
      assert dav.("PUT", "sub/dated", "bad", wrong).status == 400
      assert %{status: 204} = made = dav.("PUT", "sub/dated", "new", [{"if-match", tag}])
      assert get_resp_header(made, "x-oc-mtime") == []
      refute get_resp_header(dav.("HEAD", "sub/dated", "", []), "last-modified") == [day]
      assert dav.("PUT", "sub/z", "fresh", [{"if-none-match", "*"}]).status == 201
      assert dav.("MOVE", "a.txt", "", [{"destination", url("/dav/sub/z")}]).status == 412
      assert dav.("GET", "sub/z", "", []).resp_body == "fresh"
      assert dav.("MOVE", "a.txt", "", [{"destination", url("/dav/sub/b")}]).status == 201
      assert dav.("DELETE", "sub/b", "", []).status == 412
      assert dav.("DELETE", "sub/b", "", [{"if-match", "*"}]).status == 412
      assert dav.("DELETE", "sub/b", "", [{"if-match", etag}]).status == 412
      [current] = get_resp_header(dav.("HEAD", "sub/b", "", []), "etag")
      assert dav.("DELETE", "sub/b", "", [{"if-match", current}]).status == 204
      assert get(download, worker).status == 404

      assert [%{"version" => 1}, %{"version" => 2}, %{"version" => 3}] =
               rows("""
               SELECT version FROM perimetr_drive.versions
               WHERE workspace_id='#{ctx.schema}_1' AND file_id='#{file}' ORDER BY version
               """)

      [covering] = get_resp_header(dav.("LOCK", "sub/", @lockinfo, []), "lock-token")
      assert dav.("DELETE", "sub/z", "", [{"if", "(#{covering})"}]).status == 204
      save(reader, "/drive/disconnect", %{"root" => root})
      assert dav.("GET", "sub/b", "", []).status == 401
      dav_client(reader, root)
      save(worker, "/drive/revoke", grant)
      assert get("/drive?folder=" <> root, reader).status == 404
      save(worker, "/drive/grant", grant)
      dav_client(reader, root)
      save(admin, "/employees/2", staff("worker", ["2"], ctx.pass))
      assert get("/drive?folder=" <> root, reader).status == 404
      save(admin, "/employees/2", staff("worker", ["1", "2"], ctx.pass))
      worker = sign_in("worker", ctx.pass)
      assert get("/drive?folder=" <> root, reader).status == 404
      save(worker, "/drive/grant", grant)
      dav_client(reader, root)
      save(admin, "/employees/3/status", %{"active" => "0"})
      assert [] == rows("SELECT 1 FROM perimetr_drive.grants WHERE root_id='#{root}'")
      save(admin, "/employees/3/status", %{"active" => "1"})
      save(worker, "/drive/grant", grant)
      assert post(worker, "/drive/device", %{"root" => root}).status == 200
      # The sticky enrollment prevents an unflagged reopen bypassing revocation.
      config = PerimetrBase.RuntimeConfig.load!()

      assert_raise RuntimeError, "Drive QA enrollment mismatch", fn ->
        Storage.open!(Storage.prepare!(ctx.dir), %{config | drive: false})
      end

      stop_supervised!(PerimetrBase)
      provision(ctx.dir)
      File.touch!(Path.join(ctx.dir, "RESTORE"))
      boot(ctx)

      for table <- ["devices", "grants", "locks"] do
        assert [] ==
                 rows(
                   "SELECT 1 FROM perimetr_drive.#{table} WHERE workspace_id='#{ctx.schema}_1'"
                 )
      end
    end

    ## People from outside

    # The number of the first person of a client.
    @guest "1000000000001"

    # A folder of an employee, and somebody from a client who sees none of it yet.
    defp client_folder(ctx) do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      rpc = enable_docs(ctx)
      {admin, worker, _, %{"root" => root} = grant} = shared_folder(ctx, ["1"])
      save(worker, "/drive/revoke", grant)
      %{account: @guest} = Firm.person(Firm.client("Ромашка", 1), "guest", "Ольга Ким")
      {:ok, owner} = Drive.context(get_session(worker, "sid"))
      guest = Firm.ctx("guest")
      d = Drive.handle()
      {:ok, open} = D.create_folder(d, owner.session, root, "Open")
      {:ok, closed} = D.create_folder(d, owner.session, root, "Closed")
      {:ok, _} = D.upload(d, owner.session, closed.id, "secret.docx", <<"PK", 3, 4>>)

      %{
        d: d,
        rpc: rpc,
        admin: admin,
        worker: worker,
        client: {:guest, guest},
        root: root,
        open: open.id,
        closed: closed.id,
        owner: owner.session,
        guest: guest.session
      }
    end

    @tag :drive_qa
    test "an open document of a client takes nothing more once the right is gone", ctx do
      alias PerimetrDrive, as: D
      t = client_folder(ctx)
      %{d: d, rpc: rpc, owner: owner} = t
      bytes = <<"PK", 3, 4>>
      error = &%{"ok" => false, "error" => &1}
      {:ok, file} = D.upload(d, owner, t.open, "word.docx", bytes)
      grant = &D.grant(d, owner, &1, @guest, &2)
      revoke = &D.revoke(d, owner, &1, @guest)
      blocked = &save(t.admin, "/employees/2/status", %{"active" => &1})
      :ok = grant.(t.open, :write)

      dav = dav_client(t.worker, t.root)
      move = &dav.("MOVE", &1, "", [{"destination", url("/dav/" <> &2)}]).status
      cap = docs_cap(t.client, file, 1)
      assert %{"edit" => true} = rpc.("check", cap, %{})

      ways = [
        {fn -> revoke.(t.open) end, fn -> grant.(t.open, :write) end, "not_found"},
        {fn -> grant.(t.open, :read) end, fn -> grant.(t.open, :write) end, "forbidden"},
        {fn -> move.("Open/word.docx", "Closed/word.docx") end,
         fn ->
           # A network drive opens nothing to a client. Whoever was asked does it.
           assert move.("Closed/word.docx", "Open/word.docx") == 403
           way = {:move, ["Open", "word.docx"]}
           {:ok, _} = D.path(d, owner, t.root, ["Closed", "word.docx"], way, %{shown: [@guest]})
         end, "not_found"},
        {fn -> D.trash(d, owner, t.open, nil) end, fn -> D.undelete(d, owner, t.open) end,
         "not_found"}
      ]

      for {lose, give_back, reason} <- ways do
        start = %{"expected" => 1, "total" => 4}
        assert %{"upload" => upload} = rpc.("begin", cap, start)
        block = %{"upload" => upload, "offset" => 0, "data" => Base.encode64(bytes)}
        assert %{"offset" => 4} = rpc.("chunk", cap, block)
        lose.()

        for {op, extra} <- [
              {"begin", start},
              {"chunk", block},
              {"finish", Map.put(start, "upload", upload)},
              {"save", %{"expected" => 1, "data" => Base.encode64(bytes)}},
              {"recovery_begin", start}
            ],
            do: assert({op, rpc.(op, cap, extra)} == {op, error.(reason)})

        # Publication itself refuses, even without the check that precedes it.
        assert {:error, _} = PerimetrBase.DriveEditor.publish_upload(t.guest, file, 4, upload)
        assert {:error, _} = PerimetrBase.DriveRecovery.copy(t.guest, file, 7, bytes)
        give_back.()
        assert {:ok, %{version: 1}} = D.stat(d, owner, file.id)
      end

      # Blocked by the administrator, and back again: as before, unlike a share.
      blocked.("0")

      assert rpc.("save", cap, %{"expected" => 1, "data" => Base.encode64(bytes)}) ==
               error.("not_found")

      assert {:ok, []} = D.list(d, t.guest)
      blocked.("1")
      assert {:ok, {_, :write}} = D.rights(d, t.guest, t.open)

      assert %{"ok" => true, "version" => 2} =
               rpc.("save", cap, %{"expected" => 1, "data" => Base.encode64(bytes)})
    end

    @tag :drive_qa
    test "a client with one file keeps an edit for the company and sees no neighbour", ctx do
      alias PerimetrBase.{DriveDocs, DriveRecovery}
      alias PerimetrDrive, as: D
      t = client_folder(ctx)
      %{d: d, rpc: rpc, owner: owner, guest: guest} = t
      [old, mine, theirs] = for text <- ~w(old mine theirs), do: <<"PK", 3, 4, text::binary>>
      {:ok, file} = D.upload(d, owner, t.closed, "word.docx", old)
      :ok = D.grant(d, owner, file.id, @guest, :write)
      cap = docs_cap(t.client, file, 1)
      {:ok, _} = D.upload_version(d, owner, file.id, 1, theirs)
      seen = D.list(d, guest, t.closed)

      total = byte_size(mine)
      start = %{"expected" => 1, "total" => total}
      assert %{"upload" => upload} = rpc.("recovery_begin", cap, start)
      block = %{"upload" => upload, "offset" => 0, "data" => Base.encode64(mine)}
      assert %{"offset" => ^total} = rpc.("recovery_chunk", cap, block)

      # Nothing is kept for somebody who lost the right meanwhile.
      :ok = D.revoke(d, owner, file.id, @guest)
      finish = Map.put(start, "upload", upload)
      assert %{"error" => "not_found"} = rpc.("recovery_finish", cap, finish)
      :ok = D.grant(d, owner, file.id, @guest, :write)
      assert %{"ok" => true, "id" => copy} = reply = rpc.("recovery_finish", cap, finish)
      assert Map.keys(reply) == ~w(id ok version)

      assert {:ok, %{bytes: ^mine, name: name}} = D.download(d, owner, copy)
      assert name =~ "word_Клиент_"
      assert {:ok, %{bytes: ^theirs}} = D.download(d, owner, file.id)
      assert {:error, :not_found} = D.stat(d, guest, copy)
      assert D.list(d, guest, t.closed) == seen

      # The page of ours. The same content is not kept twice, and both answers say that it
      # is saved, without a word about the place.
      assert {:ok, %{id: page, version: 1} = kept} =
               DriveRecovery.copy(guest, file, 1, mine <> "2")

      assert {:ok, ^kept} = DriveRecovery.copy(guest, file, 1, mine <> "2")
      assert Map.keys(kept) == [:id, :version]
      assert {:ok, nodes} = D.list(d, owner, t.closed)
      assert length(nodes) == 4 and page in Enum.map(nodes, & &1.id)

      # An old format gets its new file only where the client may put one.
      {:ok, doc} = D.upload(d, owner, t.closed, "old.doc", old)
      :ok = D.grant(d, owner, doc.id, @guest, :write)
      assert {:ok, %{write: false, copy: nil}} = DriveRecovery.converted(guest, doc)
      assert {:error, :forbidden} = DriveRecovery.convert(guest, doc, "docx", mine)
      {:ok, doc} = D.upload(d, owner, t.open, "old.doc", old)
      :ok = D.grant(d, owner, t.open, @guest, :write)
      assert {:ok, %{write: true}} = DriveRecovery.converted(guest, doc)
      assert {:ok, %{name: "old.docx"}} = DriveRecovery.convert(guest, doc, "docx", mine)

      # Neither the history nor the names of those who edit.
      {:guest, ctx} = t.client
      assert {:error, :forbidden} = DriveDocs.rollback(ctx, file.id, 1, 2, true)
      assert %{"ok" => true} = rpc.("opened", docs_cap(t.worker, %{file | version: 2}, 2), %{})
      assert {:error, :forbidden} = DriveDocs.rollback(ctx, file.id, 1, 2, true)
      assert {:error, _} = PerimetrBase.Drive.recipients(guest)
    end

    @tag :drive_qa
    test "edits of an employee and a client together need the rights of both", ctx do
      alias PerimetrDrive, as: D
      t = client_folder(ctx)
      %{d: d, rpc: rpc, owner: owner} = t
      bytes = <<"PK", 3, 4>>
      {:ok, file} = D.upload(d, owner, t.closed, "word.docx", bytes)
      :ok = D.grant(d, owner, file.id, @guest, :write)
      cap = docs_cap(t.worker, file, 1)
      peer = docs_cap(t.client, file, 1)
      start = %{"expected" => 1, "total" => 4}
      %{"upload" => upload} = rpc.("begin", cap, start)
      block = %{"upload" => upload, "offset" => 0, "data" => Base.encode64(bytes)}
      %{"offset" => 4} = rpc.("chunk", cap, block)
      finish = Map.merge(start, %{"upload" => upload, "peer" => peer})

      :ok = D.grant(d, owner, file.id, @guest, :read)
      assert %{"ok" => false} = rpc.("finish", cap, finish)
      :ok = D.revoke(d, owner, file.id, @guest)
      assert %{"ok" => false} = rpc.("finish", cap, finish)
      assert {:ok, %{version: 1}} = D.stat(d, owner, file.id)
      :ok = D.grant(d, owner, file.id, @guest, :write)
      assert %{"ok" => true, "version" => 2} = rpc.("finish", cap, finish)

      # A separate copy too, and it holds the edits of both.
      {:ok, _} = D.upload_version(d, owner, file.id, 2, bytes)
      both = %{"expected" => 2, "total" => 4, "peer" => peer}
      %{"upload" => upload} = rpc.("recovery_begin", cap, both)
      block = Map.merge(block, %{"upload" => upload, "peer" => peer})
      %{"offset" => 4} = rpc.("recovery_chunk", cap, block)
      :ok = D.revoke(d, owner, file.id, @guest)
      finish = Map.put(both, "upload", upload)
      assert %{"ok" => false} = rpc.("recovery_finish", cap, finish)
      :ok = D.grant(d, owner, file.id, @guest, :write)
      assert %{"ok" => true} = rpc.("recovery_finish", cap, finish)
    end

    @tag :drive_qa
    test "a right somewhere else does not disturb a save that waits", ctx do
      alias PerimetrBase.{Drive, DriveEditor, DriveRecovery}
      alias PerimetrDrive, as: D
      t = client_folder(ctx)
      %{d: d, owner: owner, guest: guest} = t
      save(t.admin, "/employees", staff("third", ["1"], ctx.pass))
      {:ok, third} = Drive.context(get_session(sign_in("third", ctx.pass), "sid"))
      {:ok, top} = D.create_folder(d, third.session, nil, "Other owner")
      {:ok, sub} = D.create_folder(d, third.session, top.id, "Sub")
      bytes = <<"PK", 3, 4>>
      {:ok, file} = D.upload(d, owner, t.open, "word.docx", bytes)
      {:ok, old} = D.upload(d, owner, t.open, "old.doc", bytes)
      :ok = D.grant(d, owner, t.open, @guest, :write)

      {:ok, %{id: upload}} =
        D.begin_upload(DriveEditor.docs_handle(file), guest, {:version, file.id, 1}, 4)

      {:ok, 4} = D.chunk(DriveEditor.docs_handle(file), guest, upload, 0, bytes)
      {:ok, now} = DriveEditor.publish_upload(guest, file, 4, upload)
      claim = %{version: 1, request: String.duplicate("b", 64), upload: nil, restart: false}

      calls = [
        fn -> DriveEditor.outcome(guest, file.id, upload, 1, 4) end,
        fn -> DriveRecovery.prior(file.id, guest, nil, claim) end,
        fn -> DriveRecovery.converted(guest, old) end,
        fn -> DriveEditor.opened(guest, now) end
      ]

      # The answers to all of them, when `change` happened while they waited.
      during = fn change ->
        me = self()

        holder =
          spawn_link(fn ->
            {:ok, _} =
              Repo.transaction(fn ->
                query = fn sql, args -> Repo.query!(sql, args) end
                :ok = D.Postgres.lock(query, third.workspace)
                send(me, :held)
                receive do: (:go -> change.(query))
              end)

            send(me, :done)
          end)

        receive do: (:held -> :ok)
        tasks = Enum.map(calls, &Task.async/1)
        Process.sleep(500)
        assert Enum.all?(tasks, &(Task.yield(&1, 0) == nil))
        send(holder, :go)
        receive do: (:done -> :ok)
        Task.await_many(tasks)
      end

      put = fn node, action ->
        &(:ok = D.Postgres.put(&1, %{workspace_id: third.workspace}, %{id: node}, @guest, action))
      end

      calm = during.(fn _ -> :ok end)
      assert [{:ok, {:committed, _}}, {:ok, nil}, {:ok, %{write: true}}, :ok] = calm
      for action <- [{:grant, :read}, :revoke], do: assert(during.(put.(sub.id, action)) == calm)

      # The own right counts as it is once they go on.
      gone = {:error, :not_found}
      assert [^gone, ^gone, ^gone, {:error, _}] = during.(put.(t.open, :revoke))
      assert during.(put.(t.open, {:grant, :write})) == calm
    end

    # Every request of a copy for one edit, as the gateway sends them.
    defp keep_copy(rpc, cap, version, bytes, request) do
      size = %{"expected" => version, "total" => byte_size(bytes)}
      start = Map.put(size, "request_id", request)

      with %{"upload" => upload} <- rpc.("recovery_begin", cap, start) do
        block = %{"upload" => upload, "offset" => 0, "data" => Base.encode64(bytes)}
        %{"ok" => true} = rpc.("recovery_chunk", cap, block)
        rpc.("recovery_finish", cap, Map.put(size, "upload", upload))
      end
    end

    @tag :drive_qa
    test "the same request for a copy again is answered as saved, seen or not", ctx do
      alias PerimetrDrive, as: D
      t = client_folder(ctx)
      %{d: d, rpc: rpc, owner: owner} = t
      [old, mine, theirs] = for text <- ~w(old mine theirs), do: <<"PK", 3, 4, text::binary>>
      request = String.duplicate("a", 64)
      start = %{"expected" => 1, "total" => byte_size(mine), "request_id" => request}
      copies = fn at -> Enum.count(elem(D.list(d, owner, at), 1), &(&1.name =~ "word_")) end

      # Only the file, the folder to read, the folder to write.
      for {right, shown} <- [{nil, false}, {:read, true}, {:write, true}] do
        {:ok, %{id: folder}} = D.create_folder(d, owner, t.root, "Case-#{right}")
        if right, do: :ok = D.grant(d, owner, folder, @guest, right)
        {:ok, file} = D.upload(d, owner, folder, "word.docx", old)
        :ok = D.grant(d, owner, file.id, @guest, :write)
        cap = docs_cap(t.client, file, 1)
        {:ok, now} = D.upload_version(d, owner, file.id, 1, theirs)

        assert %{"ok" => true, "id" => copy} = answer = keep_copy(rpc, cap, 1, mine, request)
        # A copy that is not seen has no name either.
        assert Map.keys(answer) == if(shown, do: ~w(id name ok version), else: ~w(id ok version))

        # The answer was lost. The gateway asks again, and after a restart once more.
        assert rpc.("recovery_begin", cap, start) == answer
        again = docs_cap(t.client, now, 2)
        restart = Map.put(start, "original_name", "word.docx")
        assert rpc.("restart_begin", again, restart) == answer

        # What became of the copy is the business of the company.
        {:ok, _} = D.trash(d, owner, copy, 1)
        gone = Map.delete(answer, "name")
        assert rpc.("recovery_begin", cap, start) == gone
        assert rpc.("restart_begin", again, restart) == gone
        assert copies.(folder) == 0

        # Without the right to the file there is no answer at all.
        :ok = D.revoke(d, owner, file.id, @guest)
        reason = if right == :read, do: "forbidden", else: "not_found"

        if right != :write do
          assert %{"error" => ^reason} = rpc.("recovery_begin", cap, start)
          assert %{"error" => ^reason} = rpc.("restart_begin", again, restart)
        end
      end
    end

    # The room of the editor over the real Drive. The operations in `lose` get no answer,
    # each once and in this order. One with `:never` is not even done.
    defp editor_room(ctx, file) do
      state = Path.join(ctx.dir, "rooms")
      File.mkdir_p!(state)
      File.chmod!(state, 0o700)
      PerimetrCloud.Office.Pending.prepare!(state)
      registry = PerimetrCloud.Office.Registry

      unless Process.whereis(registry),
        do: start_supervised!({Registry, keys: :unique, name: registry})

      lose = start_supervised!({Agent, fn -> nil end}, id: make_ref())
      clock = start_supervised!({Agent, fn -> 1_000_000 end}, id: make_ref())

      base = fn op, cap, fields ->
        lost =
          Agent.get_and_update(lose, fn list ->
            case List.wrap(list) do
              [^op | rest] -> {:answer, rest}
              [{:never, ^op} | rest] -> {:all, rest}
              rest -> {nil, rest}
            end
          end)

        answer = if lost != :all, do: PerimetrBase.DriveDocs.call(op, cap, fields)
        if lost, do: {:error, :unavailable}, else: answer
      end

      engine = %{config: fn config, key, tag -> Map.merge(config, %{key: key, tag: tag}) end}

      options = %{
        file: file,
        state: state,
        ticks: false,
        now: fn -> Agent.get_and_update(clock, &{&1, &1 + 1}) end,
        base: base,
        engine: fn -> {:ok, engine} end,
        force_save: fn _, _ -> :sent end,
        departure: fn _, _, _ -> :ok end
      }

      child = Supervisor.child_spec({PerimetrCloud.Office.Room, options}, id: make_ref())
      %{pid: start_supervised!(child), id: child.id, lose: lose, clock: clock, state: state}
    end

    defp enter(room, session, file, version) do
      cap = docs_cap(session, file, version)
      {:ok, sid, config} = GenServer.call(room.pid, {:start, cap})
      :ok = GenServer.call(room.pid, {:socket, config.key, self()})
      {:ok, _} = GenServer.call(room.pid, {:source, config.key})
      :ok = GenServer.call(room.pid, {:polled, config.key})
      %{sid: sid, key: config.key, ident: config.editorConfig.user.id}
    end

    defp typed(room, p), do: GenServer.call(room.pid, {:changed, p.sid})

    # The engine hands over the whole document, in the name of one of its editors.
    defp exported(room, p, data, fields \\ %{}) do
      {:ok, parts} = PerimetrCloud.Office.Package.parts("docx", data)
      # The engine counts in nanoseconds on the clock of the room.
      at = Agent.get_and_update(room.clock, &{&1, &1 + 1}) * 1_000_000

      export = %{
        status: 6,
        user: p.ident,
        userdata: nil,
        unchanged: false,
        position: at,
        data: data,
        digest: :crypto.hash(:sha256, data),
        parts: parts
      }

      GenServer.call(room.pid, {:export, p.key, Map.merge(export, fields)})
    end

    defp page_says(room, p), do: GenServer.call(room.pid, {:notice, p.sid})
    defp records(room), do: length(PerimetrCloud.Office.Pending.inventory(room.state))

    @tag :drive_qa
    test "an edit of a client that was kept aside does not stay unconfirmed", ctx do
      import PerimetrCloud.OfficeFixtures, only: [docx: 1]
      alias PerimetrDrive, as: D
      t = client_folder(ctx)
      %{d: d, owner: owner} = t

      for {session, name} <- [{t.worker, "a.docx"}, {t.client, "b.docx"}] do
        {:ok, file} = D.upload(d, owner, t.closed, name, docx("start"))
        :ok = D.grant(d, owner, file.id, @guest, :write)
        room = editor_room(ctx, file.id)
        p = enter(room, session, file, 1)
        {:ok, now} = D.upload_version(d, owner, file.id, 1, docx("of the company"))

        # The copy is made, but the answer to that is lost. The editor repeats it.
        Agent.update(room.lose, fn _ -> :recovery_finish end)
        assert typed(room, p)
        assert exported(room, p, docx("mine")) == :error
        assert {page_says(room, p), records(room)} == {"pending", 1}
        assert typed(room, p)
        assert exported(room, p, docx("mine")) == :ok
        assert {page_says(room, p), records(room)} == {"copy", 0}

        # Or the service stopped in between, and the person opens the document again.
        Agent.update(room.lose, fn _ -> :recovery_finish end)
        assert typed(room, p)
        assert exported(room, p, docx("mine again")) == :error
        assert records(room) == 1
        :ok = stop_supervised!(room.id)
        room = editor_room(ctx, file.id)
        p = enter(room, session, now, 2)
        assert {page_says(room, p), records(room)} == {"copy", 0}
        :ok = stop_supervised!(room.id)
        room = editor_room(ctx, file.id)
        p = enter(room, session, now, 2)
        assert {page_says(room, p), records(room)} == {"live", 0}

        {:ok, nodes} = D.list(d, owner, t.closed)
        assert Enum.count(nodes, &(&1.name =~ Path.rootname(name) <> "_")) == 2
      end
    end

    @tag :drive_qa
    test "a client with one file makes no endless copies, and the last edit waits here", ctx do
      import PerimetrCloud.OfficeFixtures, only: [docx: 1]
      alias PerimetrDrive, as: D
      t = client_folder(ctx)
      %{d: d, rpc: rpc, owner: owner, guest: guest} = t

      copies = fn name ->
        {:ok, nodes} = D.list(d, owner, t.closed)
        for %{name: n, id: id} <- nodes, String.starts_with?(n, name <> "_"), do: id
      end

      # An old page of the same person is enough for a conflict.
      {:ok, file} = D.upload(d, owner, t.closed, "a.docx", docx("start"))
      :ok = D.grant(d, owner, file.id, @guest, :write)
      room = editor_room(ctx, file.id)
      p = enter(room, t.client, file, 1)
      cap = docs_cap(t.client, file, 1)
      {:ok, _} = D.upload_version(d, guest, file.id, 1, docx("own"))
      ask = &keep_copy(rpc, cap, 1, <<"PK", 3, 4, &1>>, String.pad_leading("#{&1}", 64, "0"))
      answers = for n <- 1..30, do: ask.(n)
      refused = %{"ok" => false, "error" => "too_many_copies"}
      assert {made, [^refused | _] = rest} = Enum.split(answers, 20)
      assert Enum.all?(made, & &1["ok"]) and Enum.uniq(rest) == [refused]
      assert length(copies.("a")) == 20
      # Nothing of the refused ones is left on the server.
      uploads = "SELECT id FROM perimetr_drive.uploads WHERE workspace_id='#{ctx.schema}_1'"
      assert rows(uploads) == []
      # What is saved stays saved.
      assert ask.(3) == Enum.at(answers, 2)

      # The last edit waits on the server, one for a person and a file.
      for text <- ~w(one two two) do
        assert typed(room, p)
        # After a pause the server asks for a save, which this export answers.
        Agent.update(room.clock, &(&1 + 3_000))
        send(room.pid, :autosave)
        %{auto: %{nonce: nonce}} = :sys.get_state(room.pid).rooms[p.key]
        assert exported(room, p, docx(text), %{userdata: nonce}) == :ok
        assert {page_says(room, p), records(room)} == {"copies", 1}
      end

      assert length(copies.("a")) == 20

      # Until an employee has thrown one away. Nobody has to type anything for it.
      before = copies.("a")
      {:ok, _} = D.trash(d, owner, hd(before), 1)
      Agent.update(room.clock, &(&1 + 30_000))
      send(room.pid, :sweep)
      assert {page_says(room, p), records(room)} == {"copy", 0}
      assert [made] = copies.("a") -- before
      assert {:ok, data} = D.read_chunk(d, owner, made, 1, 0, D.block_size())
      assert data == docx("two")

      # The same for a text.
      {:ok, text} = D.upload(d, owner, t.closed, "b.md", "start")
      :ok = D.grant(d, owner, text.id, @guest, :write)
      {:ok, _} = D.upload_version(d, guest, text.id, 1, "own")
      keep = &PerimetrBase.DriveRecovery.copy(guest, text, 1, "text #{&1}")
      for n <- 1..20, do: assert({:ok, %{version: 1}} = keep.(n))
      assert {:error, :too_many_copies} = keep.(21)
      assert {:ok, _} = keep.(20)
      assert length(copies.("b")) == 20
    end

    @tag :drive_qa
    test "the work of an employee does not wait for a client who lost the right", ctx do
      import PerimetrCloud.OfficeFixtures, only: [docx: 1]
      alias PerimetrDrive, as: D
      t = client_folder(ctx)
      %{d: d, owner: owner} = t

      # The client only looked on, or typed something that no save has confirmed.
      for {name, typed} <- [{"a.docx", false}, {"b.docx", true}] do
        {:ok, file} = D.upload(d, owner, t.closed, name, docx("start"))
        :ok = D.grant(d, owner, file.id, @guest, :write)
        room = editor_room(ctx, file.id)
        a = enter(room, t.worker, file, 1)
        b = enter(room, t.client, file, 1)
        assert a.key == b.key
        assert typed(room, a)
        if typed, do: assert(typed(room, b))
        :ok = D.revoke(d, owner, file.id, @guest)
        mine = docx("work of the employee")
        # The engine names whom it likes, also the one who has gone.
        user = if typed, do: a.ident, else: b.ident
        result = exported(room, a, mine, %{status: 2, user: user})
        {:ok, nodes} = D.list(d, owner, t.closed)
        copies = for n <- nodes, String.starts_with?(n.name, Path.rootname(name) <> "_"), do: n
        assert {:ok, %{version: 1}} = D.stat(d, owner, file.id)

        if typed do
          # Nobody can tell their edits apart, so they are kept until both are here.
          assert {result, copies, records(room)} == {:error, [], 1}
        else
          assert {result, records(room)} == {:ok, 0}
          assert [%{id: copy, name: name}] = copies
          assert name =~ "Сотрудник"
          assert {:ok, %{bytes: ^mine}} = D.download(d, owner, copy)
        end

        :ok = stop_supervised!(room.id)
        room = editor_room(ctx, file.id)
        a = enter(room, t.worker, file, 1)
        assert page_says(room, a) == if(typed, do: "await_peer", else: "live")
        :ok = stop_supervised!(room.id)
      end
    end

    @tag :drive_qa
    test "an earlier save without an answer does not wait for that client either", ctx do
      import PerimetrCloud.OfficeFixtures, only: [docx: 1]
      alias PerimetrDrive, as: D
      t = client_folder(ctx)
      %{d: d, owner: owner} = t

      # The Drive has not begun, has begun but not published, or has published.
      for {name, lost, now} <- [
            {"a.docx", [never: :begin], 1},
            {"b.docx", [{:never, :finish}, :outcome], 1},
            {"c.docx", [:finish, :outcome], 2}
          ] do
        {:ok, file} = D.upload(d, owner, t.closed, name, docx("start"))
        :ok = D.grant(d, owner, file.id, @guest, :write)
        room = editor_room(ctx, file.id)
        a = enter(room, t.worker, file, 1)
        b = enter(room, t.client, file, 1)
        assert a.key == b.key
        assert typed(room, a)
        Agent.update(room.lose, fn _ -> lost end)
        assert exported(room, a, docx("one"), %{user: b.ident}) == :error
        assert records(room) == 1
        :ok = D.revoke(d, owner, file.id, @guest)
        assert typed(room, a)
        assert exported(room, a, docx("one and two"), %{status: 2}) == :ok
        assert records(room) == 0

        {:ok, nodes} = D.list(d, owner, t.closed)
        copies = for n <- nodes, String.starts_with?(n.name, Path.rootname(name) <> "_"), do: n
        assert Enum.all?(copies, &(&1.name =~ "Сотрудник"))
        texts = for %{id: id} <- copies, {:ok, %{bytes: x}} = D.download(d, owner, id), do: x
        assert {:ok, %{version: ^now}} = D.stat(d, owner, file.id)
        {:ok, %{bytes: head}} = D.download(d, owner, file.id)

        if now == 1 do
          assert head == docx("start")
          assert Enum.sort(texts) == Enum.sort([docx("one"), docx("one and two")])
        else
          # Both still had the right when this was published.
          assert {head, texts} == {docx("one"), [docx("one and two")]}
        end

        :ok = stop_supervised!(room.id)
        room = editor_room(ctx, file.id)
        a = enter(room, t.worker, %{file | version: now}, now)
        assert page_says(room, a) == "live"
        :ok = stop_supervised!(room.id)
      end
    end

    # What a new room says to somebody who opens the file, and how many records stay.
    defp opened_again(ctx, session, file, version \\ 1) do
      room = editor_room(ctx, file.id)
      p = enter(room, session, %{file | version: version}, version)
      seen = {page_says(room, p), records(room)}
      :ok = stop_supervised!(room.id)
      seen
    end

    @tag :drive_qa
    test "what somebody typed last before they left goes to whoever gets the folder", ctx do
      import PerimetrCloud.OfficeFixtures, only: [docx: 1]
      alias PerimetrBase.{Drive, DriveEditor}
      alias PerimetrDrive, as: D
      t = client_folder(ctx)
      %{d: d, owner: owner} = t
      save(t.admin, "/employees", staff("third", ["1"], ctx.pass))
      save(t.admin, "/employees", staff("fourth", ["1"], ctx.pass))
      heir = sign_in("third", ctx.pass)
      {:ok, heir_ctx} = Drive.context(get_session(heir, "sid"))
      colleague = sign_in("fourth", ctx.pass)
      {:ok, %{user: %{"id" => fourth}}} = Drive.context(get_session(colleague, "sid"))
      :ok = D.grant(d, owner, t.root, to_string(fourth), :write)
      :ok = D.grant(d, owner, t.open, @guest, :write)

      # Alone, with the client who typed too, and a save that the Drive has done already.
      files =
        for {name, both, lost, version} <- [
              {"alone.docx", false, [], 1},
              {"both.docx", true, [], 1},
              {"done.docx", false, [:finish, :outcome], 2}
            ] do
          {:ok, file} = D.upload(d, owner, t.open, name, docx("start"))
          room = editor_room(ctx, file.id)
          a = enter(room, t.worker, file, 1)
          assert typed(room, a)
          if both, do: assert(typed(room, enter(room, t.client, file, 1)))
          Agent.update(room.lose, fn _ -> lost end)
          {file, room, a, both, version}
        end

      for {_, room, a, _, 2} <- files, do: exported(room, a, docx("last words"))
      save(t.admin, "/employees/2/status", %{"active" => "0"})

      for {_, room, a, _, 1} <- files,
          do: assert(exported(room, a, docx("last words"), %{status: 2}) == :error)

      for {_, room, _, _, _} <- files, do: :ok = stop_supervised!(room.id)
      # Closed to everybody until the owner of Base has decided.
      assert {:ok, []} = D.list(d, t.guest)
      assert {:ok, []} = D.list(d, heir_ctx.session)

      to = %{"to" => to_string(heir_ctx.user["id"]), "agree" => "1"}
      {:ok, _} = Firm.admin(["folders", t.root, "transfer"], to)
      waiting = length(files)

      for {file, _, _, both, version} <- files do
        # It is not for the client and not for a colleague, though both can edit here.
        assert opened_again(ctx, colleague, file, version) == {"live", waiting}
        if both, do: assert(opened_again(ctx, t.client, file) == {"live", waiting})
      end

      for {{file, _, _, both, version}, n} <- Enum.with_index(files, 1) do
        notice = if version == 1, do: "copy", else: "live"
        assert opened_again(ctx, heir, file, version) == {notice, waiting - n}
        assert opened_again(ctx, heir, file, version) == {"live", waiting - n}
        assert {:ok, %{version: ^version}} = D.stat(d, heir_ctx.session, file.id)
        {:ok, nodes} = D.list(d, heir_ctx.session, t.open)
        stem = Path.rootname(file.name) <> "_"
        copies = for node <- nodes, String.starts_with?(node.name, stem), do: node

        if version == 1 do
          assert [%{id: copy, name: name}] = copies
          assert name =~ "Сотрудник"
          assert {:ok, %{bytes: bytes}} = D.download(d, heir_ctx.session, copy)
          assert bytes == docx("last words")
          # The history tells an employee whose work it is.
          {:ok, %{versions: [%{author: author, coauthors: others}]}} =
            DriveEditor.history(heir_ctx, copy, nil)

          names = Enum.join([author | others], ", ")
          assert names =~ "worker"
          assert names =~ "Ольга Ким" == both
        else
          assert copies == []
        end
      end

      # Whoever left comes back to nothing.
      save(t.admin, "/employees/2/status", %{"active" => "1"})
      {:ok, back} = Drive.context(get_session(sign_in("worker", ctx.pass), "sid"))
      assert {:ok, []} = D.list(d, back.session)
    end

    @tag :drive_qa
    test "what a client typed last waits for them, whatever closed the document", ctx do
      import PerimetrCloud.OfficeFixtures, only: [docx: 1]
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      t = client_folder(ctx)
      %{d: d, owner: owner} = t
      save(t.admin, "/employees", staff("third", ["1"], ctx.pass))
      {:ok, third} = Drive.context(get_session(sign_in("third", ctx.pass), "sid"))
      :ok = D.grant(d, owner, t.open, @guest, :write)
      person = &({:ok, _} = Firm.admin(["people", @guest, "status"], %{"active" => &1}))
      [%{"id" => client}] = rows("SELECT id FROM #{ctx.schema}_clients.clients")

      client =
        &({:ok, _} = Firm.admin(["clients", client, "status"], %{"active" => &1, "agree" => "1"}))

      ways = [
        {fn -> person.("0") end, fn -> person.("1") end},
        {fn -> client.("0") end, fn -> client.("1") end},
        # Closed with the owner of the folder, and open again with the next one.
        {fn -> save(t.admin, "/employees/2/status", %{"active" => "0"}) end,
         fn ->
           to = %{"to" => to_string(third.user["id"]), "agree" => "1"}
           {:ok, _} = Firm.admin(["folders", t.root, "transfer"], to)
         end}
      ]

      for {{close, open}, n} <- Enum.with_index(ways) do
        {:ok, file} = D.upload(d, owner, t.open, "file#{n}.docx", docx("start"))
        guest = {:guest, Firm.ctx("guest")}
        cap = docs_cap(guest, file, 1)
        room = editor_room(ctx, file.id)
        p = enter(room, guest, file, 1)
        assert typed(room, p)
        close.()
        assert {:error, _} = PerimetrBase.DriveDocs.call(:check, cap)
        assert GenServer.call(room.pid, {:auth, p.sid}) == :error
        assert exported(room, p, docx("last words"), %{status: 2}) == :error
        assert records(room) == 1
        :ok = stop_supervised!(room.id)
        open.()
        guest = {:guest, Firm.ctx("guest")}
        assert opened_again(ctx, guest, file) == {"copy", 0}
        {:guest, %{session: session}} = guest
        {:ok, nodes} = D.list(d, session, t.open)
        assert [%{id: copy}] = for(x <- nodes, x.name =~ "file#{n}_Клиент", do: x)
        assert {:ok, %{bytes: bytes}} = D.download(d, session, copy)
        assert bytes == docx("last words")
        assert {:ok, %{version: 1}} = D.stat(d, session, file.id)
      end
    end

    ## Their rights and the service

    defp guest_rights(ctx) do
      rows("""
      SELECT node_id, account_id, access_level FROM perimetr_drive_guests.rights
      WHERE workspace_id='#{ctx.schema}_1' ORDER BY 1, 2
      """)
    end

    defp restart(ctx) do
      stop_supervised!(PerimetrBase)
      boot(ctx)
    end

    @tag :drive_qa
    test "an earlier installation gains the table of rights and keeps all else", ctx do
      alias PerimetrDrive, as: D
      {_, worker, _, %{"root" => root}} = shared_folder(ctx, ["1"])
      {:ok, %{session: s}} = PerimetrBase.Drive.context(get_session(worker, "sid"))
      {:ok, _} = D.upload(PerimetrBase.Drive.handle(), s, root, "a.txt", "text")
      all = fn -> for t <- ~w(nodes versions grants), do: rows("SELECT * FROM perimetr_drive.#{t}
        WHERE workspace_id='#{ctx.schema}_1' ORDER BY 1, 2, 3") end
      before = all.()
      DB.run(Repo, "DROP SCHEMA perimetr_drive_guests CASCADE")
      there = fn -> rows("SELECT 1 FROM pg_namespace WHERE nspname='perimetr_drive_guests'") end

      # An update that is interrupted in the middle leaves nothing behind.
      digest = &Base.encode16(:crypto.hash(:sha256, &1 <> &2), case: :lower)

      assert {:error, :stopped} =
               Repo.transact(fn ->
                 :ok = PerimetrBase.DriveGuests.open!(Repo, digest)
                 assert [_] = there.()
                 {:error, :stopped}
               end)

      assert there.() == []
      restart(ctx)
      assert [_] = there.()
      assert all.() == before
      reader = sign_in("reader", ctx.pass)
      assert get("/drive?folder=" <> root, reader).resp_body =~ "a.txt"

      # The application has no more rights than it needs, and none on the Drive itself.
      assert [%{"create" => false, "delete" => false}] =
               rows("""
               SELECT has_schema_privilege('perimetr_drive','CREATE') AS create,
                 has_table_privilege('perimetr_drive.nodes','DELETE') AS delete
               """)

      restart(ctx)
      assert all.() == before
    end

    @tag :drive_qa
    test "rights from outside stay with a restart and are those of a restored copy", ctx do
      alias PerimetrBase.Drive
      alias PerimetrDrive, as: D
      t = client_folder(ctx)
      :ok = D.grant(t.d, t.owner, t.open, @guest, :write)
      kept = guest_rights(ctx)
      assert [%{"access_level" => "write", "account_id" => @guest}] = kept
      restart(ctx)
      assert guest_rights(ctx) == kept

      stop_supervised!(PerimetrBase)
      code = provision(ctx.dir)
      File.touch!(Path.join(ctx.dir, "RESTORE"))
      boot(ctx)
      assert guest_rights(ctx) == kept

      session = fn login ->
        {:ok, %{session: session}} =
          Drive.context(get_session(sign_in(login, ctx.pass), "sid"))

        session
      end

      # A restored copy lets nobody in. The administrator switches everyone on again.
      pass = random()
      save(get("/"), "/recover", %{"code" => code, "password" => pass})
      admin = sign_in("root", pass)

      enable = fn id ->
        save(admin, "/employees/#{id}/password", %{"password" => ctx.pass})
        save(admin, "/employees/#{id}/status", %{"active" => "1"})
      end

      assert {:error, _} = PerimetrBase.Clients.login("guest", Firm.password(), "203.0.113.7")
      {:ok, _} = Firm.admin(["people", @guest, "password"], %{"password" => ctx.pass})
      {:ok, _} = Firm.admin(["people", @guest, "status"], %{"active" => "1"})
      {:ok, sid} = PerimetrBase.Clients.login("guest", ctx.pass, "203.0.113.7")
      {:ok, %{session: guest}} = Drive.context({:ext, sid})
      assert {:ok, []} = D.list(t.d, guest)
      assert {:error, :not_found} = D.stat(t.d, guest, t.open)
      enable.(2)
      assert {:ok, {_, :write}} = D.rights(t.d, guest, t.open)
      assert {:error, :not_found} = D.stat(t.d, guest, t.closed)

      # What was taken back after the copy was made has to be taken back once more.
      owner = session.("worker")
      assert {:ok, [%{level: :write}]} = D.openings(t.d, owner, @guest)
      :ok = D.revoke(t.d, owner, t.open, @guest)
      assert {:error, :not_found} = D.stat(t.d, guest, t.open)
    end

    @tag :drive_qa
    test "a changed definition of the rights stops the start", ctx do
      change =
        "ALTER TABLE perimetr_drive_guests.rights DROP CONSTRAINT rights_access_level_check"

      DB.run(Repo, change)
      stop_supervised!(PerimetrBase)
      started = start_supervised(child(ctx))
      # All tests share the table. Whatever the answer is, they get a new one.
      if match?({:error, _}, started), do: inspect_schema(ctx)
      DB.run(Repo, "DROP SCHEMA perimetr_drive_guests CASCADE")
      assert {:error, _} = started
      stop_supervised!(Repo)
      boot(ctx)
    end
  end
end
