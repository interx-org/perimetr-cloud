defmodule PerimetrBase.PersonnelStore do
  @moduledoc false
  alias PerimetrBase.{DB, Personnel}

  # Storage holds the startup advisory lock and the settings row lock.
  def open!(db, fresh, digest) do
    schema = DB.personnel_schema!(db)
    core = String.replace_suffix(schema, "_personnel", "")

    ddl = """
    CREATE TABLE #{schema}.installation (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      schema_digest TEXT NOT NULL
    );
    CREATE TABLE #{schema}.staff (
      user_id BIGINT PRIMARY KEY REFERENCES #{core}.users(id) CHECK (user_id > 1),
      metadata JSONB NOT NULL CHECK (jsonb_typeof(metadata) = 'object')
    );
    CREATE UNIQUE INDEX personnel_number ON #{schema}.staff ((metadata->>'personnel_number'))
    """

    marker =
      DB.one(db, "SELECT actor,target FROM #{core}.audit WHERE event='personnel.initialized'")

    namespace = DB.one(db, "SELECT 1 FROM pg_namespace WHERE nspname=$1", [schema])

    case {namespace, marker} do
      {nil, nil} ->
        DB.run(db, "CREATE SCHEMA #{schema}")
        ddl |> String.split(";") |> Enum.each(&DB.run(db, &1))
        1 = DB.run(db, "INSERT INTO #{schema}.installation VALUES (1,$1)", [digest.(ddl, schema)])

        DB.run(
          db,
          "INSERT INTO #{schema}.staff SELECT id,'{}'::jsonb FROM #{core}.users WHERE id<>1"
        )

        1 = DB.audit(db, nil, "personnel.initialized")

      {%{}, %{"actor" => nil, "target" => nil}} when not fresh ->
        :ok

      _ ->
        fail!()
    end

    with %{"id" => 1, "schema_digest" => stored} <-
           DB.one(db, "SELECT * FROM #{schema}.installation FOR UPDATE"),
         true <- stored == digest.(ddl, schema) do
      DB.rows(db, """
      SELECT u.id, s.user_id, s.metadata
      FROM #{schema}.staff s FULL JOIN #{core}.users u ON u.id=s.user_id AND u.id<>1
      WHERE u.id IS DISTINCT FROM 1
      """)
      |> Enum.each(fn row ->
        unless row["id"] && row["id"] == row["user_id"], do: fail!()
        canonical!(row["metadata"])
      end)
    else
      _ -> fail!()
    end
  end

  defp fail!, do: raise("missing or invalid personnel installation")

  defp canonical!(data) do
    if Personnel.validate(data) == {:ok, data}, do: data, else: fail!()
  end

  def read!(db, id) do
    schema = DB.personnel_schema!(db)
    row = DB.one(db, "SELECT metadata FROM #{schema}.staff WHERE user_id=$1", [id])
    canonical!(row["metadata"])
  end

  # Preflight under the settings lock gives a correctable error before any
  # identity allocation. The unique index also protects the stored invariant.
  def prepare!(db, id, changes) do
    saved = if id, do: read!(db, id), else: %{}

    case Personnel.validate(changes, saved) do
      {:ok, data} ->
        if number = data["personnel_number"] do
          schema = DB.personnel_schema!(db)

          sql =
            "SELECT 1 FROM #{schema}.staff WHERE metadata->>'personnel_number'=$1 AND user_id<>$2"

          if DB.one(db, sql, [number, id || 0]), do: DB.reject(db, :personnel_duplicate)
        end

        data

      :error ->
        DB.reject(db, :personnel_invalid)
    end
  end

  def write!(db, id, data, create?) do
    schema = DB.personnel_schema!(db)

    sql =
      if create?,
        do: "INSERT INTO #{schema}.staff (user_id,metadata) VALUES ($1,$2)",
        else: "UPDATE #{schema}.staff SET metadata=$2 WHERE user_id=$1"

    1 = DB.run(db, sql, [id, data])
  end
end
