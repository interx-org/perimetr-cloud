defmodule PerimetrBase.DB do
  @moduledoc false
  alias PerimetrBase.{DatabaseConfig, Repo}

  # Never accept a schema from a request or a caller. Check the active connection
  # before constructing a qualified companion identifier.
  def organization_schema!(conn), do: schema!(conn) <> "_org"
  def catalog_schema!(conn), do: schema!(conn) <> "_catalog"
  def positions_schema!(conn), do: schema!(conn) <> "_positions"
  def personnel_schema!(conn), do: schema!(conn) <> "_personnel"
  def structure_schema!(conn), do: schema!(conn) <> "_structure"
  def computers_schema!(conn), do: schema!(conn) <> "_computers"
  def search_schema!(conn), do: schema!(conn) <> "_search"
  def clients_schema!(conn), do: schema!(conn) <> "_clients"

  def schema!(conn) do
    %{
      "schema" => schema,
      "path" => path,
      "db" => "perimetr_base_qa",
      "role" => "perimetr_base_qa"
    } =
      one(conn, """
      SELECT current_schema() AS schema, current_setting('search_path') AS path,
             current_database() AS db, current_user AS role
      """)

    serve = Application.fetch_env!(:perimetr_base, :serve)
    ^schema = DatabaseConfig.schema!(serve, if(serve, do: nil, else: schema))
    ^schema = path
    schema
  end

  # Lock before reading the phase, session or editable records. All HTTP and
  # LiveView writers follow the same order, including revocation and setup.
  def transaction(fun), do: transact("UPDATE", fun)

  # For work that changes nothing. Readers run side by side, but still wait for
  # a writer, and a writer waits for them.
  def read(fun), do: transact("SHARE", fun)

  defp transact(lock, fun) do
    Repo.transact(
      fn ->
        settings = lock_settings!(Repo, lock)
        {:ok, fun.(Repo, settings)}
      end,
      timeout: 15_000
    )
  end

  def lock_settings!(conn, lock \\ "UPDATE") when lock in ["UPDATE", "SHARE"] do
    queue_settings!(conn, lock)

    case one(conn, "SELECT id, version, phase, organization FROM settings FOR #{lock}") do
      %{"id" => 1, "version" => 1} = settings -> settings
      _ -> raise "missing or incompatible pilot settings"
    end
  end

  # PostgreSQL lets new readers of a row pass a writer that already waits for it,
  # so a steady stream of them could hold up a revocation. Advisory locks queue in
  # order. Everyone takes this one before the settings row, in its own statement.
  def queue_settings!(conn, lock) do
    function =
      case lock do
        "UPDATE" -> "pg_advisory_xact_lock"
        "SHARE" -> "pg_advisory_xact_lock_shared"
      end

    1 = run(conn, "SELECT pg_catalog.#{function}(47632, hashtext(current_schema()))")
    :ok
  end

  def reject(conn, reason \\ :invalid), do: conn.rollback(reason)

  def rows(conn, sql, params \\ []) do
    %{columns: columns, rows: rows} = conn.query!(sql, params)
    Enum.map(rows, &Map.new(Enum.zip(columns, &1)))
  end

  def one(conn, sql, params \\ []) do
    case rows(conn, sql, params) do
      [] -> nil
      [row] -> row
      _ -> raise "unexpected database cardinality"
    end
  end

  def run(conn, sql, params \\ []), do: conn.query!(sql, params).num_rows

  def audit(conn, actor, event, target \\ nil) do
    run(conn, "INSERT INTO audit (utc, actor, event, target) VALUES ($1,$2,$3,$4)", [
      DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      actor,
      event,
      target
    ])
  end
end
