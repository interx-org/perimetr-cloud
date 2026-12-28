defmodule PerimetrBase.DriveRecovery do
  @moduledoc false
  # Drive store for one purpose: publish an editor's staged blocks as a new file
  # beside an original that changed. It has no append, move or remove, so it
  # cannot touch the original. Drive resolves the session, rights, original,
  # folder, lock and name again under the workspace lock that publishes the copy.
  alias PerimetrBase.{DB, Drive, DriveDocs, DriveEditor, Repo}
  alias PerimetrDrive.Postgres

  # Distinct from web (nil), DAV (hex root) and ordinary editor uploads.
  @scope "docs:recovery"

  def handle, do: %{Drive.handle() | store: __MODULE__}

  # The blocks may also hold edits of a peer, {web session, account ID}. No call on
  # this handle succeeds unless the peer may write the original and its folder.
  # Only a publication carries a claim. It commits one durable receipt with the
  # copy, or nothing if that request already has one:
  # %{version: original version, request: ID, upload: normal upload or nil,
  #   restart: whether the caller lost its grants}.
  def handle(original, author, peer, claim \\ nil),
    do: %{
      Drive.handle({Repo, {original, author, peer, claim}}, __MODULE__)
      | store: __MODULE__
    }

  defdelegate interface(), to: Drive
  def current_principal({Repo, _}, session), do: Drive.current_principal(Repo, session)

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
  # original and its folder. This takes the lock of publication, so an unfinished
  # commit is waited for. {:ok, nil} means nothing was published. A copy may be
  # older than the claim that names its normal upload. Reporting it settles that
  # upload too, so the marker commits before the caller sees the copy.
  def prior(original, author, peer, claim) do
    Postgres.transaction(Repo, fn query ->
      with {:ok, p} <- Drive.current_principal(Repo, author),
           :ok <- Postgres.lock(query, p.workspace_id),
           {:ok, ^p} <- Drive.current_principal(Repo, author),
           :ok <- writable(query, p, original),
           :ok <- check_peer(query, original, author, peer) do
        with {:ok, {:copy, _}} = found <- find(query, p, original, peer, claim),
             :ok <- DriveEditor.supersede(p, original, claim.upload, claim.version),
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
      with {:ok, p} <- Drive.current_principal(Repo, session),
           :ok <- Postgres.lock(query, p.workspace_id),
           {:ok, ^p} <- Drive.current_principal(Repo, session),
           {^file, _} <- Postgres.node(query, p, file.id) do
        write = writable(query, p, file.id) == :ok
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
  # The same content of the same person gets one copy, however often it is sent.
  def copy(session, file, version, bytes) do
    request = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    claim = %{version: version, request: request, upload: nil, restart: false}
    target = {:beside, %{file | version: version}}

    with {:ok, nil} <- prior(file.id, session, nil, claim),
         {:ok, upload} <- DriveEditor.stage_all(handle(), session, target, bytes) do
      d = handle(file.id, session, nil, claim)
      PerimetrDrive.publish(d, session, target, byte_size(bytes), upload)
    else
      {:ok, {:copy, copy}} -> {:ok, copy}
      {:ok, _} -> {:error, :conflict}
      error -> error
    end
  end

  defp writable(query, p, id) do
    with {%{kind: :file, parent_id: parent}, level} when level in [:owner, :write] <-
           Postgres.node(query, p, id),
         {%{kind: :folder}, level} when level in [:owner, :write] <-
           Postgres.node(query, p, parent) do
      :ok
    else
      nil -> {:error, :not_found}
      _ -> {:error, :forbidden}
    end
  end

  # Drive has checked the author. The peer must share the workspace it locked.
  defp check_peer(_, _, _, nil), do: :ok

  defp check_peer(query, original, author, {session, account}) do
    with {:ok, %{workspace_id: workspace}} <- Drive.current_principal(Repo, author),
         {:ok, %{active: true, member: true, workspace_id: ^workspace, account_id: ^account} = p} <-
           Drive.current_principal(Repo, session),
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
    with {:ok, p} <- Drive.current_principal(Repo, author),
         nil <- made(query, p, original, version) do
      event = converted_event(p, original, version, new)
      1 = DB.audit(Repo, String.to_integer(p.account_id), event, version)
      :ok
    else
      {:error, _} -> {:error, :forbidden}
      _ -> {:error, :conflict}
    end
  end

  defp claim(query, original, author, peer, claim, %{id: copy, kind: :file, version: 1}) do
    with {:ok, p} <- Drive.current_principal(Repo, author),
         {:ok, nil} <- find(query, p, original, peer, claim) do
      event = prefix(p, original, claim) <> Enum.join([p.account_id, account(peer), copy], ".")
      1 = DB.audit(Repo, String.to_integer(p.account_id), event, claim.version)
      # From this commit on, the normal upload of the same edits is refused.
      DriveEditor.supersede(p, original, claim.upload, claim.version)
    else
      {:error, :forbidden} = error -> error
      _ -> {:error, :conflict}
    end
  end

  defp find(query, p, original, peer, claim) do
    with nil <- normal_receipt(p, original, peer, claim),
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
    authors = [p.account_id, account(peer)]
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

  # A deleted copy is neither shown nor published again.
  defp visible(query, p, id) do
    case Postgres.node(query, p, id) do
      {%{kind: :file, name: name}, level} when level in [:owner, :write] ->
        {:ok, {:copy, %{id: id, version: 1, name: name}}}

      nil ->
        {:error, :not_found}

      _ ->
        {:error, :forbidden}
    end
  end

  defp account(nil), do: "none"
  defp account({_, id}), do: id

  # Neither a workspace nor an ID contains a dot. Sessions are never stored.
  defp prefix(p, original, %{version: version, request: request}),
    do: Enum.join(["drive.docs.recovery", p.workspace_id, original, version, request, ""], ".")

  defdelegate lock(query, workspace), to: Postgres
  defdelegate lock_shared(query, workspace), to: Postgres
  defdelegate node(query, principal, id), to: Postgres
  defdelegate child(query, principal, parent, name), to: Postgres
  defdelegate count(query, principal, folder, limit), to: Postgres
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
