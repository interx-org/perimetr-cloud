defmodule PerimetrBase.ClientFolders do
  @moduledoc false
  # The folders of the employees as the owner of Base sees them. The owner has no account in
  # the Drive and opens nothing there. They see what is open to a client and can take it
  # back, and they give the top folder of somebody who has left to a colleague.
  #
  # Every function runs in a transaction of Base. A change holds the settings lock alone,
  # which every operation of the Drive shares, so none of them sees a half of it.
  alias PerimetrBase.{ClientJournal, Clients, DB, Drive, Input}
  alias PerimetrCloud.Office.Rooms
  alias PerimetrDrive.{Guests, Postgres}

  ## What is open

  @doc """
  All rights of one person: the `path` from the top folder down, the `level`, whose folder
  it is, and `removed` for what lies in the bin and is open to nobody until it comes back.
  """
  def opened(db, person) do
    %{"client_id" => client} = Clients.person!(db, to_string(person))
    %{"office_id" => office} = Clients.client!(db, to_string(client))
    rights = Guests.everywhere(query(db), Drive.workspace(db, office), to_string(person))
    owners = owners(db, Drive.workspace(db, office), Enum.map(rights, & &1.owner_id))

    for right <- rights do
      right
      |> Map.take([:id, :kind, :level, :path])
      |> Map.merge(%{owner: owners[right.owner_id], removed: right.batch != nil})
    end
  end

  defp owners(db, workspace, ids) do
    sql =
      "SELECT id,name,password_hash IS NULL AS locked FROM users WHERE id::text=ANY($1::text[])"

    for %{"id" => id} = u <- DB.rows(db, sql, [Enum.uniq(ids)]), into: %{} do
      active = works?(db, workspace, to_string(id))
      {to_string(id), %{id: id, name: u["name"], active: active, locked: u["locked"]}}
    end
  end

  defp works?(db, workspace, id),
    do: match?({:ok, %{external: false}}, Drive.active_account(db, workspace, id))

  @doc """
  Takes one right back, wherever it is and whether its owner still works here or not. If it is
  gone already, by a second press or with the file, that is no failure.
  """
  def revoke(db, raw, node) do
    %{"id" => id, "client_id" => client} = Clients.person!(db, raw)
    %{"office_id" => office} = Clients.client!(db, to_string(client))
    p = %{workspace_id: Drive.workspace(db, office)}
    account = to_string(id)
    node = %{id: if(is_binary(node), do: node, else: "")}

    if Guests.given?(query(db), p, node, account),
      do: revoke!(db, p, node, id, client),
      else: {:saved, "/clients/#{client}", id, "right_gone"}
  end

  defp revoke!(db, p, node, id, client) do
    :ok = Guests.put(query(db), p, node, to_string(id), :revoke)

    ClientJournal.add(db, "revoke", %{
      actor: 1,
      client: client,
      person: id,
      workspace: p.workspace_id,
      node: node.id,
      name: name(db, p.workspace_id, node.id)
    })

    Rooms.recheck()
    {:saved, "/clients/#{client}", id}
  end

  defp name(db, workspace, id) do
    sql = "SELECT name FROM perimetr_drive.nodes WHERE workspace_id=$1 AND id=$2"
    DB.one(db, sql, [workspace, id])["name"]
  end

  ## Folders of somebody who has left

  @doc """
  The top folders whose owner does not work in their office any more: `clients` says how
  many of their people wait there, `heirs` who may get the folder. An owner who is `locked`
  has no password since a copy was restored: they may well work here.
  """
  def stranded(db) do
    sql = "SELECT id,name,password_hash IS NULL AS locked FROM users WHERE id::text=$1"

    for %{"id" => office, "name" => name} <- DB.rows(db, "SELECT id,name FROM offices"),
        w = Drive.workspace(db, office),
        heirs = heirs(db, w),
        root <- roots(db, w),
        not Enum.any?(heirs, &(to_string(&1.id) == root["owner_id"])) do
      owner = DB.one(db, sql, [root["owner_id"]])

      %{
        id: root["id"],
        name: root["name"],
        removed: root["removed"],
        office: name,
        owner: %{id: owner["id"], name: owner["name"], locked: owner["locked"]},
        clients: root["clients"],
        heirs: heirs
      }
    end
  end

  defp roots(db, workspace) do
    DB.rows(
      db,
      """
      SELECT r.id,r.name,r.owner_id,r.removed,
        (SELECT count(DISTINCT g.account_id) FROM #{Guests.schema()}.rights g
         JOIN perimetr_drive.nodes n ON n.workspace_id=g.workspace_id AND n.id=g.node_id
         WHERE g.workspace_id=r.workspace_id AND n.root_id=r.id) AS clients
      FROM perimetr_drive.nodes r WHERE r.workspace_id=$1 AND r.parent_id IS NULL
      ORDER BY r.name,r.id
      """,
      [workspace]
    )
  end

  defp heirs(db, workspace) do
    for %{"id" => id, "name" => name} <- Drive.employees(db, workspace), do: %{id: id, name: name}
  end

  @doc """
  Gives a top folder to another employee of its office. The rights of the clients belong to
  the nodes and were only asleep. What the colleagues had when the folder was closed comes
  back, unless they have left since. The page asks for a word of `consent`, and so does this.
  """
  def transfer(db, root, to, consent) do
    sql = "SELECT * FROM perimetr_drive.nodes WHERE id=$1 AND parent_id IS NULL"
    folder = if is_binary(root), do: DB.one(db, sql, [root])
    w = folder["workspace_id"]
    unless folder && known?(db, w), do: DB.reject(db, :missing)
    unless consent, do: DB.reject(db, :consent)
    heir = to_string(Input.id(db, to))

    cond do
      # A second press.
      folder["owner_id"] == heir and works?(db, w, heir) ->
        {:saved, "/clients/folders", String.to_integer(heir), "folder_given"}

      # Another window was faster, or the owner is back.
      works?(db, w, folder["owner_id"]) ->
        sql = "SELECT name FROM users WHERE id::text=$1"
        DB.reject(db, {:owner_active, DB.one(db, sql, [folder["owner_id"]])["name"]})

      works?(db, w, heir) ->
        give!(db, folder, heir)

      true ->
        DB.reject(db, :invalid)
    end
  end

  defp give!(db, %{"id" => root, "workspace_id" => w} = folder, heir) do
    kept =
      for %{"account_id" => account, "access_level" => level} <- kept(db, w, root),
          account != heir and works?(db, w, account),
          do: {account, level}

    :ok = Postgres.give!(query(db), w, root, heir, free_name(db, folder, heir), kept)
    DB.run(db, "DELETE FROM #{kept_table(db)} WHERE workspace_id=$1 AND root_id=$2", [w, root])

    ClientJournal.add(db, "folder.transfer", %{
      actor: 1,
      workspace: w,
      node: root,
      name: folder["name"],
      note: Enum.join([folder["owner_id"], heir], " > ")
    })

    Rooms.recheck()
    {:saved, "/clients/folders", String.to_integer(heir)}
  end

  # Another company in the same database is none of ours.
  defp known?(db, workspace) do
    sql = "SELECT id FROM offices"
    Enum.any?(DB.rows(db, sql), &(Drive.workspace(db, &1["id"]) == workspace))
  end

  # Clients see the name of a top folder, so it never tells whose it was.
  defp free_name(db, %{"workspace_id" => w, "name" => name}, heir) do
    taken =
      DB.rows(
        db,
        """
        SELECT name_key FROM perimetr_drive.nodes
        WHERE workspace_id=$1 AND owner_id=$2 AND parent_id IS NULL AND NOT removed
        """,
        [w, heir]
      )
      |> MapSet.new(& &1["name_key"])

    names =
      Stream.map(Stream.iterate(1, &(&1 + 1)), fn
        1 -> name
        n -> PerimetrDrive.Input.clip(name, 240) <> " (#{n})"
      end)

    Enum.find(names, &(PerimetrDrive.Input.key(&1) not in taken))
  end

  ## The shares of a closed folder

  @doc """
  Before the shares in the folders of an employee end, because they leave the office: notes
  them for whoever gets the folder. What was open to that employee is not noted any longer.
  """
  def remember!(db, workspace, account) do
    table = kept_table(db)

    DB.run(db, "DELETE FROM #{table} WHERE workspace_id=$1 AND account_id=$2", [
      workspace,
      account
    ])

    DB.run(
      db,
      """
      INSERT INTO #{table} SELECT g.workspace_id,g.root_id,g.account_id,g.access_level
      FROM perimetr_drive.grants g JOIN perimetr_drive.nodes r
        ON r.workspace_id=g.workspace_id AND r.id=g.root_id
      WHERE g.workspace_id=$1 AND r.owner_id=$2
      ON CONFLICT (workspace_id,root_id,account_id) DO UPDATE SET access_level=EXCLUDED.access_level
      """,
      [workspace, account]
    )
  end

  @doc "The employee is back and has the folder again. They share it anew, as always."
  def forget!(db, workspace, account) do
    DB.run(
      db,
      """
      DELETE FROM #{kept_table(db)} k USING perimetr_drive.nodes r
      WHERE k.workspace_id=$1 AND r.workspace_id=$1 AND r.id=k.root_id AND r.owner_id=$2
      """,
      [workspace, account]
    )
  end

  defp kept(db, workspace, root) do
    sql = "SELECT * FROM #{kept_table(db)} WHERE workspace_id=$1 AND root_id=$2"
    DB.rows(db, sql, [workspace, root])
  end

  defp kept_table(db), do: DB.clients_schema!(db) <> ".kept_grants"
  defp query(db), do: fn sql, args -> db.query!(sql, args, log: false) end
end
