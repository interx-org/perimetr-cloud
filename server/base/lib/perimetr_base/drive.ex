defmodule PerimetrBase.Drive do
  @moduledoc false
  @behaviour PerimetrDrive.Base
  alias PerimetrBase.{Accounts, DB, Gate, Password, Repo}
  alias PerimetrDrive.Postgres

  @impl true
  def interface, do: "perimetr.base.drive/0.1.0-qa.1"
  def handle, do: PerimetrDrive.new(Repo, __MODULE__)

  # Sticky opt-in on a brand new Base schema. Both sides must agree on
  # every restart. Never infer disabled mode from a database error.
  def open!(db, fresh, enabled, restore) do
    marker = DB.one(db, "SELECT id FROM audit WHERE event='drive.qa.initialized'")

    case {fresh, enabled, marker} do
      {_, false, nil} ->
        :ok

      {true, true, nil} ->
        :ok = Postgres.attach!(query(db), DB.schema!(db), true)
        DB.audit(db, nil, "drive.qa.initialized")

      {false, true, %{"id" => _}} ->
        org = DB.schema!(db)
        :ok = Postgres.attach!(query(db), org, false)
        if restore, do: Postgres.recover!(query(db), org)

      _ ->
        raise "Drive QA enrollment mismatch"
    end
  end

  defp query(db), do: fn sql, args -> db.query!(sql, args, log: false) end

  def remove!(db, id, offices) do
    if Gate.drive?() and offices != [] do
      org = DB.schema!(db)

      for office <- offices do
        :ok = Postgres.revoke_member!(query(db), workspace(org, office), to_string(id))
      end
    end
  end

  def password_reset!(db, id) do
    if Gate.drive?(), do: Postgres.revoke_devices!(query(db), DB.schema!(db), to_string(id))
  end

  defp workspace(org, id), do: org <> "_" <> to_string(id)

  # The native session never leaves the server. Bind the chosen office for
  # all calls while building one page, including any separate metadata reads.
  def context(sid) do
    DB.read(fn db, settings ->
      with "active" <- settings["phase"],
           %{"role" => "employee", "id" => id} = user <- Accounts.current(db, sid),
           %{"office_id" => office, "name" => name} <- office(db, id) do
        w = workspace(DB.schema!(db), office)

        %{
          session: "web:" <> w <> ":" <> sid,
          user: user,
          organization: settings["organization"],
          office: name,
          workspace: w
        }
      else
        _ -> DB.reject(db, :forbidden)
      end
    end)
  end

  def effective_office_id(db, id) do
    if Gate.drive?(), do: office(db, id)["office_id"]
  end

  # Pick one membership per employee before filtering by the requested workspace.
  defp effective_offices(db) do
    schema = DB.structure_schema!(db)

    """
    SELECT DISTINCT ON (m.user_id) m.user_id,m.office_id
    FROM memberships m LEFT JOIN #{schema}.staff s ON s.user_id=m.user_id
    ORDER BY m.user_id,(m.office_id=s.primary_office_id) DESC NULLS LAST,m.office_id
    """
  end

  defp office(db, id) do
    DB.one(
      db,
      """
      SELECT m.office_id,o.name FROM (#{effective_offices(db)}) m JOIN offices o ON o.id=m.office_id
      WHERE m.user_id=$1
      """,
      [id]
    )
  end

  defp allowed?(db) do
    db == Repo and Gate.drive?() and db.in_transaction?() and
      DB.queue_settings!(db, "SHARE") == :ok and
      DB.one(db, "SELECT phase FROM settings WHERE id=1 FOR SHARE") == %{"phase" => "active"}
  end

  @impl true
  def current_principal(db, token) do
    if allowed?(db), do: resolve(db, token), else: {:error, :denied}
  end

  defp resolve(db, "web:" <> value) do
    with [w, sid] <- String.split(value, ":", parts: 2),
         %{"role" => "employee", "id" => id} = user <- Accounts.current(db, sid),
         %{"office_id" => office} <- office(db, id),
         ^w <- workspace(DB.schema!(db), office) do
      {:ok, Map.put(principal(w, to_string(id)), :display_name, user["name"])}
    else
      _ -> {:error, :denied}
    end
  end

  defp resolve(db, "dav:" <> <<root::binary-size(32), ":", secret::binary-size(43)>>) do
    with %{"id" => id, "workspace_id" => w} <-
           DB.one(
             db,
             """
             SELECT u.id,d.workspace_id FROM perimetr_drive.devices d
             JOIN users u ON u.id::text=d.account_id
             WHERE d.digest=$1 AND d.root_id=$2 AND u.active=1 AND u.role='employee'
               AND u.password_hash IS NOT NULL
             """,
             [Password.digest(secret), root]
           ),
         %{"office_id" => office} <- office(db, id),
         ^w <- workspace(DB.schema!(db), office) do
      {:ok, Map.put(principal(w, to_string(id)), :dav_root, root)}
    else
      _ -> {:error, :denied}
    end
  end

  defp resolve(_, _), do: {:error, :denied}

  defp principal(w, id), do: %{active: true, member: true, workspace_id: w, account_id: id}

  defp eligible_accounts(db) do
    """
    SELECT u.id,u.name FROM users u JOIN (#{effective_offices(db)}) m ON u.id=m.user_id
    WHERE u.active=1 AND u.password_hash IS NOT NULL AND u.role='employee'
      AND ($2::text || '_' || m.office_id::text)=$3
    """
  end

  @impl true
  def active_account(db, w, id) do
    with true <- allowed?(db),
         true <- Regex.match?(~r/\A[1-9][0-9]{0,18}\z/, id),
         %{"id" => _} <-
           DB.one(db, eligible_accounts(db) <> " AND u.id::text=$1", [id, DB.schema!(db), w]) do
      {:ok, principal(w, id)}
    else
      _ -> {:error, :denied}
    end
  end

  def recipients(session) do
    DB.read(fn db, _ ->
      with {:ok, p} <- current_principal(db, session) do
        DB.rows(
          db,
          eligible_accounts(db) <> " AND u.id::text<>$1 ORDER BY u.name,u.id",
          [p.account_id, DB.schema!(db), p.workspace_id]
        )
      else
        _ -> DB.reject(db, :forbidden)
      end
    end)
  end
end
