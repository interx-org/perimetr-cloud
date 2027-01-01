defmodule PerimetrBase.DriveRecovery do
  @moduledoc false
  # Drive store for one purpose: publish an editor's staged blocks as a new file
  # beside an original that changed. It has no append, move or remove, so it
  # cannot touch the original. Drive resolves the session, rights, original,
  # folder, lock and name again under the workspace lock that publishes the copy.
  alias PerimetrBase.{ClientRules, Clients, DB, Drive, DriveDocs, DriveEditor, Repo}
  alias PerimetrDrive.Postgres

  # Distinct from web (nil), DAV (hex root) and ordinary editor uploads.
  @scope "docs:recovery"

  def handle, do: %{Drive.handle() | store: __MODULE__, outside: PerimetrBase.ClientEdits}

  # The blocks may also hold edits of a peer, {web session, account ID}. No call on
  # this handle succeeds unless the peer may write the original.
  # Only a publication carries a claim. It commits one durable receipt with the
  # copy, or nothing if that request already has one:
  # %{version: original version, request: ID, upload: normal upload or nil,
  #   restart: whether the caller lost its grants}, and perhaps silent: true if the peer has
  # changed nothing.
  def handle(original, author, peer, claim \\ nil),
    do: %{
      Drive.handle({Repo, {original, author, peer, claim}}, __MODULE__)
      | store: __MODULE__,
        outside: PerimetrBase.ClientEdits
    }

  defdelegate interface(), to: Drive

  # The owner of the folder keeps work of a client as a copy. Its name does not say that an
  # employee has made it.
  def current_principal({Repo, {_, _, _, %{left: %{asked: true}}}}, session) do
    with {:ok, p} <- Drive.current_principal(Repo, session),
         do: {:ok, %{p | display_name: Drive.role(true)}}
  end

  def current_principal({Repo, _}, session), do: Drive.current_principal(Repo, session)
  def active_account({Repo, _}, workspace, id), do: Drive.active_account(Repo, workspace, id)

  # The last statements before the commit, under the workspace lock and the shared
  # settings lock of the operation. A refusal rolls back all of its effects.
  def transaction({Repo, {original, author, peer, claim}}, fun) do
    Postgres.transaction(Repo, fn query ->
      with {:ok, value} = result <- fun.(query),
           :ok <- check_peer(query, original, author, peer),
           :ok <- claim(query, original, author, peer, claim, value),
           do: result
    end)
  end

  def transaction(repo, fun), do: Postgres.transaction(repo, fun)

  # What a request has already published, for authors who may still write the
  # original. This takes the lock of publication, so an unfinished
  # commit is waited for. {:ok, nil} means nothing was published. A copy may be
  # older than the claim that names its normal upload. Reporting it settles that
  # upload too, so the marker commits before the caller sees the copy.
  def prior(original, author, peer, claim) do
    Postgres.transaction(Repo, fn query ->
      with {:ok, p} <- Drive.locked_person(query, author),
           :ok <- writable(query, p, original),
           :ok <- check_peer(query, original, author, peer),
           :ok <- check_left(query, p, original, claim) do
        with {:ok, {:copy, _}} = found <- find(query, p, original, peer, claim),
             :ok <- DriveEditor.supersede(who(p, claim), original, claim.upload, claim.version),
             do: found
      else
        {:error, reason} when reason in [:not_found, :forbidden] -> {:error, reason}
        _ -> {:error, :unauthorized}
      end
    end)
  end

  # Whether the person may put a file beside this one, and the file of the new format
  # that was already made from this version, if it is still there for the person.
  def converted(session, file) do
    Postgres.transaction(Repo, fn query ->
      with {:ok, p} <- Drive.locked_person(query, session),
           {^file, _} <- Postgres.node(query, p, file.id) do
        write = writable(query, p, file.id) == :ok and folder?(query, p, file.parent_id)
        {:ok, %{write: write, copy: made(query, p, file.id, file.version)}}
      else
        nil -> {:error, :not_found}
        {%{}, _} -> {:error, :conflict}
        _ -> {:error, :unauthorized}
      end
    end)
  end

  # Publishes the file of the new format, once for each version of the old one.
  def convert(session, file, ext, bytes) do
    target = {:beside, file, ext}

    with {:ok, upload} <- DriveEditor.stage_all(handle(), session, target, bytes),
         d = handle(file.id, session, nil, %{converted: file.version}),
         {:ok, new} <- PerimetrDrive.publish(d, session, target, byte_size(bytes), upload) do
      {:ok, %{id: new.id, name: new.name, made: true}}
    else
      # Somebody was faster.
      {:error, :conflict} ->
        with {:ok, %{copy: %{} = copy}} <- converted(session, file),
             do: {:ok, Map.put(copy, :made, false)},
             else: (_ -> {:error, :conflict})

      error ->
        error
    end
  end

  defp made(query, p, original, version) do
    prefix = converted_event(p, original, version, "")
    sql = "SELECT event FROM audit WHERE starts_with(event,$1) ORDER BY id DESC"

    Enum.find_value(DB.rows(Repo, sql, [prefix]), fn %{"event" => event} ->
      id = String.replace_prefix(event, prefix, "")

      case Postgres.node(query, p, id) do
        {%{kind: :file, name: name}, _} ->
          if DriveDocs.mode(name) == :edit, do: %{id: id, name: name}

        _ ->
          nil
      end
    end)
  end

  defp converted_event(p, original, version, id),
    do: Enum.join(["drive.converted", p.workspace_id, original, version, id], ".")

  # The content of a page of ours, based on `version` of a file that changed since.
  # The same content of the same person gets one copy, however often it is sent. It has no
  # name if the person does not see it.
  def copy(session, file, version, bytes) do
    request = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    claim = %{version: version, request: request, upload: nil, restart: false}
    target = {:beside, %{file | version: version}}

    with {:ok, nil} <- prior(file.id, session, nil, claim),
         {:ok, upload} <- DriveEditor.stage_all(handle(), session, target, bytes) do
      d = handle(file.id, session, nil, claim)

      with {:ok, copy} <- PerimetrDrive.publish(d, session, target, byte_size(bytes), upload),
           do: {:ok, told(copy)}
    else
      {:ok, {:copy, copy}} -> {:ok, copy}
      {:ok, _} -> {:error, :conflict}
      error -> error
    end
  end

  # A record of edits that were never published, for the owner of the folder. One of the
  # authors is an employee who can write here no more: they have left, or their folder has
  # gone to a colleague. So the authors never meet again, and nobody else could settle it.
  # Work of a client waits for the client, whose rights come back with them, until the owner
  # does not want to wait any longer: then the record is `asked` for, see DriveWaiting.
  def left(session, file, record, bytes) do
    %{version: version, request: request, upload: upload, authors: authors} = record
    [submitter | others] = [record.submitter | authors -- [record.submitter]]
    left = %{submitter: submitter, other: List.first(others), asked: record[:asked] == true}
    claim = %{version: version, request: request, upload: upload, restart: true, left: left}
    # The mark keeps the target different from every node, see DriveDocs.
    former = Map.merge(file, %{version: version, name: record.name, restart: true})
    target = {:beside, former}

    with true <- version <= file.version || {:error, :conflict},
         {:ok, nil} <- prior(file.id, session, nil, claim),
         {:ok, upload} <- DriveEditor.stage_all(handle(), session, target, bytes),
         d = handle(file.id, session, nil, claim),
         {:ok, copy} <- PerimetrDrive.publish(d, session, target, byte_size(bytes), upload) do
      {:ok, told(copy)}
    else
      {:ok, {:committed, version}} -> {:ok, %{state: :committed, version: version}}
      {:ok, {:copy, copy}} -> {:ok, copy}
      error -> error
    end
  end

  defp check_left(query, p, original, %{left: %{submitter: submitter, other: other} = left}) do
    who = Enum.filter([submitter, other], & &1)
    asked = left.asked and Enum.any?(who, &Clients.outside?/1)

    with {%{kind: :file}, :owner} <- Postgres.node(query, p, original),
         true <- asked or Enum.any?(who, &left?(query, p, original, &1)),
         do: :ok,
         else: (_ -> {:error, :forbidden})
  end

  defp check_left(_, _, _, _), do: :ok

  defp left?(query, p, original, account) do
    cond do
      Clients.outside?(account) -> false
      not (account =~ ~r/\A[1-9][0-9]{0,17}\z/) -> false
      true -> gone?(query, p, original, account)
    end
  end

  defp gone?(query, %{workspace_id: w}, original, account) do
    case Drive.active_account(Repo, w, account) do
      {:ok, principal} ->
        writable(query, Map.merge(principal, %{scope: nil}), original) != :ok

      _ ->
        true
    end
  end

  # Whose request it is: that of the caller, or of whoever left it behind.
  defp who(p, %{left: %{submitter: account}}), do: %{p | account_id: account}
  defp who(p, _), do: p

  defp with_whom(_, %{left: %{other: nil}}), do: nil
  defp with_whom(_, %{left: %{other: account}}), do: {nil, account}
  defp with_whom(peer, _), do: peer

  @doc "What the author of a new copy is told. Without a folder it lies where they see nothing."
  def told(%{parent_id: nil} = copy), do: Map.take(copy, [:id, :version])
  def told(copy), do: Map.take(copy, [:id, :version, :name])

  # Enough to keep an edit beside the original, see the target `:beside` of the Drive.
  defp writable(query, p, id) do
    case Postgres.node(query, p, id) do
      {%{kind: :file}, level} when level in [:owner, :write] -> :ok
      nil -> {:error, :not_found}
      _ -> {:error, :forbidden}
    end
  end

  # A file of another format is made to be opened, so it needs the folder too.
  defp folder?(query, p, id),
    do: match?({_, level} when level in [:owner, :write], Postgres.node(query, p, id))

  # Drive has checked the author. The peer must share the workspace it locked.
  defp check_peer(_, _, _, nil), do: :ok

  defp check_peer(query, original, author, {session, account}) do
    with {:ok, %{workspace_id: workspace}} <- Drive.person(query, author),
         {:ok, %{workspace_id: ^workspace, account_id: ^account} = p} <-
           Drive.person(query, session),
         :ok <- writable(query, p, original) do
      :ok
    else
      _ -> {:error, :forbidden}
    end
  end

  # The audit has no unique key. The workspace lock makes this check and the
  # insert of the receipt one step.
  defp claim(_, _, _, _, nil, _), do: :ok

  defp claim(query, original, author, _, %{converted: version}, %{id: new, version: 1}) do
    with {:ok, p} <- Drive.person(query, author),
         nil <- made(query, p, original, version) do
      event = converted_event(p, original, version, new)
      1 = DB.audit(Repo, String.to_integer(p.account_id), event, version)
      :ok
    else
      {:error, _} -> {:error, :forbidden}
      _ -> {:error, :conflict}
    end
  end

  defp claim(query, original, author, peer, claim, %{id: copy, kind: :file, version: 1} = node) do
    with {:ok, p} <- Drive.person(query, author),
         :ok <- check_left(query, p, original, claim),
         {:ok, nil} <- find(query, p, original, peer, claim) do
      first = who(p, claim)
      second = account(with_whom(peer, claim))
      event = prefix(p, original, claim) <> Enum.join([first.account_id, second, copy], ".")
      1 = DB.audit(Repo, String.to_integer(p.account_id), event, claim.version)

      # The history of the copy names all whose work it is, not only who has kept it.
      for other <- [first.account_id, second] -- [p.account_id, "none"] do
        :ok = DriveEditor.with_coauthor(p, copy, claim.request, other)

        unless claim[:silent],
          do: ClientRules.helped(p, node, "edit.copy", Postgres.size(query, p, node, 1), other)
      end

      # From this commit on, the normal upload of the same edits is refused.
      DriveEditor.supersede(first, original, claim.upload, claim.version)
    else
      {:error, :forbidden} = error -> error
      _ -> {:error, :conflict}
    end
  end

  defp find(query, p, original, peer, claim) do
    peer = with_whom(peer, claim)

    with nil <- normal_receipt(who(p, claim), original, peer, claim),
         do: copy_receipt(query, p, original, peer, claim)
  end

  # The receipt of DriveEditor.publish_upload. One that names another author, peer
  # or version contradicts the request, so nothing is published for it.
  defp normal_receipt(_, _, _, %{upload: nil}), do: nil

  defp normal_receipt(p, original, peer, %{upload: upload, version: version}) do
    actor = String.to_integer(p.account_id)
    published = version + 1
    event = Enum.join(["drive.docs.receipt", p.workspace_id, original, upload], ".")

    case DB.rows(Repo, "SELECT actor,target FROM audit WHERE event=$1", [event]) do
      [] ->
        nil

      [%{"actor" => ^actor, "target" => ^published}] ->
        if DriveEditor.coauthored?(p, original, upload, published, peer),
          do: {:ok, {:committed, published}},
          else: {:error, :conflict}

      _ ->
        {:error, :conflict}
    end
  end

  # The same authors get their copy. After a restart no other set that shares an
  # author may use the request. With live grants DriveDocs checks that itself.
  # Unrelated authors can make equal edits, so their requests stay separate.
  defp copy_receipt(query, p, original, peer, claim) do
    prefix = prefix(p, original, claim)
    authors = [who(p, claim).account_id, account(peer)]
    sql = "SELECT event FROM audit WHERE starts_with(event,$1) ORDER BY id"

    known =
      for %{"event" => event} <- DB.rows(Repo, sql, [prefix]) do
        rest = String.replace_prefix(event, prefix, "")
        [submitter, other, copy] = String.split(rest, ".")
        {[submitter, other], copy}
      end

    case List.keyfind(known, authors, 0) do
      {_, copy} ->
        visible(query, p, copy)

      nil ->
        used = Enum.flat_map(known, &elem(&1, 0))
        shared = Enum.any?(authors, &(&1 != "none" and &1 in used))
        if claim.restart and shared, do: {:error, :forbidden}, else: {:ok, nil}
    end
  end

  # A deleted copy is neither shown nor published again. An employee sees every copy that
  # is still there. Somebody from outside may see none, because it is kept for the company:
  # they learn that the edit is saved, but not where, or what became of it since.
  defp visible(query, p, id) do
    case Postgres.node(query, p, id) do
      {%{kind: :file, name: name}, _} -> {:ok, {:copy, %{id: id, version: 1, name: name}}}
      nil when p.external -> {:ok, {:copy, %{id: id, version: 1}}}
      nil -> {:error, :not_found}
    end
  end

  defp account(nil), do: "none"
  defp account({_, id}), do: id

  # Neither a workspace nor an ID contains a dot. Sessions are never stored.
  defp prefix(p, original, %{version: version, request: request}),
    do: Enum.join(["drive.docs.recovery", p.workspace_id, original, version, request, ""], ".")

  defdelegate lock(query, workspace), to: Postgres
  defdelegate lock_shared(query, workspace), to: Postgres
  defdelegate hosts(query, principal), to: Postgres
  defdelegate node(query, principal, id), to: Postgres
  defdelegate above(query, principal, node), to: Postgres
  defdelegate taken?(query, principal, folder, name), to: Postgres
  defdelegate child(query, principal, parent, name), to: Postgres
  defdelegate count(query, principal, folder, limit), to: Postgres
  defdelegate kept(query, principal, file, limit), to: Postgres
  defdelegate keep(query, principal, file, copy, folder), to: Postgres
  defdelegate covering(query, principal, node), to: Postgres
  defdelegate cleanup(query, principal), to: Postgres
  defdelegate stage(query, principal, upload, bytes, digest), to: Postgres
  defdelegate block(query, principal, id, start), to: Postgres
  defdelegate seal(query, principal, upload), to: Postgres

  def start_upload(query, principal, %{scope: nil} = upload),
    do: Postgres.start_upload(query, principal, %{upload | scope: @scope})

  def staging(query, principal, nil, key), do: Postgres.staging(query, principal, @scope, key)

  # The copy and its attribution commit together or not at all.
  def insert(query, principal, %{kind: :file, version: 1} = node, bytes) do
    with :ok <- Postgres.insert(query, principal, node, bytes),
         do: DriveEditor.attribute(principal, node.id, 1)
  end
end
