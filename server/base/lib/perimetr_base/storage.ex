defmodule PerimetrBase.Storage do
  @moduledoc false
  alias PerimetrBase.{DatabaseConfig, DataFiles, DB, Organization, Password, Repo, RuntimeConfig}

  alias PerimetrBase.{Catalog, CatalogStore}

  defdelegate prepare!(dir), to: DataFiles

  defp fail!, do: raise("unsafe or incomplete BASE_DATA")

  def code_digest(path), do: path |> DataFiles.read_code() |> decode()

  def decode(code) when is_binary(code) and byte_size(code) == 64 do
    case Base.decode16(code, case: :mixed) do
      {:ok, bytes} -> Password.digest(bytes)
      _ -> nil
    end
  end

  def decode(_), do: nil

  def consume(path, digest) do
    if code_digest(path) == digest, do: File.rm!(path)
    :ok
  end

  def open!(storage, runtime \\ RuntimeConfig.load!()) do
    ddl = Application.app_dir(:perimetr_base, "priv/schema.sql") |> File.read!()

    {:ok, :ready} =
      Repo.transact(fn ->
        RuntimeConfig.verify_cluster!(runtime, &Repo.query/2)
        fresh = bootstrap!(storage, ddl)
        %{"phase" => phase} = DB.lock_settings!(Repo)
        %{"schema_digest" => digest} = DB.one(Repo, "SELECT schema_digest FROM settings")
        unless digest == schema_digest(ddl), do: fail!()
        check_data!(Repo, phase)
        PerimetrBase.Drive.open!(Repo, fresh, runtime.drive, storage.restore)

        if phase == "setup" and (storage.restore or is_nil(code_digest(storage.code))),
          do: fail!()

        open_profile!(fresh)
        open_catalog!(fresh)
        PerimetrBase.PositionStore.open!(Repo, fresh, &schema_digest/2)
        PerimetrBase.PersonnelStore.open!(Repo, fresh, &schema_digest/2)
        PerimetrBase.StructureStore.open!(Repo, fresh, &schema_digest/2)
        PerimetrBase.Computers.open!(Repo, fresh, storage.restore, &schema_digest/2)
        if runtime.drive, do: PerimetrBase.DriveSearch.open!(Repo, fresh, &schema_digest/2)

        if runtime.drive do
          PerimetrBase.DriveGuests.open!(Repo, &schema_digest/2)
          PerimetrBase.Clients.open!(Repo, fresh, storage.restore, &schema_digest/2)
        end

        DB.run(Repo, "DELETE FROM sessions")

        if storage.restore do
          DB.run(Repo, "UPDATE users SET active = 0, password_hash = NULL WHERE role <> 'owner'")
          1 = DB.run(Repo, "UPDATE settings SET phase = 'recover' WHERE id = 1")
          DB.audit(Repo, nil, "restore.gate")
        end

        {:ok, :ready}
      end)

    if storage.restore, do: File.rm!(storage.marker)
    :ok
  end

  defp bootstrap!(storage, ddl) do
    %{"path" => path, "db" => "perimetr_base_qa", "role" => "perimetr_base_qa"} =
      DB.one(Repo, """
      SELECT current_setting('search_path') AS path, current_database() AS db, current_user AS role
      """)

    serve = Application.fetch_env!(:perimetr_base, :serve)
    ^path = DatabaseConfig.schema!(serve, if(serve, do: nil, else: path))

    # The advisory lock key must stay independent of the HTTP port.
    # An absent namespace has no settings row to lock yet. Recheck existence
    # after the transaction-scoped lock, before issuing any DDL.
    DB.run(Repo, "SELECT pg_advisory_xact_lock(47631, hashtext($1))", [path])

    fresh = is_nil(DB.one(Repo, "SELECT 1 FROM pg_namespace WHERE nspname = $1", [path]))

    if fresh do
      if storage.restore or is_nil(code_digest(storage.code)), do: fail!()
      DB.run(Repo, "CREATE SCHEMA #{path}")

      ddl
      |> String.trim()
      |> String.split(";", trim: true)
      |> Enum.each(&DB.run(Repo, &1))

      1 =
        DB.run(
          Repo,
          """
          INSERT INTO settings (id, version, phase, organization, schema_digest)
          VALUES (1, 1, 'setup', '', $1)
          """,
          [schema_digest(ddl)]
        )
    end

    fresh
  end

  defp open_profile!(fresh) do
    schema = DB.organization_schema!(Repo)

    ddl = """
    CREATE TABLE #{schema}.profile (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      version BIGINT NOT NULL CHECK (version > 0),
      metadata JSONB NOT NULL CHECK (jsonb_typeof(metadata) = 'object'),
      schema_digest TEXT NOT NULL
    )
    """

    if DB.one(Repo, "SELECT 1 FROM pg_namespace WHERE nspname = $1", [schema]) do
      # A newly created core must never inherit an orphaned profile.
      if fresh, do: fail!()

      %{"id" => 1, "version" => version, "metadata" => metadata, "schema_digest" => digest} =
        DB.one(Repo, "SELECT * FROM #{schema}.profile FOR UPDATE")

      unless digest == schema_digest(ddl, schema) and version > 0 and
               Organization.valid_metadata?(metadata),
             do: fail!()
    else
      # A v1 installation has no profile events. Do not silently replace lost data.
      if DB.one(Repo, "SELECT 1 FROM audit WHERE event = 'organization.profile.update' LIMIT 1"),
        do: fail!()

      DB.run(Repo, "CREATE SCHEMA #{schema}")
      DB.run(Repo, ddl)

      1 =
        DB.run(
          Repo,
          """
          INSERT INTO #{schema}.profile (id, version, metadata, schema_digest)
          VALUES (1, 1, $1, $2)
          """,
          [Organization.defaults(), schema_digest(ddl, schema)]
        )
    end
  end

  defp open_catalog!(fresh) do
    schema = DB.catalog_schema!(Repo)
    core = String.replace_suffix(schema, "_catalog", "")
    ddl = catalog_ddl(core, schema)
    marked = CatalogStore.marked?(Repo)

    if DB.one(Repo, "SELECT 1 FROM pg_namespace WHERE nspname = $1", [schema]) do
      if fresh, do: fail!()

      case DB.one(Repo, "SELECT id, schema_digest FROM #{schema}.installation FOR UPDATE") do
        %{"id" => 1, "schema_digest" => digest} ->
          unless digest == schema_digest(ddl, schema), do: fail!()

        _ ->
          fail!()
      end
    else
      # Legacy create/update events predate companion data. Only a dedicated
      # marker distinguishes a real v1 upgrade from a lost populated schema.
      if marked, do: fail!()
      DB.run(Repo, "CREATE SCHEMA #{schema}")
      ddl |> String.split(";", trim: true) |> Enum.each(&DB.run(Repo, &1))

      1 =
        DB.run(Repo, "INSERT INTO #{schema}.installation VALUES (1,$1)", [
          schema_digest(ddl, schema)
        ])

      for kind <- CatalogStore.kinds() do
        DB.run(Repo, "INSERT INTO #{schema}.#{kind} (id) SELECT id FROM #{core}.#{kind}")
      end

      if DB.one(
           Repo,
           "SELECT id FROM entities UNION ALL SELECT id FROM offices UNION ALL SELECT id FROM departments LIMIT 1"
         ),
         do: CatalogStore.mark!(Repo)
    end

    unless CatalogStore.valid_installation?(Repo), do: fail!()
  end

  defp catalog_ddl(core, schema) do
    installation = """
    CREATE TABLE #{schema}.installation (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      schema_digest TEXT NOT NULL
    )
    """

    records =
      for kind <- CatalogStore.kinds() do
        references =
          Enum.map_join(Catalog.references(kind), ", ", fn field ->
            target = if field == "parent_id", do: "departments", else: "users"
            "#{field} BIGINT REFERENCES #{core}.#{target}(id)"
          end)

        """
        CREATE TABLE #{schema}.#{kind} (
          id BIGINT PRIMARY KEY REFERENCES #{core}.#{kind}(id),
          version BIGINT NOT NULL DEFAULT 1 CHECK (version > 0),
          metadata JSONB NOT NULL DEFAULT '{}' CHECK (
            jsonb_typeof(metadata) = 'object' AND octet_length(metadata::text) <= 16384
          ),
          #{references}
        )
        """
      end

    links =
      for kind <- CatalogStore.kinds(), {_, table, target} <- Catalog.links(kind) do
        """
        CREATE TABLE #{schema}.#{table} (
          source_id BIGINT NOT NULL REFERENCES #{schema}.#{kind}(id),
          target_id BIGINT NOT NULL REFERENCES #{schema}.#{target}(id),
          PRIMARY KEY (source_id, target_id)
        )
        """
      end

    Enum.join([installation | records ++ links], ";")
  end

  # Bind the installed DDL to PostgreSQL's actual definitions. OIDs and
  # sequence counters change across backups or inserts and are not definitions.
  defp schema_digest(ddl, schema \\ nil) do
    sql = """
    WITH objects AS (
      SELECT c.* FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = COALESCE($1::name, current_schema())
    ), definitions AS (
      SELECT json_build_array('object', relname, relkind, relpersistence, relrowsecurity)::text AS def
      FROM objects
      UNION ALL
      SELECT json_build_array('column', c.relname, a.attnum, a.attname,
        format_type(a.atttypid, a.atttypmod), a.attnotnull, a.attidentity,
        pg_get_expr(d.adbin, d.adrelid))::text
      FROM objects c JOIN pg_attribute a ON a.attrelid = c.oid
      LEFT JOIN pg_attrdef d ON d.adrelid = c.oid AND d.adnum = a.attnum
      WHERE c.relkind = 'r' AND a.attnum > 0 AND NOT a.attisdropped
      UNION ALL
      SELECT json_build_array('constraint', c.relname, k.conname, pg_get_constraintdef(k.oid),
        k.convalidated)::text
      FROM objects c JOIN pg_constraint k ON k.conrelid = c.oid
      UNION ALL
      SELECT json_build_array('index', c.relname, pg_get_indexdef(c.oid), i.indisvalid)::text
      FROM objects c JOIN pg_index i ON i.indexrelid = c.oid
      UNION ALL
      SELECT json_build_array('sequence', c.relname, s.seqstart, s.seqincrement,
        s.seqmin, s.seqmax, s.seqcycle)::text
      FROM objects c JOIN pg_sequence s ON s.seqrelid = c.oid
    )
    SELECT def FROM definitions ORDER BY def COLLATE "C"
    """

    definitions = DB.rows(Repo, sql, [schema])
    Password.digest([ddl | Enum.map(definitions, & &1["def"])])
  end

  defp check_data!(conn, phase) do
    case phase do
      "setup" ->
        if DB.one(conn, "SELECT id FROM users LIMIT 1"), do: fail!()

      p when p in ["active", "recover"] ->
        case DB.one(conn, "SELECT id,active,password_hash FROM users WHERE role = 'owner'") do
          %{"id" => 1, "active" => 1, "password_hash" => hash} when is_binary(hash) ->
            unless Regex.match?(~r/\A[0-9A-F]{96}\z/, hash), do: fail!()

          _ ->
            fail!()
        end
    end

    if DB.one(conn, """
       SELECT id FROM users WHERE active NOT IN (0,1)
         OR (active = 1 AND password_hash IS NULL)
         OR (id <> 1 AND role NOT IN ('employee','manager'))
         OR work_visible NOT IN (0,1) OR mobile_visible NOT IN (0,1)
         OR (department_id IS NOT NULL AND department_id NOT IN (SELECT id FROM departments))
       UNION ALL SELECT id FROM offices WHERE entity_id IS NOT NULL AND entity_id NOT IN (SELECT id FROM entities)
       UNION ALL SELECT user_id FROM memberships
         WHERE user_id NOT IN (SELECT id FROM users) OR office_id NOT IN (SELECT id FROM offices)
       LIMIT 1
       """),
       do: fail!()

    if phase == "recover" and
         DB.one(conn, """
         SELECT id FROM users WHERE id <> 1 AND (active <> 0 OR password_hash IS NOT NULL) LIMIT 1
         """),
       do: fail!()
  end
end
