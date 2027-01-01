defmodule PerimetrBase.Accounts do
  @moduledoc false
  alias PerimetrBase.{Computers, DB, Gate, Input, Password, Storage}
  alias PerimetrCloud.Office.Rooms

  def current(_conn, nil), do: nil

  def current(conn, sid) do
    DB.one(
      conn,
      """
      SELECT u.id, u.login, u.name, u.role FROM sessions s JOIN users u ON s.user_id = u.id
      WHERE s.digest = $1 AND s.expires > $2 AND u.active = 1 AND u.password_hash IS NOT NULL
      """,
      [Password.digest(sid), System.system_time(:second)]
    )
  end

  def unlock(conn, phase, params) do
    path = Gate.code_path()
    digest = Storage.decode(params["code"])
    expected = Storage.code_digest(path)

    unless digest && expected && Plug.Crypto.secure_compare(digest, expected) &&
             is_nil(DB.one(conn, "SELECT digest FROM used_codes WHERE digest = $1", [digest])) do
      DB.reject(conn, :credentials)
    end

    password = Input.password(conn, params)
    1 = DB.run(conn, "UPDATE settings SET phase = 'active' WHERE phase = $1", [phase])
    DB.run(conn, "INSERT INTO used_codes (digest) VALUES ($1)", [digest])

    case phase do
      "setup" ->
        org = Input.field(conn, params, "organization")
        name = Input.field(conn, params, "name")
        login = Input.login(conn, params)
        DB.run(conn, "UPDATE settings SET organization = $1 WHERE id = 1", [org])

        DB.run(
          conn,
          """
          INSERT INTO users (id, name, login, role, active, password_hash)
          VALUES (1,$1,$2,'owner',1,$3)
          """,
          [name, login, Password.hash(password)]
        )

      "recover" ->
        change_hash(conn, 1, password)
        DB.run(conn, "DELETE FROM sessions")
    end

    DB.audit(conn, 1, "owner." <> phase, 1)
    {:unlocked, path, digest}
  end

  # The active person with this login and password.
  def verify!(conn, params) do
    login = Input.login(conn, params)
    password = Input.password(conn, params)
    row = DB.one(conn, "SELECT * FROM users WHERE active = 1 AND login = $1", [login])

    if is_nil(row) do
      Password.hash(password)
      DB.reject(conn, :credentials)
    end

    unless Password.matches?(password, row["password_hash"]), do: DB.reject(conn, :credentials)
    row
  end

  def login(conn, params) do
    row = verify!(conn, params)
    sid = Password.token()
    now = System.system_time(:second)
    DB.run(conn, "DELETE FROM sessions WHERE expires <= $1", [now])

    DB.run(conn, "INSERT INTO sessions (digest,user_id,expires) VALUES ($1,$2,$3)", [
      Password.digest(sid),
      row["id"],
      now + 28_800
    ])

    DB.audit(conn, row["id"], "login")
    {:login, sid}
  end

  def logout(conn, user, sid) do
    DB.run(conn, "DELETE FROM sessions WHERE digest = $1", [Password.digest(sid)])
    DB.audit(conn, user["id"], "logout")
    Rooms.recheck()
    :logout
  end

  def personal(conn, user, params) do
    current = Input.password(conn, params, "current_password")
    id = user["id"]
    unless Password.matches?(current, hash(conn, id)), do: DB.reject(conn, :credentials)
    change_hash(conn, id, Input.password(conn, params))
    DB.audit(conn, id, "password.change", id)
    :logout
  end

  def change_hash(conn, id, password) do
    if Password.matches?(password, hash(conn, id)), do: DB.reject(conn)

    1 =
      DB.run(conn, "UPDATE users SET password_hash = $1 WHERE id = $2", [
        Password.hash(password),
        id
      ])

    PerimetrBase.Drive.password_reset!(conn, id)
    Computers.revoke_all(conn, id)
    revoke(conn, id)
  end

  defp hash(conn, id),
    do: DB.one(conn, "SELECT password_hash FROM users WHERE id = $1", [id])["password_hash"]

  def revoke(conn, id) do
    DB.run(conn, "DELETE FROM sessions WHERE user_id = $1", [id])
    Rooms.recheck()
  end
end
