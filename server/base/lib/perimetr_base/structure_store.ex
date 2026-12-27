defmodule PerimetrBase.StructureStore do
  @moduledoc false
  alias PerimetrBase.{DB, Structure}

  # The startup transaction holds the advisory lock and core settings lock.
  def open!(db, fresh, digest) do
    schema = DB.structure_schema!(db)
    core = String.replace_suffix(schema, "_structure", "")

    ddl = """
    CREATE TABLE #{schema}.installation (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      schema_digest TEXT NOT NULL
    );
    CREATE TABLE #{schema}.staff (
      user_id BIGINT PRIMARY KEY REFERENCES #{core}.users(id) CHECK (user_id > 1),
      entity_id BIGINT REFERENCES #{core}.entities(id),
      primary_office_id BIGINT REFERENCES #{core}.offices(id),
      supervisor_id BIGINT REFERENCES #{core}.users(id) CHECK (supervisor_id <> user_id)
    );
    CREATE TABLE #{schema}.extra_departments (
      user_id BIGINT NOT NULL REFERENCES #{schema}.staff(user_id),
      department_id BIGINT NOT NULL REFERENCES #{core}.departments(id),
      PRIMARY KEY (user_id, department_id)
    )
    """

    namespace = DB.one(db, "SELECT 1 FROM pg_namespace WHERE nspname=$1", [schema])

    marker =
      DB.one(db, "SELECT actor,target,utc FROM #{core}.audit WHERE event='structure.initialized'")

    case {namespace, marker} do
      {nil, nil} ->
        DB.run(db, "CREATE SCHEMA #{schema}")
        ddl |> String.split(";") |> Enum.each(&DB.run(db, &1))
        1 = DB.run(db, "INSERT INTO #{schema}.installation VALUES (1,$1)", [digest.(ddl, schema)])

        DB.run(
          db,
          "INSERT INTO #{schema}.staff (user_id) SELECT id FROM #{core}.users WHERE id<>1"
        )

        1 = DB.audit(db, nil, "structure.initialized")

      {%{}, %{"actor" => nil, "target" => nil, "utc" => utc}} when not fresh ->
        unless match?({:ok, _, 0}, DateTime.from_iso8601(utc)), do: fail!()

      _ ->
        fail!()
    end

    with %{"id" => 1, "schema_digest" => stored} <-
           DB.one(db, "SELECT * FROM #{schema}.installation FOR UPDATE"),
         true <- stored == digest.(ddl, schema) do
      verify_data!(db, schema, core)
    else
      _ -> fail!()
    end
  end

  defp fail!, do: raise("missing or invalid structure installation")

  defp verify_data!(db, schema, core) do
    # Verify both directions even after a restore with constraints disabled.
    invalid =
      DB.one(db, """
      SELECT 1 FROM #{schema}.staff s
      FULL JOIN (SELECT id FROM #{core}.users WHERE id<>1) u ON u.id=s.user_id
      LEFT JOIN #{core}.entities e ON e.id=s.entity_id
      LEFT JOIN #{core}.users boss ON boss.id=s.supervisor_id
      LEFT JOIN #{core}.memberships m ON m.user_id=s.user_id AND m.office_id=s.primary_office_id
      WHERE u.id IS NULL OR s.user_id IS NULL
         OR e.id IS DISTINCT FROM s.entity_id OR boss.id IS DISTINCT FROM s.supervisor_id
         OR m.office_id IS DISTINCT FROM s.primary_office_id
      UNION ALL
      SELECT 1 FROM #{schema}.extra_departments x
      LEFT JOIN #{schema}.staff s ON s.user_id=x.user_id
      LEFT JOIN #{core}.users u ON u.id=x.user_id
      LEFT JOIN #{core}.departments d ON d.id=x.department_id
      WHERE s.user_id IS NULL OR d.id IS NULL OR x.department_id=u.department_id
      UNION ALL
      SELECT 1 FROM #{schema}.extra_departments GROUP BY user_id HAVING count(*)>64
      LIMIT 1
      """)

    if invalid || not Structure.acyclic?(parents(db, schema)), do: fail!()
  end

  defp parents(db, schema) do
    DB.rows(
      db,
      "SELECT user_id,supervisor_id FROM #{schema}.staff WHERE supervisor_id IS NOT NULL"
    )
    |> Map.new(&{&1["user_id"], &1["supervisor_id"]})
  end

  def read!(db, id) do
    schema = DB.structure_schema!(db)

    row =
      DB.one(
        db,
        """
        SELECT s.*, ARRAY(SELECT department_id FROM #{schema}.extra_departments
                          WHERE user_id=s.user_id ORDER BY department_id) AS extra_department_ids
        FROM #{schema}.staff s WHERE s.user_id=$1
        """,
        [id]
      ) || fail!()

    %{
      "entity_id" => to_string(row["entity_id"]),
      "primary_office_id" => to_string(row["primary_office_id"]),
      "supervisor_id" => to_string(row["supervisor_id"]),
      "extra_department_ids" => Enum.map(row["extra_department_ids"], &to_string/1)
    }
  end

  # All target checks use current rows under the same lock as the profile write.
  # A later archive or block never invalidates a previously accepted link.
  def prepare!(db, id, changes, offices, department) do
    saved = if id, do: read!(db, id), else: Structure.empty()

    offices = Enum.map(offices, &to_string/1)

    case Structure.validate(changes, saved, offices, to_string(department)) do
      {:ok, links} ->
        check_catalogs!(db, saved, links)
        check_supervisor!(db, id, saved["supervisor_id"], links["supervisor_id"])
        if is_nil(id) or links != saved, do: links

      {:error, reason} ->
        DB.reject(db, reason)
    end
  end

  defp check_catalogs!(db, saved, links) do
    for {key, kind} <- [{"entity_id", "entities"}, {"primary_office_id", "offices"}],
        links[key] != "",
        links[key] != saved[key] do
      catalog = DB.catalog_schema!(db)

      sql = """
      SELECT 1 FROM #{kind} t JOIN #{catalog}.#{kind} d ON d.id=t.id
      WHERE t.id=$1 AND COALESCE(d.metadata->>'status','active')='active'
      """

      unless DB.one(db, sql, [number(links[key])]), do: DB.reject(db, :structure_target)
    end

    extras = links["extra_department_ids"]

    if extras != [] do
      found =
        DB.rows(db, "SELECT id FROM departments WHERE id=ANY($1::bigint[])", [
          Enum.map(extras, &number/1)
        ])

      if length(found) != length(extras), do: DB.reject(db, :structure_target)
    end
  end

  defp check_supervisor!(_db, _id, saved, value) when value in ["", saved], do: :ok

  defp check_supervisor!(db, id, _saved, value) do
    boss = number(value)

    unless DB.one(db, "SELECT 1 FROM users WHERE id=$1 AND active=1", [boss]),
      do: DB.reject(db, :structure_target)

    # A new account cannot already be in a reporting chain.
    if id do
      graph = parents(db, DB.structure_schema!(db)) |> Map.put(id, boss)
      unless Structure.acyclic?(graph), do: DB.reject(db, :supervisor_cycle)
    end
  end

  defp number(""), do: nil
  defp number(id), do: String.to_integer(id)

  def write!(db, id, links, create?) do
    schema = DB.structure_schema!(db)

    sql =
      if create? do
        "INSERT INTO #{schema}.staff (user_id,entity_id,primary_office_id,supervisor_id) VALUES ($1,$2,$3,$4)"
      else
        "UPDATE #{schema}.staff SET entity_id=$2,primary_office_id=$3,supervisor_id=$4 WHERE user_id=$1"
      end

    1 =
      DB.run(db, sql, [
        id,
        number(links["entity_id"]),
        number(links["primary_office_id"]),
        number(links["supervisor_id"])
      ])

    DB.run(db, "DELETE FROM #{schema}.extra_departments WHERE user_id=$1", [id])

    if links["extra_department_ids"] != [] do
      DB.run(
        db,
        "INSERT INTO #{schema}.extra_departments (user_id,department_id) SELECT $1::bigint,unnest($2::bigint[])",
        [id, Enum.map(links["extra_department_ids"], &number/1)]
      )
    end
  end

  def protect!(db, kind, id) do
    schema = DB.structure_schema!(db)

    {source, field} =
      case kind do
        "entities" -> {"staff", "entity_id"}
        "offices" -> {"staff", "primary_office_id"}
        "departments" -> {"extra_departments", "department_id"}
      end

    if DB.one(db, "SELECT 1 FROM #{schema}.#{source} WHERE #{field}=$1 LIMIT 1", [id]),
      do: DB.reject(db, :structure_linked)
  end
end
