defmodule PerimetrDrive.Postgres do
  @moduledoc false
  alias PerimetrDrive.Input
  # Ecto SQL and its PostgreSQL driver are supplied only by the parent.
  @compile {:no_warn_undefined, Ecto.Adapters.SQL}

  def transaction(repo, fun) do
    if repo.in_transaction?() do
      {:error, :unavailable}
    else
      case repo.transaction(fn ->
             query = fn sql, params -> Ecto.Adapters.SQL.query!(repo, sql, params, log: false) end
             query.("SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])

             case fun.(query) do
               {:error, reason} -> repo.rollback({:drive, reason})
               result -> result
             end
           end) do
        {:ok, result} -> result
        {:error, {:drive, reason}} -> {:error, reason}
        {:error, _} -> {:error, :unavailable}
      end
    end
  end

  # ACL changes, creates, appends and restores take this transaction-scoped
  # lock alone before consulting the tree. Operations that only read share it:
  # they wait for a change and a change waits for them, but not for each other.
  # A hash collision only adds contention. Identity and rights are read in
  # fresh statements.
  def lock(query, workspace), do: lock(query, workspace, "pg_advisory_xact_lock")
  def lock_shared(query, workspace), do: lock(query, workspace, "pg_advisory_xact_lock_shared")

  defp lock(query, workspace, function) do
    %{rows: [[1]]} =
      query.(
        """
        SELECT 1 FROM pg_catalog.#{function}(
          pg_catalog.hashtextextended($1::text, 73041861::bigint))
        """,
        [workspace]
      )

    :ok
  end

  @authorized """
  SELECT n.id, n.root_id, n.parent_id, n.name, n.head, n.link_type, n.link_id,
         CASE WHEN r.owner_id = $2 THEN 'owner' ELSE g.access_level END
  FROM perimetr_drive.nodes AS n
  JOIN perimetr_drive.nodes AS r
    ON r.workspace_id = n.workspace_id AND r.id = n.root_id AND r.parent_id IS NULL
  LEFT JOIN perimetr_drive.grants AS g
    ON g.workspace_id = n.workspace_id AND g.root_id = n.root_id AND g.account_id = $2
  WHERE n.workspace_id = $1 AND (r.owner_id = $2 OR g.access_level IN ('read', 'write'))
  """
  @visible @authorized <> " AND NOT n.removed AND NOT r.removed"
  @trash @authorized <>
           """
             AND n.removed AND n.removed_by=n.id AND (r.owner_id=$2 OR g.access_level='write')
             AND ((n.parent_id IS NULL AND r.owner_id=$2) OR (NOT r.removed AND EXISTS
               (SELECT 1 FROM perimetr_drive.nodes parent WHERE parent.workspace_id=$1
                AND parent.id=n.parent_id AND NOT parent.removed)))
           """
  @ordered " ORDER BY n.id LIMIT 50"

  def node(query, p, id) do
    case query.(@visible <> " AND n.id = $3", [p.workspace_id, p.account_id, id]).rows do
      [row] -> decode(row)
      [] -> nil
    end
  end

  # Every root this account may see, one more than the most that a list shows.
  def roots(query, p) do
    query.(
      """
      SELECT n.id,n.name,n.owner_id,floor(extract(epoch FROM n.modified))::bigint
      FROM perimetr_drive.nodes n LEFT JOIN perimetr_drive.grants g
        ON g.workspace_id=n.workspace_id AND g.root_id=n.id AND g.account_id=$2
      WHERE n.workspace_id=$1 AND n.parent_id IS NULL AND NOT n.removed
        AND (n.owner_id=$2 OR g.access_level IN ('read','write'))
      ORDER BY n.id LIMIT 2001
      """,
      [p.workspace_id, p.account_id]
    ).rows
    |> Enum.map(fn [id, name, owner, modified] ->
      %{id: id, name: name, owner_id: owner, modified: modified}
    end)
  end

  def child(query, p, parent, name) do
    sql = @visible <> " AND n.parent_id=$3 AND n.name_key=$4"

    case query.(sql, [p.workspace_id, p.account_id, parent, Input.key(name)]).rows do
      [row] -> elem(decode(row), 0)
      [] -> nil
    end
  end

  # Entries of a folder, counted up to a limit. Those in the recycle bin do not count.
  def count(q, p, folder, limit) do
    %{rows: [[count]]} =
      q.(
        """
        SELECT count(*) FROM (SELECT 1 FROM perimetr_drive.nodes
          WHERE workspace_id=$1 AND parent_id=$2 AND NOT removed LIMIT $3) entries
        """,
        [p.workspace_id, folder, limit]
      )

    count
  end

  def metadata(query, p, [parent | _] = nodes) do
    inherited = covering(query, p, parent) != nil

    query.(
      """
      SELECT n.id, coalesce(v.size,0),
             floor(extract(epoch FROM n.modified))::bigint, l.node_id IS NOT NULL
      FROM perimetr_drive.nodes n LEFT JOIN perimetr_drive.versions v
        ON (v.workspace_id,v.file_id,v.version)=(n.workspace_id,n.id,n.head)
      LEFT JOIN perimetr_drive.locks l ON l.workspace_id=n.workspace_id AND l.node_id=n.id
        AND l.expires>clock_timestamp()
      WHERE n.workspace_id=$1 AND n.id=ANY($2::text[]) AND NOT n.removed
      """,
      [p.workspace_id, Enum.map(nodes, & &1.id)]
    ).rows
    |> Map.new(fn [id, size, modified, direct] ->
      {id, %{size: size, modified: modified, locked: inherited or direct}}
    end)
  end

  def date(q, p, n, seconds) do
    %{num_rows: 1} =
      q.(
        """
        UPDATE perimetr_drive.nodes SET modified=to_timestamp($3::bigint)
        WHERE workspace_id=$1 AND id=$2 AND NOT removed
        """,
        [p.workspace_id, n.id, seconds]
      )

    :ok
  end

  def move(q, p, n) do
    %{num_rows: 1} =
      q.(
        """
        UPDATE perimetr_drive.nodes SET parent_id=$3,name=$4,name_key=$5,modified=clock_timestamp()
        WHERE workspace_id=$1 AND id=$2 AND NOT removed
        """,
        [p.workspace_id, n.id, n.parent_id, n.name, Input.key(n.name)]
      )

    :ok
  end

  def remove(q, p, n) do
    q.(
      """
        WITH RECURSIVE tree(id) AS (
          SELECT id FROM perimetr_drive.nodes WHERE workspace_id=$1 AND id=$2 AND NOT removed
          UNION ALL
          SELECT c.id FROM perimetr_drive.nodes c JOIN tree ON c.parent_id=tree.id
            WHERE c.workspace_id=$1 AND NOT c.removed
        )
        UPDATE perimetr_drive.nodes SET removed=true,removed_by=$2
          WHERE workspace_id=$1 AND id IN (SELECT id FROM tree)
      """,
      [p.workspace_id, n.id]
    )

    if match?(%{parent_id: nil}, n) do
      for table <- ["grants", "devices"] do
        q.("DELETE FROM perimetr_drive.#{table} WHERE workspace_id=$1 AND root_id=$2", [
          p.workspace_id,
          n.id
        ])
      end
    end

    unlock(q, p, n)
  end

  def bin(q, p, cursor) do
    q.(@trash <> " AND n.id > $3" <> @ordered, [p.workspace_id, p.account_id, cursor]).rows
    |> Enum.map(&elem(decode(&1), 0))
  end

  def deleted(q, p, id) do
    case q.(@trash <> " AND n.id=$3", [p.workspace_id, p.account_id, id]).rows do
      [] -> nil
      [row] -> elem(decode(row), 0)
    end
  end

  def undelete(q, p, n) do
    collision =
      q.(
        """
           SELECT 1 FROM perimetr_drive.nodes WHERE workspace_id=$1 AND NOT removed
             AND name_key=$2 AND (parent_id=$3 OR ($3 IS NULL AND parent_id IS NULL AND owner_id=$4))
           LIMIT 1
        """,
        [p.workspace_id, Input.key(n.name), n.parent_id, p.account_id]
      ).rows

    if collision == [] do
      %{num_rows: count} =
        q.(
          """
            UPDATE perimetr_drive.nodes SET removed=false, removed_by=NULL
            WHERE workspace_id=$1 AND removed AND removed_by=$2
          """,
          [p.workspace_id, n.id]
        )

      true = count > 0
      :ok
    else
      {:error, :already_exists}
    end
  end

  # Exclusive locks cover a file or a complete subtree. Walk only ancestors
  # for ordinary writes. A subtree move or new collection lock also checks
  # for existing locks below it.
  def covering(q, p, n) do
    case q.(
           """
           WITH RECURSIVE path(id,parent_id) AS (
             SELECT id,parent_id FROM perimetr_drive.nodes WHERE workspace_id=$1 AND id=$2
             UNION ALL
             SELECT a.id,a.parent_id FROM perimetr_drive.nodes a JOIN path ON a.id=path.parent_id
             WHERE a.workspace_id=$1
           )
           SELECT l.node_id,l.account_id,l.token FROM path JOIN perimetr_drive.locks l
             ON l.workspace_id=$1 AND l.node_id=path.id WHERE l.expires>clock_timestamp()
           """,
           [p.workspace_id, n.id]
         ).rows do
      [] -> nil
      [[id, owner, token]] -> {id, owner, token}
    end
  end

  def locked_below?(q, p, n) do
    q.(
      """
      WITH RECURSIVE parents(id) AS (
        SELECT c.parent_id FROM perimetr_drive.locks l JOIN perimetr_drive.nodes c
          ON c.workspace_id=l.workspace_id AND c.id=l.node_id
          WHERE l.workspace_id=$1 AND l.expires>clock_timestamp()
        UNION
        SELECT c.parent_id FROM perimetr_drive.nodes c JOIN parents ON c.id=parents.id
          WHERE c.workspace_id=$1
      )
      SELECT 1 FROM parents WHERE id=$2 LIMIT 1
      """,
      [p.workspace_id, n.id]
    ).rows != []
  end

  def lease(q, p, n, token) do
    %{num_rows: 1} =
      q.(
        """
        INSERT INTO perimetr_drive.locks(workspace_id,node_id,account_id,token,expires)
        VALUES($1,$2,$3,$4,clock_timestamp()+interval '300 seconds')
        ON CONFLICT(workspace_id,node_id) DO UPDATE SET
          account_id=EXCLUDED.account_id,token=EXCLUDED.token,expires=EXCLUDED.expires
        """,
        [p.workspace_id, n.id, p.account_id, token]
      )

    :ok
  end

  def unlock(q, p, n) do
    q.("DELETE FROM perimetr_drive.locks WHERE workspace_id=$1 AND node_id=$2", [
      p.workspace_id,
      n.id
    ])

    :ok
  end

  def page(query, p, scope, cursor) do
    {filter, params} =
      case scope do
        {:children, nil} ->
          {" AND n.parent_id IS NULL", []}

        {:children, id} ->
          {" AND n.parent_id = $4", [id]}

        {:link, link} ->
          {" AND n.link_type = $4 AND n.link_id = $5", [link.type, link.id]}

        {:search, key} ->
          {" AND (strpos(n.name_key, $4) > 0 OR strpos(n.content_key, $4) > 0)", [key]}
      end

    sql = @visible <> " AND n.id > $3" <> filter <> @ordered

    query.(sql, [p.workspace_id, p.account_id, cursor | params]).rows
    |> Enum.map(fn row -> elem(decode(row), 0) end)
  end

  defp decode([id, root, parent, name, head, type, ref, level]) do
    access =
      case level do
        "owner" -> :owner
        "write" -> :write
        "read" -> :read
      end

    {%{
       id: id,
       root_id: root,
       parent_id: parent,
       name: name,
       version: head,
       kind: if(is_nil(head), do: :folder, else: :file),
       link: if(type, do: %{type: type, id: ref})
     }, access}
  end

  def insert(query, p, n, bytes) do
    owner = if is_nil(n.parent_id), do: p.account_id

    result =
      query.(
        """
        INSERT INTO perimetr_drive.nodes
          (workspace_id,id,root_id,parent_id,owner_id,name,name_key,content_key,head,link_type,link_id)
        VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11)
        ON CONFLICT DO NOTHING
        """,
        [
          p.workspace_id,
          n.id,
          n.root_id,
          n.parent_id,
          owner,
          n.name,
          Input.key(n.name),
          Input.content_key(bytes),
          n.version,
          n.link && n.link.type,
          n.link && n.link.id
        ]
      )

    case result.num_rows do
      0 -> :duplicate
      1 when is_nil(bytes) -> :ok
      1 -> add_version(query, p, n.id, 1, bytes)
    end
  end

  def append(query, p, n, bytes) do
    result =
      query.(
        """
        UPDATE perimetr_drive.nodes SET head = head + 1, modified = clock_timestamp(), content_key = $4
        WHERE workspace_id = $1 AND id = $2 AND head = $3
        """,
        [p.workspace_id, n.id, n.version, Input.content_key(bytes)]
      )

    case result.num_rows do
      0 -> :stale
      1 -> add_version(query, p, n.id, n.version + 1, bytes)
    end
  end

  defp add_version(q, p, id, v, {:blob, upload, size}) do
    %{num_rows: 1} =
      q.(
        """
          INSERT INTO perimetr_drive.versions(workspace_id,file_id,version,upload_id,object_size)
          VALUES ($1,$2,$3,$4,$5)
        """,
        [p.workspace_id, id, v, upload, size]
      )

    :ok
  end

  defp add_version(query, p, id, version, bytes) do
    %{num_rows: 1} =
      query.(
        """
        INSERT INTO perimetr_drive.versions (workspace_id,file_id,version,payload)
        VALUES ($1,$2,$3,$4)
        """,
        [p.workspace_id, id, version, bytes]
      )

    :ok
  end

  def fetch(query, p, n, v) do
    result =
      query.(
        """
        SELECT payload,upload_id,size FROM perimetr_drive.versions
        WHERE workspace_id = $1 AND file_id = $2 AND version = $3
        """,
        [p.workspace_id, n.id, v]
      )

    case result.rows do
      [[nil, id, size]] -> {:blob, id, size}
      [[bytes, nil, _]] -> bytes
      [] -> nil
    end
  end

  def size(q, p, n, v) do
    case q.(
           "SELECT size FROM perimetr_drive.versions WHERE workspace_id=$1 AND file_id=$2 AND version=$3",
           [p.workspace_id, n.id, v]
         ).rows do
      [[size]] -> size
      [] -> nil
    end
  end

  def block(q, p, id, start) do
    %{rows: [[payload]]} =
      q.(
        """
          SELECT payload FROM perimetr_drive.chunks WHERE workspace_id=$1 AND upload_id=$2 AND start_byte=$3
        """,
        [p.workspace_id, id, start]
      )

    payload
  end

  def cleanup(q, p) do
    q.(
      """
        DELETE FROM perimetr_drive.uploads WHERE workspace_id=$1 AND NOT published
          AND id IN (SELECT id FROM perimetr_drive.uploads WHERE workspace_id=$1 AND NOT published
            AND expires <= clock_timestamp() ORDER BY expires LIMIT 8)
      """,
      [p.workspace_id]
    )

    :ok
  end

  def start_upload(q, p, u) do
    %{num_rows: 1} =
      q.(
        """
          INSERT INTO perimetr_drive.uploads(workspace_id,id,account_id,scope,target,total,anchor)
          VALUES ($1,$2,$3,$4,$5,$6,$7)
        """,
        [p.workspace_id, u.id, p.account_id, u.scope, u.target, u.total, u.anchor]
      )

    :ok
  end

  def staging(q, p, scope, key) do
    {filter, value} =
      case key do
        {:id, id} -> {"u.id=$4", id}
        {:target, target} -> {"u.target=$4", target}
      end

    case q.(
           """
             SELECT u.id,u.target,u.total,u.received,u.anchor,
               (SELECT digest FROM perimetr_drive.chunks c
                WHERE c.workspace_id=$1 AND c.upload_id=u.id ORDER BY start_byte DESC LIMIT 1)
             FROM perimetr_drive.uploads u WHERE u.workspace_id=$1 AND u.account_id=$2
               AND u.scope IS NOT DISTINCT FROM $3::text AND NOT published AND #{filter}
               AND expires > clock_timestamp() ORDER BY expires DESC LIMIT 1
           """,
           [p.workspace_id, p.account_id, scope, value]
         ).rows do
      [] ->
        nil

      [[id, target, total, offset, anchor, digest]] ->
        %{
          id: id,
          scope: scope,
          anchor: anchor,
          target: target,
          total: total,
          offset: offset,
          digest: digest || ""
        }
    end
  end

  def stage(q, p, u, bytes, digest) do
    %{num_rows: 1} =
      q.(
        """
          INSERT INTO perimetr_drive.chunks(workspace_id,upload_id,start_byte,payload,digest)
          VALUES ($1,$2,$3,$4,$5)
        """,
        [p.workspace_id, u.id, u.offset, bytes, digest]
      )

    %{num_rows: 1} =
      q.(
        """
          UPDATE perimetr_drive.uploads SET received=$4, expires=clock_timestamp()+interval '24 hours'
            WHERE workspace_id=$1 AND id=$2 AND received=$3 AND NOT published
        """,
        [p.workspace_id, u.id, u.offset, u.offset + byte_size(bytes)]
      )

    :ok
  end

  def discard(q, p, u) do
    %{num_rows: 1} =
      q.(
        """
          DELETE FROM perimetr_drive.uploads
          WHERE workspace_id=$1 AND account_id=$2 AND scope IS NOT DISTINCT FROM $3::text
            AND id=$4 AND anchor=$5 AND target=$6 AND NOT published
        """,
        [p.workspace_id, p.account_id, u.scope, u.id, u.anchor, u.target]
      )

    :ok
  end

  def seal(q, p, u) do
    sql =
      if u.offset <= 1_048_576,
        do: "DELETE FROM perimetr_drive.uploads",
        else: "UPDATE perimetr_drive.uploads SET published=true"

    %{num_rows: 1} =
      q.(sql <> " WHERE workspace_id=$1 AND id=$2 AND NOT published", [p.workspace_id, u.id])

    :ok
  end

  def versions(query, p, n, cursor) do
    query.(
      """
      SELECT version, size FROM perimetr_drive.versions
      WHERE workspace_id = $1 AND file_id = $2 AND version > $3
      ORDER BY version LIMIT 50
      """,
      [p.workspace_id, n.id, cursor]
    ).rows
    |> Enum.map(fn [v, size] -> %{version: v, size: size} end)
  end

  def share(query, p, root, target, {:grant, role}) do
    if role == :read, do: clear_locks(query, [p.workspace_id, root, target])

    %{num_rows: 1} =
      query.(
        """
        INSERT INTO perimetr_drive.grants (workspace_id,root_id,account_id,access_level)
        VALUES ($1,$2,$3,$4)
        ON CONFLICT (workspace_id,root_id,account_id)
        DO UPDATE SET access_level = EXCLUDED.access_level
        """,
        [p.workspace_id, root, target, Atom.to_string(role)]
      )

    :ok
  end

  def share(query, p, root, target, :revoke) do
    qargs = [p.workspace_id, root, target]

    query.(
      "DELETE FROM perimetr_drive.devices WHERE workspace_id=$1 AND root_id=$2 AND account_id=$3",
      qargs
    )

    clear_locks(query, qargs)

    query.(
      """
      DELETE FROM perimetr_drive.grants WHERE workspace_id = $1 AND root_id = $2 AND account_id = $3
      """,
      [p.workspace_id, root, target]
    )

    :ok
  end

  defp clear_locks(query, qargs) do
    query.(
      """
      DELETE FROM perimetr_drive.locks l USING perimetr_drive.nodes n
        WHERE l.workspace_id=$1 AND n.workspace_id=$1 AND l.node_id=n.id AND n.root_id=$2 AND l.account_id=$3
      """,
      qargs
    )
  end

  def device(q, p, root, action) do
    params = [p.workspace_id, root, p.account_id]
    clear_locks(q, params)

    q.(
      "DELETE FROM perimetr_drive.devices WHERE workspace_id=$1 AND root_id=$2 AND account_id=$3",
      params
    )

    if action != :disconnect do
      %{num_rows: 1} =
        q.(
          """
          INSERT INTO perimetr_drive.devices(workspace_id,root_id,account_id,digest)
            VALUES ($1,$2,$3,$4)
          """,
          params ++ [action]
        )
    end

    :ok
  end

  # Trusted Base lifecycle only. The caller holds its settings row FOR
  # UPDATE, excluding all adapter lookups (FOR SHARE) until commit.
  def attach!(q, org, fresh) do
    if fresh do
      %{num_rows: 1} =
        q.("INSERT INTO perimetr_drive.installations(organization,fixture) VALUES ($1,1)", [org])
    end

    %{rows: [[1]]} =
      q.("SELECT fixture FROM perimetr_drive.installations WHERE organization=$1", [org])

    q.(
      """
      SELECT n.removed_by,n.modified,v.size,g.access_level,l.expires,d.digest,u.received,c.digest
      FROM perimetr_drive.nodes n, perimetr_drive.versions v, perimetr_drive.grants g,
           perimetr_drive.locks l, perimetr_drive.devices d, perimetr_drive.uploads u, perimetr_drive.chunks c WHERE false
      """,
      []
    )

    :ok
  end

  def revoke_member!(q, w, account) do
    q.(
      """
      DELETE FROM perimetr_drive.grants g
      WHERE g.workspace_id=$1 AND (g.account_id=$2 OR g.root_id IN
        (SELECT id FROM perimetr_drive.nodes WHERE workspace_id=$1 AND owner_id=$2))
      """,
      [w, account]
    )

    q.(
      """
      DELETE FROM perimetr_drive.devices
      WHERE workspace_id=$1 AND (account_id=$2 OR root_id IN
        (SELECT id FROM perimetr_drive.nodes WHERE workspace_id=$1 AND owner_id=$2))
      """,
      [w, account]
    )

    q.(
      """
      DELETE FROM perimetr_drive.locks l WHERE l.workspace_id=$1 AND (l.account_id=$2 OR
        l.node_id IN (SELECT n.id FROM perimetr_drive.nodes n JOIN perimetr_drive.nodes r
          ON n.workspace_id=r.workspace_id AND n.root_id=r.id WHERE n.workspace_id=$1 AND r.owner_id=$2))
      """,
      [w, account]
    )

    :ok
  end

  # Organization names can contain underscores. Only a canonical office ID may follow.
  @office_scope "starts_with(workspace_id,$1) AND substr(workspace_id,length($1)+1) ~ '^[1-9][0-9]*$'"

  def revoke_devices!(q, org, account) do
    for table <- ["devices", "locks"] do
      q.("DELETE FROM perimetr_drive.#{table} WHERE #{@office_scope} AND account_id=$2", [
        org <> "_",
        account
      ])
    end

    :ok
  end

  def recover!(q, org) do
    for table <- ["grants", "devices", "locks"] do
      q.("DELETE FROM perimetr_drive.#{table} WHERE #{@office_scope}", [org <> "_"])
    end

    :ok
  end
end
