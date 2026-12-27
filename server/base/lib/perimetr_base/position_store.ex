defmodule PerimetrBase.PositionStore do
  @moduledoc false
  alias PerimetrBase.{CatalogStore, DB, Input, Position}

  # Called inside Storage.open!'s advisory lock and transaction. All subsequent
  # reads and writes run under the core settings lock.
  def open!(db, fresh, digest) do
    schema = DB.positions_schema!(db)
    core = String.replace_suffix(schema, "_positions", "")

    ddl = """
    CREATE TABLE #{schema}.installation (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      schema_digest TEXT NOT NULL
    );
    CREATE TABLE #{schema}.positions (
      id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY CHECK (id > 0),
      name TEXT NOT NULL UNIQUE,
      version BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
      metadata JSONB NOT NULL CHECK (jsonb_typeof(metadata) = 'object')
    );
    CREATE TABLE #{schema}.staff (
      user_id BIGINT PRIMARY KEY REFERENCES #{core}.users(id) CHECK (user_id > 1),
      version BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
      position_id BIGINT REFERENCES #{schema}.positions(id),
      assigned_version BIGINT CHECK (assigned_version > 0),
      snapshot TEXT,
      CHECK ((position_id IS NULL) = (snapshot IS NULL)),
      CHECK ((position_id IS NULL) = (assigned_version IS NULL))
    )
    """

    if DB.one(db, "SELECT 1 FROM pg_namespace WHERE nspname=$1", [schema]) do
      if fresh, do: fail!()
    else
      if DB.one(
           db,
           "SELECT 1 FROM audit WHERE event='positions.initialized' OR event LIKE 'position.%' LIMIT 1"
         ),
         do: fail!()

      DB.run(db, "CREATE SCHEMA #{schema}")
      ddl |> String.split(";") |> Enum.each(&DB.run(db, &1))
      1 = DB.run(db, "INSERT INTO #{schema}.installation VALUES (1,$1)", [digest.(ddl, schema)])
      DB.run(db, "INSERT INTO #{schema}.staff (user_id) SELECT id FROM #{core}.users WHERE id<>1")
      DB.audit(db, nil, "positions.initialized")
    end

    with %{"actor" => nil, "target" => nil} <-
           DB.one(db, "SELECT actor,target FROM audit WHERE event='positions.initialized'"),
         %{"id" => 1, "schema_digest" => stored} <-
           DB.one(db, "SELECT * FROM #{schema}.installation FOR UPDATE"),
         true <- stored == digest.(ddl, schema) do
      verify_data!(db, schema, core)
    else
      _ -> fail!()
    end
  end

  defp fail!, do: raise("missing or invalid positions installation")

  defp verify_data!(db, schema, core) do
    positions = Map.new(list(db), &{&1["id"], &1})
    # A missing template (including an unassigned one) must not look like
    # an intentional deletion after restore.
    history =
      DB.rows(db, """
      SELECT target, count(*) FILTER (WHERE event='position.create') AS creates,
             count(*) FILTER (WHERE event='position.update') + 1 AS version
      FROM audit WHERE event IN ('position.create','position.update','position.delete')
      GROUP BY target HAVING count(*) FILTER (WHERE event='position.delete') = 0
      """)

    unless length(history) == map_size(positions) and
             Enum.all?(history, fn row ->
               row["creates"] == 1 and
                 positions[row["target"]]["catalog_version"] == to_string(row["version"])
             end),
           do: fail!()

    DB.rows(db, """
    WITH changes AS (
      SELECT DISTINCT ON (target) target,event FROM audit
      WHERE event IN ('position.assign','position.unlink') ORDER BY target,id DESC
    )
    SELECT s.*, u.id, u.job_title, changes.event
    FROM #{schema}.staff s FULL JOIN #{core}.users u ON u.id=s.user_id
    LEFT JOIN changes ON changes.target=s.user_id
    WHERE u.id IS DISTINCT FROM 1
    """)
    |> Enum.each(fn row ->
      unless row["id"] && row["id"] == row["user_id"] && row["version"] > 0, do: fail!()

      assigned = row["event"] == "position.assign"
      if assigned != (row["position_id"] != nil), do: fail!()

      if id = row["position_id"] do
        template = positions[id]
        snapshot = row["snapshot"]

        unless template && Position.title?(snapshot) && String.trim(snapshot) == snapshot &&
                 snapshot == row["job_title"] &&
                 row["assigned_version"] <= String.to_integer(template["catalog_version"]) &&
                 (to_string(row["assigned_version"]) != template["catalog_version"] ||
                    snapshot == template["name"]),
               do: fail!()
      end
    end)
  end

  def list(db) do
    schema = DB.positions_schema!(db)
    DB.rows(db, "SELECT * FROM #{schema}.positions ORDER BY name,id") |> Enum.map(&decode!/1)
  end

  defp decode!(%{"id" => id, "name" => name, "metadata" => data, "version" => version}) do
    row = %{"name" => name, "details" => data}
    unless Position.validate(row) == {:ok, name, data}, do: fail!()
    Map.merge(row, %{"id" => id, "catalog_version" => to_string(version)})
  end

  def current!(db, id) do
    schema = DB.positions_schema!(db)

    case DB.one(db, "SELECT * FROM #{schema}.positions WHERE id=$1", [id]) do
      nil -> DB.reject(db, :stale)
      row -> decode!(row)
    end
  end

  def save(db, [raw, "delete"], p) do
    unless p["confirm"] == "yes", do: DB.reject(db)
    id = Input.id(db, raw)
    row = current!(db, id)
    check_record!(db, p, id)
    CatalogStore.verify!(db, row, p, :delete)
    schema = DB.positions_schema!(db)

    if DB.one(db, "SELECT 1 FROM #{schema}.staff WHERE position_id=$1 LIMIT 1", [id]),
      do: DB.reject(db, :position_linked)

    1 = DB.run(db, "DELETE FROM #{schema}.positions WHERE id=$1", [id])
    DB.audit(db, 1, "position.delete", id)
    {:deleted, "positions", id}
  end

  def save(db, rest, p) do
    schema = DB.positions_schema!(db)

    old =
      case rest do
        [] -> nil
        [raw] -> current!(db, Input.id(db, raw))
        _ -> DB.reject(db, :missing)
      end

    check_record!(db, p, old["id"])

    if old do
      if p["catalog_version"] != old["catalog_version"], do: DB.reject(db, :stale)
      CatalogStore.verify!(db, old, p, :update)
    end

    changes = Map.get(p, "details", %{})
    unless is_map(changes) and Enum.all?(Map.keys(p), &allowed_key?/1), do: DB.reject(db)
    params = Map.put(p, "details", Map.merge(old["details"] || %{}, changes))

    {name, data} =
      case Position.validate(params) do
        {:ok, name, data} -> {name, data}
        :error -> DB.reject(db, :position_invalid)
      end

    if DB.one(db, "SELECT 1 FROM #{schema}.positions WHERE name=$1 AND id<>$2", [
         name,
         old["id"] || 0
       ]),
       do: DB.reject(db)

    id =
      if old do
        1 =
          DB.run(
            db,
            "UPDATE #{schema}.positions SET name=$1,metadata=$2,version=version+1 WHERE id=$3",
            [name, data, old["id"]]
          )

        old["id"]
      else
        DB.one(
          db,
          "INSERT INTO #{schema}.positions (name,metadata) VALUES ($1,$2) RETURNING id",
          [name, data]
        )["id"]
      end

    DB.audit(db, 1, if(old, do: "position.update", else: "position.create"), id)
    {:saved, "/manage?catalog=positions", id}
  end

  defp check_record!(db, p, id) do
    if Map.get(p, "record", to_string(id)) != to_string(id) or
         Map.get(p, "kind", "positions") != "positions",
       do: DB.reject(db, :stale)
  end

  defp allowed_key?("_unused_" <> _), do: true

  defp allowed_key?(key),
    do:
      key in ~w(name details catalog_version original kind record old_entity create_draft _csrf_token _target)

  def staff!(db, id) do
    schema = DB.positions_schema!(db)
    DB.one(db, "SELECT * FROM #{schema}.staff WHERE user_id=$1", [id]) || fail!()
  end

  defp check_version!(db, row, p) do
    if p["staff_version"] != to_string(row["version"]), do: DB.reject(db, :stale)
  end

  def access_change!(db, id, p) do
    schema = DB.positions_schema!(db)
    if Map.has_key?(p, "staff_version"), do: check_version!(db, staff!(db, id), p)
    1 = DB.run(db, "UPDATE #{schema}.staff SET version=version+1 WHERE user_id=$1", [id])
  end

  def assignment!(db, id, p) do
    if Map.get(p, "staff_id", to_string(id)) != to_string(id), do: DB.reject(db, :stale)
    staff = if id, do: staff!(db, id)
    # Legacy unlinked manual forms have no editor version or position fields.
    if staff &&
         (staff["position_id"] || Map.has_key?(p, "staff_id") || Map.has_key?(p, "details") ||
            Map.has_key?(p, "structure") ||
            Map.has_key?(p, "position_id") ||
            Map.has_key?(p, "staff_version")) do
      check_version!(db, staff, p)
    end

    choice = Map.get(p, "position_id", if(staff["position_id"], do: "keep", else: ""))
    if choice in ["keep", ""] and Map.has_key?(p, "position_ack"), do: DB.reject(db, :stale)

    case choice do
      "keep" ->
        unless staff["position_id"], do: DB.reject(db)

        %{
          title: staff["snapshot"],
          position: staff["position_id"],
          version: staff["assigned_version"],
          event: nil
        }

      "" ->
        %{
          title: Input.field(db, p, "job_title", false),
          position: nil,
          version: nil,
          event: if(staff["position_id"], do: "position.unlink")
        }

      raw ->
        position = current!(db, Input.id(db, raw))

        case Position.review(position, p["position_ack"]) do
          :ok ->
            %{
              title: position["name"],
              position: position["id"],
              version: String.to_integer(position["catalog_version"]),
              event: "position.assign"
            }

          error ->
            DB.reject(db, error)
        end
    end
  end

  def write_assignment!(db, id, assignment) do
    schema = DB.positions_schema!(db)

    1 =
      DB.run(
        db,
        """
        INSERT INTO #{schema}.staff AS s (user_id,position_id,assigned_version,snapshot)
        VALUES ($1,$2,$3,$4)
        ON CONFLICT (user_id) DO UPDATE SET version=s.version+1,position_id=$2,assigned_version=$3,snapshot=$4
        """,
        [
          id,
          assignment.position,
          assignment.version,
          if(assignment.position, do: assignment.title)
        ]
      )

    if assignment.event, do: DB.audit(db, 1, assignment.event, id)
  end
end
