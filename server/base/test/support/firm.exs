defmodule PerimetrBase.Firm do
  @moduledoc """
  A made-up company on the real database, for the tests about its clients: the owner, an
  office with employees, and clients with people of their own.
  """
  import ExUnit.Assertions
  import ExUnit.Callbacks
  alias PerimetrBase.{Accounts, Clients, DatabaseConfig, DB, Drive, Office, Repo}
  alias PerimetrDrive, as: D

  @password "a long password 1"
  def password, do: @password

  @parts ~w(_clients _search _computers _structure _personnel _positions _catalog _org)

  @doc "Starts the site with an owner and nothing else."
  def start(dir) do
    File.chmod!(dir, 0o700)
    schema = "qa_test_" <> random(16)
    code = code(dir)
    start_supervised!({PerimetrBase, dir: dir, qa_schema: schema, http: false})
    on_exit(fn -> drop(schema) end)

    {:ok, {:unlocked, _, _}} =
      DB.transaction(fn db, _ ->
        Accounts.unlock(db, "setup", %{
          "code" => code,
          "organization" => "Компания",
          "name" => "Анна Владелец",
          "login" => "root",
          "password" => @password
        })
      end)

    schema
  end

  @doc "Starts the same site again, as after an update or, with a marker, a restored copy."
  def restart(dir, schema) do
    :ok = stop_supervised(PerimetrBase)
    start_supervised!({PerimetrBase, dir: dir, qa_schema: schema, http: false})
  end

  def code(dir) do
    code = random(32)
    path = Path.join(dir, "setup.code")
    File.write!(path, code <> "\n")
    File.chmod!(path, 0o600)
    code
  end

  def drop(schema) do
    schema = DatabaseConfig.schema!(false, schema)
    {:ok, repo} = Repo.start_link(qa_schema: schema)

    for part <- @parts ++ [""],
        do: DB.run(Repo, "DROP SCHEMA IF EXISTS #{schema}#{part} CASCADE")

    Supervisor.stop(repo)
  end

  @doc "Two offices, and in the first one Мария and Иван."
  def staff do
    [office, other] = for name <- ~w(Офис Склад), do: office(name)

    maria = employee("maria", "Мария Петрова", office)
    ivan = employee("ivan", "Иван Сидоров", office)
    %{office: office, elsewhere: other, maria: maria, ivan: ivan}
  end

  def office(name) do
    {:ok, {:saved, _, id}} =
      DB.transaction(fn db, _ -> Office.save(db, ["offices"], %{"name" => name}) end)

    id
  end

  def employee(login, name, office) do
    {:ok, {:saved, _, id}} =
      DB.transaction(fn db, _ ->
        Office.save(db, ["employees"], %{
          "name" => name,
          "login" => login,
          "role" => "employee",
          "office_ids" => [to_string(office)],
          "password" => @password
        })
      end)

    %{id: id, account: to_string(id), login: login, name: name}
  end

  @doc "Blocks or admits an employee, as the owner does it on their card."
  def employed(%{id: id}, active) do
    {:ok, {:saved, _, _}} =
      DB.transaction(fn db, _ ->
        Office.save(db, ["employees", to_string(id), "status"], %{"active" => active})
      end)

    :ok
  end

  @doc "An operation of the owner on the clients: `{:ok, id}` or `{:error, reason}`."
  def admin(path, params \\ %{}, user \\ %{"id" => 1, "role" => "owner"}) do
    path = Enum.map(List.wrap(path), &to_string/1)

    with {:ok, {:saved, _, id}} <-
           DB.transaction(fn db, _ -> Clients.save(db, user, path, params) end),
         do: {:ok, id}
  end

  def client(name, office) do
    {:ok, id} = admin("clients", %{"name" => name, "office_id" => to_string(office)})
    id
  end

  def person(client, login, name, job \\ "") do
    params = %{"name" => name, "job_title" => job, "login" => login, "password" => @password}
    {:ok, id} = admin(["clients", client, "people"], params)
    %{id: id, account: to_string(id), login: login, name: name}
  end

  @doc "The session of an employee in the browser, as the Drive takes it."
  def session(person), do: web(person).session

  @doc "All that a page of an employee knows about them."
  def web(%{login: login}) do
    {:ok, {:login, sid}} =
      DB.transaction(fn db, _ ->
        Accounts.login(db, %{"login" => login, "password" => @password})
      end)

    {:ok, ctx} = Drive.context(sid)
    ctx
  end

  @doc "The same for a person of a client."
  def outside(%{login: login}), do: ctx(login).session

  def ctx(login) when is_binary(login) do
    {:ok, sid} = Clients.login(login, @password, "203.0.113.7")
    {:ok, ctx} = Drive.context({:ext, sid})
    ctx
  end

  @doc "Folders and files of an employee: `tree(session, %{\"Ромашка\" => %{\"a.txt\" => \"text\"}})`."
  def tree(session, tree, parent \\ nil) do
    for {name, content} <- tree, reduce: %{} do
      all ->
        if is_map(content) do
          {:ok, folder} = D.create_folder(Drive.handle(), session, parent, name)
          all |> Map.put(name, folder.id) |> Map.merge(tree(session, content, folder.id))
        else
          {:ok, file} = D.upload(Drive.handle(), session, parent, name, content)
          Map.put(all, name, file.id)
        end
    end
  end

  def rows(sql, args \\ []), do: DB.rows(Repo, sql, args)

  def journal(filter \\ %{}) do
    {:ok, found} = DB.read(fn db, _ -> PerimetrBase.ClientJournal.page(db, filter) end)
    found
  end

  def random(bytes), do: Base.encode16(:crypto.strong_rand_bytes(bytes), case: :lower)

  def eventually(check, tries \\ 100) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("did not happen in time")
      true -> Process.sleep(50) && eventually(check, tries - 1)
    end
  end
end

defmodule PerimetrBase.Pages do
  @moduledoc "The site as an employee or the owner uses it in a browser."
  import ExUnit.Assertions
  import Plug.Conn
  import Plug.Test
  alias PerimetrBase.{Firm, Router}

  @home "http://127.0.0.1:47631"

  def request(method, path, session, params \\ %{}) do
    conn = conn(method, @home <> path, Plug.Conn.Query.encode(params))
    conn = if session, do: recycle_cookies(conn, session), else: conn

    conn
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> Router.call([])
  end

  def get(path, session), do: request(:get, path, session)

  def post(session, path, params) do
    [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, session.resp_body)
    request(:post, path, session, Map.put(params, "_csrf_token", csrf))
  end

  # Signed in, with a page that has a token for the forms.
  def enter(login) do
    answer = post(get("/", nil), "/login", %{"login" => login, "password" => Firm.password()})
    assert answer.status == 303
    get("/", answer)
  end

  def saved(session, path, params) do
    answer = post(session, path, params)
    assert answer.status == 303, "#{answer.status} #{plain(answer)}"
    [to] = get_resp_header(answer, "location")
    page = get(to, answer)
    assert page.status == 200
    assert {"success", _} = notice(page)
    {to, page}
  end

  # The kind and the text of the message on a page.
  def notice(conn) do
    found = ~r/<aside class="notice" data-kind="(\w+)"[^>]*>\s*<span[^>]*>([^<]*)</
    [_, kind, text] = Regex.run(found, conn.resp_body)
    {kind, text}
  end

  def plain(conn),
    do:
      conn.resp_body |> String.replace(~r/<style.*?<\/style>|<script.*?<\/script>|<[^>]+>/s, " ")

  def text(path, session), do: path |> get(session) |> plain()
end
