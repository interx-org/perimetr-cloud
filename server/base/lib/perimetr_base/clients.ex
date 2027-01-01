defmodule PerimetrBase.Clients do
  @moduledoc false
  # The clients of the company and their people, who come in from outside only.
  #
  # They live in a schema of their own and never in `users`. Their numbers begin far above
  # those of the employees, so one number means one person everywhere: in the rights of the
  # Drive, in the audit and in an open document. Nobody can be turned from the one kind into
  # the other, so no right can pass between them. An earlier release does not look at this.
  alias PerimetrBase.{ClientFolders, ClientJournal, DB, Drive, Input, Password}
  alias PerimetrCloud.External.Attempts
  alias PerimetrCloud.Office.Rooms

  @first 1_000_000_000_001
  # One working day. Each person has a few browsers, one more ends the oldest session.
  @session 12 * 3600
  @sessions 5
  # What the people of one client may bring in altogether. The owner can change it.
  @quota 20 * 1_073_741_824

  # The startup transaction holds the advisory lock and the core settings lock.
  def open!(db, fresh, restore, digest) do
    schema = DB.clients_schema!(db)
    core = String.replace_suffix(schema, "_clients", "")
    ddl = ddl(schema, core)
    marker = DB.one(db, "SELECT id FROM audit WHERE event='clients.initialized' LIMIT 1")

    if DB.one(db, "SELECT 1 FROM pg_namespace WHERE nspname=$1", [schema]) do
      if fresh, do: fail!()
    else
      # The first start of a release that knows clients. A lost store is not made again.
      if marker, do: fail!()
      DB.run(db, "CREATE SCHEMA #{schema}")
      ddl |> String.split(";") |> Enum.each(&DB.run(db, &1))

      1 =
        DB.run(db, "INSERT INTO #{schema}.installation VALUES (1,$1,$2)", [
          digest.(ddl, schema),
          Password.token()
        ])

      DB.audit(db, nil, "clients.initialized")
    end

    with %{"id" => 1, "schema_digest" => stored} <-
           DB.one(db, "SELECT * FROM #{schema}.installation FOR UPDATE"),
         true <- stored == digest.(ddl, schema) do
      DB.run(db, "DELETE FROM #{schema}.sessions")
      ClientJournal.trim(db)

      # A copy knows nothing about who was blocked since. Like the employees, everybody waits
      # for a new password from the owner. Their rights stay, and so do the clients.
      if restore do
        DB.run(db, "UPDATE #{schema}.people SET active=0, password_hash=NULL")
        DB.run(db, "DELETE FROM #{schema}.kept_grants")
      end

      :ok
    else
      _ -> fail!()
    end
  end

  defp ddl(schema, core) do
    """
    CREATE TABLE #{schema}.installation (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      schema_digest TEXT NOT NULL,
      secret TEXT NOT NULL
    );
    CREATE TABLE #{schema}.clients (
      id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      office_id BIGINT NOT NULL REFERENCES #{core}.offices(id),
      name TEXT NOT NULL,
      active INTEGER NOT NULL DEFAULT 1 CHECK (active IN (0,1)),
      quota BIGINT NOT NULL CHECK (quota >= 0),
      stored BIGINT NOT NULL DEFAULT 0 CHECK (stored >= 0),
      UNIQUE (office_id, name)
    );
    CREATE TABLE #{schema}.people (
      id BIGINT GENERATED ALWAYS AS IDENTITY (START WITH #{@first}) PRIMARY KEY
        CHECK (id >= #{@first}),
      client_id BIGINT NOT NULL REFERENCES #{schema}.clients(id),
      name TEXT NOT NULL,
      job_title TEXT NOT NULL DEFAULT '',
      login TEXT NOT NULL UNIQUE,
      password_hash TEXT,
      active INTEGER NOT NULL DEFAULT 1 CHECK (active IN (0,1)),
      CHECK (active = 0 OR password_hash IS NOT NULL)
    );
    CREATE INDEX people_by_client ON #{schema}.people (client_id);
    CREATE TABLE #{schema}.sessions (
      digest TEXT PRIMARY KEY,
      id BIGINT GENERATED ALWAYS AS IDENTITY,
      person_id BIGINT NOT NULL REFERENCES #{schema}.people(id),
      expires BIGINT NOT NULL
    );
    CREATE INDEX sessions_by_person ON #{schema}.sessions (person_id, id);
    CREATE TABLE #{schema}.kept_grants (
      workspace_id TEXT COLLATE "C" NOT NULL,
      root_id TEXT COLLATE "C" NOT NULL,
      account_id TEXT COLLATE "C" NOT NULL,
      access_level TEXT NOT NULL CHECK (access_level IN ('read', 'write')),
      PRIMARY KEY (workspace_id, root_id, account_id)
    );
    CREATE TABLE #{schema}.journal (
      id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      first BIGINT NOT NULL,
      last BIGINT NOT NULL,
      times INTEGER NOT NULL DEFAULT 1 CHECK (times > 0),
      event TEXT NOT NULL,
      actor BIGINT,
      person_id BIGINT,
      client_id BIGINT,
      workspace_id TEXT COLLATE "C",
      node_id TEXT COLLATE "C",
      name TEXT,
      note TEXT
    );
    CREATE INDEX journal_by_client ON #{schema}.journal (client_id, id);
    CREATE INDEX journal_by_actor ON #{schema}.journal (actor, event, id);
    CREATE INDEX journal_by_node ON #{schema}.journal (node_id, id)
    """
  end

  defp fail!, do: raise("missing or invalid clients installation")

  ## Signing in

  @doc """
  A new session of an active person: `{:ok, sid}` or `{:error, :credentials}`.

  The password is checked outside of any lock, because that takes a good part of a second.
  Who is unknown, blocked or without a password takes as long as anybody and gets the same
  answer. `address` is what the server in the internet says, and only noted.
  """
  def login(login, password, address) do
    with {:ok, login} <- shape(login, password),
         {:ok, row} <- DB.read(fn db, settings -> known(db, settings, login) end) do
      if matches?(password, row["password_hash"]),
        do: admit(row, address),
        else: refuse(row, address)
    end
  end

  # The form of what was typed tells nothing about who exists.
  defp shape(login, password) do
    login = if is_binary(login), do: login |> String.trim() |> String.downcase(), else: ""

    if Input.login?(login) and Input.password?(password),
      do: {:ok, login},
      else: {:error, :credentials}
  end

  defp known(db, %{"phase" => "active"}, login),
    do: DB.one(db, "SELECT id,client_id,password_hash FROM #{people(db)} WHERE login=$1", [login])

  defp known(_, _, _), do: nil

  defp matches?(password, nil) do
    Password.hash(password)
    false
  end

  defp matches?(password, hash), do: Password.matches?(password, hash)

  # The same row again, now under the lock that a block takes too.
  defp admit(%{"id" => id, "client_id" => client, "password_hash" => hash} = row, address) do
    result =
      DB.transaction(fn db, settings ->
        schema = DB.clients_schema!(db)

        found =
          DB.one(
            db,
            """
            SELECT p.id FROM #{schema}.people p JOIN #{schema}.clients c ON c.id=p.client_id
            WHERE p.id=$1 AND p.password_hash=$2 AND p.active=1 AND c.active=1
            """,
            [id, hash]
          )

        if settings["phase"] != "active" or found == nil, do: DB.reject(db, :credentials)
        sid = Password.token()
        now = System.system_time(:second)
        DB.run(db, "DELETE FROM #{schema}.sessions WHERE expires <= $1", [now])

        DB.run(
          db,
          "INSERT INTO #{schema}.sessions (digest,person_id,expires) VALUES ($1,$2,$3)",
          [
            Password.digest(sid),
            id,
            now + @session
          ]
        )

        DB.run(
          db,
          """
          DELETE FROM #{schema}.sessions WHERE person_id=$1 AND id NOT IN
            (SELECT id FROM #{schema}.sessions WHERE person_id=$1 ORDER BY id DESC LIMIT #{@sessions})
          """,
          [id]
        )

        ClientJournal.add(db, "login", %{actor: id, client: client, note: address})
        sid
      end)

    with {:error, _} <- result, do: refuse(row, address)
  end

  # Who does not exist is noted too, without what was typed: the journal shows that somebody
  # tries, and the answer takes as long.
  defp refuse(row, address), do: noted("login.refused", row, address, {:error, :credentials})

  @doc "Notes that the limits have refused a sign-in without a look at the password."
  def stopped(login, address) do
    {:ok, row} =
      DB.read(fn db, settings -> if Input.login?(login), do: known(db, settings, login) end)

    noted("login.stopped", row, address, :ok)
  end

  # A shared lock is enough: nothing here depends on what somebody else changes.
  defp noted(event, row, address, answer) do
    fields = %{actor: row["id"], client: row["client_id"], note: address}
    {:ok, _} = DB.read(fn db, _ -> ClientJournal.add(db, event, fields) end)
    answer
  end

  def logout(sid) do
    {:ok, _} =
      DB.transaction(fn db, _ ->
        if user = current(db, sid) do
          sql = "DELETE FROM #{DB.clients_schema!(db)}.sessions WHERE digest=$1"
          DB.run(db, sql, [Password.digest(sid)])
          ClientJournal.add(db, "logout", %{actor: user["id"], client: user["client_id"]})
          Rooms.recheck()
        end
      end)

    :ok
  end

  @doc "The person of a live session, in the form of `Accounts.current/2`."
  def current(db, sid) when is_binary(sid) do
    schema = DB.clients_schema!(db)

    DB.one(
      db,
      """
      SELECT p.id,p.login,p.name,'client' AS role,c.id AS client_id,c.name AS client,c.office_id
      FROM #{schema}.sessions s JOIN #{schema}.people p ON p.id=s.person_id
      JOIN #{schema}.clients c ON c.id=p.client_id
      WHERE s.digest=$1 AND s.expires > $2 AND p.active=1 AND c.active=1
        AND p.password_hash IS NOT NULL
      """,
      [Password.digest(sid), System.system_time(:second)]
    )
  end

  def current(_, _), do: nil

  @doc "The office of an active person, whether signed in or not."
  def active_office(db, id) do
    schema = DB.clients_schema!(db)

    row =
      DB.one(
        db,
        """
        SELECT c.office_id FROM #{schema}.people p JOIN #{schema}.clients c ON c.id=p.client_id
        WHERE p.id=$1 AND p.active=1 AND c.active=1 AND p.password_hash IS NOT NULL
        """,
        [id]
      )

    row["office_id"]
  end

  @doc "Whether a number is that of a person from outside, by the number alone."
  def outside?(id) when is_integer(id), do: id >= @first

  def outside?(id) when is_binary(id) do
    case Integer.parse(id) do
      {number, ""} -> outside?(number)
      _ -> false
    end
  end

  ## Lists

  @doc "All clients with their people, for the owner."
  def list(db) do
    schema = DB.clients_schema!(db)

    people =
      db
      |> DB.rows("""
      SELECT id,client_id,name,job_title,login,active,password_hash IS NOT NULL AS ready
      FROM #{schema}.people ORDER BY name,id
      """)
      |> Enum.group_by(& &1["client_id"], fn p ->
        %{
          id: p["id"],
          name: p["name"],
          job: p["job_title"],
          login: p["login"],
          active: p["active"] == 1,
          ready: p["ready"]
        }
      end)

    for c <-
          DB.rows(db, """
          SELECT c.*,o.name AS office FROM #{schema}.clients c JOIN offices o ON o.id=c.office_id
          ORDER BY c.name,c.id
          """) do
      %{
        id: c["id"],
        name: c["name"],
        office_id: c["office_id"],
        office: c["office"],
        active: c["active"] == 1,
        quota: c["quota"],
        stored: c["stored"],
        people: people[c["id"]] || []
      }
    end
  end

  @doc """
  The people of all clients of the office of an employee, by their accounts: the `name`, `job`
  and `client`, and whether they can sign in now. Nobody from outside learns of anybody.
  """
  def outsiders(session) do
    answer =
      DB.read(fn db, _ ->
        with {:ok, %{external: false, workspace_id: w}} <- Drive.current_principal(db, session) do
          for client <- list(db),
              Drive.workspace(db, client.office_id) == w,
              p <- client.people,
              into: %{},
              do:
                {to_string(p.id),
                 %{
                   account: to_string(p.id),
                   name: p.name,
                   job: p.job,
                   client: client.name,
                   active: client.active and p.active and p.ready
                 }}
        else
          _ -> %{}
        end
      end)

    case answer do
      {:ok, people} -> people
      _ -> %{}
    end
  end

  ## Changes by the owner

  @doc """
  An operation of the owner, in a `DB.transaction/1`: `{:saved, path, id}`, or a refusal
  that rolls back. The paths are those of the forms, `Office.save/3` has the same kind.
  """
  def save(db, %{"role" => "owner", "id" => 1}, path, params), do: change(db, path, params)
  def save(db, _, _, _), do: DB.reject(db, :forbidden)

  defp change(db, ["clients"], p) do
    name = Input.field(db, p, "name")
    office = Input.reference(db, "offices", p["office_id"]) || DB.reject(db)
    schema = DB.clients_schema!(db)
    unique!(db, office, name, 0)

    %{"id" => id} =
      DB.one(
        db,
        "INSERT INTO #{schema}.clients (office_id,name,quota) VALUES ($1,$2,$3) RETURNING id",
        [office, name, @quota]
      )

    record(db, "client.create", id, nil)
  end

  defp change(db, ["clients", raw], p) do
    %{"id" => id, "office_id" => office} = client!(db, raw)
    name = Input.field(db, p, "name")
    unique!(db, office, name, id)
    1 = DB.run(db, "UPDATE #{clients(db)} SET name=$1 WHERE id=$2", [name, id])
    record(db, "client.update", id, nil)
  end

  defp change(db, ["clients", raw, "quota"], %{"gigabytes" => given}) do
    id = client!(db, raw)["id"]
    size = Input.id(db, given)
    if size > 100_000, do: DB.reject(db)
    sql = "UPDATE #{clients(db)} SET quota=$1 WHERE id=$2"
    1 = DB.run(db, sql, [size * 1_073_741_824, id])
    record(db, "client.quota", id, nil)
  end

  defp change(db, ["clients", raw, "status"], p) do
    id = client!(db, raw)["id"]
    active = active!(db, p)
    # It ends the work of all of them at once. The page asks first, and so does this.
    if active == 0 and p["agree"] != "1", do: DB.reject(db, :consent)
    1 = DB.run(db, "UPDATE #{clients(db)} SET active=$1 WHERE id=$2", [active, id])
    schema = DB.clients_schema!(db)

    DB.run(
      db,
      """
      DELETE FROM #{schema}.sessions WHERE person_id IN
        (SELECT id FROM #{schema}.people WHERE client_id=$1)
      """,
      [id]
    )

    record(db, if(active == 1, do: "client.enable", else: "client.block"), id, nil)
  end

  defp change(db, ["clients", raw, "people"], p) do
    client = client!(db, raw)["id"]
    {name, job, login} = card!(db, p, 0)
    hash = Password.hash(Input.password(db, p))

    %{"id" => id} =
      DB.one(
        db,
        """
        INSERT INTO #{people(db)} (client_id,name,job_title,login,password_hash)
        VALUES ($1,$2,$3,$4,$5) RETURNING id
        """,
        [client, name, job, login, hash]
      )

    record(db, "person.create", client, id)
  end

  defp change(db, ["people", raw], p) do
    %{"id" => id, "client_id" => client} = person!(db, raw)
    {name, job, login} = card!(db, p, id)
    sql = "UPDATE #{people(db)} SET name=$1,job_title=$2,login=$3 WHERE id=$4"
    1 = DB.run(db, sql, [name, job, login, id])
    record(db, "person.update", client, id)
  end

  defp change(db, ["people", raw, "password"], p) do
    %{"id" => id, "client_id" => client, "login" => login} = person!(db, raw)
    hash = Password.hash(Input.password(db, p))
    1 = DB.run(db, "UPDATE #{people(db)} SET password_hash=$1 WHERE id=$2", [hash, id])
    sign_out(db, id)
    # Whoever guesses must not keep out a person who has just got a new one.
    Attempts.forget(login)
    record(db, "person.password", client, id)
  end

  defp change(db, ["people", raw, "status"], p) do
    %{"id" => id, "client_id" => client} = row = person!(db, raw)
    active = active!(db, p)
    if active == 1 and row["password_hash"] == nil, do: DB.reject(db, :reset)
    1 = DB.run(db, "UPDATE #{people(db)} SET active=$1 WHERE id=$2", [active, id])
    sign_out(db, id)
    record(db, if(active == 1, do: "person.enable", else: "person.block"), client, id)
  end

  defp change(db, ["people", raw, "revoke"], p), do: ClientFolders.revoke(db, raw, p["node"])

  defp change(db, ["folders", root, "transfer"], p),
    do: ClientFolders.transfer(db, root, p["to"], p["agree"] == "1")

  defp change(db, _, _), do: DB.reject(db, :missing)

  defp card!(db, p, id) do
    login = Input.login(db, p)

    if DB.one(db, "SELECT id FROM #{people(db)} WHERE login=$1 AND id<>$2", [login, id]),
      do: DB.reject(db, :login_taken)

    {Input.field(db, p, "name"), Input.field(db, p, "job_title", false), login}
  end

  defp unique!(db, office, name, id) do
    sql = "SELECT id FROM #{clients(db)} WHERE office_id=$1 AND name=$2 AND id<>$3"
    if DB.one(db, sql, [office, name, id]), do: DB.reject(db, :name_taken)
  end

  defp active!(_, %{"active" => active}) when active in ["0", "1"], do: String.to_integer(active)
  defp active!(db, _), do: DB.reject(db)

  def client!(db, raw) do
    DB.one(db, "SELECT * FROM #{clients(db)} WHERE id=$1", [Input.id(db, raw)]) ||
      DB.reject(db, :missing)
  end

  def person!(db, raw) do
    DB.one(db, "SELECT * FROM #{people(db)} WHERE id=$1", [Input.id(db, raw)]) ||
      DB.reject(db, :missing)
  end

  defp sign_out(db, id),
    do: DB.run(db, "DELETE FROM #{DB.clients_schema!(db)}.sessions WHERE person_id=$1", [id])

  defp record(db, event, client, person) do
    ClientJournal.add(db, event, %{actor: 1, client: client, person: person})
    if String.ends_with?(event, [".block", ".password"]), do: Rooms.recheck()
    {:saved, "/clients/#{client}", person || client}
  end

  @doc "Whether the company has any client. Without one nobody reads a word about clients."
  def any?(db),
    do: PerimetrBase.Gate.drive?() and DB.one(db, "SELECT 1 FROM #{clients(db)} LIMIT 1") != nil

  @doc "Whether clients still belong to an office, which has to stay then."
  def in_office?(db, id) do
    PerimetrBase.Gate.drive?() and
      DB.one(db, "SELECT 1 FROM #{clients(db)} WHERE office_id=$1 LIMIT 1", [id]) != nil
  end

  defp clients(db), do: DB.clients_schema!(db) <> ".clients"
  defp people(db), do: DB.clients_schema!(db) <> ".people"
end
