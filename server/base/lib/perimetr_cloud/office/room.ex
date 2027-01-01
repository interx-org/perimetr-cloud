defmodule PerimetrCloud.Office.Room do
  @moduledoc """
  All open rooms of one Drive file.

  A room is one document inside the engine: a viewer alone, or one or two
  editors together. A PDF has only one editor: in the engine two of them do not
  reliably get each other's changes. This process decides who may enter, asks the engine to save,
  publishes its exports in the Drive with the rights of their authors, and keeps
  everything that is not confirmed.

  Rights are asked from the Drive for every request; nothing here remembers a
  positive answer. An export is acknowledged to the engine only after a receipt.
  """
  use GenServer, restart: :temporary
  alias PerimetrBase.{I18n, Locale}
  alias PerimetrCloud.External.Places
  alias PerimetrCloud.Office.{Legacy, Package, Pdf, Pending}
  require Logger

  @registry PerimetrCloud.Office.Registry
  @block 1_048_576
  # The engine opens no larger file and returns at most twice as much.
  @source 100 * @block
  @idle 1_200_000
  # Callbacks of a room are still recognized this long after its last traffic.
  @late @idle + 120_000
  # Nobody joins a document before its first editor is connected. The page may take as long as
  # its line needs, but this long after its last question it is gone. And once somebody else
  # needs the document, it has had its time after so many ms, see `launching/3`.
  @launch 60_000
  @launching 180_000
  @viewer 60_000
  @rooms 64
  @kept 128

  # A pause of 3 s without changes publishes a version. During slow typing the
  # editor hands changes over every 2.0 to 2.1 s, so a shorter pause would publish
  # all the time. Without a pause the first unsaved change waits at most 30 s.
  @quiet 3_000
  @longest 30_000
  # Sessions of all people from outside together, of one client and of one person.
  @outside 32
  @outside_client div(@outside, 2)
  @outside_each 5

  # An accepted command without its callback counts as failed after this time.
  @answer 60_000
  # A change and the command take different ways. Newer changes are saved again.
  @grace 500
  @retry [5_000, 15_000, 30_000, 60_000]
  # How long a page has for its last edits when the space of a client is used up.
  @last_edits 120_000
  # How often the Drive is asked again whether somebody outside may see a file.
  @ask 5_000
  # How often work that waits for a place in the Drive asks for one.
  @place 30_000

  # A room with any of these keeps its document until the engine has ended it.
  @unsettled ~w(uncertain escrow receipt pending_digest detached recovering copy leaving
                retained restart_blocked storage_full)a

  # Why the Drive takes no copy, although nothing is wrong with it.
  @no_place [:copies]

  @kinds %{
    "docx" => "word",
    "xlsx" => "cell",
    "pptx" => "slide",
    "pdf" => "pdf",
    "doc" => "word",
    "xls" => "cell",
    "ppt" => "slide"
  }
  @mine {"docs.mine", %{}}
  @full {"docs.two", %{}}

  defstruct [
    :key,
    :file,
    :name,
    :ext,
    # What the content of a file with an old name really is.
    :type,
    :v,
    :hash,
    :until,
    :writer,
    :parts,
    :position,
    :submitter,
    :disconnect,
    :launch,
    # Save state: times of the first and the last change without a receipt, the
    # autosave in flight, and when the newest accepted export arrived.
    :first,
    :changed,
    :later,
    :stored,
    :exported,
    :export_ok,
    :auto,
    :auto_next,
    # The single force save the engine works on for this document.
    :slot,
    :farewell,
    :leaving,
    :checkpoint,
    # A finish with an unknown result, its upload and its private record.
    :uncertain,
    :receipt,
    :escrow,
    :not_sent,
    :pending_digest,
    :retry_at,
    :copy,
    # The grant of the one who works on alone after the other has lost the right.
    :heir,
    # The record of the last work while the Drive has no place for a copy of it: `short` says
    # whether there are too many `:copies` already. One is enough, because every export is the
    # whole document. `place_at` is when to ask again.
    :spare,
    :short,
    :place_at,
    # Whether somebody outside may see a file that is open with real names: nil as far as we
    # know, `{:ask, at}` while the Drive has not answered, `:wait` once they may, or
    # `{:asked, nonce}` while the engine says whether it holds anything newer.
    :exposed,
    users: [],
    # The file is open to somebody outside: the engine knows no name of anybody, because it
    # writes them into comments and tells them to the other editor. The real ones are here
    # for employees, see `Relay`.
    neutral: false,
    labels: %{},
    # The client of each author from outside.
    clients: %{},
    # Who of the editors is far beyond the space of their client, and when their edits end.
    # Until then their page saves the last ones and opens the document again to read it.
    over: %{},
    # When each editor changed something last.
    typed: %{},
    # The private records of this room, each with the authors whose edits no save had
    # confirmed when it was written.
    records: %{},
    passed: %{},
    recoverable: [],
    held: [],
    notice: :live,
    fails: 0,
    backoff: 2,
    sockets: 0,
    departing: 0,
    urgent: false,
    configured: false,
    closed: false,
    stopped: false,
    # Ended with everything saved. The page gets this code and asks to open the document again.
    reopen: nil,
    detached: false,
    recovering: false,
    retained: false,
    restart_blocked: false,
    storage_full: false,
    # Records of earlier documents that wait in the same way, the oldest first.
    waits: []
  ]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    case Registry.register(@registry, {:file, opts.file}, nil) do
      {:ok, _} ->
        s =
          Map.merge(
            %{
              rooms: %{},
              # Browser sessions: room, grant, end and whether it may edit.
              sessions: %{},
              # The secret part of the callback address of each room.
              tags: %{},
              # Rooms whose authors lost their rights. Late exports are only kept, or saved
              # beside the file for the one who still has the right.
              quarantine: %{},
              # Confirmed and left rooms. Their last export must hold nothing new.
              settled: %{},
              # Who keeps others out of the file while their editor is not connected: since
              # when, and when that ended.
              launches: %{},
              # Pages that wait for the answer to their goodbye, by command.
              goodbyes: %{},
              transfer: nil,
              waiting: :queue.new(),
              monitors: %{},
              registered: MapSet.new(),
              ticks: true,
              now: fn -> System.monotonic_time(:millisecond) end
            },
            opts
          )

        if s.ticks, do: tick(s)
        {:ok, s}

      {:error, {:already_registered, pid}} ->
        {:stop, {:already_started, pid}}
    end
  end

  defp tick(_) do
    :timer.send_interval(250, :autosave)
    :timer.send_interval(5_000, :sweep)
  end

  # Grants, sessions and keys never reach a log.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {key, _} when key in [:state, :message, :reason, :log] -> {key, :redacted}
      other -> other
    end)
  end

  # A mistake in one request must not end the rooms with their unsaved work. The
  # request is refused, and the state stays as it was before.
  @impl true
  def handle_call(request, from, s) do
    call(request, from, s)
  rescue
    error ->
      report(error, __STACKTRACE__)
      with {:export, key, e} <- request, do: keep(s, key, e)
      {:reply, :error, s}
  end

  @impl true
  def handle_info(message, s) do
    info(message, s)
  rescue
    error ->
      report(error, __STACKTRACE__)

      case {message, s.transfer} do
        {{:transfer, _}, %{export: e}} ->
          keep(s, e.key, e)
          {:noreply, answer(%{s | transfer: nil}, e, :error)}

        _ ->
          {:noreply, s}
      end
  end

  # Whatever went wrong, a finished export is not lost.
  defp keep(s, key, e) do
    if d = s.rooms[key], do: write(s, d, e, nil)
  rescue
    error -> report(error, __STACKTRACE__)
  end

  defp report(error, stack) do
    place =
      for {m, f, a, at} when m == __MODULE__ <- stack,
          do: {f, if(is_list(a), do: length(a), else: a), at[:line]}

    Logger.error(
      "Docs: internal error #{inspect(error.__struct__)} in #{inspect(Enum.take(place, 3))}"
    )
  end

  ## Requests

  defp call({:start, cap}, _, s) do
    case start(s, cap) do
      {:ok, sid, config, s} -> {:reply, {:ok, sid, config}, done(s)}
      {:error, reason, s} -> {:reply, {:error, reason}, done(s)}
    end
  end

  # The editor of this page never came to life. Its grant opens the document once more.
  defp call({:again, sid}, _, s) do
    with {:ok, key, s} <- auth(s, sid),
         {:ok, cap, s} <- forget(s, s.rooms[key], sid) do
      Logger.notice("Docs: an editor did not start, its document is opened again")

      case start(s, cap) do
        {:ok, sid, config, s} -> {:reply, {:ok, sid, config}, done(s)}
        {:error, reason, s} -> {:reply, {:error, reason}, done(s)}
      end
    else
      {:error, s} -> {:reply, :error, done(s)}
      {:busy, s} -> {:reply, {:error, :unavailable}, done(s)}
    end
  end

  defp call({:auth, sid}, _, s) do
    case auth(s, sid) do
      {:ok, key, s} -> {:reply, {:ok, key}, done(s)}
      {:error, s} -> {:reply, :error, done(s)}
    end
  end

  # The grant behind a session, for more work on the same file.
  defp call({:grant, sid}, _, s) do
    case auth(s, sid) do
      {:ok, _, s} -> {:reply, {:ok, s.sessions[sid].cap}, done(s)}
      {:error, s} -> {:reply, :error, done(s)}
    end
  end

  # The real names for this session by the name in the engine, or nil if there is nothing to
  # tell: employees get all of them, and somebody from outside only their own.
  defp call({:labels, sid}, _, s) do
    labels =
      case session(s, sid) do
        {%{external: false}, %{neutral: true} = d} ->
          Map.new(d.labels, fn {ident, {label, _}} -> {ident, label} end)

        {%{cap: cap}, %{neutral: true} = d} ->
          for {ident, ^cap} <- d.users, {_, own} <- [d.labels[ident]], into: %{}, do: {ident, own}

        _ ->
          nil
      end

    {:reply, labels, s}
  end

  # The page only asks. That never renews a session or a grant.
  defp call({:notice, sid}, _, s) do
    {status, s} = s |> loading(sid) |> notice(sid)
    {:reply, if(ending?(s, sid, status), do: "limit", else: status), done(s)}
  end

  defp call({:save_now, sid}, _, s) do
    s =
      with {%{edit: true} = row, d} <- session(s, sid) do
        # Whoever saves is still here.
        d = if match?({^sid, _}, d.farewell), do: %{d | farewell: nil}, else: d
        put(s, row.key, if(not d.closed and d.first, do: %{d | urgent: true}, else: d))
      else
        _ -> s
      end

    {status, s} = notice(s, sid)
    {:reply, status, done(s)}
  end

  defp call({:farewell, sid}, from, s) do
    now = s.now.()

    with {%{until: until} = row, %{closed: false} = d} when until > now <- session(s, sid) do
      # The engine has never heard of a document whose editor was not connected.
      if row.edit and d.launch == nil and finished?(s, d, sid) do
        # A change and a save take different ways, so the engine has the last word:
        # it must hold nothing newer. Otherwise it now exports that in the usual way.
        nonce = nonce()

        s =
          put(%{s | goodbyes: Map.put(s.goodbyes, nonce, from)}, d.key, %{
            d
            | farewell: {sid, nonce}
          })

        {:noreply, done(force_save(s, d.key, nonce))}
      else
        d = if row.edit and d.launch, do: %{d | farewell: {sid, :confirmed}}, else: d
        {:reply, :ok, done(put(s, d.key, d))}
      end
    else
      _ -> {:reply, :error, done(s)}
    end
  end

  # False if the session ended after its rights were checked: nothing may pass then.
  defp call({:changed, sid}, _, s) do
    now = s.now.()

    case session(s, sid) do
      # The page has had the time for its last edits, see `spacious/2`.
      {%{edit: true} = row, %{closed: false} = d} when now >= :erlang.map_get(row.cap, d.over) ->
        {:reply, false, s}

      {%{edit: true} = row, %{closed: false} = d} ->
        later = if d.auto, do: d.later || now, else: d.later
        typed = for {ident, cap} <- d.users, cap == row.cap, into: d.typed, do: {ident, now}
        d = %{d | farewell: nil, changed: now, first: d.first || now, later: later, typed: typed}
        {:reply, true, done(put(s, row.key, d))}

      {_, %{closed: false}} ->
        {:reply, true, s}

      _ ->
        {:reply, false, s}
    end
  end

  # The process that has the line of a page. It may end without a goodbye.
  defp call({:socket, key, pid}, _, s) do
    ref = Process.monitor(pid)
    s = %{s | monitors: Map.put(s.monitors, ref, {:socket, key})}
    {:reply, :ok, done(socket(s, key, 1))}
  end

  ## The engine side

  defp call({:tagged, key, tag}, _, s) do
    now = s.now.()

    case s.tags[key] do
      %{tag: known, until: until} when until > now ->
        {:reply, Plug.Crypto.secure_compare(known, tag), s}

      _ ->
        {:reply, false, s}
    end
  end

  # The type of the document, which its exports must have too.
  defp call({:ext, key}, _, s) do
    room = s.rooms[key] || s.quarantine[key] || s.settled[key]
    {:reply, if(room, do: {:ok, room.ext}, else: :error), s}
  end

  defp call({:source, key}, _, s) do
    {reply, s} = event(s, key, fn s -> source(s, key) end)
    {:reply, reply, done(s)}
  end

  defp call({:read, key, version, offset}, _, s) do
    {reply, s} =
      event(s, key, fn s ->
        with {:ok, info, s} <- source(s, key) do
          with true <- info.version == version and offset in 0..(info.total - 1),
               {:ok, %{data: data}} <- base(s, :read, info.cap, %{offset: offset}),
               do: {:ok, data, s},
               else: (_ -> {:error, :failed, s})
        end
      end)

    {:reply, reply, done(s)}
  end

  # One complete, checked export. Blocks of a large one alternate with other work.
  defp call({:export, key, export}, from, s) do
    export = Map.merge(export, %{key: key, from: from})

    if s.transfer,
      do: {:noreply, %{s | waiting: :queue.in(export, s.waiting)}},
      else: {:noreply, export(s, export)}
  end

  # The engine or the read of its result failed. It will not repeat it by itself.
  defp call({:unsaved, key, nonce}, _, s) do
    s =
      cond do
        s.settled[key] -> late_end(s, key, "no result")
        d = open(s, key) -> put(s, key, d |> lost(nonce, s.now.()) |> free(nonce))
        true -> s
      end

    {:reply, :ok, done(s)}
  end

  # Nobody is in the document and it has no changes.
  defp call({:done, key}, _, s) do
    if s.settled[key] do
      {:reply, :ok, done(late_end(s, key, "no changes"))}
    else
      {reply, s} = event(s, key, fn s -> {:ok, :ok, parted(s, key)} end)
      {:reply, reply, done(s)}
    end
  end

  # One of two editors left. Until their work is confirmed both names stay bound.
  defp call({:left, key, gone, stay}, _, s) do
    {reply, s} =
      event(s, key, fn s ->
        idents = s.rooms[key].users |> Enum.map(&elem(&1, 0)) |> Enum.sort()

        with true <- (gone != stay and idents == Enum.sort([gone, stay])) || {:error, :failed, s},
             {:ok, s} <- check_room(s, key) do
          d = s.rooms[key]
          cap = grant(d, gone)
          nonce = PerimetrCloud.Files.random(16)

          d = %{
            d
            | leaving: {gone, stay, d.position},
              notice: :handoff,
              checkpoint: {gone, stay, nonce},
              departing: d.departing + 1
          }

          sessions = Map.reject(s.sessions, fn {_, row} -> row.key == key and row.cap == cap end)
          me = self()
          {_, ref} = spawn_monitor(fn -> s.departure.(me, key, nonce) end)
          monitors = Map.put(s.monitors, ref, {:departure, key})
          {:ok, nonce, put(%{s | sessions: sessions, monitors: monitors}, key, d)}
        end
      end)

    {:reply, reply, done(s)}
  end

  # `:wait` while an autosave holds the slot, `:gone` once the question is settled.
  defp call({:checkpoint, key, nonce}, _, s) do
    now = s.now.()

    reply =
      case open(s, key) do
        %{checkpoint: {_, _, ^nonce}, slot: {_, until}} when until > now -> :wait
        %{checkpoint: {_, _, ^nonce}} -> :ask
        _ -> :gone
      end

    {:reply, reply, s}
  end

  # No changes is not a receipt. Both stay bound, unless we hold a receipt that
  # covers every change we have seen.
  defp call({:handoff_pending, key, nonce, unchanged}, _, s) do
    {reply, s} =
      event(s, key, fn s ->
        d = s.rooms[key]

        with {gone, stay, ^nonce} <- d.checkpoint, {^gone, ^stay, _} <- d.leaving do
          # A late callback can still confirm it.
          s = put(s, key, %{d | notice: :retry})

          if unchanged and proven?(d) and not busy?(s, key) and not d.recovering and
               not d.detached do
            with {:ok, s} <- check_room(s, key) do
              d = s.rooms[key]
              d = if d.first, do: stored(d, d.changed), else: d
              {:ok, :ok, hand_over(put(s, key, d), key, gone, stay)}
            end
          else
            {:ok, :ok, s}
          end
        else
          _ -> {:error, :failed, s}
        end
      end)

    {:reply, reply, done(s)}
  end

  # Before the service stops: whether every change has a receipt. Saves the rest.
  defp call(:held, _, s) do
    now = s.now.()
    parted = for {_, %{spare: path, until: until}} <- s.quarantine, path && until > now, do: path
    {:reply, held(s) ++ parted, s}
  end

  defp call(:drain, _, s) do
    now = s.now.()

    s =
      Enum.reduce(s.rooms, s, fn {key, d}, s ->
        if (not d.closed and d.writer) && d.first && d.auto == nil,
          do: put(s, key, %{d | urgent: true, auto_next: nil}),
          else: s
      end)

    s = autosave(s, now)

    unsaved =
      Enum.any?(s.rooms, fn {_, d} -> not d.closed and (d.first != nil or d.uncertain != nil) end)

    {:reply, not unsaved and s.transfer == nil, done(s)}
  end

  defp info(:autosave, s), do: {:noreply, done(autosave(s, s.now.()))}

  defp info(:sweep, s) do
    s = s |> sweep(s.now.()) |> done()

    if s.transfer == nil and
         Enum.all?([s.rooms, s.sessions, s.tags, s.quarantine, s.settled], &(&1 == %{})),
       do: {:stop, :normal, s},
       else: {:noreply, s}
  end

  # Somebody outside may see more than before, perhaps this file too. The question waits for
  # the end of the transaction that did it.
  defp info(:shared, s) do
    s =
      Enum.reduce(s.rooms, s, fn {key, d}, s ->
        if not d.closed and not d.neutral and d.writer != nil and d.exposed == nil,
          do: ask_shown(s, key, s.now.()),
          else: s
      end)

    {:noreply, done(s)}
  end

  defp info({:transfer, ref}, %{transfer: %{ref: ref}} = s), do: {:noreply, step(s)}

  defp info({:force_saved, key, nonce, state}, s),
    do: {:noreply, done(answered(s, key, nonce, state))}

  defp info({:DOWN, ref, _, _, _}, s) do
    case Map.pop(s.monitors, ref) do
      {nil, _} -> {:noreply, s}
      {{:socket, key}, monitors} -> {:noreply, done(socket(%{s | monitors: monitors}, key, -1))}
      {{:departure, key}, monitors} -> {:noreply, departed(%{s | monitors: monitors}, key)}
    end
  end

  # The engine and everything typed since the last export are gone. Exports that
  # we hold stay: a transfer goes on, an unresolved one waits for the next start.
  defp info(:engine_lost, s) do
    s =
      Enum.reduce(s.rooms, s, fn {key, d}, s ->
        # The page still has to learn the reason, so its grant stays.
        put(s, key, %{d | stopped: true, slot: nil, closed: d.closed or not busy?(s, key)})
      end)

    {:noreply, done(%{s | settled: %{}})}
  end

  defp info(_, s), do: {:noreply, s}

  # Names of this process follow its state. Ended rooms are dropped, but a page
  # whose engine stopped still learns the reason.
  defp done(s) do
    now = s.now.()

    rooms =
      Map.reject(s.rooms, fn {key, d} ->
        d.closed and not busy?(s, key) and not ((d.stopped or d.reopen != nil) and d.until > now)
      end)

    open = Map.filter(s.sessions, fn {_, row} -> match?(%{closed: false}, rooms[row.key]) end)

    sessions = Map.filter(s.sessions, fn {_, row} -> is_map_key(rooms, row.key) end)
    s = %{s | rooms: rooms, sessions: sessions}

    names =
      Enum.concat([
        for({sid, _} <- s.sessions, do: {:session, sid}),
        for({sid, _} <- open, do: {:seat, sid}),
        for({key, _} <- s.tags, do: {:room, key}),
        for({key, %{closed: false}} <- s.rooms, do: {:open, key}),
        for(
          {sid, %{external: {client, user}}} <- open,
          do: {:outside, {client, user, sid}}
        )
      ])
      |> MapSet.new()

    for name <- MapSet.difference(s.registered, names), do: Registry.unregister(@registry, name)

    # A session says whose it is if the person is from outside.
    value = fn
      {:session, sid} -> s.sessions[sid].external || nil
      _ -> nil
    end

    for name <- MapSet.difference(names, s.registered),
        do: {:ok, _} = Registry.register(@registry, name, value.(name))

    %{s | registered: names}
  end

  ## Opening

  defp start(s, cap) do
    sid = PerimetrCloud.Files.random(24)
    key = PerimetrCloud.Files.random(20)

    with {:ok, info, s} <- entering(s, cap),
         {:ok, engine} <- engine(s),
         {:ok, info, at, s} <- reserve(s, cap, info, key) do
      ident = "#{info.user}-#{PerimetrCloud.Files.random(6)}"
      d = s.rooms[at]
      edit = info.edit

      d = %{
        d
        | users: d.users ++ [{ident, cap}],
          writer: d.writer || (edit && cap) || nil,
          labels: Map.put(d.labels, ident, {info.label, info.own}),
          clients: if(info.external, do: Map.put(d.clients, ident, info.client), else: d.clients)
      }

      now = s.now.()
      external = info.external and {info.client, info.user}
      row = %{key: at, cap: cap, until: now + @idle, edit: edit, external: external}
      tag = s.tags[at] || %{tag: PerimetrCloud.Files.random(32)}
      s = put(s, at, d)
      s = put_in(s.sessions[sid], row)
      s = put_in(s.tags[at], Map.put(tag, :until, now + @late))

      # No live room may race the recovery of its own unresolved save.
      s =
        if edit and at == key,
          do: put(s, at, %{d | recoverable: Pending.inventory(s.state)}),
          else: s

      s = if edit, do: restore(s, at), else: s

      # The version this person returns to with a rollback. Autosaves do not move
      # it, and there is no editor without it.
      case if(edit, do: base(s, :opened, cap), else: {:ok, nil}) do
        {:ok, _} ->
          d = s.rooms[at]
          d = if at == key, do: %{d | configured: true, launch: now + @launch}, else: d
          s = if at == key and edit, do: launching(s, opener(d), now), else: s
          config = engine.config.(config(d, info, ident, edit), at, tag.tag)
          # Only for our page, so not a part of what is signed for the engine.
          config = if note = note(info), do: Map.put(config, :note, note), else: config
          config = Map.merge(config, Map.take(info, [:convert, :unreadable, :locked]))
          config = if external, do: Map.put(config, :picture, Places.picture()), else: config
          {:ok, sid, config, put(s, at, d)}

        _ ->
          s = %{s | sessions: Map.delete(s.sessions, sid)}

          s =
            if at == key,
              do: %{s | rooms: Map.delete(s.rooms, at), tags: Map.delete(s.tags, at)},
              else:
                put(s, at, %{s.rooms[at] | users: List.keydelete(s.rooms[at].users, ident, 0)})

          refuse(s, cap, :unavailable)
      end
    else
      {:error, reason, s} -> refuse(s, cap, reason)
      {:error, reason} -> refuse(s, cap, reason)
    end
  end

  defp refuse(s, cap, reason) do
    reason =
      if match?({:occupied, _}, reason) or reason == :stopped, do: reason, else: :unavailable

    {:error, reason, release(s, [cap])}
  end

  defp entering(s, cap) do
    with {:ok, %{size: size} = info} when size in 1..@source <- base(s, :info, cap),
         true <- info.id == s.file and is_map_key(@kinds, ext(info.name)),
         do: {:ok, Map.put(info, :cap, cap), s},
         else: (_ -> {:error, :unavailable, s})
  end

  # Only a person whose right to the file is known learns that the engine is down.
  defp engine(s), do: s.engine.()

  defp reserve(s, cap, info, key) do
    now = s.now.()

    with {:ok, s} <- settle_priors(s, info, now) do
      {keep, drop} =
        Map.split_with(s.rooms, fn {_, d} ->
          busy?(s, d.key) or (d.closed and d.reopen != nil and d.until > now) or
            (not d.closed and (d.until > now or d.uncertain != nil) and
               not (d.writer == nil and d.v < info.version and d.ext != "pdf"))
        end)

      stale = for {_, d} <- drop, not d.closed or d.stopped, {_, c} <- d.users, c != cap, do: c

      sessions =
        Map.filter(s.sessions, fn {_, row} -> row.until > now and is_map_key(keep, row.key) end)

      s = done(release(%{s | rooms: keep, sessions: sessions}, stale))

      with true <-
             (count(:seat) < @rooms and count(:open) < @rooms) || {:error, :unavailable, s},
           :ok <- few(info),
           {:ok, at, s} <-
             if(info.edit, do: join(s, info, now, Map.keys(s.rooms)), else: {:ok, nil, s}) do
        if at, do: {:ok, info, at, s}, else: create(s, cap, info, key, now)
      else
        # A PDF opens for reading beside its only editor.
        {:reading, note, s} -> create(s, cap, reading(info, note), key, now)
        {:many, why} -> {:error, {:occupied, text(info, why)}, s}
        error -> error
      end
    end
  end

  # Employees always find room beside the people from outside, and the people of one client
  # beside those of another.
  defp few(%{external: false}), do: :ok

  defp few(%{client: client, user: user}) do
    cond do
      count(:outside, {client, user, :_}) >= @outside_each ->
        {:many, {"docs.many_own", %{"limit" => @outside_each}}}

      count(:outside, {client, :_, :_}) >= @outside_client ->
        {:many, {"docs.many_client", %{"limit" => @outside_client}}}

      count(:outside) >= @outside ->
        {:many, {"docs.many_all", %{}}}

      true ->
        :ok
    end
  end

  # A person who may edit the file only reads it now, and learns why.
  defp reading(info, why), do: Map.merge(info, %{edit: false, why: why})

  # The engine lets a reader fill in the fields of a PDF, but saves nothing of it.
  defp note(info) do
    default = if ext(info.name) == "pdf" and not info.edit, do: {"docs.pdf_view", %{}}
    if why = info[:why] || default, do: text(info, why)
  end

  defp text(info, {key, values}) do
    lang = info[:lang] || "ru"
    key = I18n.key(key, info[:external] == true)
    Locale.with_locale({lang, lang}, fn -> I18n.t(key, values) end)
  end

  # A file of an old format: what it is, and how the person can get one to edit.
  defp old(s, cap, info) do
    if Legacy.new(ext(info.name)) do
      large = info.size > Legacy.limit()
      size = if large, do: @block, else: info.size

      with {:ok, data} <- Legacy.read(&base(s, &1, &2, &3), cap, size),
           {:ok, old} <- inspected(info, data, large),
           {:ok, state} <- base(s, :converted, cap) do
        {:ok, old.type, offer(info, old, state, large)}
      else
        :error -> {:error, {:occupied, text(info, {"docs.old_unknown", %{}})}}
        _ -> :error
      end
    else
      {:ok, nil, info}
    end
  end

  # The list of the parts of a large file may lie at its end.
  defp inspected(info, <<0xD0CF11E0A1B11AE1::64, _::binary>>, true),
    do: {:ok, %{type: ext(info.name), protected: false}}

  defp inspected(info, data, _), do: Legacy.inspect(ext(info.name), data)

  defp offer(info, old, state, large) do
    {why, label} =
      cond do
        state.write and state.copy != nil ->
          name = %{"name" => state.copy.name}
          {{"docs.old_has", name}, {"docs.old_open", name}}

        not state.write ->
          {{"docs.old_no_right", %{}}, nil}

        old.protected ->
          {{"docs.old_password", %{}}, nil}

        large ->
          {{"docs.old_large", %{"size" => div(Legacy.limit(), @block)}}, nil}

        true ->
          {{"docs.old_view", %{}}, {"docs.old_edit", %{}}}
      end

    # Our look at the file is a quick one. The engine may still find it damaged.
    info = Map.merge(info, %{why: why, unreadable: text(info, {"docs.old_unknown", %{}})})
    info = if old.protected, do: Map.put(info, :locked, true), else: info

    if label do
      offer = %{
        label: text(info, label),
        working: text(info, {"docs.old_working", %{}}),
        failed: text(info, {"docs.old_failed", %{}})
      }

      Map.put(info, :convert, offer)
    else
      info
    end
  end

  # An unknown result of the same file is cleared up first.
  defp settle_priors(s, info, now) do
    Enum.reduce_while(Map.keys(s.rooms), {:ok, s}, fn key, {:ok, s} ->
      d = s.rooms[key]

      if d.closed or d.until <= now do
        {:cont, {:ok, s}}
      else
        case reconcile(s, key) do
          {:ok, s} ->
            {:cont, {:ok, s}}

          {:error, reason, s} ->
            d = s.rooms[key]
            keep = if reason == :failed, do: info.version <= d.v, else: d.uncertain != nil

            if keep,
              do: {:halt, {:error, reason, s}},
              else: {:cont, {:ok, put(s, key, %{d | closed: true})}}
        end
      end
    end)
  end

  # An editor joins the one live editor of the same version. A viewer never does:
  # it reads a committed version, and closing a writer must not close it.
  defp join(s, _, _, []), do: {:ok, nil, s}

  defp join(s, info, now, [key | rest]) do
    d = s.rooms[key]

    cond do
      d.closed or d.writer == nil or d.v != info.version or d.detached ->
        join(s, info, now, rest)

      vacated?(s, d) and map_size(s.settled) < @kept ->
        # It may be the same page, loaded once more.
        join(settle(s, d, [info.cap]), info, now, rest)

      overdue?(s, d, now) ->
        join(close(s, key, [info.cap]), info, now, rest)

      true ->
        with {:ok, s} <- check_room(s, key) do
          d = s.rooms[key]
          own = Enum.any?(d.users, fn {ident, _} -> account(ident) == info.user end)

          cond do
            d.ext == "pdf" and d.ext == ext(info.name) ->
              meet(s, d, info, own, now, rest)

            not d.configured or d.launch != nil or d.ext != ext(info.name) ->
              {:error, :unavailable, s}

            length(d.users) >= 2 and info.external and not d.neutral ->
              {:reading, {"docs.guest_wait", %{}}, s}

            length(d.users) >= 2 ->
              {:many, if(own, do: @mine, else: @full)}

            true ->
              meet(s, d, info, own, now, rest)
          end
        else
          # The old room stays for its delayed export, but nobody joins it.
          {:error, :conflict, s} -> join(detach(s, key), info, now, rest)
          {:error, :denied, s} -> join(s, info, now, rest)
          error -> error
        end
    end
  end

  defp meet(s, %{key: key} = d, info, own, now, rest) do
    [{_, grant} | _] = d.users

    case base(s, :check, grant) do
      {:error, :conflict} ->
        join(detach(s, key), info, now, rest)

      # Whoever may not edit any more cannot hold the document either.
      result
      when result == {:error, :denied} or (elem(result, 0) == :ok and not elem(result, 1).edit) ->
        join(s |> isolate(key) |> close(key), info, now, rest)

      {:ok, %{edit: true} = peer}
      when peer.version == info.version and peer.id == info.id and not d.recovering ->
        own = own or peer.user == info.user

        case {d.ext, own} do
          {"pdf", true} ->
            {:reading, {"docs.pdf_mine", %{}}, s}

          {"pdf", false} ->
            name = if info.external, do: peer.role, else: peer.label
            {:reading, {"docs.pdf_busy", %{"name" => name}}, s}

          {_, true} ->
            {:many, @mine}

          # The engine knows the names here. The room ends as soon as all is saved.
          _ when info.external and not d.neutral ->
            {:reading, {"docs.guest_wait", %{}}, s}

          _ ->
            {:ok, key, s}
        end

      _ ->
        {:error, :unavailable, s}
    end
  end

  defp create(s, cap, info, key, now) do
    with {:ok, hash, protection} <-
           if(info.edit, do: digest(s, cap, info), else: {:ok, nil, nil}),
         {:ok, type, info} <- old(s, cap, info) do
      {info, hash} =
        if protection,
          do: {reading(info, {"docs.pdf_#{protection}", %{}}), nil},
          else: {info, hash}

      room = %__MODULE__{
        key: key,
        file: info.id,
        name: info.name,
        ext: ext(info.name),
        type: type,
        v: info.version,
        hash: hash,
        neutral: info.shown,
        until: now + @idle
      }

      {:ok, info, key, put(s, key, room)}
    else
      {:error, {:occupied, _} = reason} -> {:error, reason, s}
      _ -> {:error, :unavailable, s}
    end
  end

  # The digest of the file and, for a PDF, why it must not be edited.
  defp digest(s, cap, %{size: total, name: name}) do
    pdf = ext(name) == "pdf"
    start = {:ok, :crypto.hash_init(:sha256), {nil, ""}}

    Enum.reduce_while(0..(total - 1)//@block, start, fn offset, {:ok, hash, protection} ->
      case base(s, :read, cap, %{offset: offset}) do
        {:ok, %{data: data}} when byte_size(data) == min(total - offset, @block) ->
          protection = if pdf, do: Pdf.protection(protection, data), else: protection
          {:cont, {:ok, :crypto.hash_update(hash, data), protection}}

        _ ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, hash, {protection, _}} -> {:ok, :crypto.hash_final(hash), protection}
      error -> error
    end
  end

  defp config(d, info, ident, edit) do
    editor = %{
      mode: if(edit, do: "edit", else: "view"),
      lang: info[:lang] || "ru",
      # Nobody shares the room of a reader, and nothing of it is saved.
      user: %{id: ident, name: if(edit and d.neutral, do: info.role, else: info.own)},
      customization: %{forcesave: true, autosave: true, plugins: false}
    }

    # A filled form of ONLYOFFICE opens like any other PDF. Without this the editor first loads
    # a page that asks the engine, which is refused here, and only then itself.
    form = if d.ext == "pdf", do: %{isForm: false}, else: %{}

    %{
      documentType: @kinds[d.ext],
      type: "desktop",
      width: "100%",
      height: "100%",
      document:
        Map.merge(form, %{
          key: d.key,
          title: info.name,
          fileType: d.type || d.ext,
          permissions: %{edit: edit, review: edit, comment: edit, download: false, print: false}
        }),
      editorConfig:
        if(edit, do: Map.put(editor, :coEditing, %{mode: "fast", change: false}), else: editor)
    }
  end

  # Exports without a receipt from before a restart become a separate copy, or
  # turn out to be published. Only their own authors, all present, can do that, or the
  # owner of the folder if one of the authors can never come again.
  defp restore(s, key) do
    d = s.rooms[key]

    if d.uncertain || d.recovering,
      do: s,
      else: Enum.reduce(d.recoverable, s, &restore(&2, key, &1))
  end

  defp restore(s, key, path) do
    d = s.rooms[key]
    grants = Map.new(d.users, fn {ident, cap} -> {account(ident), cap} end)

    with false <- path in held(s),
         {:ok, %{"file" => file, "ext" => ext} = meta, raw} when file == d.file and ext == d.ext <-
           Pending.read(s.state, path),
         false <- left(s, d, path, meta, raw, grants),
         %{"submitter" => who, "authors" => authors} when is_map_key(grants, who) <- meta do
      cond do
        who not in authors or length(authors) > 2 or Enum.uniq(authors) != authors ->
          put(s, key, %{d | restart_blocked: true})

        not Enum.all?(authors, &is_map_key(grants, &1)) ->
          put(s, key, %{d | notice: :await_peer})

        true ->
          case replay(s, d, meta, raw, grants, who, authors -- [who]) do
            {:ok, notice} ->
              Pending.delete(path)
              Logger.notice("Docs: unresolved export settled: #{notice}")
              put(s, key, %{d | notice: notice, recoverable: List.delete(d.recoverable, path)})

            {:error, reason} when reason in @no_place ->
              put(s, key, wait(d, path, reason, s.now.()))

            {:error, _} ->
              Logger.warning("Docs: private export retained")
              put(s, key, %{d | restart_blocked: true})
          end
      end
    else
      {:ok, s} -> s
      _ -> s
    end
  end

  # The records that a document which is still open works with.
  defp held(s),
    do:
      for(
        {_, %{closed: false} = r} <- s.rooms,
        path <- [r.escrow, r.spare | r.held],
        path,
        do: path
      )

  # Each of them is the work of another document from before. Nothing says that a newer one
  # holds all of an older one, so every one waits for a copy of its own.
  defp wait(d, path, reason, now),
    do: %{d | waits: List.delete(d.waits, path) ++ [path], short: reason, place_at: now + @place}

  # The Drive decides whether one of those present may have it.
  defp left(s, d, path, %{"authors" => authors} = meta, raw, grants) do
    with false <- Enum.all?(authors, &is_map_key(grants, &1)),
         {:ok, parts} <- Package.parts(d.ext, raw),
         record = %{
           submitter: meta["submitter"],
           authors: authors,
           version: meta["version"],
           name: meta["original_name"],
           upload: meta["upload"],
           request: Package.request_id(parts),
           data: raw
         },
         {:ok, result} <-
           Enum.find_value(grants, fn {_, cap} ->
             with {:error, _} <- base(s, :left, cap, record), do: nil
           end) do
      Pending.delete(path)
      Logger.notice("Docs: work of an author who has left saved separately")
      notice = if result[:state] == :committed, do: d.notice, else: :copy
      d = %{d | notice: notice, recoverable: List.delete(d.recoverable, path)}
      {:ok, put(s, d.key, d)}
    else
      _ -> false
    end
  end

  defp replay(s, d, meta, raw, grants, who, others) do
    cap = grants[who]
    peer = for other <- others, into: %{}, do: {:peer, grants[other]}
    args = Map.merge(%{expected: meta["version"], total: byte_size(raw)}, peer)

    with true <- Enum.all?([who | others], &author?(s, grants[&1], &1, d.file)),
         {:ok, parts} <- Package.parts(d.ext, raw),
         request = %{request_id: Package.request_id(parts), original_name: meta["original_name"]},
         named = if(meta["upload"], do: %{original_upload: meta["upload"]}, else: %{}),
         {:ok, result} <-
           base(s, :restart_begin, cap, args |> Map.merge(request) |> Map.merge(named)) do
      case result do
        %{state: :committed, version: version} ->
          if meta["upload"] && version == meta["version"] + 1,
            do: {:ok, :live},
            else: {:error, :failed}

        _ ->
          with {:ok, _} <- copy(s, d, cap, result, raw, args, peer), do: {:ok, :copy}
      end
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :failed}
    end
  end

  defp author?(s, cap, user, file) do
    case base(s, :check, cap) do
      {:ok, %{edit: true, id: ^file, user: ^user}} -> true
      _ -> false
    end
  end

  # Uploads a separate copy, unless the receipt already names one.
  defp copy(s, d, cap, result, data, args, peer, silent \\ %{}) do
    result =
      with %{upload: upload} <- result,
           :ok <- blocks(s, :recovery_chunk, cap, upload, data, peer),
           args = args |> Map.put(:upload, upload) |> Map.merge(silent),
           {:ok, result} <- base(s, :recovery_finish, cap, args),
           do: result

    case result do
      %{version: 1, id: id} when id != d.file -> {:ok, id}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :failed}
    end
  end

  defp blocks(s, op, cap, upload, data, extra) do
    Enum.reduce_while(0..(byte_size(data) - 1)//@block, :ok, fn offset, :ok ->
      case block(s, op, cap, upload, data, offset, extra) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp block(s, op, cap, upload, data, offset, extra) do
    count = min(byte_size(data) - offset, @block)

    fields =
      Map.merge(%{upload: upload, offset: offset, data: binary_part(data, offset, count)}, extra)

    case base(s, op, cap, fields) do
      {:ok, %{offset: next}} when next == offset + count -> :ok
      {:ok, _} -> {:error, :failed}
      error -> error
    end
  end

  ## Rights

  defp auth(s, sid) do
    now = s.now.()

    with {%{until: until} = row, %{closed: false}} when until > now <- session(s, sid),
         {:ok, s} <- reconcile(s, row.key),
         %{closed: false, detached: false} <- s.rooms[row.key],
         {:ok, s} <- check_room(s, row.key),
         {:ok, v} <- base(s, :check, row.cap),
         d = s.rooms[row.key],
         true <- (v.edit or not row.edit) and v.id == d.file,
         true <- current?(d, v.version) do
      now = s.now.()
      s = put(s, d.key, %{d | until: now + @idle})
      s = put_in(s.sessions[sid].until, now + @idle)
      {:ok, d.key, put_in(s.tags[d.key].until, now + @late)}
    else
      {:error, _, s} -> {:error, s}
      _ -> {:error, s}
    end
  end

  # A PDF is often read beside its editor, whose saves must not end the reading.
  defp current?(d, version), do: version == d.v or (d.ext == "pdf" and d.writer == nil)

  # An export of two authors is never published with the rights of one.
  defp check_room(s, key) do
    d = s.rooms[key]

    if d.writer && length(d.users) > 1 do
      answers =
        for {_, cap} <- d.users do
          case base(s, :check, cap) do
            {:ok, %{edit: true} = v} when v.version == d.v and v.id == d.file -> :ok
            {:ok, %{edit: true}} -> :failed
            {:ok, _} -> :denied
            {:error, reason} -> reason
          end
        end

      cond do
        # Delayed callbacks are kept, but nothing goes into the file any more. This comes
        # first: a file that has changed too asks for a copy, and that needs both of them.
        :denied in answers -> {:error, :denied, s |> isolate(key) |> close(key)}
        reason = Enum.find(answers, &(&1 != :ok)) -> {:error, reason, s}
        true -> {:ok, s}
      end
    else
      {:ok, s}
    end
  end

  # Only the binding of the callbacks is remembered, not the lost grants. If one of two
  # authors still has the right, see inherit/2, theirs stays for the last exports.
  defp isolate(s, key) do
    d = s.rooms[key]
    now = s.now.()
    kept = Map.filter(s.quarantine, fn {_, q} -> q.until > now end)

    if d.writer == nil or is_map_key(kept, key) or map_size(kept) >= @kept,
      do: %{s | quarantine: kept},
      else: %{
        s
        | quarantine:
            Map.put(
              kept,
              key,
              inherit(s, %{
                d
                | until: now + @late,
                  uncertain: nil,
                  escrow: nil,
                  held: [],
                  spare: nil,
                  waits: []
              })
            )
      }
  end

  # One of two authors has lost the right. When a save has confirmed everything they typed,
  # all else that the engine still sends is the work of the other one, who needs nobody for
  # it. Otherwise it may hold edits of both. Nothing can tell these apart, and they must not
  # go under the name of the other one, so both names stay bound. The same counts for every
  # record of an earlier export: a text that was taken back since is in no save.
  defp inherit(s, %{users: [_, _]} = d) do
    # A file that has changed since says nothing against the right.
    right? = fn {_, cap} ->
      case base(s, :check, cap) do
        {:ok, %{edit: edit}} -> edit
        {:error, reason} -> reason == :conflict
      end
    end

    with {[{stay, cap}], [{gone, _}]} <- Enum.split_with(d.users, right?),
         false <- account(gone) in unconfirmed(d) do
      Logger.info("Docs: one author lost the right, the other one inherits")
      q = %{d | users: [{stay, cap}], passed: Map.put(d.passed, gone, stay), heir: cap}
      both = Enum.sort([account(gone), account(stay)])
      for {path, open} <- d.records, account(gone) not in open, do: adopt(s, q, path, both)
      q
    else
      _ -> d
    end
  end

  defp inherit(_, d), do: d

  defp unconfirmed(d) do
    for {ident, _} <- d.users,
        last = d.typed[ident],
        d.stored == nil or last > d.stored,
        do: account(ident)
  end

  # A record of both becomes one of the heir, and a copy beside the file if the Drive takes
  # it now. Its upload was never published, or the room would know.
  defp adopt(s, %{users: [{ident, _}]} = q, path, both) do
    with {:ok, %{"authors" => ^both} = meta, raw} <- Pending.read(s.state, path),
         {:ok, parts} <- Package.parts(q.ext, raw) do
      e = %{user: ident, data: raw, digest: :crypto.hash(:sha256, raw), parts: parts}
      former = %{q | v: meta["version"], name: meta["original_name"]}

      with false <- same?(q, e), {:ok, own} <- write(s, former, e, nil) do
        Pending.delete(path)
        beside(s, q, own)
      else
        # The file already holds this.
        true -> Pending.delete(path)
        _ -> Logger.warning("Docs: private record still names both authors")
      end
    end
  end

  defp detach(s, key), do: put(s, key, %{s.rooms[key] | detached: true})

  defp close(s, key, kept \\ []) do
    d = s.rooms[key]
    s |> put(key, %{d | closed: true}) |> release(for({_, cap} <- d.users, do: cap) -- kept)
  end

  # The engine has ended the document. A page that is still there, for example without a
  # connection, hears for as long as after `reopen/2` that its work is not in the file.
  defp parted(s, key) do
    s = close(s, key)
    d = s.rooms[key]

    code =
      cond do
        d.reopen -> d.reopen
        d.spare -> "copies_end"
        d.copy -> "copy_end"
        true -> nil
      end

    if code,
      do: put(s, key, %{d | reopen: code, exposed: nil, until: s.now.() + @late}),
      else: s
  end

  # A repeated request must not evict a live author or reader.
  defp release(s, caps) do
    live = for {_, %{closed: false} = d} <- s.rooms, {_, cap} <- d.users, do: cap
    heirs = for {_, %{heir: cap}} when cap != nil <- s.quarantine, do: cap
    for cap <- Enum.uniq(caps) -- (live ++ heirs), do: base(s, :release, cap)
    s
  end

  ## What the page is told

  # A page that has other trouble hears of that first, and saves later.
  defp ending?(s, sid, status) do
    case session(s, sid) do
      {%{cap: cap}, %{over: over}} ->
        is_map_key(over, cap) and
          status not in ~w(denied stopped reopen reopen_copy copy_end copies_end pending full)

      _ ->
        false
    end
  end

  defp notice(s, sid) do
    case session(s, sid) do
      # Without the engine nothing typed now reaches the Drive. Lost rights still
      # come first.
      {row, %{stopped: true}} ->
        case base(s, :check, row.cap) do
          {:ok, %{edit: false}} when row.edit -> {"denied", s}
          {:error, :denied} -> {"denied", s}
          {:error, :failed} -> {"pending", s}
          _ -> {"stopped", s}
        end

      {_, %{reopen: code}} when code != nil ->
        {code, s}

      {row, %{closed: false} = d} ->
        if row.until > s.now.(), do: {standing(s, row, d), s}, else: {"denied", s}

      _ ->
        {"denied", s}
    end
  end

  defp standing(s, row, d) do
    case (row.edit or d.ext == "pdf") && base(s, :check, row.cap) do
      {:ok, %{edit: false}} when row.edit ->
        "denied"

      {:error, :denied} ->
        "denied"

      # A page that only reads has nothing to lose.
      {:error, _} when not row.edit ->
        to_string(d.notice)

      {:error, :failed} ->
        "pending"

      {:error, :conflict} ->
        cond do
          d.storage_full -> "full"
          d.short -> short(d)
          d.retained or d.escrow != nil -> "pending"
          d.copy -> "copy"
          true -> "conflict"
        end

      _ ->
        cond do
          d.storage_full -> "full"
          d.short -> short(d)
          d.restart_blocked or d.retained or d.uncertain != nil or d.escrow != nil -> "pending"
          d.copy -> "copy"
          row.edit and d.notice == :live -> to_string(save_state(d))
          true -> to_string(d.notice)
        end
    end
  end

  # Only what is on the disk is told to wait there.
  defp short(d) do
    case save_state(d) do
      state when state in [:live, :saved] -> to_string(d.short)
      state -> to_string(state)
    end
  end

  # One attempt without a receipt can still be a button save on its way.
  defp save_state(%{first: nil, stored: nil}), do: :live
  defp save_state(%{first: nil}), do: :saved
  defp save_state(d), do: if(d.export_ok == false or d.fails > 1, do: :pending, else: :saving)

  ## Autosave

  defp autosave(s, now) do
    Enum.reduce(Map.keys(s.rooms), s, fn key, s ->
      d = s.rooms[key]
      d = if d.auto && now >= d.auto.until, do: unsaved(d, now, 2), else: d
      s = put(s, key, d)
      s = if match?({:ask, _}, d.exposed), do: ask_shown(s, key, now), else: s
      s = ask_exposed(s, key, now)
      d = s.rooms[key]
      due = d.urgent or now - (d.changed || now) >= @quiet or now - (d.first || now) >= @longest

      if d.closed or d.writer == nil or d.first == nil or d.auto != nil or
           now < (d.auto_next || now) or
           d.uncertain != nil or (d.leaving != nil and d.notice == :handoff) or not due do
        put(s, key, d)
      else
        nonce = nonce()
        auto = %{nonce: nonce, through: now - @grace, until: now + @answer}
        s |> put(key, %{d | auto: auto, urgent: false}) |> force_save(key, nonce)
      end
    end)
  end

  # At most one force save per document. The checkpoint of a departure goes first.
  defp force_save(s, key, nonce) do
    d = s.rooms[key]
    now = s.now.()

    if d.departing > 0 or match?({_, until} when until > now, d.slot) do
      answered(s, key, nonce, :busy)
    else
      me = self()
      ask = s.force_save
      spawn(fn -> send(me, {:force_saved, key, nonce, ask.(key, nonce)}) end)
      put(s, key, %{d | slot: {nonce, now + @answer}})
    end
  end

  # The callback may arrive before this answer. `:none` means that the engine has
  # nothing newer than its last export.
  defp answered(s, key, nonce, state) do
    {from, goodbyes} = Map.pop(s.goodbyes, nonce)
    if from, do: GenServer.reply(from, :ok)
    s = %{s | goodbyes: goodbyes}

    case s.rooms[key] do
      nil ->
        s

      d ->
        now = s.now.()
        d = if state in [:none, :refused], do: free(d, nonce), else: d
        Logger.info("Docs: force save #{state}")

        case d do
          %{farewell: {sid, ^nonce}} ->
            calm = state == :none and finished?(s, d, sid)
            put(s, key, %{d | farewell: if(calm, do: {sid, :confirmed})})

          %{exposed: {:asked, ^nonce}} ->
            if state == :none and all_saved?(s, d) and map_size(s.settled) < @kept,
              do: reopen(s, d),
              else: put(s, key, %{d | exposed: {:wait, now + @quiet}})

          %{auto: %{nonce: ^nonce}} when state not in [:sent, :unknown] ->
            put(
              s,
              key,
              cond do
                state == :busy -> %{d | auto: nil, auto_next: now + 1000}
                state == :none and proven?(d) -> stored(d, d.changed)
                true -> unsaved(d, now, 1)
              end
            )

          _ ->
            put(s, key, d)
        end
    end
  end

  # The last export is in the Drive only if it was accepted, and it covers only
  # the changes before it.
  defp proven?(d),
    do:
      d.export_ok != false and
        (d.changed == nil or (d.exported != nil and d.exported > d.changed))

  defp unsaved(d, now, count) do
    fails = d.fails + count
    wait = Enum.at(@retry, min(fails, length(@retry)) - 1)
    %{d | auto: nil, later: nil, fails: fails, auto_next: now + wait}
  end

  defp stored(d, through) do
    newer = (d.changed || through) > through
    first = if newer, do: d.later || d.changed
    urgent = newer and d.urgent
    stored = max(d.stored || through, through)

    %{
      d
      | auto: nil,
        fails: 0,
        auto_next: nil,
        later: nil,
        stored: stored,
        first: first,
        urgent: urgent
    }
  end

  defp landed(d, position),
    do: %{d | export_ok: true, exported: div(position, 1_000_000)}

  # An export did not reach the Drive.
  defp lost(d, nonce, now) do
    d = %{d | export_ok: false}
    if nonce != nil and match?(%{nonce: ^nonce}, d.auto), do: unsaved(d, now, 1), else: d
  end

  defp free(%{slot: {nonce, _}} = d, nonce), do: %{d | slot: nil}
  defp free(d, _), do: d

  defp nonce, do: "auto-" <> PerimetrCloud.Files.random(16)

  ## Closing

  # The engine waits 5 s after the last editor left, exports the document once
  # more, and only then ends it. The page says goodbye when the Drive has confirmed
  # everything. That ends nothing yet: any change or save takes it back. The next
  # start then gets a room of its own, and the late export of the old one is never
  # published: it must hold nothing new, or it is kept privately.
  defp vacated?(s, d) do
    case d.farewell do
      {sid, :confirmed} -> d.launch != nil or finished?(s, d, sid)
      _ -> false
    end
  end

  # This session is the only editor, and nothing of the room is unsettled.
  defp finished?(s, d, sid) do
    row = s.sessions[sid]

    row != nil and row.key == d.key and d.writer == row.cap and
      match?([{_, cap}] when cap == row.cap, d.users) and calm?(s, d)
  end

  # Everything that was typed here is in the Drive, and nothing is under way.
  defp calm?(s, d) do
    not d.closed and d.configured and save_state(d) in [:saved, :live] and
      d.auto == nil and d.export_ok != false and d.notice == :live and d.held == [] and
      Enum.all?(@unsettled, &(Map.fetch!(d, &1) in [nil, false])) and not busy?(s, d.key)
  end

  # The same, but it may be saved beside the file. Work from before this document that waits
  # for something is none of it.
  defp all_saved?(s, d) do
    beside = %{recovering: false, detached: false, copy: nil, restart_blocked: false}
    notice = if d.notice in [:copy, :await_peer], do: :live, else: d.notice
    calm?(s, d |> Map.merge(beside) |> Map.put(:notice, notice))
  end

  # Whether somebody outside may see the file. No answer is no reason to go on with the names,
  # so the question is repeated. If the file has changed since, or has another name or place,
  # these grants cannot tell any more, and then it counts as open if there are clients at all.
  defp ask_shown(s, key, now) do
    d = s.rooms[key]

    due =
      case d.exposed do
        nil -> true
        {:ask, at} -> now >= at
        _ -> false
      end

    if due and not d.closed do
      answers =
        Enum.map(d.users, fn {_, cap} ->
          case base(s, :info, cap) do
            {:ok, %{shown: shown}} -> shown
            {:error, :conflict} -> clients?(s, cap)
            {:error, reason} -> reason
          end
        end)

      exposed =
        cond do
          true in answers -> :wait
          false in answers -> nil
          :failed in answers -> {:ask, now + @ask}
          # Nobody here has the right any more, which ends the document anyway.
          true -> nil
        end

      if exposed == :wait, do: Logger.info("Docs: the file is open to somebody outside now")
      put(s, key, %{d | exposed: exposed})
    else
      s
    end
  end

  defp clients?(s, cap) do
    case base(s, :clients, cap) do
      {:ok, %{any: any}} -> any
      {:error, reason} -> reason
    end
  end

  # A document with real names, whose file somebody outside may see now, ends at the first
  # moment when nothing in it is unsaved. The engine has the last word, like at a goodbye.
  defp ask_exposed(s, key, now) do
    d = s.rooms[key]

    due =
      case d.exposed do
        :wait -> true
        {:wait, at} -> now >= at
        _ -> false
      end

    if due and all_saved?(s, d) do
      nonce = nonce()
      s |> put(key, %{d | exposed: {:asked, nonce}}) |> force_save(key, nonce)
    else
      s
    end
  end

  # The pages stay for the reason. What the engine still sends holds nothing new, or is kept.
  defp reopen(s, d) do
    Logger.info("Docs: a document with names was ended to be opened again")
    until = s.now.() + @late
    s = %{s | settled: Map.put(s.settled, d.key, %{d | until: until})}
    s = close(s, d.key)
    code = if d.copy, do: "reopen_copy", else: "reopen"
    put(s, d.key, %{s.rooms[d.key] | reopen: code, exposed: nil, until: until})
  end

  defp settle(s, d, kept \\ []) do
    room = %{d | until: s.now.() + @late}
    sessions = Map.reject(s.sessions, fn {_, row} -> row.key == d.key end)
    Logger.info("Docs: closed room let go")
    close(%{s | settled: Map.put(s.settled, d.key, room), sessions: sessions}, d.key, kept)
  end

  # Takes a page that has changed nothing out of its document, and keeps its grant. Beside
  # somebody else only its name goes. The engine tells later that it has left, which is then
  # nobody's work. A document of its own is let go as after a goodbye.
  defp forget(s, d, sid) do
    %{cap: cap} = s.sessions[sid]
    {own, others} = Enum.split_with(d.users, fn {_, c} -> c == cap end)

    cond do
      Enum.any?(own, fn {ident, _} -> is_map_key(d.typed, ident) end) or d.leaving != nil ->
        {:busy, s}

      others != [] ->
        writer = if d.writer == cap, do: others |> hd() |> elem(1), else: d.writer
        s = put(s, d.key, %{d | users: others, writer: writer})
        {:ok, cap, %{s | sessions: Map.delete(s.sessions, sid)}}

      d.writer == nil ->
        {:ok, cap, close(s, d.key, [cap])}

      map_size(s.settled) < @kept and (d.launch != nil or all_saved?(s, d)) ->
        {:ok, cap, settle(s, d, [cap])}

      true ->
        {:busy, s}
    end
  end

  defp late_end(s, key, what) do
    Logger.info("Docs: late end, #{what}")
    %{s | settled: Map.delete(s.settled, key)}
  end

  # The last export of a settled room never reaches the Drive.
  defp late(s, e) do
    room = s.settled[e.key]
    same = e.parts == room.parts or e.digest == room.hash

    cond do
      room.until <= s.now.() or not List.keymember?(room.users, e.user, 0) ->
        {:error, s}

      # Exports of the same presentation differ: the engine numbers its shapes at
      # random. Its signed word counts then: nothing changed since the force save.
      same or (e.status == 2 and e.unchanged) ->
        Logger.info("Docs: late export holds nothing new")
        {:ok, if(e.status == 2, do: %{s | settled: Map.delete(s.settled, e.key)}, else: s)}

      # Not expected. Kept for a separate copy, like any unconfirmed export.
      true ->
        write(s, room, e, nil)
        Logger.warning("Docs: late export differs, retained privately, NOT published")
        {:error, s}
    end
  end

  defp sweep(s, now) do
    s =
      Enum.reduce(Map.keys(s.rooms), s, fn key, s ->
        d = s.rooms[key]
        gone = d.writer == nil and d.sockets == 0 and (d.disconnect || now) + @viewer <= now

        cond do
          d.closed or busy?(s, key) ->
            s

          d.uncertain ->
            if now >= (d.retry_at || now), do: retry(s, key, now), else: s

          (d.launch && now >= d.launch) || gone || d.until <= now ->
            close(s, key)

          true ->
            place(s, key, now)
        end
      end)

    alive = fn map -> Map.filter(map, fn {_, x} -> x.until > now end) end

    %{
      s
      | sessions: alive.(s.sessions),
        tags: alive.(s.tags),
        quarantine: alive.(s.quarantine),
        settled: alive.(s.settled),
        launches: launches(s, now)
    }
  end

  # Somebody may have made a place meanwhile.
  defp place(s, key, now) do
    case s.rooms[key] do
      %{place_at: at, waits: waits} = d when at != nil and at <= now ->
        s = put(s, key, %{d | place_at: now + @place})
        s = if d.spare, do: place_own(s, key), else: s

        # What was there before starts from the file as it is now. A room whose file has
        # changed has only its own work to save. The next one takes the rest.
        if d.recovering or d.detached or d.closed,
          do: placed(s, key),
          else:
            waits
            |> Enum.reduce(put(s, key, %{s.rooms[key] | waits: []}), &restore(&2, key, &1))
            |> placed(key)

      _ ->
        s
    end
  end

  defp placed(s, key) do
    case s.rooms[key] do
      %{spare: nil, waits: []} = d -> put(s, key, %{d | short: nil, place_at: nil})
      _ -> s
    end
  end

  defp place_own(s, key) do
    d = s.rooms[key]

    with {:ok, %{"submitter" => who}, raw} <- Pending.read(s.state, d.spare),
         {ident, cap} <- Enum.find(d.users, fn {ident, _} -> account(ident) == who end),
         {:ok, parts} <- Package.parts(d.ext, raw),
         digest = :crypto.hash(:sha256, raw),
         e = %{key: key, cap: cap, user: ident, data: raw, digest: digest, parts: parts},
         e = Map.merge(e, %{position: d.position, status: 6}),
         {:error, :conflict, s} <- rights(s, e),
         {:ok, s} <- make_copy(s, e) do
      s
    else
      {:error, _, s} -> s
      _ -> s
    end
  end

  defp retry(s, key, now) do
    case resolve(s, key) do
      {:ok, s} ->
        s

      {:error, _, s} ->
        d = s.rooms[key]
        backoff = min(120, d.backoff * 2)
        Logger.warning("Docs: publication unresolved; retained privately")
        put(s, key, %{d | backoff: backoff, retry_at: now + backoff * 1000})
    end
  end

  # Its page had said goodbye too early.
  defp connected(%{launch: nil} = d), do: d
  defp connected(d), do: %{d | launch: nil, farewell: nil}

  # Whoever opens a document keeps the others out of it until their editor is connected. One
  # that is slow may take any time, but not from somebody else who needs the document. The time
  # goes on when they open it again and again. Only a pause of the same length ends it.
  defp launching(s, who, now) do
    since =
      case s.launches[who] do
        nil -> now
        {since, nil} -> since
        {since, ended} -> since + now - ended
      end

    put_in(s.launches[who], {since, nil})
  end

  defp overdue?(s, %{launch: at} = d, now) when at != nil do
    {since, _} = s.launches[opener(d)]
    now - since >= @launching and d.uncertain == nil and not busy?(s, d.key)
  end

  defp overdue?(_, _, _), do: false

  # Everybody from one client counts as one.
  defp opener(%{users: [{ident, _} | _]} = d),
    do: with(nil <- d.clients[ident], do: {:person, account(ident)})

  defp launches(s, now) do
    open =
      for {_, %{closed: false, launch: at, writer: cap} = d} when at != nil and cap != nil <-
            s.rooms,
          do: opener(d)

    for {who, {since, ended}} <- s.launches,
        who in open or ended == nil or now - ended < @launching,
        into: %{},
        do: {who, {since, if(who not in open, do: ended || now)}}
  end

  # Whoever asks is still there.
  defp loading(s, sid) do
    case session(s, sid) do
      {row, %{launch: at} = d} when at != nil ->
        put(s, row.key, %{d | launch: s.now.() + @launch})

      _ ->
        s
    end
  end

  # A viewer may reconnect. The engine does not always say that one has left.
  defp socket(s, key, delta) do
    case s.rooms[key] do
      %{closed: false} = d ->
        d = if delta > 0, do: connected(d), else: d

        if d.writer do
          put(s, key, d)
        else
          sockets = max(0, d.sockets + delta)
          put(s, key, %{d | sockets: sockets, disconnect: if(sockets == 0, do: s.now.())})
        end

      _ ->
        s
    end
  end

  # All work of the one who left is in the Drive. The engine still names them as
  # the last editor, so later exports go with the rights of the one who stayed.
  defp hand_over(s, key, gone, stay) do
    d = s.rooms[key]
    old = grant(d, gone)

    d = %{
      d
      | users: List.keydelete(d.users, gone, 0),
        leaving: nil,
        checkpoint: nil,
        passed: Map.put(d.passed, gone, stay),
        writer: grant(d, stay),
        notice: :live
    }

    Logger.info("Docs: handoff confirmed")
    s |> put(key, d) |> release([old])
  end

  defp departed(s, key) do
    if d = s.rooms[key], do: put(s, key, %{d | departing: d.departing - 1}), else: s
  end

  defp successor(d, user), do: Enum.reduce(d.passed, user, fn _, u -> Map.get(d.passed, u, u) end)

  ## Exports

  # Runs only for a live room whose earlier saves are cleared up.
  defp event(s, key, work) do
    with %{} <- open(s, key), {:ok, s} <- reconcile(s, key), %{} <- open(s, key) do
      case work.(s) do
        {:ok, reply, s} -> {{:ok, reply}, s}
        {:error, _, s} -> {:error, s}
      end
    else
      {:error, _, s} -> {:error, s}
      _ -> {:error, s}
    end
  end

  defp source(s, key) do
    with {:ok, s} <- check_room(s, key) do
      d = s.rooms[key]

      Enum.find_value(d.users, {:error, :failed, s}, fn {_, cap} ->
        case base(s, :info, cap) do
          {:ok, %{size: size, version: version}} when size in 1..@source ->
            if current?(d, version), do: {:ok, %{total: size, version: version, cap: cap}, s}

          _ ->
            nil
        end
      end)
    end
  end

  defp export(s, e) do
    known = s.rooms[e.key] || s.quarantine[e.key] || s.settled[e.key]
    e = if known, do: %{e | user: successor(known, e.user)}, else: e
    d = open(s, e.key)

    # A final export without news needs no version, whether or not someone reopens.
    s =
      if d && e.status == 2 && e.unchanged && vacated?(s, d) && map_size(s.settled) < @kept,
        do: settle(s, d),
        else: s

    d = open(s, e.key)

    cond do
      s.settled[e.key] ->
        {result, s} = late(s, e)
        answer(s, e, result)

      s.quarantine[e.key] ->
        {result, s} = outlive(s, e)
        answer(s, e, result)

      d == nil ->
        answer(s, e, :error)

      d.uncertain ->
        # A newer export never replaces an earlier one without a receipt.
        s =
          case reconcile(s, e.key) do
            {:ok, s} -> s
            {:error, _, s} -> s
          end

        d = open(s, e.key)

        cond do
          d && d.uncertain == nil ->
            accept(s, e)

          # Meanwhile one of the authors has lost the right.
          d == nil && match?(%{heir: <<_::binary>>}, s.quarantine[e.key]) ->
            {result, s} = outlive(s, e)
            answer(s, e, result)

          true ->
            answer(retain(s, s.rooms[e.key], e), e, :error)
        end

      true ->
        accept(s, e)
    end
  end

  defp accept(s, e) do
    d = s.rooms[e.key]
    cap = grant(d, e.user)

    if cap && d.writer && (d.position == nil or e.position > d.position) do
      s = put(s, e.key, %{d | submitter: account(e.user), launch: nil})
      e = Map.put(e, :cap, cap)

      case rights(s, e) do
        {:ok, s} -> publish(s, e)
        {:error, reason, s} -> divert(s, e, reason)
      end
    else
      answer(s, e, :error)
    end
  end

  defp rights(s, e) do
    with {:ok, s} <- check_room(s, e.key) do
      d = s.rooms[e.key]

      case base(s, :check, e.cap) do
        {:ok, %{edit: false}} -> {:error, :denied, s}
        {:ok, _} when d.recovering or d.detached -> {:error, :conflict, s}
        {:ok, %{version: version}} when version != d.v -> {:error, :conflict, s}
        {:ok, _} -> {:ok, s}
        {:error, reason} -> {:error, reason, s}
      end
    end
  end

  # The file changed outside: a separate copy. No rights: only kept. No answer: no
  # authority to publish, so only kept.
  defp divert(s, e, :conflict) do
    case recover(s, e) do
      {:ok, s} -> answer(s, e, :ok)
      {:error, _, s} -> answer(s, e, :error)
    end
  end

  defp divert(s, e, :denied) do
    {result, s} = s |> isolate(e.key) |> outlive(e)

    # The engine has ended the document. Its records wait for the next one of their authors,
    # who may get the right back, and not for this one.
    ended = e.status == 2 and is_map_key(s.quarantine, e.key) and open(s, e.key) != nil
    answer(if(ended, do: close(s, e.key), else: s), e, result)
  end

  defp divert(s, e, :failed), do: answer(retain(s, s.rooms[e.key], e), e, :error)

  # Two exports of one PDF differ: the engine writes random numbers into it. Its
  # signed word counts then: nothing changed since the force save, which we have.
  defp same?(d, e) do
    e.digest == d.hash or (d.parts != nil and e.parts == d.parts) or
      (d.ext == "pdf" and e[:unchanged] == true and d.export_ok == true)
  end

  defp publish(s, e) do
    d = s.rooms[e.key]

    if same?(d, e) do
      answer(accepted(s, e, %{}), e, :ok)
    else
      case base(s, :begin, e.cap, %{expected: d.v, total: byte_size(e.data)}) do
        {:ok, %{upload: upload}} ->
          step(%{s | transfer: %{ref: make_ref(), export: e, upload: upload, offset: 0}})

        _ ->
          answer(retain(s, d, e), e, :error)
      end
    end
  end

  defp step(%{transfer: %{export: e, upload: upload, offset: offset} = t} = s) do
    cond do
      s.rooms[e.key].closed ->
        # The rights ended between two blocks.
        {result, s} = outlive(%{s | transfer: nil}, e)
        answer(s, e, result)

      offset >= byte_size(e.data) ->
        finish(%{s | transfer: nil}, e, upload)

      true ->
        case block(s, :chunk, e.cap, upload, e.data, offset, %{}) do
          :ok ->
            send(self(), {:transfer, t.ref})
            done(%{s | transfer: %{t | offset: offset + @block}})

          _ ->
            case rights(%{s | transfer: nil}, e) do
              {:ok, s} -> divert(s, e, :failed)
              {:error, reason, s} -> divert(s, e, reason)
            end
        end
    end
  end

  # The durable record comes before the finish, and leaves after its receipt.
  defp finish(s, e, upload) do
    abandon = fn s ->
      base(s, :abandon, e.cap, %{
        expected: s.rooms[e.key].v,
        upload: upload,
        total: byte_size(e.data)
      })
    end

    with {:ok, s} <- rights(s, e),
         {:ok, s} <- preserve(s, e, upload) do
      d = s.rooms[e.key]

      uncertain = %{
        cap: e.cap,
        v: d.v,
        size: byte_size(e.data),
        digest: e.digest,
        parts: e.parts,
        position: e.position,
        closing: e.status == 2,
        work: unconfirmed(d)
      }

      s = put(s, e.key, %{d | not_sent: nil, receipt: upload, uncertain: uncertain})

      case commit(s, d, uncertain, upload) do
        {:ok, version} ->
          Logger.info("Docs: Drive published #{d.ext} #{version}")
          s = accepted(s, e, %{v: version, hash: e.digest})
          answer(clear(s, e.key), e, :ok)

        {:error, :conflict} ->
          case save_copy(s, e) do
            {:ok, s} -> answer(clear(s, e.key), e, :ok)
            {:error, _, s} -> answer(s, e, :error)
          end

        {:error, :denied} ->
          d = s.rooms[e.key]
          s = put(s, e.key, %{d | uncertain: nil})

          s =
            case check_room(s, e.key) do
              {:ok, s} -> s
              {:error, _, s} -> s
            end

          # Nothing was published.
          divert(s, e, :denied)

        {:error, :failed} ->
          case resolve(s, e.key) do
            {:ok, s} -> answer(s, e, :ok)
            {:error, _, s} -> answer(s, e, :error)
          end
      end
    else
      {:error, :storage, s} ->
        abandon.(s)
        answer(s, e, :error)

      {:error, reason, s} ->
        divert(s, e, reason)
    end
  end

  # A repeated finish of the same upload cannot publish twice.
  defp commit(s, d, u, upload) do
    fields = %{upload: upload, expected: u.v, total: u.size}

    with {:ok, peer} <- peer(d, u.cap),
         fields = fields |> Map.merge(peer) |> Map.merge(silent(d, peer, u.work)),
         {:ok, %{version: version}} <- base(s, :finish, u.cap, fields) do
      if version == u.v + 1, do: {:ok, version}, else: {:error, :failed}
    end
  end

  # The other of two authors. The Drive checks both in the transaction itself.
  defp peer(d, cap) do
    case for({_, c} <- d.users, do: c) do
      [^cap] -> {:ok, %{}}
      [^cap, other] when other != cap -> {:ok, %{peer: other}}
      [other, ^cap] when other != cap -> {:ok, %{peer: other}}
      _ -> {:error, :failed}
    end
  end

  # After every save: who has brought more than their client may store, by a wide margin. A
  # question without an answer is asked again after the next one.
  defp spacious(s, d) do
    outside = for {_, %{cap: cap, external: who}} when who != false <- s.sessions, do: cap

    over =
      for {_, cap} <- d.users, cap in outside, reduce: d.over do
        over ->
          case base(s, :space, cap) do
            {:ok, %{over: true}} -> Map.put_new(over, cap, s.now.() + @last_edits)
            {:ok, %{over: false}} -> Map.delete(over, cap)
            _ -> over
          end
      end

    %{d | over: over}
  end

  # Whoever has changed nothing since the last save is no author of this one. The journal of
  # the clients and what they have stored depend on that.
  defp silent(d, %{peer: other}, work) do
    {ident, _} = Enum.find(d.users, fn {_, cap} -> cap == other end)
    if account(ident) in work, do: %{}, else: %{silent: true}
  end

  defp silent(_, _, _), do: %{}

  defp accepted(s, e, change) do
    d = Map.merge(s.rooms[e.key], change)
    put(s, e.key, %{d | parts: e.parts, position: e.position, closed: d.closed or e.status == 2})
  end

  # Everything after an export: the save state, a waiting departure, the engine's
  # answer and the next export.
  defp answer(s, e, result) do
    now = s.now.()
    d = s.rooms[e.key]

    nonce =
      if d && match?({_, _}, d.slot) && elem(d.slot, 0) == e.userdata && e.status == 6,
        do: e.userdata

    {result, s} =
      cond do
        d == nil ->
          {result, s}

        result == :ok and d.position == e.position ->
          d = spacious(s, landed(d, e.position))
          d = if nonce && match?(%{nonce: ^nonce}, d.auto), do: stored(d, d.auto.through), else: d
          checkpoint(put(s, e.key, d), d, e)

        result == :error and not d.closed ->
          {:error, put(s, e.key, lost(d, nonce, now))}

        true ->
          {result, s}
      end

    s = if d = s.rooms[e.key], do: put(s, e.key, free(d, e.userdata)), else: s
    d = s.rooms[e.key]

    s =
      cond do
        d == nil -> s
        d.closed and result == :ok and e.status == 2 -> parted(s, e.key)
        d.closed -> close(s, e.key)
        d.stopped -> put(s, e.key, %{d | closed: true})
        true -> s
      end

    if result == :error, do: Logger.warning("Docs: export refused")
    if e.from, do: GenServer.reply(e.from, result)

    case :queue.out(s.waiting) do
      {{:value, next}, waiting} -> export(done(%{s | waiting: waiting}), next)
      {:empty, _} -> done(s)
    end
  end

  # The export that the departure asked for proves that all shared work is stored.
  defp checkpoint(s, d, e) do
    with {gone, stay, nonce} <- d.checkpoint, true <- nonce == e.userdata and e.status == 6 do
      case d.leaving do
        {^gone, ^stay, before}
        when (before == nil or e.position > before) and not d.recovering and not d.detached ->
          with {:ok, s} <- check_room(s, e.key),
               do: {:ok, hand_over(s, e.key, gone, stay)},
               else: ({:error, _, s} -> {:error, s})

        _ ->
          {:error, s}
      end
    else
      _ -> {:ok, s}
    end
  end

  ## Unconfirmed exports

  # An export of a room whose author has lost the right. The one who still has it gets a copy
  # beside the file, which itself stays as it is. If that fails now, it is made like after a
  # restart, when they open the file again.
  defp outlive(s, e) do
    case s.quarantine[e.key] do
      nil ->
        {:error, s}

      # What the file has already needs no record, which would wait for somebody for nothing.
      %{heir: nil} = q ->
        if same?(q, e), do: {:ok, s}, else: {:error, retain(s, q, e)}

      q ->
        {result, spare} = bequeath(s, q, %{e | user: successor(q, e.user)})
        s = put_in(s.quarantine[e.key].spare, spare)

        # The engine has ended the document.
        if e.status == 2,
          do: {result, release(put_in(s.quarantine[e.key].heir, nil), [q.heir])},
          else: {result, s}
    end
  end

  defp bequeath(s, q, e) do
    with false <- same?(q, e),
         true <- q.until > s.now.() and List.keymember?(q.users, e.user, 0),
         {:ok, path} <- write(s, q, e, nil) do
      result = beside(s, q, path)

      # Every export is the whole document. While there is no room for one more copy only the
      # last one waits, or each save would leave another file on the server.
      if q.spare not in [nil, path] and (result == :ok or elem(result, 1) in @no_place),
        do: Pending.delete(q.spare)

      case result do
        :ok -> {:ok, nil}
        {:error, reason} when reason in @no_place -> {:error, path}
        _ -> {:error, q.spare}
      end
    else
      true -> {:ok, q.spare}
      _ -> {:error, q.spare}
    end
  end

  # The copy of a record that names only the heir.
  defp beside(s, q, path) do
    with {:ok, %{"submitter" => who} = meta, raw} <- Pending.read(s.state, path),
         {:ok, _} <- replay(s, q, meta, raw, %{who => q.heir}, who, []) do
      Pending.delete(path)
      Logger.notice("Docs: work of the remaining author saved separately")
      :ok
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :failed}
    end
  end

  # Only stored, never published. The engine gets no receipt for it.
  defp retain(s, holder, e) do
    u = holder.uncertain

    cond do
      holder.until <= s.now.() or not List.keymember?(holder.users, e.user, 0) ->
        s

      # The first export already owns the record for these same edits.
      u != nil and u.parts == e.parts ->
        s

      true ->
        {result, change} =
          case write(s, holder, e, nil) do
            {:ok, path} ->
              {:kept, &%{noted(&1, path) | held: Enum.uniq([path | &1.held]), retained: true}}

            {:error, :full} ->
              {:full, &%{&1 | storage_full: true}}

            _ ->
              {:refused, & &1}
          end

        Logger.warning("Docs: export not published, private record: #{result}")
        if d = s.rooms[e.key], do: put(s, e.key, change.(d)), else: s
    end
  end

  defp preserve(s, e, upload) do
    d = s.rooms[e.key]

    case write(s, d, e, upload) do
      {:ok, path} ->
        sent = if upload, do: {path, upload}, else: d.not_sent
        d = %{noted(d, path) | escrow: path, storage_full: false, not_sent: sent}
        {:ok, put(s, e.key, d)}

      {:error, reason} ->
        if reason == :full, do: Logger.error("Docs: private recovery storage full")
        {:error, :storage, put(s, e.key, %{d | storage_full: d.storage_full or reason == :full})}
    end
  end

  defp noted(d, path), do: %{d | records: Map.put(d.records, path, unconfirmed(d))}

  defp write(s, d, e, upload) do
    export = %{
      authors: for({ident, _} <- d.users, do: account(ident)),
      submitter: account(e.user),
      file: d.file,
      version: d.v,
      ext: d.ext,
      upload: upload,
      name: d.name,
      clients: clients(d)
    }

    Pending.write(s.state, export, e.data, e.parts, d.not_sent)
  end

  defp clients(d), do: for({ident, _} <- d.users, c = d.clients[ident], uniq: true, do: c)

  # The document changed outside the editor. A mixed or uncertain export never
  # goes through a surviving grant.
  defp recover(s, e) do
    d = s.rooms[e.key]
    changed = not same?(d, e)

    with true <- d.uncertain == nil || {:error, :failed, s},
         {:ok, s} <-
           if(changed and d.pending_digest != e.digest, do: preserve(s, e, nil), else: {:ok, s}),
         s = if(changed, do: put(s, e.key, %{s.rooms[e.key] | pending_digest: e.digest}), else: s),
         {:ok, s} <- save_copy(s, e) do
      {:ok, if(changed, do: clear(s, e.key), else: s)}
    end
  end

  defp save_copy(s, e) do
    d = s.rooms[e.key]

    if same?(d, e), do: {:ok, accepted(s, e, %{})}, else: make_copy(s, e)
  end

  defp make_copy(s, e) do
    d = s.rooms[e.key]
    s = put(s, e.key, %{d | recovering: true})
    # A late finish of the uncertain upload is refused once the copy exists.
    named = d.receipt && d.uncertain && d.uncertain.parts == e.parts

    with {:ok, peer} <- peer(d, e.cap),
         args = Map.merge(%{expected: d.v, total: byte_size(e.data)}, peer),
         request = %{request_id: Package.request_id(e.parts)},
         request = if(named, do: Map.put(request, :original_upload, d.receipt), else: request),
         {:ok, result} <- base(s, :recovery_begin, e.cap, Map.merge(args, request)),
         silent = silent(d, peer, unconfirmed(d)),
         {:ok, id} <- copy(s, d, e.cap, result, e.data, args, peer, silent) do
      Logger.notice("Docs: conflict copy saved separately")
      s = accepted(s, e, %{copy: id})
      {:ok, s |> spared(e.key, nil) |> placed(e.key)}
    else
      {:error, reason} when reason in @no_place -> put_aside(s, e, reason)
      _ -> {:error, :failed, s}
    end
  end

  # The Drive has no place for a copy of this person now. The record that every export has
  # before it is published stays instead of the one before of the same document, and the
  # document goes on. So it is on the disk whatever happens to the page, the connection or
  # this service. The work of earlier documents waits beside it, see `wait/4`.
  defp put_aside(s, %{key: key} = e, reason) do
    d = s.rooms[key]

    cond do
      # It is there already and was only tried again.
      d.escrow == nil ->
        {:error, reason, s}

      Pending.roomy?(s.state, clients(d)) ->
        Logger.warning("Docs: no place for a copy, the last work waits on the server")
        s = spared(s, key, d.escrow)
        change = %{escrow: nil, short: reason, place_at: s.now.() + @place}
        {:ok, accepted(s, e, change)}

      true ->
        Logger.error("Docs: no place for a copy and none for a record")
        s = clear(s, key)
        {:error, reason, put(s, key, %{s.rooms[key] | storage_full: true})}
    end
  end

  # The newer work holds all of the older one.
  defp spared(s, key, path) do
    d = s.rooms[key]
    if d.spare not in [nil, path], do: Pending.delete(d.spare)
    put(s, key, %{d | spare: path, records: Map.delete(d.records, d.spare)})
  end

  defp reconcile(s, key), do: if(s.rooms[key].uncertain, do: resolve(s, key), else: {:ok, s})

  # The answer to a finish was lost. Only the receipt of that upload counts.
  defp resolve(s, key) do
    d = s.rooms[key]
    u = d.uncertain

    case base(s, :outcome, u.cap, %{upload: d.receipt, expected: u.v}) do
      {:ok, %{state: :committed, version: version}} when version == u.v + 1 ->
        {:ok, resolved(s, key)}

      {:ok, %{state: :staged}} ->
        with {:ok, _, raw} <- Pending.read(s.state, d.escrow),
             true <- byte_size(raw) == u.size and :crypto.hash(:sha256, raw) == u.digest do
          again(s, key, raw)
        else
          _ -> {:error, :failed, s}
        end

      {:error, :denied} ->
        orphaned(s, key)

      {:error, reason} ->
        {:error, reason, s}

      _ ->
        {:error, :failed, s}
    end
  end

  # Whose upload it was has lost the right, and nobody else may ask about it. The grant of
  # the other author has moved on with the file if it was published.
  defp orphaned(s, key) do
    d = s.rooms[key]
    next = d.uncertain.v + 1
    others = for {_, cap} <- d.users, cap != d.uncertain.cap, do: base(s, :check, cap)

    if match?([{:ok, %{version: ^next}}], others),
      do: {:ok, resolved(s, key)},
      else: with({:ok, s} <- check_room(s, key), do: {:error, :denied, s})
  end

  defp again(s, key, raw) do
    d = s.rooms[key]
    u = d.uncertain

    case base(s, :check, u.cap) do
      {:ok, v} when v.version == u.v and not d.detached and not d.recovering ->
        with true <- (v.edit and v.id == d.file) || {:error, :failed, s},
             {:ok, s} <- check_room(s, key) do
          case commit(s, d, u, d.receipt) do
            {:ok, _} -> {:ok, resolved(s, key)}
            {:error, reason} -> {:error, reason, s}
          end
        end

      {:error, reason} when reason != :conflict ->
        {:error, reason, s}

      # The file has moved on.
      _ ->
        e = %{
          key: key,
          cap: u.cap,
          data: raw,
          digest: u.digest,
          parts: u.parts,
          position: u.position,
          status: if(u.closing, do: 2, else: 6)
        }

        with {:ok, s} <- save_copy(s, e), do: {:ok, clear(s, key)}
    end
  end

  defp resolved(s, key) do
    d = s.rooms[key]
    u = d.uncertain
    d = %{d | v: u.v + 1, hash: u.digest, parts: u.parts, position: u.position}
    s = s |> put(key, landed(d, u.position)) |> clear(key)
    if u.closing, do: close(s, key), else: s
  end

  defp clear(s, key) do
    d = s.rooms[key]
    if d.escrow, do: Pending.delete(d.escrow)
    held = List.delete(d.held, d.escrow)

    put(s, key, %{
      d
      | uncertain: nil,
        receipt: nil,
        pending_digest: nil,
        retry_at: nil,
        backoff: 2,
        escrow: nil,
        held: held,
        records: Map.delete(d.records, d.escrow),
        retained: d.retained and held != []
    })
  end

  ## Small helpers

  defp base(s, op, cap, fields \\ %{}) do
    case s.base.(op, cap, fields) do
      {:ok, _} = ok -> ok
      {:error, :conflict} -> {:error, :conflict}
      {:error, :too_many_copies} -> {:error, :copies}
      {:error, reason} when reason in [:forbidden, :not_found, :unauthorized] -> {:error, :denied}
      _ -> {:error, :failed}
    end
  end

  defp open(s, key), do: with(%{closed: true} <- s.rooms[key], do: nil)
  defp busy?(s, key), do: match?(%{export: %{key: ^key}}, s.transfer)
  defp put(s, key, d), do: %{s | rooms: Map.put(s.rooms, key, d)}
  defp grant(d, ident), do: with({_, cap} <- List.keyfind(d.users, ident, 0), do: cap)
  defp account(ident), do: ident |> String.split("-") |> hd()

  defp ext(name),
    do: name |> Path.extname() |> String.trim_leading(".") |> String.downcase(:ascii)

  defp session(s, sid) do
    with %{} = row <- s.sessions[sid], %{} = d <- s.rooms[row.key], do: {row, d}
  end

  defp count(kind, name \\ :_),
    do: Registry.count_select(@registry, [{{{kind, name}, :_, :_}, [], [true]}])
end
