defmodule PerimetrBase.ClientJournal do
  @moduledoc false
  # What the clients do and what is done for them: who, when, with which file. Never a
  # password, what somebody typed instead of a login, or anything of a content.
  #
  # `actor` is who did it, `person` whom it was done to. The name of a file is the one it had
  # then. What repeats within half an hour is one line with a number, so an editor that saves
  # all the time or somebody who guesses passwords cannot fill the disk.
  alias PerimetrBase.DB

  @merged ~w(login.refused login.stopped edit open download)
  @span 1_800
  @keep 400 * 86_400
  @page 100

  def add(db, event, fields) do
    table = table(db)
    now = System.system_time(:second)
    known = Map.new(~w(actor person client workspace node name note)a, &{&1, fields[&1]})

    unless event in @merged and again(db, table, event, known, now) == 1 do
      1 =
        DB.run(
          db,
          """
          INSERT INTO #{table}
            (first,last,event,actor,person_id,client_id,workspace_id,node_id,name,note)
          VALUES ($1,$1,$2,$3,$4,$5,$6,$7,$8,$9)
          """,
          [now, event, known.actor, known.person, known.client] ++
            [known.workspace, known.node, known.name, known.note]
        )
    end

    :ok
  end

  defp again(db, table, event, known, now) do
    DB.run(
      db,
      """
      UPDATE #{table} SET last=$1, times=times+1, name=$5, note=$6 WHERE id=(
        SELECT id FROM #{table} WHERE event=$2 AND actor IS NOT DISTINCT FROM $3
          AND node_id IS NOT DISTINCT FROM $4 AND last > $7 ORDER BY id DESC LIMIT 1)
      """,
      [now, event, known.actor, known.node, known.name, known.note, now - @span]
    )
  end

  @doc """
  One page, the newest first: of everything, of a `:client`, or of what is older than the
  line with the time and number `:before`. The time is the one that is shown, when something
  has happened last. Names of people are those of now.
  """
  def page(db, filter \\ %{}) do
    schema = DB.clients_schema!(db)
    {last, id} = filter[:before] || {nil, nil}

    for row <-
          DB.rows(
            db,
            """
            SELECT j.*,c.name AS client,
              coalesce(u.name,a.name) AS actor_name,p.name AS person_name
            FROM #{schema}.journal j LEFT JOIN #{schema}.clients c ON c.id=j.client_id
            LEFT JOIN users u ON u.id=j.actor LEFT JOIN #{schema}.people a ON a.id=j.actor
            LEFT JOIN #{schema}.people p ON p.id=j.person_id
            WHERE ($1::bigint IS NULL OR j.client_id=$1)
              AND ($2::bigint IS NULL OR (j.last,j.id) < ($2,$3::bigint))
            ORDER BY j.last DESC,j.id DESC LIMIT #{@page}
            """,
            [filter[:client], last, id]
          ) do
      %{
        id: row["id"],
        event: row["event"],
        first: row["first"],
        last: row["last"],
        times: row["times"],
        client: row["client"],
        actor: %{id: row["actor"], name: row["actor_name"]},
        person: if(row["person_id"], do: %{id: row["person_id"], name: row["person_name"]}),
        node: row["node_id"],
        name: row["name"],
        note: row["note"]
      }
    end
  end

  @brought ~w(upload upload.version upload.copy edit edit.copy)

  @doc """
  What a client has done last to each of these files, whoever has changed them since: the
  `account`, when, and whether the file itself was `new`.
  """
  def latest(db, workspace, nodes) do
    sql = """
    SELECT DISTINCT ON (node_id) node_id,actor,last,event FROM #{table(db)}
    WHERE node_id=ANY($1::text[]) AND workspace_id=$2 AND event=ANY($3::text[])
    ORDER BY node_id,last DESC,id DESC
    """

    for row <- DB.rows(db, sql, [nodes, workspace, @brought]), into: %{} do
      new = row["event"] in ~w(upload upload.copy edit.copy)
      {row["node_id"], %{account: to_string(row["actor"]), time: row["last"], new: new}}
    end
  end

  def trim(db),
    do:
      DB.run(db, "DELETE FROM #{table(db)} WHERE last < $1", [System.system_time(:second) - @keep])

  defp table(db), do: DB.clients_schema!(db) <> ".journal"
end
