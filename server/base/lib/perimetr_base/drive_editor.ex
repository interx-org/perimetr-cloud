defmodule PerimetrBase.DriveEditor do
  @moduledoc false
  alias PerimetrBase.{ClientRules, DB, Drive, DriveRender, DriveSlots, Gate, Repo}
  alias PerimetrDrive, as: D
  alias PerimetrDrive.Postgres

  @limit 1_048_576
  @failure {:error, :unavailable}
  @page 50
  @restored "drive.docs.restored"

  def open(ctx, id, version, engine \\ &request/3) do
    DriveSlots.run(:edit, ctx.user["id"], fn ->
      with {:ok, file, code} <- writable(ctx.session, id, version),
           {:ok, source} <- read(ctx.session, file),
           {:ok, fields} <- engine.(code, source, nil),
           true <- valid_fields?(code, fields),
           {:ok, ^file, ^code} <- writable(ctx.session, id, version) do
        {:ok, file, fields, ticket(ctx.session, file, System.system_time(:second))}
      else
        {:error, _} = err -> err
        _ -> @failure
      end
    end)
  end

  def save(ctx, id, version, token, values, engine \\ &request/3) do
    DriveSlots.run(:edit, ctx.user["id"], fn ->
      with {:ok, file, code} <- writable(ctx.session, id, version),
           :ok <- verify(ctx.session, file, token),
           :ok <- validate(code, values),
           {:ok, source} <- read(ctx.session, file),
           {:ok, <<"PK", 3, 4, _::binary>> = changed}
           when byte_size(changed) <= @limit and changed != source <-
             engine.(code, source, values),
           {:ok, ^file, ^code} <- writable(ctx.session, id, version),
           :ok <- verify(ctx.session, file, token) do
        publish(ctx.session, file, changed)
      else
        {:error, _} = err -> err
        {:ok, _, _} -> {:error, :conflict}
        _ -> @failure
      end
    end)
  end

  # Drive rechecks the principal, write rights, DAV locks and head in
  # its publication transaction. The store adds attribution atomically.
  def publish(session, file, bytes),
    do: D.upload_version(handle(file), session, file.id, file.version, bytes)

  # The same guarantees for staged blocks. Sealing, append, audit and receipt
  # share one transaction, so a rejected publication leaves the upload staged.
  # The upload may also hold edits of a peer, {web session, account ID}. The peer
  # must still be able to write this file when the version is appended. `silent` says that
  # they have not changed anything since the last save.
  def publish_upload(session, file, total, upload, peer \\ nil, silent \\ false) do
    target = {:version, file.id, file.version}
    D.publish(handle({:staged, file, upload, peer, silent}), session, target, total, upload)
  end

  # The whole content from a page of ours. The mark names that page, so that the
  # history can show its many saves as one, nil leaves every save visible. The
  # version it starts from is noted too.
  def publish_page(ctx, file, bytes, page) do
    target = {:version, file.id, file.version}
    mark = page_event(ctx.workspace, file.id, page)
    started = page && DB.rows(Repo, "SELECT 1 FROM audit WHERE event=$1 LIMIT 1", [mark]) != []

    with :ok <- if(started, do: :ok, else: opened(ctx.session, file)),
         {:ok, upload} <- stage_all(handle(file), ctx.session, target, bytes) do
      D.publish(handle({:page, file, page}), ctx.session, target, byte_size(bytes), upload)
    end
  end

  def stage_all(d, session, target, bytes) do
    with {:ok, %{id: upload}} <- D.begin_upload(d, session, target, byte_size(bytes), :fresh),
         :ok <- stage_blocks(d, session, upload, 0, bytes),
         do: {:ok, upload}
  end

  defp stage_blocks(_, _, _, _, ""), do: :ok

  defp stage_blocks(d, session, upload, at, bytes) do
    size = min(byte_size(bytes), @limit)
    <<block::binary-size(^size), rest::binary>> = bytes

    with {:ok, next} <- D.chunk(d, session, upload, at, block),
         do: stage_blocks(d, session, upload, next, rest)
  end

  # Versions that a later one of the same page followed within the same ten
  # minutes. They stay stored and can be restored, the history only skips them.
  def folded(workspace, id, versions) do
    prefix = page_event(workspace, id, "")

    sql = """
    SELECT target, event, actor, left(utc, 15) AS slot FROM audit
    WHERE starts_with(event,$1) AND target = ANY($2::bigint[])
    """

    wanted = Enum.flat_map(versions, &[&1.version, &1.version + 1])
    marks = Map.new(DB.rows(Repo, sql, [prefix, wanted]), &Map.pop!(&1, "target"))
    for {v, mark} <- marks, marks[v + 1] == mark, into: MapSet.new(), do: v
  end

  defp page_event(workspace, id, page), do: Enum.join(["drive.page", workspace, id, page], ".")

  # What became of one publish_upload whose reply was lost. The original may have
  # been renamed, moved or replaced since. This takes the lock of publication, so
  # an unfinished commit is waited for. `total` is nil unless the caller's grant
  # still holds this upload. Without proof either way the answer is a conflict.
  def outcome(session, id, upload, expected, total) do
    Postgres.transaction(Repo, fn query ->
      with {:ok, p} <- Drive.locked_person(query, session),
           {%{kind: :file} = file, level} when level in [:owner, :write] <-
             Postgres.node(query, p, id) do
        find_outcome(query, p, file, upload, expected + 1, total)
      else
        nil -> {:error, :not_found}
        {%{kind: :file}, :read} -> {:error, :forbidden}
        _ -> {:error, :unauthorized}
      end
    end)
  end

  defp find_outcome(query, p, %{id: id} = file, upload, version, total) do
    actor = String.to_integer(p.account_id)
    event = receipt_event(p.workspace_id, id, upload)

    case DB.rows(Repo, "SELECT actor,target FROM audit WHERE event=$1", [event]) do
      [%{"actor" => ^actor, "target" => ^version}] ->
        {:ok, {:committed, file}}

      [] when is_integer(total) ->
        case staging({query, nil}, p, nil, {:id, upload}) do
          %{anchor: ^id, total: ^total, offset: ^total} -> {:ok, :staged}
          _ -> {:error, :conflict}
        end

      _ ->
        {:error, :conflict}
    end
  end

  def docs_handle(file), do: handle(file)

  # The version a person starts from, in the transaction that finds it current.
  def opened(session, %{id: id} = file) do
    Postgres.transaction(Repo, fn query ->
      with {:ok, p} <- Drive.locked_person(query, session),
           {^file, level} when level in [:owner, :write] <- Postgres.node(query, p, id) do
        event = opened_event(p.workspace_id, id)
        1 = DB.audit(Repo, String.to_integer(p.account_id), event, file.version)
        :ok
      else
        {:error, _} = error -> error
        {^file, _} -> {:error, :forbidden}
        _ -> {:error, :conflict}
      end
    end)
  end

  # A new version with the content of an older one. Drive checks write access, the
  # DAV lock and the head. The authors in between are checked in its transaction.
  def rollback(session, id, source, expected, confirmed) do
    with true <- D.Input.node_id?(id) and source in 1..2_147_483_647 and source < expected,
         {:ok, {%{kind: :file} = file, _}} <- D.rights(Drive.handle(), session, id) do
      D.restore(handle({:rollback, file, source, confirmed}), session, id, source, expected)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_input}
    end
  end

  # One page of history, newest first. A time or an author is present only if it
  # was stored: neither uploads nor DAV writes leave them.
  # Where only one version an hour is left, a page may find none. Then it goes on.
  def history(ctx, id, before) do
    with {:ok, %{versions: [], before: next}} when next != nil <- history_page(ctx, id, before),
         do: history(ctx, id, next)
  end

  defp history_page(ctx, id, before) do
    d = Drive.handle()

    with true <- D.Input.node_id?(id),
         {:ok, {%{kind: :file} = file, level}} <- D.rights(d, ctx.session, id),
         last = min(before || file.version + 1, file.version + 1),
         start = max(last - 1 - @page, 0),
         {:ok, rows} <- D.versions(d, ctx.session, id, start) do
      actor = ctx.user["id"]
      event = opened_event(ctx.workspace, id)
      facts = facts(ctx.workspace, id, start, last - 1)
      own = "SELECT DISTINCT target FROM audit WHERE event=$1 AND actor=$2 AND target > $3"
      opened = MapSet.new(DB.rows(Repo, own, [event, actor, start]), & &1["target"])

      point =
        DB.one(
          Repo,
          "SELECT target AS version, utc AS time FROM audit WHERE event=$1 AND actor=$2 ORDER BY id DESC LIMIT 1",
          [event, actor]
        )

      folded = folded(ctx.workspace, id, rows)

      versions =
        for %{version: v, size: size} <- Enum.reverse(rows), v < last, v not in folded do
          known = Map.get(facts, v, %{author: nil, time: nil, coauthors: [], restored: nil})
          Map.merge(known, %{version: v, size: size, opened: v in opened})
        end

      {:ok,
       %{
         id: id,
         name: file.name,
         head: file.version,
         write: level in [:owner, :write],
         point: point,
         restored: restored(ctx.workspace, id, file.version),
         versions: versions,
         before: if(start > 0, do: start + 1)
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_input}
    end
  end

  def names(accounts) do
    sql = "SELECT name FROM #{everyone()} u WHERE id = ANY($1::bigint[]) ORDER BY name, id"
    for %{"name" => name} <- DB.rows(Repo, sql, [accounts]), do: name
  end

  # Only employees read what comes from here, so a person of a client has their real name
  # and that of the client.
  defp everyone do
    clients = DB.clients_schema!(Repo)

    """
    (SELECT id,name FROM users UNION ALL SELECT p.id,p.name || ' (' || c.name || ')'
     FROM #{clients}.people p JOIN #{clients}.clients c ON c.id=p.client_id)
    """
  end

  # What the audit knows about the versions from + 1 to last, by version.
  defp facts(workspace, id, from, last) do
    edits =
      DB.rows(
        Repo,
        """
        SELECT a.target, a.utc, u.name FROM audit a LEFT JOIN #{everyone()} u ON a.actor = u.id
        WHERE a.event = $1 AND a.target > $2 AND a.target <= $3
        """,
        [event(workspace, id), from, last]
      )

    sources = Map.new(marks(@restored, workspace, id, from, last))
    others = Enum.group_by(coauthors(workspace, id, from, last), &elem(&1, 0), &elem(&1, 1))

    Map.new(edits, fn %{"target" => v, "utc" => time, "name" => name} ->
      coauthors = names(Map.get(others, v, []))
      {v, %{author: name, time: time, coauthors: coauthors, restored: sources[v]}}
    end)
  end

  defp restored(workspace, id, version),
    do: Map.new(marks(@restored, workspace, id, version - 1, version))[version]

  defp coauthors(workspace, id, from, last),
    do: marks("drive.docs.coauthor", workspace, id, from, last)

  # Events whose last part is a number, as {version, number}. A coauthor event ends
  # with an account or "none", a restore with its source.
  defp marks(kind, workspace, id, from, last) do
    sql =
      "SELECT event, target FROM audit WHERE starts_with(event,$1) AND target > $2 AND target <= $3"

    for %{"event" => event, "target" => version} <-
          DB.rows(Repo, sql, [Enum.join([kind, workspace, id, ""], "."), from, last]),
        {number, ""} <- [event |> String.split(".") |> List.last() |> Integer.parse()],
        do: {version, number}
  end

  defp opened_event(workspace, id), do: Enum.join(["drive.docs.opened", workspace, id], ".")

  defp handle(file) do
    %{
      Drive.handle({Repo, file}, __MODULE__)
      | store: __MODULE__,
        outside: PerimetrBase.ClientEdits
    }
  end

  defp writable(s, id, version) do
    with true <- D.Input.node_id?(id) and version in 1..2_147_483_647,
         {:ok, {file, level}} <- D.rights(Drive.handle(), s, id) do
      code = DriveRender.format(file.name)

      cond do
        level not in [:owner, :write] -> {:error, :forbidden}
        file.kind != :file or code not in [?W, ?X] -> {:error, :invalid_input}
        file.version != version -> {:error, :conflict}
        true -> {:ok, file, code}
      end
    else
      {:error, _} = err -> err
      _ -> {:error, :invalid_input}
    end
  end

  def read(s, file) do
    d = Drive.handle()

    with {:ok, %{size: size}} <- D.open_file(d, s, file.id, file.version) do
      cond do
        size > @limit ->
          {:error, :too_large}

        size == 0 ->
          {:error, :unsupported}

        true ->
          case D.read_chunk(d, s, file.id, file.version, 0, size) do
            {:ok, bytes} when byte_size(bytes) == size -> {:ok, bytes}
            {:error, _} = err -> err
            _ -> @failure
          end
      end
    end
  end

  defp ticket(session, file, time) do
    data = :erlang.term_to_binary({:drive_edit, session, file.id, file.version, file.name, time})
    mac = :crypto.mac(:hmac, :sha256, Gate.key(), data)
    Base.url_encode64(<<time::64, mac::binary>>, padding: false)
  end

  defp verify(s, file, token) do
    with true <- is_binary(token) and byte_size(token) == 54,
         {:ok, <<time::64, _::binary-size(32)>>} <- Base.url_decode64(token, padding: false),
         true <- (System.system_time(:second) - time) in 0..900,
         true <- Plug.Crypto.secure_compare(ticket(s, file, time), token) do
      :ok
    else
      _ -> {:error, :forbidden}
    end
  end

  defp validate(code, values) do
    if is_map(values) and valid_fields?(code, Enum.map(values, fn {k, v} -> [k, v] end)),
      do: :ok,
      else: {:error, :invalid_input}
  end

  defp valid_fields?(code, fields) when is_list(fields) and length(fields) in 1..64 do
    pattern = if code == ?W, do: ~r/\Ap[1-9][0-9]?\z/, else: ~r/\A[A-Z]{1,2}[1-9][0-9]{0,3}\z/

    Enum.all?(fields, fn
      [key, value] when is_binary(key) and is_binary(value) ->
        Regex.match?(pattern, key) and String.valid?(value) and byte_size(value) <= 4096 and
          not Regex.match?(~r/[\x00-\x1f\x7f]/, value)

      _ ->
        false
    end) and length(Enum.uniq_by(fields, &hd/1)) == length(fields) and
      Enum.sum(for [_, v] <- fields, do: byte_size(v)) <= 8192
  end

  defp valid_fields?(_, _), do: false

  defp request(code, source, values) do
    json = if values, do: Jason.encode!(values), else: ""
    opts = [:binary, packet: 4, packet_size: @limit + 1, active: false, send_timeout: 5000]

    with {:ok, port, key} <-
           DriveRender.config(
             System.get_env("CLOUD_EDITOR_PORT"),
             System.get_env("CLOUD_EDITOR_KEY")
           ),
         {:ok, socket} <- :gen_tcp.connect({127, 0, 0, 1}, port, opts, 3000) do
      try do
        with :ok <- :gen_tcp.send(socket, [key, <<code, byte_size(json)::32>>, json, source]),
             {:ok, reply} <- :gen_tcp.recv(socket, 0, 50_000) do
          case reply do
            "O" <> data when is_nil(values) and byte_size(data) <= 32768 ->
              case Jason.decode(data) do
                {:ok, fields} -> {:ok, fields}
                _ -> @failure
              end

            "O" <> data when is_map(values) ->
              {:ok, data}

            "I" ->
              {:error, :unsupported}

            "B" ->
              {:error, :busy}

            _ ->
              @failure
          end
        else
          _ -> @failure
        end
      after
        :gen_tcp.close(socket)
      end
    else
      _ -> @failure
    end
  end

  # Limit the adapter to upload_version and publish. It uses the same transaction and
  # PostgreSQL implementation as the rest of Drive.
  # Carry the original descriptor through the transaction as well. DAV can
  # rename a node without changing its head between rights and publication.
  defdelegate interface(), to: Drive
  def current_principal({Repo, _}, session), do: Drive.current_principal(Repo, session)
  def active_account({Repo, _}, workspace, id), do: Drive.active_account(Repo, workspace, id)

  def transaction({Repo, expected}, fun) do
    Postgres.transaction(Repo, fn query -> fun.({query, expected}) end)
  end

  def lock({query, _}, workspace), do: Postgres.lock(query, workspace)
  def hosts({query, _}, principal), do: Postgres.hosts(query, principal)
  def node({query, _}, principal, id), do: Postgres.node(query, principal, id)
  def covering({query, _}, principal, file), do: Postgres.covering(query, principal, file)

  # Distinct from ordinary web (nil) and DAV (hex root) upload scopes.
  @docs_scope "docs:private"
  def cleanup({query, _}, p), do: Postgres.cleanup(query, p)

  def start_upload({query, _}, p, %{scope: nil} = u),
    do: Postgres.start_upload(query, p, %{u | scope: @docs_scope})

  def stage({query, _}, p, u, bytes, digest), do: Postgres.stage(query, p, u, bytes, digest)

  def staging({query, _}, principal, nil, key),
    do: Postgres.staging(query, principal, @docs_scope, key)

  def block({query, _}, principal, id, start), do: Postgres.block(query, principal, id, start)

  def discard({query, %{id: id}}, p, %{scope: @docs_scope, anchor: id} = u),
    do: Postgres.discard(query, p, u)

  def seal({query, _}, principal, upload), do: Postgres.seal(query, principal, upload)

  # Used by a rollback only. It reads the older version in the same transaction.
  def fetch({query, {:rollback, _, _, _}}, principal, file, version),
    do: Postgres.fetch(query, principal, file, version)

  def append({query, {:rollback, expected, source, confirmed}}, principal, file, bytes) do
    unless confirmed or expected != file, do: check_authors!(principal, file, source)

    with :ok <- append({query, expected}, principal, file, bytes) do
      event = Enum.join([@restored, principal.workspace_id, file.id, source], ".")
      1 = DB.audit(Repo, String.to_integer(principal.account_id), event, file.version + 1)
      :ok
    end
  end

  def append({query, {:staged, expected, upload, peer, silent}}, principal, file, bytes) do
    if expected == file, do: check_peer!(query, principal, file, peer)

    if superseded?(principal, file.id, upload, file.version) do
      :stale
    else
      with :ok <- append({query, expected}, principal, file, bytes),
           :ok <- receipt(principal, file.id, upload, file.version + 1, peer) do
        helped(principal, file, bytes, if(silent, do: nil, else: peer))
      end
    end
  end

  def append({query, {:page, expected, page}}, principal, file, bytes) do
    with :ok <- append({query, expected}, principal, file, bytes) do
      event = page_event(principal.workspace_id, file.id, page)
      actor = String.to_integer(principal.account_id)
      if page, do: 1 = DB.audit(Repo, actor, event, file.version + 1)
      :ok
    end
  end

  def append({_, expected}, _, file, _) when expected != file, do: :stale

  def append({query, _}, principal, file, bytes) do
    with :ok <- Postgres.append(query, principal, file, bytes),
         do: attribute(principal, file.id, file.version + 1)
  end

  # The Drive tells about the work of whoever submits it, and knows nobody else.
  defp helped(_, _, _, nil), do: :ok
  defp helped(%{account_id: same}, _, _, {_, same}), do: :ok

  defp helped(principal, file, bytes, {_, account}) do
    size = with {:blob, _, size} <- bytes, do: size
    size = if is_binary(size), do: byte_size(size), else: size
    ClientRules.helped(principal, file, "edit", size, account)
  end

  # Runs under the workspace lock and the shared settings lock of the publication,
  # so neither the peer's rights nor its session can change before the commit.
  # Drive's append has no result for a refusal. Roll back as Postgres.transaction does.
  defp check_peer!(_, _, _, nil), do: :ok

  defp check_peer!(query, %{workspace_id: workspace}, file, {session, account}) do
    with {:ok, %{workspace_id: ^workspace, account_id: ^account} = p} <-
           Drive.person(query, session),
         {^file, level} when level in [:owner, :write] <- Postgres.node(query, p, file.id) do
      :ok
    else
      _ -> Repo.rollback({:drive, :forbidden})
    end
  end

  # Versions that would leave the head with this rollback and hold the work of
  # others, or have no stored author. The person must have seen the names.
  defp check_authors!(
         %{workspace_id: workspace, account_id: account},
         %{id: id, version: head},
         source
       ) do
    me = String.to_integer(account)
    sql = "SELECT actor, target FROM audit WHERE event=$1 AND target > $2 AND target <= $3"
    edits = DB.rows(Repo, sql, [event(workspace, id), source, head])
    unknown = head - source - length(Enum.uniq_by(edits, & &1["target"]))
    peers = for {_, account} <- coauthors(workspace, id, source, head), do: account
    others = Enum.uniq(Enum.map(edits, & &1["actor"]) ++ peers) -- [me]

    if others != [] or unknown > 0,
      do: Repo.rollback({:drive, {:others, %{names: names(others), unknown: unknown}}})
  end

  # Call only inside the transaction that adds this version.
  def attribute(principal, id, version) do
    event = event(principal.workspace_id, id)
    1 = DB.audit(Repo, String.to_integer(principal.account_id), event, version)
    :ok
  end

  @doc "Notes which transfer has made this version, in the transaction that adds it."
  def brought(_, _, nil), do: :ok

  def brought(principal, node, upload) do
    event = brought_event(principal.workspace_id, upload) <> node.id
    1 = DB.audit(Repo, String.to_integer(principal.account_id), event, node.version)
    :ok
  end

  @doc "The file and the version that this transfer of this person has made, or `nil`."
  def brought(ctx, upload) do
    prefix = brought_event(ctx.workspace, upload)
    sql = "SELECT event, target FROM audit WHERE starts_with(event,$1) AND actor=$2 LIMIT 1"

    with [%{"event" => event, "target" => version}] <-
           DB.rows(Repo, sql, [prefix, ctx.user["id"]]),
         do: {String.replace_prefix(event, prefix, ""), version},
         else: (_ -> nil)
  end

  defp brought_event(workspace, upload),
    do: Enum.join(["drive.brought", workspace, upload, ""], ".")

  defp event(workspace, id), do: "drive.edit." <> workspace <> "." <> id

  # The seal in the same transaction spends the upload, so each has one receipt
  # at most. A small upload leaves no other trace of its ID. The marker beside it
  # names the peer account, or none, and never a session.
  defp receipt(principal, id, upload, version, peer) do
    actor = String.to_integer(principal.account_id)
    1 = DB.audit(Repo, actor, receipt_event(principal.workspace_id, id, upload), version)
    1 = DB.audit(Repo, actor, coauthor_event(principal, id, upload, peer), version)
    :ok
  end

  # The first version of a separate copy, with work of somebody else in it.
  def with_coauthor(principal, id, request, account) do
    event = coauthor_event(principal, id, request, {nil, account})
    1 = DB.audit(Repo, String.to_integer(principal.account_id), event, 1)
    :ok
  end

  # Whether the receipt of this upload was committed with exactly this peer. A
  # receipt older than the markers has none, so its authors stay unproven.
  def coauthored?(principal, id, upload, version, peer) do
    sql = "SELECT 1 FROM audit WHERE event=$1 AND actor=$2 AND target=$3 LIMIT 1"
    event = coauthor_event(principal, id, upload, peer)
    DB.rows(Repo, sql, [event, String.to_integer(principal.account_id), version]) != []
  end

  # Another grant of the publisher's own account is no second author.
  defp coauthor_event(%{workspace_id: workspace, account_id: account}, id, upload, peer) do
    other =
      case peer do
        {_, other} when other != account -> other
        _ -> "none"
      end

    Enum.join(["drive.docs.coauthor", workspace, id, upload, other], ".")
  end

  # Neither a workspace nor an ID contains a dot.
  defp receipt_event(workspace, id, upload),
    do: Enum.join(["drive.docs.receipt", workspace, id, upload], ".")

  # The edits of this staged upload are in a recovery copy, so publish_upload must
  # refuse it from now on. Call only under the workspace lock, in the transaction
  # that publishes or replays the copy. The marker binds the caller's own account
  # and the version. It cannot stop an upload of another author, file or version.
  def supersede(_, _, nil, _), do: :ok

  def supersede(principal, id, upload, version) do
    unless superseded?(principal, id, upload, version) do
      event = superseded_event(principal.workspace_id, id, upload)
      1 = DB.audit(Repo, String.to_integer(principal.account_id), event, version)
    end

    :ok
  end

  defp superseded?(principal, id, upload, version) do
    sql = "SELECT 1 FROM audit WHERE event=$1 AND actor=$2 AND target=$3 LIMIT 1"
    event = superseded_event(principal.workspace_id, id, upload)
    DB.rows(Repo, sql, [event, String.to_integer(principal.account_id), version]) != []
  end

  defp superseded_event(workspace, id, upload),
    do: Enum.join(["drive.docs.superseded", workspace, id, upload], ".")

  @doc "Who has made these versions of a file: the `author`, the `time` and the `coauthors`."
  def authors(_, _, []), do: %{}

  def authors(ctx, file, versions) do
    # Called only after Drive.versions has authorized these version numbers.
    {first, last} = versions |> Enum.map(& &1.version) |> Enum.min_max()
    facts(ctx.workspace, file.id, first - 1, last)
  end
end
