defmodule PerimetrBase.Computers do
  @moduledoc false
  # Sign-ins of the desktop program: one row per computer, revoked one by one.
  # A row proves only who signed in. Every request asks again whether that person
  # is active, has an office and may see the folder, see Drive.current_principal.
  alias PerimetrBase.{Accounts, DB, Drive, Input, Password}
  alias PerimetrCloud.Office.Rooms

  # Unlike a browser session a computer stays signed in while it is used.
  @idle 30 * 86_400
  # How exactly the last use is known. More would write on every request.
  @step 300

  # The startup transaction holds the advisory lock and the core settings lock.
  # A lost table only asks for passwords again, so it needs no marker.
  def open!(db, fresh, restore, digest) do
    schema = DB.computers_schema!(db)
    core = String.replace_suffix(schema, "_computers", "")

    ddl = """
    CREATE TABLE #{schema}.installation (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      schema_digest TEXT NOT NULL
    );
    CREATE TABLE #{schema}.computers (
      id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      digest TEXT NOT NULL UNIQUE,
      user_id BIGINT NOT NULL REFERENCES #{core}.users(id) CHECK (user_id > 1),
      name TEXT NOT NULL,
      created BIGINT NOT NULL,
      used BIGINT NOT NULL
    );
    CREATE INDEX computers_by_user ON #{schema}.computers (user_id)
    """

    if DB.one(db, "SELECT 1 FROM pg_namespace WHERE nspname=$1", [schema]) do
      if fresh, do: fail!()
    else
      DB.run(db, "CREATE SCHEMA #{schema}")
      ddl |> String.split(";") |> Enum.each(&DB.run(db, &1))
      1 = DB.run(db, "INSERT INTO #{schema}.installation VALUES (1,$1)", [digest.(ddl, schema)])
    end

    with %{"id" => 1, "schema_digest" => stored} <-
           DB.one(db, "SELECT * FROM #{schema}.installation FOR UPDATE"),
         true <- stored == digest.(ddl, schema) do
      # A copy may be older than a sign-out. It never brings a computer back.
      if restore, do: DB.run(db, "DELETE FROM #{schema}.computers")
      :ok
    else
      _ -> fail!()
    end
  end

  defp fail!, do: raise("missing or invalid computers installation")

  def login(db, params) do
    name = name(db, params)
    user = Accounts.verify!(db, params)

    unless user["role"] == "employee" and Drive.effective_office_id(db, user["id"]),
      do: DB.reject(db, :no_drive)

    token = Password.token()
    now = now()
    table = table(db)
    DB.run(db, "DELETE FROM #{table} WHERE used <= $1", [now - @idle])

    %{"id" => id} =
      DB.one(
        db,
        """
        INSERT INTO #{table} (digest,user_id,name,created,used)
        VALUES ($1,$2,$3,$4,$4) RETURNING id
        """,
        [Password.digest(token), user["id"], name, now]
      )

    DB.audit(db, user["id"], "computer.login", id)
    %{token: token, account: to_string(user["id"]), name: user["name"]}
  end

  defp name(db, params) do
    raw = params["device"]
    unless is_binary(raw) and String.valid?(raw), do: DB.reject(db, :device)
    name = raw |> String.replace(~r/\p{C}/u, "") |> String.trim() |> String.slice(0, 100)
    if name == "", do: DB.reject(db, :device), else: name
  end

  # The person of a live sign-in, in the form of Accounts.current/2.
  def current(db, token) do
    DB.one(
      db,
      """
      SELECT u.id,u.login,u.name,u.role FROM #{table(db)} c JOIN users u ON u.id=c.user_id
      WHERE c.digest=$1 AND c.used > $2 AND u.active=1 AND u.password_hash IS NOT NULL
      """,
      [Password.digest(token), now() - @idle]
    )
  end

  # Call it in a transaction that takes no further locks.
  def touch(db, token) do
    now = now()

    DB.run(db, "UPDATE #{table(db)} SET used=$1 WHERE digest=$2 AND used <= $3", [
      now,
      Password.digest(token),
      now - @step
    ])

    :ok
  end

  def logout(db, user, token) do
    case DB.one(db, "DELETE FROM #{table(db)} WHERE digest=$1 RETURNING id", [
           Password.digest(token)
         ]) do
      %{"id" => id} -> DB.audit(db, user["id"], "computer.logout", id)
      nil -> DB.reject(db, :forbidden)
    end

    Rooms.recheck()
  end

  # The owner sees every computer, an employee only their own.
  def list(db, %{"role" => role, "id" => id}) do
    DB.rows(
      db,
      """
      SELECT c.id,c.name,c.created,c.used,u.name AS person
      FROM #{table(db)} c JOIN users u ON u.id=c.user_id
      WHERE ($1 OR c.user_id=$2) AND c.used > $3 ORDER BY u.name,u.id,c.used DESC,c.id
      """,
      [role == "owner", id, now() - @idle]
    )
  end

  def revoke!(db, %{"role" => role, "id" => user}, raw) do
    id = Input.id(db, raw)
    sql = "DELETE FROM #{table(db)} WHERE id=$1 AND ($2 OR user_id=$3)"
    if DB.run(db, sql, [id, role == "owner", user]) == 0, do: DB.reject(db, :missing)
    DB.audit(db, user, "computer.revoke", id)
    Rooms.recheck()
    {:saved, "/computers", id}
  end

  def revoke_all(db, user) do
    DB.run(db, "DELETE FROM #{table(db)} WHERE user_id=$1", [user])
    Rooms.recheck()
  end

  defp table(db), do: DB.computers_schema!(db) <> ".computers"
  defp now, do: System.system_time(:second)
end
