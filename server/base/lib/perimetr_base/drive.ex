defmodule PerimetrBase.Drive do
  @moduledoc false
  @behaviour PerimetrDrive.Base
  alias PerimetrBase.{Accounts, ClientFolders, Clients, Computers, DB, Gate, Password, Repo}
  alias PerimetrCloud.Office.Rooms
  alias PerimetrDrive.{Base, Input, Postgres}

  @impl true
  def interface, do: "perimetr.base.drive/0.2.0-qa.1"
  def handle, do: handle(Repo, __MODULE__)

  # Every handle of the Drive is made here, so that each write knows the free space and what
  # holds for people from outside.
  def handle(repo, base) do
    %{
      PerimetrDrive.new(repo, base)
      | space: &PerimetrBase.DriveSpace.enough?/1,
        outside: PerimetrBase.ClientRules
    }
  end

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
        w = workspace(org, office)
        ClientFolders.remember!(db, w, to_string(id))
        :ok = Postgres.revoke_member!(query(db), w, to_string(id))
      end

      Rooms.recheck()
    end
  end

  # The employee works in this office, again or for the first time.
  def welcome!(db, id) do
    if office = effective_office_id(db, id),
      do: ClientFolders.forget!(db, workspace(db, office), to_string(id))
  end

  def password_reset!(db, id) do
    if Gate.drive?(), do: Postgres.revoke_devices!(query(db), DB.schema!(db), to_string(id))
  end

  def workspace(org, id) when is_binary(org), do: org <> "_" <> to_string(id)
  def workspace(db, id), do: workspace(DB.schema!(db), id)

  # The native session never leaves the server. Bind the chosen office for
  # all calls while building one page, including any separate metadata reads.
  # A computer of the desktop program is {:app, token}, see Computers. A person of a client,
  # who comes from outside, is {:ext, sid}, see Clients.
  def context(key), do: DB.read(&context!(&1, &2, key))

  # Browser pages send a signed-out visitor to sign-in instead of a dead-end 403.
  def web_context(sid) do
    DB.read(fn db, settings ->
      user = if settings["phase"] == "active", do: signed(db, :web, sid)

      if user == nil,
        do: DB.reject(db, :anonymous),
        else: context!(db, settings, {:web, sid}, user)
    end)
  end

  defp context!(db, settings, key) do
    {kind, sid} = if is_tuple(key), do: key, else: {:web, key}
    user = if settings["phase"] == "active", do: signed(db, kind, sid)
    context!(db, settings, {kind, sid}, user)
  end

  defp context!(db, settings, {:ext, sid}, user) do
    if user == nil, do: DB.reject(db, :forbidden)
    w = workspace(db, user["office_id"])

    %{
      session: "ext:#{w}:#{sid}",
      user: user,
      organization: settings["organization"],
      workspace: w,
      external: true
    }
  end

  defp context!(db, settings, {kind, sid}, user) do
    with %{"role" => "employee", "id" => id} <- user,
         %{"office_id" => office, "name" => name} <- office(db, id) do
      if kind == :app, do: :ok = Computers.touch(db, sid)
      w = workspace(DB.schema!(db), office)

      %{
        session: "#{kind}:#{w}:#{sid}",
        user: user,
        organization: settings["organization"],
        office: name,
        workspace: w,
        external: false
      }
    else
      _ -> DB.reject(db, :forbidden)
    end
  end

  defp signed(db, :web, sid), do: Accounts.current(db, sid)
  defp signed(db, :app, token), do: Computers.current(db, token)
  defp signed(db, :ext, sid), do: if(Gate.drive?(), do: Clients.current(db, sid))

  # Everything a computer finds at the top: own folders under their names, shared
  # ones with the name of the owner. The label is also the first part of the path,
  # so it does not depend on what other people share later.
  def entrance(token) do
    DB.read(fn db, settings ->
      ctx = context!(db, settings, {:app, token})
      me = to_string(ctx.user["id"])
      # Computers belong to employees only, see context!/4.
      p = %{workspace_id: ctx.workspace, account_id: me, external: false}
      found = Postgres.roots(query(db), p)
      owners = found |> Enum.map(& &1.owner_id) |> Enum.uniq()

      people =
        db
        |> DB.rows("SELECT id::text AS id,name FROM users WHERE id::text=ANY($1::text[])", [
          owners
        ])
        |> Map.new(&{&1["id"], &1["name"]})

      {own, shared} = Enum.split_with(found, &(&1.owner_id == me))
      {ctx, labels(own, shared, people)}
    end)
  end

  defp labels(own, shared, people) do
    own = Enum.map(own, &Map.put(&1, :label, &1.name))
    shared = Enum.map(shared, &Map.put(&1, :label, label(&1, people[&1.owner_id], nil)))
    count = Enum.frequencies_by(own ++ shared, &Input.key(&1.label))

    shared =
      Enum.map(shared, fn root ->
        if count[Input.key(root.label)] == 1,
          do: root,
          else: %{root | label: label(root, people[root.owner_id], binary_part(root.id, 0, 8))}
      end)

    own ++ shared
  end

  defp label(root, owner, id) do
    owner = Input.person(owner || "")
    owner = if owner == "", do: root.owner_id, else: owner
    suffix = " (" <> Enum.join([owner | List.wrap(id)], " ") <> ")"
    Input.clip(root.name, 255 - byte_size(suffix)) <> suffix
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

  @doc """
  The person of a session in the form that the queries of the Drive take, for the modules
  that ask them directly.
  """
  def person(query, token) do
    case Base.person(__MODULE__, Repo, token) do
      {:ok, p} -> {:ok, Base.hosted(__MODULE__, Repo, Postgres, query, p)}
      :error -> {:error, :denied}
    end
  end

  @doc """
  The same person under the lock of the workspace. Who it is must not change during the wait.
  All else is asked again: whose folders are open to somebody from outside may have changed,
  and a right in another folder must not disturb this work.
  """
  def locked_person(query, token) do
    with {:ok, %{workspace_id: w, account_id: id, external: external}} <- person(query, token),
         :ok <- Postgres.lock(query, w),
         {:ok, %{workspace_id: ^w, account_id: ^id, external: ^external} = p} <-
           person(query, token),
         do: {:ok, p},
         else: (_ -> {:error, :denied})
  end

  @impl true
  def current_principal(db, token) do
    if allowed?(db), do: resolve(db, token), else: {:error, :denied}
  end

  @doc """
  What stands for the name of a person where others from outside may read it: in the name of a
  copy and in an open document. A file can be opened to a client later, so a copy never has
  the real name. The history has it, for employees.
  """
  def role(external),
    do: PerimetrBase.I18n.t(if(external, do: "docs.client", else: "role.employee"), %{})

  defp resolve(db, <<kind::binary-size(3), ":", value::binary>>) when kind in ["web", "app"] do
    with [w, sid] <- String.split(value, ":", parts: 2),
         %{"role" => "employee", "id" => id} <- signed(db, String.to_existing_atom(kind), sid),
         %{"office_id" => office} <- office(db, id),
         ^w <- workspace(DB.schema!(db), office) do
      {:ok, w |> principal(id, false) |> Map.put(:display_name, role(false))}
    else
      _ -> {:error, :denied}
    end
  end

  defp resolve(db, "ext:" <> value) do
    with [w, sid] <- String.split(value, ":", parts: 2),
         %{"id" => id, "office_id" => office} <- signed(db, :ext, sid),
         ^w <- workspace(db, office) do
      {:ok, w |> principal(id, true) |> Map.put(:display_name, role(true))}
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
      {:ok, w |> principal(id, false) |> Map.put(:dav_root, root)}
    else
      _ -> {:error, :denied}
    end
  end

  defp resolve(_, _), do: {:error, :denied}

  # Who is from outside is decided by where the account lives, see Clients. Nothing that
  # somebody sends takes part in it.
  defp principal(w, id, external),
    do: %{
      active: true,
      member: true,
      external: external,
      workspace_id: w,
      account_id: to_string(id)
    }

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
         true <- Regex.match?(~r/\A[1-9][0-9]{0,17}\z/, id),
         external = Clients.outside?(id),
         true <- if(external, do: client?(db, w, id), else: employee?(db, w, id)) do
      {:ok, principal(w, id, external)}
    else
      _ -> {:error, :denied}
    end
  end

  defp client?(db, w, id) do
    office = Clients.active_office(db, String.to_integer(id))
    office != nil and workspace(db, office) == w
  end

  defp employee?(db, w, id) do
    sql = eligible_accounts(db) <> " AND u.id::text=$1"
    DB.one(db, sql, [id, DB.schema!(db), w]) != nil
  end

  @doc "Everybody who works in the office of a workspace and may have folders there."
  def employees(db, workspace) do
    sql = eligible_accounts(db) <> " AND $1::text='' ORDER BY u.name,u.id"
    DB.rows(db, sql, ["", DB.schema!(db), workspace])
  end

  @doc "The folders from the top one down to the folder `id`, each with its number and name."
  def trail(session, id, below \\ [])
  def trail(_, nil, below), do: {:ok, below}

  def trail(session, id, below) do
    with {:ok, {node, _}} <- PerimetrDrive.rights(handle(), session, id),
         do: trail(session, node.parent_id, [Map.take(node, [:id, :name]) | below])
  end

  def recipients(session) do
    DB.read(fn db, _ ->
      # Nobody from outside learns who works here.
      with {:ok, %{external: false} = p} <- current_principal(db, session) do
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
