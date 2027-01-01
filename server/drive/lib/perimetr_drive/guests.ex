defmodule PerimetrDrive.Guests do
  @moduledoc """
  The rights of people from outside: the clients of the company, not its employees.

  An employee has a whole top folder or nothing of it, see `PerimetrDrive.Postgres`.
  A person from outside gets single subfolders and files inside. All rules are here:

  * A right counts for its node and for everything below it, now and later. The strongest
    of several counts. There are no prohibitions.
  * It belongs to the node, so it goes along with a move and a new name. What follows
    from the folders above is never stored: the place of a node decides about it.
  * It counts only while the node is not in the bin, where all goes that is inside of a
    removed folder, and while the owner of the top folder
    is an active employee, one of the `hosts` of `PerimetrDrive.Base.hosted/5`.
  * A folder above something open can be passed: `path` instead of a right. It shows its
    name, and of its content only what is open or leads there.

  Whether a person is from outside is not asked here. A row says nothing about that.

  The rows live in a schema of their own that the parent creates from `ddl/0`, because the
  application may not change the schema of the Drive. So there is no foreign key. None
  is missing: a node is never deleted, it only goes to the bin.

  An edit that met another one is kept as a copy beside the file, also with the right on the
  file only. Such a copy is noted here: one person has only some of them beside one file, and
  in a folder where the person may not write it takes no place of the employees.

  A restored copy has the rights of its time. What was taken back since is open again until
  the owner of the top folder takes it back once more. The owner of the product decided so.
  """
  @schema "perimetr_drive_guests"
  @rights "#{@schema}.rights"
  @copies "#{@schema}.copies"
  @nodes "perimetr_drive.nodes"

  def schema, do: @schema

  def ddl do
    """
    CREATE TABLE #{@schema}.installation (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      schema_digest TEXT NOT NULL
    );
    CREATE TABLE #{@rights} (
      workspace_id TEXT COLLATE "C" NOT NULL,
      account_id TEXT COLLATE "C" NOT NULL,
      node_id TEXT COLLATE "C" NOT NULL CHECK (node_id ~ '^[0-9a-f]{32}$'),
      access_level TEXT NOT NULL CHECK (access_level IN ('read', 'write')),
      PRIMARY KEY (workspace_id, account_id, node_id)
    );
    CREATE INDEX rights_by_node ON #{@rights} (workspace_id, node_id);
    CREATE TABLE #{@copies} (
      workspace_id TEXT COLLATE "C" NOT NULL,
      node_id TEXT COLLATE "C" NOT NULL CHECK (node_id ~ '^[0-9a-f]{32}$'),
      file_id TEXT COLLATE "C" NOT NULL CHECK (file_id ~ '^[0-9a-f]{32}$'),
      account_id TEXT COLLATE "C" NOT NULL,
      hidden_in TEXT COLLATE "C",
      PRIMARY KEY (workspace_id, node_id)
    );
    CREATE INDEX copies_by_file ON #{@copies} (workspace_id, file_id, account_id)
    """
  end

  ## What a person sees

  # Every query of a person starts with these rows. $1 is the workspace, $2 the account.
  defp granted(hosts) do
    """
    granted AS MATERIALIZED (
      SELECT n.id, n.parent_id, g.access_level = 'write' AS write
      FROM #{@rights} g
      JOIN #{@nodes} n ON n.workspace_id = g.workspace_id AND n.id = g.node_id
      JOIN #{@nodes} r ON r.workspace_id = n.workspace_id AND r.id = n.root_id
      WHERE g.workspace_id = $1 AND g.account_id = $2
        AND NOT n.removed AND r.owner_id = ANY(#{hosts}::text[])
    )
    """
  end

  # One place: a node, or what lies directly in a folder, or the top folders with nil. So it
  # is enough to go up from there once, and a folder that is only passed is never searched
  # for what is hidden in it.
  defp place({:node, id}), do: {id, "n.id = $4", []}
  defp place({:child, id, key}), do: {id, "n.parent_id = $4 AND n.name_key = $5", [key]}

  defp place({:children, nil, after_id}),
    do: {nil, "n.parent_id IS NULL AND n.id > $5", [after_id]}

  defp place({:children, id, after_id}), do: {id, "n.parent_id = $4 AND n.id > $5", [after_id]}

  @doc "The visible nodes of one place, in the columns of `PerimetrDrive.Postgres`."
  def near(query, p, place, limit \\ 50) do
    {at, filter, params} = place(place)

    sql = """
    WITH RECURSIVE #{granted("$3")},
    way(id, parent_id) AS (
      SELECT id, parent_id FROM granted
      UNION
      SELECT a.id, a.parent_id FROM way
      JOIN #{@nodes} a ON a.workspace_id = $1 AND a.id = way.parent_id
    ),
    up(id, parent_id) AS (
      SELECT id, parent_id FROM #{@nodes} WHERE workspace_id = $1 AND id = $4::text
      UNION ALL
      SELECT a.id, a.parent_id FROM up
      JOIN #{@nodes} a ON a.workspace_id = $1 AND a.id = up.parent_id
    ),
    inherited AS (SELECT bool_or(g.write) AS write FROM up JOIN granted g ON g.id = up.id)
    SELECT n.id, n.root_id, n.parent_id, n.name, n.head, NULL, NULL,
      CASE WHEN i.write OR g.write THEN 'write'
           WHEN NOT i.write OR NOT g.write THEN 'read' ELSE 'path' END
    FROM #{@nodes} n CROSS JOIN inherited i LEFT JOIN granted g ON g.id = n.id
    WHERE n.workspace_id = $1 AND NOT n.removed AND #{filter}
      AND (i.write IS NOT NULL OR n.id IN (SELECT id FROM way))
    ORDER BY n.id LIMIT #{limit}
    """

    query.(sql, [p.workspace_id, p.account_id, p.hosts, at | params]).rows
  end

  @doc """
  A query for all that is open to a person, for a search. A folder that is only passed is
  not among it. `hosts` is the parameter with the hosts of the person, a node is `n`.
  """
  def open(columns, join, hosts) do
    """
    WITH RECURSIVE #{granted(hosts)},
    open(id) AS (
      SELECT id FROM granted
      UNION
      SELECT c.id FROM open
      JOIN #{@nodes} c ON c.workspace_id = $1 AND c.parent_id = open.id AND NOT c.removed
    )
    SELECT #{columns}
    FROM open JOIN #{@nodes} n ON n.id = open.id
    #{join}
    WHERE n.workspace_id = $1
    """
  end

  @doc "The owners of the top folders in which the person has a right."
  def hosts(query, p) do
    query.(
      """
      SELECT DISTINCT r.owner_id FROM #{@rights} g
      JOIN #{@nodes} n ON n.workspace_id = g.workspace_id AND n.id = g.node_id
      JOIN #{@nodes} r ON r.workspace_id = n.workspace_id AND r.id = n.root_id
      WHERE g.workspace_id = $1 AND g.account_id = $2 ORDER BY 1
      """,
      [p.workspace_id, p.account_id]
    ).rows
    |> Enum.map(&hd/1)
  end

  ## Giving and taking

  def given?(query, p, node, account) do
    query.(
      "SELECT 1 FROM #{@rights} WHERE workspace_id = $1 AND account_id = $2 AND node_id = $3",
      [p.workspace_id, account, node.id]
    ).rows != []
  end

  def put(query, p, node, account, {:grant, role}) do
    %{num_rows: 1} =
      query.(
        """
        INSERT INTO #{@rights} (workspace_id, account_id, node_id, access_level)
        VALUES ($1, $2, $3, $4) ON CONFLICT (workspace_id, account_id, node_id)
        DO UPDATE SET access_level = EXCLUDED.access_level
        """,
        [p.workspace_id, account, node.id, Atom.to_string(role)]
      )

    :ok
  end

  def put(query, p, node, account, :revoke) do
    query.(
      "DELETE FROM #{@rights} WHERE workspace_id = $1 AND account_id = $2 AND node_id = $3",
      [p.workspace_id, account, node.id]
    )

    :ok
  end

  ## Copies beside a file

  @doc """
  How many copies of the person beside a file, or with nil beside all files, are not in the
  bin, counted up to a limit.
  """
  def kept(query, p, file, limit) do
    %{rows: [[count]]} =
      query.(
        """
        SELECT count(*) FROM (SELECT 1 FROM #{@copies} c
          JOIN #{@nodes} n ON n.workspace_id = c.workspace_id AND n.id = c.node_id
          WHERE c.workspace_id = $1 AND ($2::text IS NULL OR c.file_id = $2)
            AND c.account_id = $3 AND NOT n.removed
          LIMIT $4) kept
        """,
        [p.workspace_id, file, p.account_id, limit]
      )

    count
  end

  @doc "Notes a new copy, and the folder if the person may not write in it."
  def keep(query, p, file, copy, folder) do
    %{num_rows: 1} =
      query.(
        "INSERT INTO #{@copies} VALUES ($1, $2, $3, $4, $5)",
        [p.workspace_id, copy.id, file, p.account_id, folder]
      )

    :ok
  end

  @doc "Whether a node is a hidden copy that still lies where it was put, also in the bin."
  def hidden?(query, p, node) do
    sql = "SELECT 1 FROM #{@nodes} n WHERE n.workspace_id = $1 AND n.id = $2 AND #{hidden()}"
    query.(sql, [p.workspace_id, node.id]).rows != []
  end

  @doc "The same as a condition on the node `n`."
  def hidden do
    """
    EXISTS (SELECT 1 FROM #{@copies} c WHERE c.workspace_id = n.workspace_id
      AND c.node_id = n.id AND c.hidden_in = n.parent_id)
    """
  end

  ## For the owner of the top folder

  @doc "All rights inside of one top folder, also on what is in the bin."
  def inside(query, p, root), do: given(query, "n.root_id = $2", [p.workspace_id, root])

  @doc "The rights of an account in the top folders of the caller, also in the bin."
  def openings(query, p, account),
    do:
      given(query, "g.account_id = $2 AND r.owner_id = $3", [
        p.workspace_id,
        account,
        p.account_id
      ])

  @doc "The rights of an account in all top folders of the workspace, for the owner of Base."
  def everywhere(query, workspace, account),
    do: given(query, "g.account_id = $2", [workspace, account])

  # `line` and `path` are the numbers and the names from the top folder down to the node.
  # `batch` is the node that somebody threw away, which took this one along, or nil.
  defp given(query, filter, params) do
    query.(
      """
      SELECT g.account_id, g.access_level, n.id, n.root_id, n.parent_id, n.name, n.head,
        n.removed_by, up.line, up.path, r.owner_id
      FROM #{@rights} g
      JOIN #{@nodes} n ON n.workspace_id = g.workspace_id AND n.id = g.node_id
      JOIN #{@nodes} r ON r.workspace_id = n.workspace_id AND r.id = n.root_id
      CROSS JOIN LATERAL (
        WITH RECURSIVE up(parent_id, line, path) AS (
          SELECT n.parent_id, ARRAY[n.id], ARRAY[n.name]
          UNION ALL
          SELECT a.parent_id, a.id || up.line, a.name || up.path FROM up
          JOIN #{@nodes} a ON a.workspace_id = $1 AND a.id = up.parent_id
        )
        SELECT line, path FROM up WHERE parent_id IS NULL) up
      WHERE g.workspace_id = $1 AND #{filter}
      ORDER BY up.path, n.id, g.account_id
      """,
      params
    ).rows
    |> Enum.map(fn [account, level, id, root, parent, name, head, batch, line, path, owner] ->
      %{
        account_id: account,
        level: level(level),
        id: id,
        root_id: root,
        parent_id: parent,
        name: name,
        version: head,
        kind: if(head, do: :file, else: :folder),
        batch: batch,
        line: line,
        path: path,
        owner_id: owner
      }
    end)
  end

  @doc """
  The rights that touch a node, of all `inside` of its top folder: of itself and the folders
  `:above` it, whose numbers are in `above`, and of what lies `:below`. Of a node in the
  bin these are the ones that will count once it is back: what was thrown away before it
  stays in the bin then.
  """
  def touching(inside, node, above) do
    for right <- inside, where = where(right, node, above), do: Map.put(right, :where, where)
  end

  defp where(right, node, above) do
    cond do
      right.id == node.id or right.id in above -> :above
      node.id in right.line and right.batch == node[:batch] -> :below
      true -> nil
    end
  end

  @doc "The folders of a line, from the top down, whose names the account does not see now."
  def unseen(inside, account, line) do
    mine = for %{account_id: ^account, batch: nil} = right <- inside, do: right

    # An open folder shows all in it, and everything open the folders above it.
    if Enum.any?(mine, fn right -> Enum.any?(line, &(&1.id == right.id)) end),
      do: [],
      else: Enum.reject(line, fn folder -> Enum.any?(mine, &(folder.id in &1.line)) end)
  end

  defp level("read"), do: :read
  defp level("write"), do: :write
end
