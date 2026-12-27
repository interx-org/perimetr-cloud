defmodule PerimetrBase.CatalogStore do
  @moduledoc false
  alias PerimetrBase.{Catalog, DB}

  @kinds ~w(entities offices departments)
  def kinds, do: @kinds

  def marked?(db),
    do: DB.one(db, "SELECT 1 FROM audit WHERE event = 'catalog.initialized' LIMIT 1") != nil

  def mark!(db) do
    unless marked?(db), do: DB.audit(db, nil, "catalog.initialized")
  end

  # All entry points run under the same settings row lock used by staff edits.
  # Only fixed catalog descriptors and the validated namespace supply SQL identifiers.
  def lists(db) do
    schema = DB.catalog_schema!(db)
    Map.new(@kinds, fn kind -> {kind, fetch(db, schema, kind, nil)} end)
  end

  def current!(db, kind, id) when kind in @kinds do
    case fetch(db, DB.catalog_schema!(db), kind, id) do
      [row] -> row
      [] -> DB.reject(db, :stale)
    end
  end

  defp fetch(db, schema, kind, id) do
    refs = Enum.map_join(Catalog.references(kind), ", ", &"d.#{&1}")

    links =
      Enum.map_join(Catalog.links(kind), fn {key, table, _} ->
        ", ARRAY(SELECT target_id FROM #{schema}.#{table} WHERE source_id = t.id ORDER BY target_id) AS #{key}"
      end)

    {where, args} = if id, do: {"WHERE t.id = $1", [id]}, else: {"", []}

    DB.rows(
      db,
      """
      SELECT t.*,d.version,d.metadata,#{refs}#{links}
      FROM #{kind} t LEFT JOIN #{schema}.#{kind} d ON d.id = t.id
      #{where} ORDER BY t.name,t.id
      """,
      args
    )
    |> Enum.map(fn row ->
      unless is_integer(row["version"]) and row["version"] > 0 and
               Catalog.valid_metadata?(kind, row["metadata"]),
             do: raise("missing or invalid catalog data")

      details =
        Enum.reduce(Catalog.references(kind), row["metadata"], fn key, acc ->
          if row[key], do: Map.put(acc, key, to_string(row[key])), else: acc
        end)

      details =
        Enum.reduce(Catalog.links(kind), details, fn {key, _, _}, acc ->
          Map.put(acc, key, Enum.map(row[key], &to_string/1))
        end)

      Map.merge(Map.take(row, ~w(id name entity_id)), %{
        "catalog_version" => to_string(row["version"]),
        "details" => details
      })
    end)
  end

  def valid_installation?(db) do
    schema = DB.catalog_schema!(db)
    rows = Map.new(@kinds, fn kind -> {kind, fetch(db, schema, kind, nil)} end)
    users = MapSet.new(DB.rows(db, "SELECT id FROM users"), &to_string(&1["id"]))
    targets = Map.new(rows, fn {kind, list} -> {kind, MapSet.new(list, &to_string(&1["id"]))} end)
    parents = Map.new(rows["departments"], &{to_string(&1["id"]), &1["details"]["parent_id"]})

    (Enum.all?(rows, fn {_, list} -> list == [] end) or marked?(db)) and
      Enum.all?(rows, fn {kind, list} ->
        Enum.all?(list, fn row ->
          details = row["details"]

          Catalog.validate(kind, details) == {:ok, details} and
            Enum.all?(Catalog.references(kind), fn key ->
              ids = if key == "parent_id", do: targets["departments"], else: users
              is_nil(details[key]) or MapSet.member?(ids, details[key])
            end) and
            Enum.all?(Catalog.links(kind), fn {key, _, target} ->
              Enum.all?(details[key], &MapSet.member?(targets[target], &1))
            end) and
            (kind != "offices" or to_string(row["entity_id"]) not in details["entity_ids"]) and
            (kind != "departments" or Catalog.acyclic?(parents, to_string(row["id"])))
        end)
      end)
  end

  def verify!(db, row, params, action) do
    # Legacy name-only writes may omit the version. Never let an unversioned
    # full editor or deletion discard private data.
    rich = Enum.any?(row["details"], fn {_, value} -> value != [] end)

    required =
      Map.has_key?(params, "details") or Map.has_key?(params, "catalog_version") or
        (action == :delete and rich)

    if required and params["catalog_version"] != row["catalog_version"], do: DB.reject(db, :stale)

    if (action == :delete or Map.has_key?(params, "original")) and
         row["name"] != params["original"],
       do: DB.reject(db, :stale)

    if Map.has_key?(params, "old_entity") and to_string(row["entity_id"]) != params["old_entity"],
      do: DB.reject(db, :stale)
  end

  def prepare!(db, kind, old, p, primary) when kind in @kinds do
    if old, do: verify!(db, old, p, :update)
    changes = Map.get(p, "details", %{})
    unless is_map(changes), do: DB.reject(db)

    case Catalog.validate(kind, Map.merge(old["details"] || %{}, changes)) do
      {:ok, details} ->
        details =
          if kind == "offices",
            do: Map.update(details, "entity_ids", [], &List.delete(&1, to_string(primary))),
            else: details

        validate_references!(db, kind, old["id"], details)
        details

      {:error, field} ->
        DB.reject(db, {:catalog, field})
    end
  end

  defp validate_references!(db, kind, id, details) do
    for key <- Catalog.references(kind), value = details[key] do
      table = if key == "parent_id", do: "departments", else: "users"

      unless DB.one(db, "SELECT id FROM #{table} WHERE id = $1", [String.to_integer(value)]),
        do: DB.reject(db, {:catalog, key})
    end

    for {key, _, target} <- Catalog.links(kind), ids = details[key], ids != [] do
      rows =
        DB.rows(db, "SELECT id FROM #{target} WHERE id = ANY($1::bigint[])", [
          Enum.map(ids, &String.to_integer/1)
        ])

      if length(rows) != length(ids), do: DB.reject(db, {:catalog, key})
    end

    if id && details["parent_id"] do
      schema = DB.catalog_schema!(db)

      parents =
        DB.rows(db, "SELECT id,parent_id FROM #{schema}.departments WHERE parent_id IS NOT NULL")
        |> Map.new(&{to_string(&1["id"]), to_string(&1["parent_id"])})
        |> Map.put(to_string(id), details["parent_id"])

      unless Catalog.acyclic?(parents, to_string(id)), do: DB.reject(db, {:catalog, "parent_id"})
    end
  end

  def write!(db, kind, id, old, details) when kind in @kinds do
    schema = DB.catalog_schema!(db)

    refs = Catalog.references(kind)
    values = Enum.map(refs, fn key -> if details[key], do: String.to_integer(details[key]) end)
    args = [id, Catalog.metadata(kind, details) | values]

    if old do
      columns =
        refs |> Enum.with_index(3) |> Enum.map_join(", ", fn {key, i} -> "#{key} = $#{i}" end)

      count =
        DB.run(
          db,
          """
          UPDATE #{schema}.#{kind} SET version = version + 1, metadata = $2, #{columns}
          WHERE id = $1 AND version = $#{length(args) + 1}
          """,
          args ++ [String.to_integer(old["catalog_version"])]
        )

      if count != 1, do: DB.reject(db, :stale)
    else
      mark!(db)
      params = Enum.map_join(1..length(args), ", ", &"$#{&1}")

      1 =
        DB.run(
          db,
          "INSERT INTO #{schema}.#{kind} (id,metadata,#{Enum.join(refs, ", ")}) VALUES (#{params})",
          args
        )
    end

    for {key, table, _} <- Catalog.links(kind), details[key] != old["details"][key] do
      DB.run(db, "DELETE FROM #{schema}.#{table} WHERE source_id = $1", [id])

      if details[key] != [] do
        DB.run(
          db,
          "INSERT INTO #{schema}.#{table} (source_id,target_id) SELECT $1::bigint, unnest($2::bigint[])",
          [id, Enum.map(details[key], &String.to_integer/1)]
        )
      end
    end
  end

  def remove!(db, kind, id) when kind in @kinds do
    schema = DB.catalog_schema!(db)

    for source <- @kinds, {_, table, target} <- Catalog.links(source), target == kind do
      if DB.one(db, "SELECT 1 FROM #{schema}.#{table} WHERE target_id = $1 LIMIT 1", [id]),
        do: DB.reject(db, :linked)
    end

    if kind == "departments" and
         DB.one(db, "SELECT 1 FROM #{schema}.departments WHERE parent_id = $1 LIMIT 1", [id]) !=
           nil,
       do: DB.reject(db, :linked)

    for {_, table, _} <- Catalog.links(kind) do
      DB.run(db, "DELETE FROM #{schema}.#{table} WHERE source_id = $1", [id])
    end

    1 = DB.run(db, "DELETE FROM #{schema}.#{kind} WHERE id = $1", [id])
  end
end
