defmodule PerimetrDrive.Search do
  @moduledoc """
  The text of documents in PostgreSQL: which files still have to be read, their
  words, and the search in them.

  Everything here is derived from the files. It lives in a schema of its own that the
  parent creates, and can be dropped at any time.

  There is no list of files to read. A file has to be read while its current version
  is not the one that was read last. So a new version is due from the moment it is
  saved, and the files of an older release or a restored copy need no special step.
  """
  alias PerimetrDrive.{Input, Postgres, Words}

  # Raise it when the same file would give other words: then all are read again.
  @edition 1
  # Of the text, in bytes. A part is found, ranked and shown on its own.
  @part 16_384
  @page 50
  @pages 20
  @attempts 3
  # Of one file, for its rank and its extract.
  @parts 3
  @states ~w(waiting done empty failed protected large)a
  @extension "split_part(n.name_key, '.', -1)"

  def pages, do: @pages
  def states, do: @states

  def ddl(schema) do
    """
    CREATE TABLE #{schema}.installation (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      schema_digest TEXT NOT NULL
    );
    CREATE TABLE #{schema}.files (
      workspace_id TEXT COLLATE "C" NOT NULL,
      file_id TEXT COLLATE "C" NOT NULL,
      version INTEGER NOT NULL CHECK (version > 0),
      state TEXT NOT NULL
        CHECK (state IN ('working', 'done', 'empty', 'failed', 'protected', 'large')),
      attempts INTEGER NOT NULL DEFAULT 0,
      due TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
      PRIMARY KEY (workspace_id, file_id)
    );
    CREATE TABLE #{schema}.texts (
      workspace_id TEXT COLLATE "C" NOT NULL,
      file_id TEXT COLLATE "C" NOT NULL,
      version INTEGER NOT NULL,
      part INTEGER NOT NULL CHECK (part > 0),
      body TEXT NOT NULL,
      words TSVECTOR NOT NULL,
      PRIMARY KEY (workspace_id, file_id, version, part)
    );
    CREATE INDEX texts_by_word ON #{schema}.texts USING gin (words);
    COMMENT ON SCHEMA #{schema} IS 'words of documents, edition #{@edition}'
    """
  end

  ## The queue

  @doc """
  Files of the organization whose current version has not been read, the latest first.
  `kinds` are the extensions that can be read now. Call it in a transaction.
  """
  def due(q, schema, org, kinds, limit) do
    # As in find/5: nobody knows beforehand how many there are.
    q.("SET LOCAL enable_nestloop = off", [])

    q.(
      """
      WITH due AS MATERIALIZED (
        SELECT n.workspace_id, n.id, n.head, #{@extension} AS kind, n.modified
        FROM perimetr_drive.nodes n LEFT JOIN #{schema}.files f
          ON (f.workspace_id, f.file_id, f.version) = (n.workspace_id, n.id, n.head)
        WHERE n.head IS NOT NULL AND NOT n.removed AND #{@extension} = ANY($2::text[])
          AND (f.version IS NULL OR (f.state = 'working' AND f.due <= clock_timestamp()))
          AND #{String.replace(Postgres.office_scope(), "workspace_id", "n.workspace_id")}
        ORDER BY n.modified DESC, n.id LIMIT $3
      )
      SELECT d.workspace_id, d.id, d.head, d.kind, (
        SELECT v.size FROM perimetr_drive.versions v
        WHERE v.workspace_id = d.workspace_id AND v.file_id = d.id AND v.version = d.head)
      FROM due d ORDER BY d.modified DESC, d.id
      """,
      [org <> "_", kinds, limit]
    ).rows
    |> Enum.map(fn [w, id, version, kind, size] ->
      %{workspace_id: w, id: id, version: version, kind: kind, size: size}
    end)
  end

  @doc """
  Counts an attempt before it begins: a file that takes the whole service down must
  not do so for ever. False when there were enough of them. After `seconds` the file
  is due again, unless it was finished.
  """
  def claim(q, schema, file, seconds) do
    %{rows: [[attempts]]} =
      q.(
        """
        INSERT INTO #{schema}.files AS f (workspace_id, file_id, version, state, attempts, due)
        VALUES ($1, $2, $3, 'working', 1, clock_timestamp() + make_interval(secs => $4))
        ON CONFLICT (workspace_id, file_id) DO UPDATE SET
          version = EXCLUDED.version, state = 'working', due = EXCLUDED.due,
          attempts = CASE WHEN f.version = EXCLUDED.version THEN f.attempts + 1 ELSE 1 END
        RETURNING attempts
        """,
        [file.workspace_id, file.id, file.version, seconds / 1]
      )

    attempts <= @attempts
  end

  @doc "The attempt was interrupted from outside and does not count."
  def release(q, schema, file) do
    q.(
      """
      UPDATE #{schema}.files SET attempts = greatest(attempts - 1, 0), due = clock_timestamp()
      WHERE workspace_id = $1 AND file_id = $2 AND version = $3 AND state = 'working'
      """,
      [file.workspace_id, file.id, file.version]
    )

    :ok
  end

  @doc "The bytes of a version. Neither they nor their blocks ever change."
  def bytes(q, file) do
    %{rows: [[payload, upload]]} =
      q.(
        """
        SELECT payload, upload_id FROM perimetr_drive.versions
        WHERE workspace_id = $1 AND file_id = $2 AND version = $3
        """,
        [file.workspace_id, file.id, file.version]
      )

    if payload, do: payload, else: blocks(q, file, upload, 0, [])
  end

  defp blocks(_, %{size: size}, _, at, done) when at >= size,
    do: done |> Enum.reverse() |> IO.iodata_to_binary()

  defp blocks(q, file, upload, at, done) do
    %{rows: [[block]]} =
      q.(
        """
        SELECT payload FROM perimetr_drive.chunks
        WHERE workspace_id = $1 AND upload_id = $2 AND start_byte = $3
        """,
        [file.workspace_id, upload, at]
      )

    blocks(q, file, upload, at + byte_size(block), [block | done])
  end

  @doc """
  Stores the result for one version and drops what was stored of the others. `result`
  is `{:ok, text}` or the reason why there is none.
  """
  def put(q, schema, file, result) do
    key = [file.workspace_id, file.id]
    q.("DELETE FROM #{schema}.texts WHERE workspace_id = $1 AND file_id = $2", key)

    state =
      case result do
        {:ok, text} ->
          parts = Words.parts(text, @part)
          for {body, part} <- Enum.with_index(parts, 1), do: add(q, schema, file, part, body)
          if parts == [], do: "empty", else: "done"

        {:error, reason} when reason in [:protected, :large, :failed] ->
          Atom.to_string(reason)
      end

    q.(
      """
      INSERT INTO #{schema}.files (workspace_id, file_id, version, state) VALUES ($1, $2, $3, $4)
      ON CONFLICT (workspace_id, file_id) DO UPDATE SET
        version = EXCLUDED.version, state = EXCLUDED.state
      """,
      key ++ [file.version, state]
    )

    :ok
  end

  # Russian and English stems have the dictionary `russian`. The Turkish one needs its
  # own letters, but what it finds is stored without them, like all words.
  defp add(q, schema, file, part, body) do
    %{plain: plain, latin: latin, pieces: pieces} = Words.index(body)
    {from, to} = Words.folding()

    %{num_rows: 1} =
      q.(
        """
        INSERT INTO #{schema}.texts (workspace_id, file_id, version, part, body, words)
        SELECT $1, $2, $3, $4, $5,
          to_tsvector('pg_catalog.simple', $6) || to_tsvector('pg_catalog.russian', $6)
          || array_to_tsvector(ARRAY(
            SELECT DISTINCT form
            FROM unnest(tsvector_to_array(to_tsvector('pg_catalog.turkish', $7))) stem,
              LATERAL translate(stem, $9, $10) folded,
              LATERAL (VALUES (folded), (regexp_replace(folded, $11, '\\1'))) forms(form)
            WHERE form <> ''))
          || array_to_tsvector($8::text[])
        """,
        [file.workspace_id, file.id, file.version, part, body] ++
          [plain, Enum.join(latin, " "), pieces, from, to, Words.unstem()]
      )
  end

  ## The search

  @doc """
  The found rows of one page and the plan that marks their words, for `show/2`.
  `index` has the `schema` and `kinds`, the extensions of files that get read.
  """
  def find(q, p, index, question, page) do
    plan = Words.plan(question, stems(q, question))
    {from, to} = Words.folding()
    queries = for %{query: query} when is_binary(query) <- plan, do: "(#{query})"

    # PostgreSQL cannot know how much a question finds and expects one row. Comparing
    # every row with every other one would then take minutes. What has to go row by row,
    # like a lookup by the key, stands in a LATERAL with an OFFSET or a LIMIT.
    q.("SET LOCAL enable_nestloop = off", [])

    {sql, hosts} = sql(index.schema, p)

    params =
      [
        p.workspace_id,
        p.account_id,
        Enum.map(plan, & &1.name),
        Enum.map(plan, & &1.query),
        from,
        to,
        index.kinds,
        Enum.join(queries, " & "),
        question |> String.trim() |> Input.key(),
        (page - 1) * @page
      ]

    {q.(sql, params ++ hosts).rows, plan}
  end

  # One statement: whoever loses a right between two of them must not learn anything.
  #
  # `seen` is all that the account may see, and nothing else enters the search: not the
  # list, not the numbers, not the extracts. `hits` are the groups of words that a file
  # has in its name or its current text. All groups must be there, in any place.
  # Only the best of a great many are ranked by their text, and of a long document
  # only a few parts. The `path` needs no check: who may open something may see the names
  # of all folders above it.
  defp sql(schema, p) do
    columns = """
    n.id, n.root_id, n.parent_id, n.name, n.head, n.modified,
    translate(n.name_key, $5, $6) AS folded,
    CASE WHEN f.state <> 'working' THEN f.state
         WHEN n.head IS NOT NULL AND #{@extension} = ANY($7::text[]) THEN 'waiting' END AS state,
    CASE WHEN f.state IS NULL OR f.state = 'working'
         THEN translate(n.content_key, $5, $6) ELSE '' END AS content
    """

    join = """
    LEFT JOIN #{schema}.files AS f
      ON f.workspace_id = n.workspace_id AND f.file_id = n.id AND f.version = n.head
    """

    {visible, hosts} = Postgres.visible(p, columns, join, 10)

    sql = """
    WITH seen AS MATERIALIZED (#{visible}),
    asked AS MATERIALIZED (
      SELECT i, name, query::tsquery AS query
      FROM unnest($3::text[], $4::text[]) WITH ORDINALITY u(name, query, i)
    ),
    hits AS MATERIALIZED (
      SELECT s.id, a.i, 0 AS part FROM seen s JOIN asked a ON s.folded ~ a.name
      UNION ALL
      SELECT s.id, a.i, -1 FROM seen s JOIN asked a ON s.content <> '' AND s.content ~ a.name
      UNION ALL
      SELECT s.id, a.i, t.part
      FROM asked a CROSS JOIN LATERAL (
        SELECT file_id, version, part FROM #{schema}.texts
        WHERE workspace_id = $1 AND words @@ a.query OFFSET 0) t
      JOIN seen s ON s.id = t.file_id AND s.head = t.version
    ),
    places AS (
      SELECT id, part, bit_or(1 << (i::integer - 1)) AS groups FROM hits GROUP BY id, part
    ),
    found AS MATERIALIZED (
      SELECT id, bool_or(part = -1) AS fresh,
        bit_count(coalesce(bit_or(groups) FILTER (WHERE part = 0), 0)::bit(16)) AS names,
        (array_agg(part ORDER BY bit_count(groups::bit(16)) DESC, part)
          FILTER (WHERE part > 0))[1:#{@parts}] AS parts
      FROM places GROUP BY id HAVING bit_or(groups) = (1 << cardinality($3::text[])) - 1
    ),
    best AS MATERIALIZED (
      SELECT s.*, f.fresh, f.names, f.parts,
        strpos(s.folded, translate($9, $5, $6)) > 0 AS literal
      FROM found f JOIN seen s ON s.id = f.id
      ORDER BY literal DESC, f.names DESC, s.modified DESC, s.id LIMIT #{@page * @pages}
    ),
    page AS MATERIALIZED (
      SELECT b.*, r.part, row_number() OVER (
        ORDER BY b.literal DESC, b.names = cardinality($3::text[]) DESC,
          coalesce(r.rank, 0) + 0.05 * b.names DESC, b.modified DESC, b.id) AS place
      FROM best b LEFT JOIN LATERAL (
        SELECT t.part, ts_rank(t.words, $8::text::tsquery) AS rank FROM #{schema}.texts t
        WHERE t.workspace_id = $1 AND t.file_id = b.id AND t.version = b.head
          AND t.part = ANY(b.parts) ORDER BY rank DESC, t.part LIMIT 1
      ) r ON true ORDER BY place LIMIT #{@page} OFFSET $10
    )
    SELECT (SELECT count(*) FROM found), (SELECT count(*) FROM seen WHERE state = 'waiting'),
      g.id, g.root_id, g.parent_id, g.name, g.head, g.state, folders.path,
      CASE WHEN g.part IS NOT NULL THEN (
             SELECT t.body FROM #{schema}.texts t WHERE t.workspace_id = $1
               AND t.file_id = g.id AND t.version = g.head AND t.part = g.part)
           WHEN g.fresh THEN (
             SELECT convert_from(v.payload, 'UTF8') FROM perimetr_drive.versions v
             WHERE v.workspace_id = $1 AND v.file_id = g.id AND v.version = g.head)
      END
    FROM (VALUES (1)) one LEFT JOIN page g ON true
    LEFT JOIN LATERAL (
      WITH RECURSIVE up(parent_id, path) AS (
        SELECT g.parent_id, ARRAY[g.name]
        UNION ALL
        SELECT a.parent_id, a.name || up.path FROM up CROSS JOIN LATERAL (
          SELECT parent_id, name FROM perimetr_drive.nodes
          WHERE workspace_id = $1 AND id = up.parent_id OFFSET 0) a
      )
      SELECT path FROM up WHERE parent_id IS NULL
    ) folders ON g.id IS NOT NULL
    ORDER BY g.place
    """

    {sql, hosts}
  end

  @doc "What `find/5` answers, with extracts instead of texts."
  def show([[total, waiting | _] | _] = rows, plan) do
    items =
      for [_, _, id, root, parent, name, head, state, path, body] when is_binary(id) <- rows do
        %{
          id: id,
          root_id: root,
          parent_id: parent,
          name: name,
          version: head,
          kind: if(head, do: :file, else: :folder),
          path: path,
          state: state && String.to_existing_atom(state),
          snippet: snippet(body, plan)
        }
      end

    %{total: total, waiting: waiting, items: items}
  end

  # Nothing to show when only the name matches.
  defp snippet(nil, _), do: []

  defp snippet(body, plan) do
    parts = Words.extract(body, plan)
    if List.keymember?(parts, :hit, 0), do: parts, else: []
  end

  # What the dictionaries make of the words of a question, with their own letters.
  defp stems(q, question) do
    asked =
      for %{typed: typed, words: words} <- Words.ask(question),
          {typed, word} <- Enum.zip(typed, words),
          dictionary <- dictionaries(typed),
          do: {dictionary, typed, word}

    found =
      q.(
        """
        SELECT ts_lexize(dictionary::regdictionary, word)
        FROM unnest($1::text[], $2::text[]) WITH ORDINALITY u(dictionary, word, i) ORDER BY i
        """,
        [Enum.map(asked, &elem(&1, 0)), Enum.map(asked, &elem(&1, 1))]
      ).rows

    asked
    |> Enum.zip(found)
    |> Enum.group_by(fn {{_, _, word}, _} -> word end, fn {{dictionary, _, _}, [stems]} ->
      {dictionary, stems}
    end)
    |> Map.new(fn {word, answers} ->
      if List.keymember?(answers, [], 1),
        do: {word, :stop},
        else: {word, Enum.flat_map(answers, &forms/1)}
    end)
  end

  defp forms({_, nil}), do: []

  defp forms({"pg_catalog.turkish_stem", stems}),
    do: Enum.flat_map(stems, &(&1 |> Words.fold() |> Words.turkish()))

  defp forms({_, stems}), do: Enum.map(stems, &Words.fold/1)

  defp dictionaries(word) do
    cond do
      word =~ ~r/\A[а-я]+\z/u -> ["pg_catalog.russian_stem"]
      word =~ ~r/\A[a-z]+\z/ -> ["pg_catalog.english_stem", "pg_catalog.turkish_stem"]
      word =~ ~r/\A[a-zşğıöüçâîû]+\z/u -> ["pg_catalog.turkish_stem"]
      true -> []
    end
  end
end
