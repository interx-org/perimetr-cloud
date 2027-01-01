defmodule PerimetrBase.DriveDocs do
  @moduledoc false
  # The Drive side of open documents. Capabilities stay in this process.
  # Every call reauthorizes the browser session that received the capability.
  use GenServer
  require Logger

  alias PerimetrBase.{ClientRules, Clients, DB, Drive, DriveEditor, DriveRecovery}
  alias PerimetrBase.{Locale, Password, RuntimeConfig}
  alias PerimetrCloud.Office.Legacy
  alias PerimetrDrive, as: D

  # One block.
  @limit 1_048_576
  # Idle seconds. Every successful call renews the capability.
  @ttl 1200
  @sweep 60_000
  @per_user 50
  # Of a person from outside.
  @per_guest 20
  # Recovery requests remembered by one capability. None is ever forgotten.
  @receipts 64
  @recovery ~w(recovery_begin recovery_chunk recovery_finish)a
  # A restart begins on the exact current file, so it is not in @recovery.
  @writes ~w(opened save begin chunk finish abandon outcome restart_begin)a ++ @recovery

  def config!(get \\ &System.get_env/1) do
    if origin = get.("CLOUD_DOCS_ORIGIN") do
      with [_, host, port] <-
             Regex.run(~r/\Ahttps:\/\/([0-9.]{7,15}):([1-9][0-9]{0,4})\z/, origin),
           true <- String.to_integer(port) <= 65535 do
        RuntimeConfig.private!(host)
        %{origin: origin}
      else
        _ -> raise ArgumentError, "invalid CLOUD_DOCS_ORIGIN"
      end
    end
  end

  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  # One operation with a capability. Answers {:ok, map} or {:error, reason}. A
  # caller that times out does not know whether a publication was committed.
  def call(op, cap, fields \\ %{})

  # `:space` is whether the client of this person has used up even what is left for documents
  # that are open already. It does not mind whether the file has changed meanwhile.
  # The same holds for `:clients`, whether the company has any at all.
  def call(op, cap, fields)
      when op in [:convert, :follow, :space, :clients] and is_binary(cap) do
    {kind, check} =
      case op do
        :space -> {:edit, :outcome}
        :clients -> {:any, :outcome}
        _ -> {:view, :origin}
      end

    with {:ok, origin} <- GenServer.call(__MODULE__, {:origin, cap, kind, check}, 60_000),
         do: beside(op, origin, fields)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  # The last edits of somebody who can write here no more, from a private record of the
  # gateway. They go to the owner of the folder, see DriveRecovery.
  def call(:left, cap, %{data: data} = record) when is_binary(cap) do
    with {:ok, %{session: session, file: file}} <-
           GenServer.call(__MODULE__, {:origin, cap, :edit, :origin}, 60_000),
         :edit <- mode(record.name),
         do: DriveRecovery.left(session, file, Map.delete(record, :data), data),
         else: (
           {:error, _} = error -> error
           _ -> {:error, :unsupported}
         )
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def call(op, cap, fields) do
    with {:ok, request} <- parse(Map.merge(fields, %{op: op, cap: cap})) do
      try do
        GenServer.call(__MODULE__, {:rpc, request}, 60_000)
      catch
        :exit, _ -> {:error, :unavailable}
      end
    end
  end

  # A file of the new format beside one of an old format. The large work happens in
  # the calling process, under the same checks in every transaction.
  defp beside(:convert, origin, %{data: <<"PK", 3, 4, _::binary>> = data}),
    do: DriveRecovery.convert(origin.session, origin.file, Legacy.new(ext(origin)), data)

  defp beside(:convert, _, _), do: {:error, :unsupported}

  # A grant for that file, for the same person.
  defp beside(:follow, %{session: session, file: file} = origin, _) do
    case DriveRecovery.converted(session, file) do
      {:ok, %{copy: %{id: id}}} -> grant(origin, id)
      {:ok, %{copy: nil}} -> {:error, :not_found}
      error -> error
    end
  end

  defp beside(:clients, _, _), do: DB.read(fn db, _ -> %{any: Clients.any?(db)} end)

  defp beside(:space, %{sid: sid}, _) do
    with {:ok, ctx} <- Drive.context(sid),
         do:
           {:ok, %{over: match?({:ext, _}, sid) and ClientRules.over?(to_string(ctx.user["id"]))}}
  end

  defp grant(%{session: session, sid: sid, lang: lang}, id) do
    with {:ok, %{session: ^session} = ctx} <- Drive.context(sid),
         {:ok, {%{version: version}, _}} <- D.rights(Drive.handle(), session, id),
         {:ok, cap} <- Locale.with_locale({lang, lang}, fn -> issue(ctx, id, version) end) do
      {:ok, %{cap: cap}}
    else
      {:error, _} = error -> error
      _ -> {:error, :forbidden}
    end
  end

  defp ext(%{file: %{name: name}}),
    do: name |> Path.extname() |> String.trim_leading(".") |> String.downcase(:ascii)

  # Nil unless the service is running.
  def origin do
    :ets.lookup_element(__MODULE__, :origin, 2)
  rescue
    ArgumentError -> nil
  end

  def mode(name) do
    case String.downcase(Path.extname(name), :ascii) do
      ext when ext in [".docx", ".xlsx", ".pptx", ".pdf"] -> :edit
      # The engine cannot write these.
      ext when ext in [".doc", ".xls", ".ppt"] -> :view
      _ -> nil
    end
  end

  def issue(ctx, id, version) do
    d = Drive.handle()

    with true <- D.Input.node_id?(id) and version in 1..2_147_483_647,
         {:ok, {%{kind: :file} = file, level}} <- D.rights(d, ctx.session, id),
         mode when not is_nil(mode) <- mode(file.name),
         {:head, ^version} <- {:head, file.version},
         {:ok, %{size: size}} <- D.open_file(d, ctx.session, id, version),
         :ok <- size(size) do
      [kind, _, sid] = String.split(ctx.session, ":", parts: 3)
      sid = %{"app" => {:app, sid}, "ext" => {:ext, sid}}[kind] || sid

      GenServer.call(
        __MODULE__,
        {:issue,
         %{
           session: ctx.session,
           sid: sid,
           user: ctx.user["id"],
           file: file,
           edit: mode == :edit and level in [:owner, :write],
           upload: nil,
           # The last normal upload, even after a newer head ended it. A recovery
           # of its edits may name it.
           normal: nil,
           # Oldest version whose edits this capability may still recover.
           base: version,
           recovery: nil,
           # Outcomes by {request_id, version}: {:published, reply} or, when the
           # commit result is unknown, {:uncertain, upload, total}.
           receipts: %{},
           # Peer capability digests by {request_id, version}, for mixed requests.
           peers: %{},
           # Normal uploads by {request_id, version}, for requests that named one.
           originals: %{},
           # Set once this grant has an editor: the version it opened.
           opened: nil,
           lang: Locale.current()
         }}
      )
    else
      {:error, _} = error -> error
      {:head, _} -> {:error, :conflict}
      _ -> {:error, :invalid_input}
    end
  end

  # Appends the content of an older version. It runs in this process: a room keeps
  # its grants until its last export is settled, and no editor can start meanwhile.
  def rollback(ctx, id, source, expected, confirmed) do
    request = {:rollback, ctx, id, source, expected, confirmed}
    if origin(), do: GenServer.call(__MODULE__, request, 30_000), else: restore(request)
  end

  defp restore({:rollback, ctx, id, source, expected, confirmed}),
    do: DriveEditor.rollback(ctx.session, id, source, expected, confirmed)

  defp size(0), do: {:error, :unsupported}
  defp size(n), do: if(n > D.max_size(), do: {:error, :too_large}, else: :ok)

  @impl true
  def init(_) do
    %{origin: origin} = config!()
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    :ets.insert(__MODULE__, {:origin, origin})
    Process.send_after(self(), :sweep, @sweep)
    {:ok, %{caps: %{}}}
  end

  # Database work runs here one call at a time. A check can therefore never
  # see a published version before the capabilities have moved to it.
  @impl true
  def handle_call({:issue, entry}, _, state) do
    caps = live(state.caps)

    limit = if match?({:ext, _}, entry[:sid]), do: @per_guest, else: @per_user

    if Enum.count(caps, fn {_, e} -> e.user == entry.user end) < limit do
      cap = Password.token()
      caps = Map.put(caps, Password.digest(cap), Map.put(entry, :expires, now() + @ttl))
      {:reply, {:ok, cap}, %{state | caps: caps}}
    else
      {:reply, {:error, :busy}, %{state | caps: caps}}
    end
  end

  def handle_call({:rollback, ctx, id, _, _, _} = request, _, state) do
    reply =
      try do
        with {:ok, {_, level}} when level in [:owner, :write] <-
               D.rights(Drive.handle(), ctx.session, id),
             # Who may not see the older versions does not learn either who edits now.
             {:ok, _} <- D.versions(Drive.handle(), ctx.session, id),
             [] <- editors(live(state.caps), id) do
          restore(request)
        else
          {:ok, _} -> {:error, :forbidden}
          {:error, _} = error -> error
          users -> {:error, {:editing, DriveEditor.names(users)}}
        end
      catch
        _, _ -> {:error, :unavailable}
      end

    {:reply, reply, state}
  end

  # Who asks for a new file, and beside which one. Only for the large work of `call/3`.
  def handle_call({:origin, cap, mode, check}, _, state) do
    key = Password.digest(cap)

    reply =
      try do
        with {:ok, entry} <- fetch(live(state.caps), key),
             {:ok, _, _} <- authorize(check, entry),
             do:
               if(mode in [:any, mode(entry.file.name)],
                 do: {:ok, entry},
                 else: {:error, :conflict}
               )
      catch
        _, _ -> {:error, :unavailable}
      end

    if match?({:ok, _}, reply),
      do: {:reply, reply, put_in(state.caps[key].expires, now() + @ttl)},
      else: {:reply, reply, state}
  end

  def handle_call({:rpc, request}, _, state) do
    {reply, caps} =
      try do
        run(request, state.caps)
      catch
        _, _ -> {{:error, :unavailable}, state.caps}
      end

    {:reply, reply, %{state | caps: caps}}
  end

  @impl true
  def handle_info(:sweep, state) do
    Process.send_after(self(), :sweep, @sweep)
    {:noreply, %{state | caps: live(state.caps)}}
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def format_status(status) do
    Map.new(status, fn
      {key, _} when key in [:state, :message] -> {key, :redacted}
      other -> other
    end)
  end

  defp editors(caps, id) do
    for {_, %{opened: version, file: %{id: ^id}, user: user}} <- caps,
        version != nil,
        uniq: true,
        do: user
  end

  defp now, do: System.monotonic_time(:second)

  defp live(caps) do
    now = now()
    Map.reject(caps, fn {_, e} -> e.expires <= now end)
  end

  # Authenticated gateway only. Revocation grants no access and never publishes
  # or discards an upload. It also works after logout or a head change.
  defp run({:release, cap}, caps), do: {{:ok, %{}}, Map.delete(caps, Password.digest(cap))}

  defp run(request, caps) do
    key = Password.digest(elem(request, 1))

    with {:ok, entry} <- fetch(caps, key),
         {:ok, user, edit} <- authorize(elem(request, 0), entry),
         :ok <- permit(elem(request, 0), edit),
         :ok <- content(request, entry.file.name),
         # A copy that this makes is named in the language of its author.
         act = fn -> act(request, entry, user, edit, key, caps) end,
         {{:ok, _} = reply, caps} <- Locale.with_locale({entry.lang, entry.lang}, act) do
      {reply, put_in(caps[key].expires, now() + @ttl)}
    else
      # An error renews nothing, but it may leave a receipt.
      {{:error, _} = error, caps} -> {error, caps}
      error -> {error, caps}
    end
  end

  defp permit(op, false) when op in @writes, do: {:error, :forbidden}
  defp permit(_, _), do: :ok

  # The first block must be of the type that the name of the file says.
  defp content(request, name) do
    first =
      case request do
        {:save, _, _, data} -> data
        {:chunk, _, _, 0, data} -> data
        {:recovery_chunk, _, _, 0, data, _} -> data
        _ -> nil
      end

    pdf = String.downcase(Path.extname(name), :ascii) == ".pdf"

    if first == nil or String.starts_with?(first, "%PDF-") == pdf,
      do: :ok,
      else: {:error, :unsupported}
  end

  defp fetch(caps, key) do
    now = now()

    case caps[key] do
      %{expires: expires} = entry when expires > now -> {:ok, entry}
      _ -> {:error, :forbidden}
    end
  end

  # Recovery needs the same session and write rights to the same file, but not the
  # pinned descriptor. Drive checks what changed.
  defp authorize(op, %{session: session, file: file} = entry) when op in @recovery do
    d = Drive.handle()

    with {:ok, user} <- account(entry),
         {:ok, {_, level}} <- D.rights(d, session, file.id) do
      {:ok, user, entry.edit and level in [:owner, :write]}
    end
  end

  # The original may have changed. Its rights are checked by the transaction that
  # looks for the outcome.
  defp authorize(:outcome, entry) do
    with {:ok, user} <- account(entry), do: {:ok, user, entry.edit}
  end

  # The descriptor covers name, location and head version. An issued view
  # never becomes editable, and a lost write right applies at once.
  defp authorize(_, %{session: session, file: file} = entry) do
    with {:ok, user} <- account(entry),
         {:ok, {^file, level}} <- D.rights(Drive.handle(), session, file.id) do
      {:ok, user, entry.edit and level in [:owner, :write]}
    else
      {:error, _} = error -> error
      {:ok, {_, _}} -> {:error, :conflict}
    end
  end

  defp account(%{session: session, sid: sid, user: id}) do
    case Drive.context(sid) do
      {:ok, %{session: ^session, user: %{"id" => ^id} = user}} -> {:ok, user}
      {:error, _} = error -> error
      _ -> {:error, :forbidden}
    end
  end

  defp act(
         {:save, _, version, bytes},
         %{file: %{version: version} = old} = entry,
         _,
         _,
         key,
         caps
       ),
       do: advance(DriveEditor.publish(entry.session, old, bytes), old, key, caps)

  # The gateway gives this person an editor now. Their opening version is stored
  # once and never follows the saves of the session.
  defp act({:opened, _}, %{opened: nil, file: file} = entry, _, _, key, caps) do
    case DriveEditor.opened(entry.session, file) do
      :ok -> {{:ok, %{version: file.version}}, put_in(caps[key].opened, file.version)}
      error -> {error, caps}
    end
  end

  defp act({:opened, _}, %{opened: version}, _, _, _, caps),
    do: {{:ok, %{version: version}}, caps}

  # A capability holds one upload. Beginning again abandons the previous one.
  defp act({:begin, _, version, total}, %{file: %{version: version}} = entry, _, _, key, caps) do
    target = {:version, entry.file.id, version}

    case D.begin_upload(DriveEditor.docs_handle(entry.file), entry.session, target, total, :fresh) do
      {:ok, %{id: id}} ->
        upload = %{id: id, version: version, total: total}
        {{:ok, %{upload: id}}, update_in(caps[key], &%{&1 | upload: upload, normal: upload})}

      error ->
        {error, caps}
    end
  end

  defp act(
         {:chunk, _, id, offset, bytes},
         %{upload: %{id: id, version: version}, file: %{version: version}} = entry,
         _,
         _,
         _,
         caps
       ) do
    case D.chunk(DriveEditor.docs_handle(entry.file), entry.session, id, offset, bytes) do
      {:ok, next} -> {{:ok, %{offset: next}}, caps}
      error -> {error, caps}
    end
  end

  defp act(
         {:finish, _, id, version, total},
         %{
           upload: %{id: id, version: version, total: total},
           file: %{version: version} = old
         } = entry,
         _,
         _,
         key,
         caps
       ),
       do: advance(DriveEditor.publish_upload(entry.session, old, total, id), old, key, caps)

  # The gateway names the other user whose edits are in this upload. The peer's
  # session and rights are checked by the transaction that publishes it.
  defp act(
         {:finish, _, id, version, total, peer, silent},
         %{
           upload: %{id: id, version: version, total: total},
           file: %{version: version} = old
         } = entry,
         _,
         _,
         key,
         caps
       ) do
    case peer(caps, key, Password.digest(peer), old) do
      {:ok, peer} ->
        saved = DriveEditor.publish_upload(entry.session, old, total, id, peer, silent)
        advance(saved, old, key, caps)

      error ->
        {error, caps}
    end
  end

  defp act(
         {:abandon, _, id, version, total},
         %{upload: %{id: id, version: version, total: total}, file: %{version: version} = file} =
           entry,
         _,
         _,
         key,
         caps
       ) do
    case D.abandon(
           DriveEditor.docs_handle(file),
           entry.session,
           {:version, file.id, version},
           total,
           id
         ) do
      :ok -> {{:ok, %{}}, update_in(caps[key], &%{&1 | upload: nil, normal: nil})}
      error -> {error, caps}
    end
  end

  # The gateway lost the reply to a finish. A receipt proves the commit, whatever
  # happened to the file since. If the commit result never reached this process
  # either, the capabilities catch up, but only while the file is exactly what
  # that finish published. A renamed file or a later head is never adopted. Then
  # only the publisher's upload and base follow the proof, not its descriptor.
  defp act({:outcome, _, upload, version}, %{file: file} = entry, _, _, key, caps) do
    held = file.version == version and match?(%{id: ^upload, version: ^version}, entry.upload)
    # A base above the pinned version comes only from an earlier proof here. One
    # upload published that version, so a receipt for it names the same upload.
    proven = file.version == version and entry.base > version
    total = if held, do: entry.upload.total
    published = %{file | version: version + 1}

    case DriveEditor.outcome(entry.session, file.id, upload, version, total) do
      {:ok, {:committed, ^published}} when held or proven ->
        {_, caps} = advance({:ok, published}, file, key, caps)
        {{:ok, %{state: :committed, version: version + 1}}, caps}

      {:ok, {:committed, _}} when held ->
        {{:ok, %{state: :committed, version: version + 1}}, spend(caps, key, version)}

      {:ok, {:committed, _}} ->
        {{:ok, %{state: :committed, version: version + 1}}, caps}

      {:ok, :staged} ->
        {{:ok, %{state: :staged}}, caps}

      error ->
        {error, caps}
    end
  end

  # A known request is answered from its receipt, even after later saves. The
  # caller has already rechecked the original and its current folder. The handle
  # rechecks a peer in the transaction of every step, including a replay. The copy
  # refuses a late finish of the normal upload that the request names.
  defp act({:recovery_begin, _, version, total, request, peer}, entry, _, _, key, caps) do
    receipt = request && {request.id, version}

    claim =
      request &&
        %{version: version, request: request.id, upload: request.upload, restart: false}

    with {:ok, peer, author} <- contributor(caps, key, entry, peer),
         :ok <- bound(entry, receipt, peer),
         {:ok, original} <- original(entry, receipt, total, claim) do
      handle = store(entry, author)

      plan = %{
        receipt: receipt,
        claim: claim,
        target: {:beside, %{entry.file | version: version}},
        total: total,
        peer: peer,
        author: author,
        original: original
      }

      # Neither author may recover a version older than their own last save.
      entry = if peer, do: %{entry | base: max(entry.base, caps[peer].base)}, else: entry

      case receipt && entry.receipts[receipt] do
        nil ->
          if receipt != nil and full?(entry, receipt, peer, original),
            do: {{:error, :busy}, caps},
            else: stage_recovery(plan, entry, key, caps)

        {:published, copy} ->
          {replay(handle, plan, entry, copy), caps}

        {:uncertain, upload, staged} ->
          case unpublished(handle, entry, upload, staged) do
            :ok -> stage_recovery(plan, entry, key, caps)
            {:error, :conflict} -> settle(plan, entry, key, caps)
            error -> {error, caps}
          end
      end
    else
      error -> {error, caps}
    end
  end

  # The gateway lost its grants. It has verified the original authors, name and
  # version in its private record, and holds new grants of the same authors. Base
  # checks those grants and its own receipts. The version may be older than any
  # this grant held, and the original may be unchanged. The result is always a
  # copy. Its receipt is in the database only, so the grant remembers none.
  defp act(
         {:restart_begin, _, version, total, original, peer},
         %{file: file} = entry,
         _,
         _,
         key,
         caps
       ) do
    claim = %{
      version: version,
      request: original.request,
      upload: original.upload,
      restart: true
    }

    with true <- version <= file.version,
         {:ok, peer, author} <- contributor(caps, key, entry, peer),
         :ok <- distinct(entry, author),
         :ok <- bound(entry, {original.request, version}, peer),
         {:ok, nil} <- DriveRecovery.prior(file.id, entry.session, author, claim) do
      # The mark keeps this descriptor different from every current node. Drive
      # refuses a copy beside an original that still equals its descriptor.
      former = Map.merge(file, %{version: version, name: original.name, restart: true})

      plan = %{
        receipt: nil,
        claim: claim,
        target: {:beside, former},
        total: total,
        peer: peer,
        author: author,
        original: nil
      }

      begin_recovery(plan, entry, key, caps)
    else
      false -> {{:error, :conflict}, caps}
      {:ok, {:committed, version}} -> {{:ok, %{state: :committed, version: version}}, caps}
      {:ok, {:copy, copy}} -> {{:ok, copy}, caps}
      error -> {error, caps}
    end
  end

  defp act(
         {:recovery_chunk, _, id, offset, bytes, peer},
         %{recovery: %{id: id}} = entry,
         _,
         _,
         key,
         caps
       ) do
    with {:ok, author} <- same_contributor(caps, key, entry, peer),
         {:ok, next} <- D.chunk(store(entry, author), entry.session, id, offset, bytes) do
      {{:ok, %{offset: next}}, caps}
    else
      error -> {error, caps}
    end
  end

  # The capability never follows the copy. Its upload is spent, so a repeated
  # finish cannot publish twice.
  defp act(
         {:recovery_finish, _, id, version, total, peer, silent},
         %{
           recovery:
             %{id: id, target: {:beside, %{version: version}} = target, total: total} = recovery
         } = entry,
         _,
         _,
         key,
         caps
       ) do
    with {:ok, author} <- same_contributor(caps, key, entry, peer),
         claim = recovery.claim && Map.put(recovery.claim, :silent, silent),
         handle = store(entry, author, claim),
         {:ok, copy} <- D.publish(handle, entry.session, target, total, id) do
      reply = DriveRecovery.told(copy)
      caps = record(caps, key, recovery.receipt, {:published, reply})
      {{:ok, reply}, put_in(caps[key].recovery, nil)}
    else
      # The transaction may have committed before its connection failed.
      {:error, :unavailable} = error ->
        {error, record(caps, key, recovery.receipt, {:uncertain, recovery.id, total})}

      error ->
        {error, caps}
    end
  end

  defp act(request, _, _, _, _, caps) when elem(request, 0) in @writes,
    do: {{:error, :conflict}, caps}

  defp act({:converted, _}, %{file: file} = entry, _, _, _, caps) do
    if mode(file.name) == :view,
      do: {DriveRecovery.converted(entry.session, file), caps},
      else: {{:error, :conflict}, caps}
  end

  # A read may stop early at a block boundary. The caller continues from there.
  defp act({:read, _, offset}, %{file: file} = entry, _, _, _, caps) do
    reply =
      with {:ok, bytes} <-
             D.read_chunk(
               Drive.handle(),
               entry.session,
               file.id,
               file.version,
               offset,
               D.block_size()
             ),
           do: {:ok, %{data: bytes}}

    {reply, caps}
  end

  defp act({op, _}, %{file: file} = entry, user, edit, _, caps) do
    external = match?({:ext, _}, entry.sid)

    info = %{
      id: file.id,
      version: file.version,
      name: file.name,
      user: to_string(user["id"]),
      # Only for employees and for the person themselves: `role` is for everybody else.
      label: if(external, do: "#{user["name"]} (#{user["client"]})", else: user["name"]),
      own: user["name"],
      role: Locale.with_locale({entry.lang, entry.lang}, fn -> Drive.role(external) end),
      external: external,
      client: user["client_id"],
      edit: edit,
      lang: entry.lang
    }

    reply =
      case op do
        :open ->
          with {:ok, bytes} <- DriveEditor.read(entry.session, file),
               do: {:ok, Map.put(info, :data, bytes)}

        :info ->
          d = Drive.handle()

          with {:ok, %{size: size}} <- D.open_file(d, entry.session, file.id, file.version),
               {:ok, shown} <- D.shown_outside?(d, entry.session, file.id),
               do: {:ok, info |> Map.merge(%{size: size, shown: shown}) |> spacious()}

        :check ->
          {:ok, info}
      end

    {reply, caps}
  end

  # A client without space only reads. A document that is open already goes on for a little
  # more, see `:space`: what somebody has typed is saved.
  defp spacious(%{external: true, edit: true} = info) do
    if ClientRules.full?(info.user),
      do: Map.merge(info, %{edit: false, why: {"docs.client_full", %{}}}),
      else: info
  end

  defp spacious(info), do: info

  # Another live edit capability for exactly the same descriptor.
  defp peer(caps, key, other, file) do
    with true <- other != key,
         {:ok, %{edit: true, file: ^file, session: session, user: user}} <- fetch(caps, other) do
      {:ok, {session, to_string(user)}}
    else
      _ -> {:error, :forbidden}
    end
  end

  # The digest of the peer and its {session, account ID}. A single author has neither.
  defp contributor(_, _, _, nil), do: {:ok, nil, nil}

  defp contributor(caps, key, %{file: file}, peer) do
    digest = Password.digest(peer)
    with {:ok, author} <- peer(caps, key, digest, file), do: {:ok, digest, author}
  end

  # Staged blocks stay with the peer they began with, or with none.
  defp same_contributor(caps, key, %{recovery: %{peer: known}} = entry, peer) do
    case contributor(caps, key, entry, peer) do
      {:ok, ^known, author} -> {:ok, author}
      {:ok, _, _} -> {:error, :forbidden}
      error -> error
    end
  end

  # After a restart the peer is the second author, not another grant of the first.
  defp distinct(_, nil), do: :ok

  defp distinct(%{user: user}, {_, account}),
    do: if(to_string(user) == account, do: {:error, :forbidden}, else: :ok)

  # A handle that checks the session and rights of a peer in every transaction. A
  # claim adds the durable receipt and belongs only to a publication.
  defp store(entry, author, claim \\ nil)
  defp store(_, nil, nil), do: DriveRecovery.handle()

  defp store(entry, author, claim),
    do: DriveRecovery.handle(entry.file.id, entry.session, author, claim)

  # A request also stays with its peer or with none, even once it is published.
  defp bound(_, nil, _), do: :ok

  defp bound(%{peers: peers, receipts: receipts, recovery: recovery}, receipt, peer) do
    same =
      case {peers, receipts, recovery} do
        {%{^receipt => known}, _, _} -> known == peer
        {_, %{^receipt => _}, _} -> peer == nil
        {_, _, %{receipt: ^receipt, peer: known}} -> known == peer
        _ -> true
      end

    if same, do: :ok, else: {:error, :forbidden}
  end

  # The normal upload that a request names, or nil. It must be the last one of this
  # grant, for exactly this version and size. A known request keeps the one it
  # began with, or none, whatever the grant has staged since.
  defp original(_, nil, _, _), do: {:ok, nil}

  defp original(entry, receipt, total, %{upload: upload, version: version}) do
    expected =
      case entry do
        %{originals: %{^receipt => known}} -> known
        %{receipts: %{^receipt => _}} -> nil
        %{recovery: %{receipt: ^receipt}} -> nil
        _ -> if upload, do: entry.normal
      end

    case expected do
      %{id: ^upload, version: ^version, total: ^total} -> {:ok, expected}
      nil when upload == nil -> {:ok, nil}
      _ -> {:error, :conflict}
    end
  end

  defp full?(%{receipts: receipts} = entry, receipt, peer, original) do
    map_size(receipts) >= @receipts or
      Enum.any?([{peer, entry.peers}, {original, entry.originals}], fn {value, known} ->
        value != nil and map_size(known) >= @receipts and not is_map_key(known, receipt)
      end)
  end

  # The edits started from a version this capability held. Name and folder are
  # the same in all of them, because only a save can move a capability.
  # Once the grant advances, only an already admitted logical recovery
  # can restart under its old version. Never lower the grant's base. A base above
  # the pinned version is a proven publication, where later edits may start.
  defp stage_recovery(%{receipt: receipt} = plan, entry, key, caps) do
    {:beside, %{version: version}} = plan.target
    admitted = receipt != nil and match?(%{receipt: ^receipt}, entry.recovery)

    with true <-
           admitted or (version >= entry.base and version <= max(entry.base, entry.file.version)),
         {:ok, nil} <- published(plan, entry) do
      begin_recovery(plan, entry, key, caps)
    else
      # Without its own receipt a grant learns nothing about the copy.
      {:error, _} = error -> {error, caps}
      _ -> {{:error, :conflict}, caps}
    end
  end

  defp published(%{claim: nil}, _), do: {:ok, nil}

  defp published(%{claim: claim, author: author}, entry),
    do: DriveRecovery.prior(entry.file.id, entry.session, author, claim)

  # The upload of an unknown commit is gone. Only the durable receipt proves that
  # the same authors published it.
  defp settle(plan, entry, key, caps) do
    case published(plan, entry) do
      {:ok, {:copy, copy}} -> {{:ok, copy}, record(caps, key, plan.receipt, {:published, copy})}
      # Nothing was published, or the normal upload was. Its own outcome tells.
      {:ok, _} -> {{:error, :conflict}, caps}
      error -> {error, caps}
    end
  end

  defp begin_recovery(plan, entry, key, caps) do
    %{receipt: receipt, peer: peer, original: original, total: total, target: target} = plan

    case D.begin_upload(store(entry, plan.author), entry.session, target, total, :fresh) do
      {:ok, %{id: id}} ->
        recovery = %{
          id: id,
          target: target,
          total: total,
          receipt: receipt,
          peer: peer,
          claim: plan.claim
        }

        receipts = Map.delete(entry.receipts, receipt)
        peers = if peer && receipt, do: Map.put(entry.peers, receipt, peer), else: entry.peers

        originals =
          if original, do: Map.put(entry.originals, receipt, original), else: entry.originals

        caps =
          update_in(
            caps[key],
            &%{&1 | recovery: recovery, receipts: receipts, peers: peers, originals: originals}
          )

        {{:ok, %{upload: id}}, caps}

      error ->
        {error, caps}
    end
  end

  defp record(caps, _, nil, _), do: caps

  defp record(caps, key, receipt, outcome),
    do: update_in(caps[key].receipts, &Map.put(&1, receipt, outcome))

  # The original reply, only while the copy is still visible under that name. Whoever does
  # not see it gets what the receipt says.
  defp replay(handle, plan, entry, %{id: id} = copy) do
    name = copy[:name]

    case D.rights(handle, entry.session, id) do
      {:ok, {%{name: ^name}, _}} ->
        {:ok, copy}

      {:ok, _} when name != nil ->
        {:error, :conflict}

      _ ->
        with {:ok, {:copy, copy}} <- published(plan, entry),
             do: {:ok, copy},
             else: (
               {:ok, _} -> {:error, :conflict}
               error -> error
             )
    end
  end

  # Publication consumes an upload. An empty block at its end is always refused,
  # but only a staged upload is refused for its offset or the block. A missing one
  # may have been published. The probe waits for the lock of an unfinished commit.
  defp unpublished(handle, entry, id, total) do
    case D.chunk(handle, entry.session, id, total, "") do
      {:error, reason} when reason in [:conflict, :invalid_input] -> :ok
      {:error, :not_found} -> {:error, :conflict}
      {:error, _} = error -> error
    end
  end

  # All capabilities for the old head follow it. Their uploads targeted that
  # head and can no longer be published. The publisher's own edits are in the new
  # head and need no recovery, unless it had staged edits of another one. Other
  # editors may still hold edits of an older one.
  defp advance({:ok, new}, old, key, caps) do
    # `mode/1` has checked the extension. Nothing else of the name is told.
    ext = new.name |> Path.extname() |> String.trim_leading(".") |> String.downcase(:ascii)
    Logger.notice("Docs: document saved, #{ext}, version #{new.version}")

    caps =
      Map.new(caps, fn
        {key, %{file: ^old} = e} -> {key, %{e | file: new, upload: nil}}
        other -> other
      end)

    {{:ok, %{version: new.version}}, spend(caps, key, old.version)}
  end

  defp advance(error, _, _, caps), do: {error, caps}

  # The publisher's edits of the saved version are in the next one. Neither its
  # own staging of them nor a mixed one it contributed to may become a copy.
  defp spend(caps, key, saved) do
    caps = update_in(caps[key], &%{&1 | base: saved + 1, upload: nil})

    Map.new(caps, fn
      {k, %{recovery: %{target: {:beside, %{version: ^saved}}, peer: peer}} = e}
      when key in [k, peer] ->
        {k, %{e | recovery: nil}}

      other ->
        other
    end)
  end

  # A peer who has only looked on since the last save. Both finishes always carry the field.
  defp parse(%{op: op, peer: _, silent: silent} = params)
       when op in [:finish, :recovery_finish] and is_boolean(silent) do
    with {:ok, request} <- parse(Map.delete(params, :silent)),
         do: {:ok, put_elem(request, 6, silent)}
  end

  defp parse(%{silent: _}), do: {:error, :invalid_input}

  # Only finish and recovery check a peer. Any other operation refuses one, never
  # ignores it. Recovery requests always carry the field, nil for a single author.
  defp parse(%{op: op, peer: peer} = params)
       when op in ~w(finish restart_begin recovery_begin recovery_chunk recovery_finish)a do
    with true <- is_binary(peer) and Regex.match?(~r/\A[A-Za-z0-9_-]{43}\z/, peer),
         {:ok, request} <- parse(Map.delete(params, :peer)) do
      case request do
        {:finish, cap, upload, version, total} ->
          {:ok, {:finish, cap, upload, version, total, peer, false}}

        request when elem(request, 5) == nil ->
          {:ok, put_elem(request, 5, peer)}
      end
    else
      false -> {:error, :invalid_input}
      error -> error
    end
  end

  defp parse(%{peer: _}), do: {:error, :invalid_input}

  defp parse(%{op: :open, cap: cap}) when is_binary(cap), do: {:ok, {:open, cap}}
  defp parse(%{op: :check, cap: cap}) when is_binary(cap), do: {:ok, {:check, cap}}
  defp parse(%{op: :opened, cap: cap}) when is_binary(cap), do: {:ok, {:opened, cap}}
  defp parse(%{op: :converted, cap: cap}) when is_binary(cap), do: {:ok, {:converted, cap}}

  defp parse(%{op: :release, cap: cap}) when is_binary(cap) and byte_size(cap) == 43,
    do: {:ok, {:release, cap}}

  defp parse(%{op: :info, cap: cap}) when is_binary(cap), do: {:ok, {:info, cap}}

  defp parse(%{op: :read, cap: cap, offset: offset})
       when is_binary(cap) and is_integer(offset) and offset >= 0,
       do: {:ok, {:read, cap, offset}}

  defp parse(%{op: :save, cap: cap, expected: version, data: data})
       when is_binary(cap) and is_integer(version) and is_binary(data) do
    with {:ok, bytes} <- block(data, 0), do: {:ok, {:save, cap, version, bytes}}
  end

  defp parse(%{op: :recovery_begin, request_id: request} = params) do
    upload = Map.get(params, :original_upload)
    rest = Map.drop(params, [:request_id, :original_upload])

    with true <- is_binary(request) and Regex.match?(~r/\A[0-9a-f]{64}\z/, request),
         true <- not is_map_key(params, :original_upload) or D.Input.node_id?(upload),
         {:ok, {op, cap, version, total, nil, nil}} <- parse(rest) do
      request = %{id: request, upload: upload}
      {:ok, {op, cap, version, total, request, nil}}
    else
      _ -> {:error, :invalid_input}
    end
  end

  # Only a request leaves the receipt and marker that refuse a named upload.
  defp parse(%{op: :recovery_begin, original_upload: _}), do: {:error, :invalid_input}

  # The name becomes part of a new file name. Only a plain stored name of an
  # editable type is accepted, never a path or a name that Drive would change.
  defp parse(
         %{
           op: :restart_begin,
           cap: cap,
           expected: version,
           original_name: name,
           total: total,
           request_id: request
         } = params
       )
       when is_binary(cap) and version in 1..2_147_483_647 and is_integer(total) and total > 0 and
              is_binary(request) do
    upload = Map.get(params, :original_upload)

    with true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, request),
         true <- not is_map_key(params, :original_upload) or D.Input.node_id?(upload),
         {:ok, ^name} <- D.Input.name(name),
         :edit <- mode(name) do
      original = %{
        request: request,
        name: name,
        upload: upload
      }

      {:ok, {:restart_begin, cap, version, total, original, nil}}
    else
      _ -> {:error, :invalid_input}
    end
  end

  defp parse(%{op: op, cap: cap, expected: version, total: total})
       when op in [:begin, :recovery_begin] and is_binary(cap) and is_integer(version) and
              is_integer(total) and total > 0 do
    if op == :begin,
      do: {:ok, {:begin, cap, version, total}},
      else: {:ok, {:recovery_begin, cap, version, total, nil, nil}}
  end

  defp parse(%{op: :outcome, cap: cap, upload: upload, expected: version})
       when is_binary(cap) and is_binary(upload) and version in 1..2_147_483_646 do
    if D.Input.node_id?(upload),
      do: {:ok, {:outcome, cap, upload, version}},
      else: {:error, :invalid_input}
  end

  defp parse(%{
         op: op,
         cap: cap,
         upload: upload,
         offset: offset,
         data: data
       })
       when op in [:chunk, :recovery_chunk] and is_binary(cap) and is_binary(upload) and
              is_integer(offset) and offset >= 0 and is_binary(data) and data != "" do
    with {:ok, bytes} <- block(data, offset) do
      if op == :chunk,
        do: {:ok, {:chunk, cap, upload, offset, bytes}},
        else: {:ok, {:recovery_chunk, cap, upload, offset, bytes, nil}}
    end
  end

  defp parse(%{
         op: :recovery_finish,
         cap: cap,
         upload: upload,
         expected: version,
         total: total
       })
       when is_binary(cap) and is_binary(upload) and is_integer(version) and is_integer(total),
       do: {:ok, {:recovery_finish, cap, upload, version, total, nil, false}}

  defp parse(%{
         op: op,
         cap: cap,
         upload: upload,
         expected: version,
         total: total
       })
       when op in [:finish, :abandon] and is_binary(cap) and is_binary(upload) and
              is_integer(version) and is_integer(total),
       do: {:ok, {op, cap, upload, version, total}}

  defp parse(_), do: {:error, :invalid_input}

  # Only the start of a file carries the signature of a ZIP or a PDF.
  defp block(data, _) when byte_size(data) > @limit, do: {:error, :too_large}
  defp block(<<"PK", 3, 4, _::binary>> = data, _), do: {:ok, data}
  defp block("%PDF-" <> _ = data, _), do: {:ok, data}
  defp block(data, offset) when offset > 0, do: {:ok, data}
  defp block(_, _), do: {:error, :unsupported}
end
