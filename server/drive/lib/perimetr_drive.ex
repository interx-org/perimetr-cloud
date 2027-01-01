defmodule PerimetrDrive do
  @moduledoc """
  Experimental built-in Drive. Construct on the server with new/2. Every
  operation resolves a live Base session. See docs/interface.md for the API.

  People from outside get only the operations that run through `run_for_all/4` and
  `read_for_all/4`. Every other one is refused before it looks at anything.
  """
  alias PerimetrDrive.{Base, Guests, Input, Search}
  @enforce_keys [:repo, :base]
  # `space`, if set, says whether so many new bytes still fit on the disk. `outside` is the
  # module with the rules of Base for people from outside, see `PerimetrDrive.Outside`.
  defstruct [:repo, :base, :tx, :copy_clock, :space, :outside, store: PerimetrDrive.Postgres]

  @max_version 2_147_483_647
  @max_children 2000
  @page 50
  # Of one person from outside beside one file, and beside all files together.
  @max_copies 20
  @max_all_copies 100
  # How long a download that has begun may take, in seconds.
  @pinned 86_400
  @invalid {:error, :invalid_input}
  @denied {:error, :unauthorized}

  def interface, do: "perimetr.base.drive/0.2.0-qa.1"
  def new(repo, base), do: %__MODULE__{repo: repo, base: base}

  def create_folder(d, session, parent, name, link \\ nil) do
    run(d, session, fn d, p ->
      with :ok <- valid(is_nil(link) or Input.link?(link)),
           {:ok, name} <- Input.name(name),
           {:ok, folder} <- parent(d, p, parent, :write) do
        insert(d, p, folder, name, link, nil)
      end
    end)
  end

  def upload(d, session, folder_id, name, bytes) do
    run_for_all(d, session, fn d, p ->
      with :ok <- Input.bytes(bytes),
           {:ok, name} <- Input.name(name),
           {:ok, folder} <- access(d, p, folder_id, :folder, :write),
           :ok <- accept(d, p, :begin, byte_size(bytes)),
           {:ok, node} <- insert(d, p, folder, name, nil, bytes),
           do: stored(d, p, node, :new, byte_size(bytes), nil)
    end)
  end

  defp insert(d, p, parent, name, link, bytes) do
    with :ok <- writable(d, p, parent, nil), do: add(d, p, parent, name, link, bytes)
  end

  # A new entry with new content. A publication stored its content before.
  defp add(d, p, parent, name, link, bytes) do
    with :ok <- space(d, byte_size(bytes || "")),
         :ok <- room(d, p, parent),
         do: insert_node(d, p, parent, name, link, bytes)
  end

  # Every new entry passes add/6 or destination/3, which ask for room, relocate/6 or undelete/3.
  defp insert_node(d, p, parent, name, link, bytes) do
    id = hex(:crypto.strong_rand_bytes(16))

    node = %{
      id: id,
      root_id: if(parent, do: parent.root_id, else: id),
      parent_id: parent && parent.id,
      name: name,
      link: link,
      kind: if(is_nil(bytes), do: :folder, else: :file),
      version: if(not is_nil(bytes), do: 1)
    }

    case d.store.insert(d.tx, p, node, bytes) do
      :ok -> {:ok, node}
      :duplicate -> {:error, :already_exists}
    end
  end

  # Asked in the transaction that adds the entry, under the exclusive lock of the
  # workspace, so two writers cannot take the same last place. A new version of a
  # file and a new name in the same folder add nothing. Roots are in no folder.
  defp room(_, _, nil), do: :ok

  defp room(d, p, folder) do
    if d.store.count(d.tx, p, folder.id, @max_children) < @max_children,
      do: :ok,
      else: {:error, :too_many}
  end

  # PostgreSQL stops completely when its log finds no space, and then nothing can
  # be read either. So new data is refused while some space is left.
  defp space(%{space: enough?}, bytes) when is_function(enough?, 1),
    do: if(enough?.(bytes), do: :ok, else: {:error, :no_space})

  defp space(_, _), do: :ok

  def upload_version(d, session, file, expected, bytes) do
    run_for_all(d, session, fn d, p ->
      with {:ok, node} <-
             change(d, p, file, expected, fn _node ->
               with :ok <- Input.bytes(bytes),
                    :ok <- accept(d, p, :begin, byte_size(bytes)),
                    do: {:ok, bytes}
             end),
           do: stored(d, p, node, :version, byte_size(bytes), nil)
    end)
  end

  def restore(d, session, file, source, expected) do
    run(d, session, fn d, p ->
      change(d, p, file, expected, fn node -> object(d, p, node, source) end)
    end)
  end

  defp change(d, p, file, expected, source) do
    with :ok <- version(expected),
         {:ok, node} <- access(d, p, file, :file, :write),
         :ok <- writable(d, p, node, nil),
         :ok <- check_head(node, expected),
         {:ok, bytes} <- source.(node),
         :ok <- space(d, if(is_binary(bytes), do: byte_size(bytes), else: 0)) do
      append(d, p, node, bytes)
    end
  end

  defp append(d, p, node, bytes) do
    case d.store.append(d.tx, p, node, bytes) do
      :ok -> {:ok, %{node | version: node.version + 1}}
      :stale -> {:error, :conflict}
    end
  end

  defp accept(%{outside: rules}, %{external: true} = p, step, bytes) when rules != nil,
    do: rules.accept(p, step, bytes)

  defp accept(_, _, _, _), do: :ok

  defp stored(%{outside: rules}, %{external: true} = p, node, kind, size, upload)
       when rules != nil do
    :ok = rules.stored(p, node, kind, size, upload)
    {:ok, node}
  end

  defp stored(_, _, node, _, _, _), do: {:ok, node}

  defp check_head(%{version: n}, n) when n < @max_version, do: :ok
  defp check_head(_, _), do: {:error, :conflict}

  def download(d, session, file, which \\ :latest) do
    read_for_all(d, session, fn d, p ->
      with {:ok, node} <- access(d, p, file, :file, :read),
           n = if(which == :latest, do: node.version, else: which),
           :ok <- current(d, p, node, n, nil),
           {:ok, bytes} <- fetch(d, p, node, n) do
        {:ok, %{name: node.name, version: n, bytes: bytes}}
      end
    end)
  end

  # Older versions may hold drafts of the company, so nobody from outside gets one. The only
  # exception is the rest of a version that was replaced while they were reading it: the pin
  # proves that they began while it was the current one.
  defp current(d, %{external: true} = p, %{version: head} = n, v, pin) when v != head,
    do: if(pinned?(d, p, n, v, pin), do: :ok, else: {:error, :not_found})

  defp current(_, _, _, _, _), do: :ok

  # The pin belongs to the account, not to its session, and gives no right to anything: every
  # part of the file asks for the right again.
  defp pin(%{outside: rules} = d, %{external: true} = p, node, v) when rules != nil do
    until = Integer.to_string(System.system_time(:second) + @pinned)
    until <> "." <> seal(d, p, node, v, until)
  end

  defp pin(_, _, _, _), do: nil

  defp pinned?(%{outside: rules} = d, p, node, v, pin) when rules != nil and is_binary(pin) do
    with [until, code] <- String.split(pin, ".", parts: 2),
         {time, ""} <- Integer.parse(until),
         left = time - System.system_time(:second),
         true <- left in 1..@pinned,
         do: secure_equal?(code, seal(d, p, node, v, until)),
         else: (_ -> false)
  end

  defp pinned?(_, _, _, _, _), do: false

  defp seal(d, p, node, v, until),
    do: d.outside.seal(Enum.join(["pin", p.workspace_id, p.account_id, node.id, v, until], " "))

  # Takes as long wherever the two differ.
  defp secure_equal?(one, other),
    do: byte_size(one) == byte_size(other) and :crypto.hash_equals(one, other)

  defp fetch(d, p, node, n) do
    case object(d, p, node, n) do
      {:ok, {:blob, _, _}} -> {:error, :too_large}
      result -> result
    end
  end

  defp object(d, p, node, n) do
    with :ok <- version(n) do
      case d.store.fetch(d.tx, p, node, n) do
        nil -> missing(node, n)
        bytes -> {:ok, bytes}
      end
    end
  end

  # Of the versions that are older than a day only one an hour is kept.
  defp missing(%{version: head}, v) when v < head, do: {:error, :version_gone}
  defp missing(_, _), do: {:error, :not_found}

  @block 1_048_576
  @max_size 1_099_511_627_776
  def block_size, do: @block
  def max_size, do: @max_size
  def max_children, do: @max_children
  def max_copies, do: @max_copies

  @doc """
  The descriptor of a version for `read_chunk/8`. Somebody from outside gets the current one
  and a `pin`, with which they can read it to the end when a newer one is saved meanwhile.
  To go on later they give the version together with the pin.
  """
  def open_file(d, s, file, which \\ :latest) do
    read_for_all(d, s, fn d, p ->
      with {:ok, n} <- access(d, p, file, :file, :read),
           {v, pin} = wanted(which, n),
           :ok <- version(v),
           :ok <- current(d, p, n, v, pin),
           {size, _} when is_integer(size) <- {d.store.size(d.tx, p, n, v), n} do
        pin = if v == n.version, do: pin(d, p, n, v), else: pin
        {:ok, Map.merge(%{n | version: v}, %{size: size, pin: pin})}
      else
        {nil, n} -> missing(n, elem(wanted(which, n), 0))
        error -> error
      end
    end)
  end

  defp wanted(:latest, node), do: {node.version, nil}
  defp wanted({version, pin}, _), do: {version, pin}
  defp wanted(version, _), do: {version, nil}

  # The descriptor pins an immutable version, never a reusable authorization.
  def read_chunk(d, s, file, v, offset, count, scope \\ nil, pin \\ nil) do
    read_for_all(d, s, scope, fn d, p ->
      with :ok <-
             valid(
               is_integer(offset) and offset in 0..@max_size and
                 is_integer(count) and count in 1..@block
             ),
           {:ok, n} <- access(d, p, file, :file, :read),
           :ok <- current(d, p, n, v, pin),
           true <- scope == nil or scope == n.root_id,
           {:ok, data} <- object(d, p, n, v) do
        {bytes, start} =
          case data do
            {:blob, id, size} when offset < size ->
              start = offset - rem(offset, @block)
              {d.store.block(d.tx, p, id, start), start}

            {:blob, _, _} ->
              {"", 0}

            bytes ->
              {bytes, 0}
          end

        pos = offset - start

        if pos < byte_size(bytes),
          do: {:ok, binary_part(bytes, pos, min(count, byte_size(bytes) - pos))},
          else: @invalid
      else
        false -> {:error, :not_found}
        err -> err
      end
    end)
  end

  defp scope({:dav, root, _, _}), do: root
  defp scope(_), do: nil

  @doc """
  `:resume` goes on with an unfinished upload of the same bytes for the same place, `:fresh`
  begins another one beside it, and `:replace` begins anew instead of all that this person
  has not finished for the same file, or for the same name in the same folder. `:only` goes on
  like `:resume`, and ends the others like `:replace`.
  """
  def begin_upload(d, s, target, total, mode \\ :resume) do
    root = scope(target)

    with {:error, :no_space} = full <- start(d, s, root, target, total, mode) do
      # Expired transfers of others may be what fills the disk.
      run_for_all(d, s, root, fn d, p -> d.store.cleanup(d.tx, p) end)
      full
    end
  end

  defp start(d, s, root, target, total, mode) do
    run_for_all(d, s, root, fn d, p ->
      with :ok <- valid(mode in [:resume, :fresh] or (mode in [:replace, :only] and root == nil)),
           :ok <- size_limit(total, root),
           {:ok, dest} <- destination(d, p, target),
           key = fingerprint(target, total, dest),
           prior = prior(d, p, root, mode, key),
           :ok <-
             if(mode in [:replace, :only], do: supplant(d, p, target, dest, prior), else: :ok),
           # What was sent already is counted, and it was accepted as a whole.
           left = (total || 0) - if(prior, do: prior.offset, else: 0),
           :ok <- accept(d, p, if(prior, do: :part, else: :begin), left),
           :ok = d.store.cleanup(d.tx, p),
           :ok <- space(d, left) do
        u = prior || new_upload(d, p, root, key, total, anchor(target, dest))
        {:ok, %{id: u.id, offset: u.offset, digest: hex(u.digest)}}
      end
    end)
  end

  defp prior(d, p, nil, mode, key) when mode in [:resume, :only],
    do: d.store.staging(d.tx, p, nil, {:target, key})

  defp prior(_, _, _, _, _), do: nil

  # The place is not stored in words, so what waits is compared with its own size.
  defp supplant(d, p, target, dest, prior) do
    for u <- d.store.unfinished(d.tx, p, nil, anchor(target, dest)),
        prior == nil or u.id != prior.id,
        elem(target, 0) == :version or u.target == fingerprint(target, u.total, dest),
        do: :ok = d.store.discard(d.tx, p, u)

    :ok
  end

  @doc "Deletes everywhere what was sent and has expired. Its bytes have been in no file."
  def clean(d) do
    d.store.transaction(d.repo, fn tx -> d.store.abandoned(tx) end)
    |> Enum.each(fn workspace ->
      d.store.transaction(d.repo, fn tx ->
        :ok = d.store.lock(tx, workspace)
        d.store.cleanup(tx, %{workspace_id: workspace})
      end)
    end)
  end

  # Every chunk rechecks write access to the anchor.
  defp anchor({:beside, original}, _), do: original.id
  defp anchor({:beside, original, _}, _), do: original.id
  defp anchor(_, dest), do: elem(dest, 1).id

  defp new_upload(d, p, root, key, total, anchor) do
    u = %{
      id: hex(:crypto.strong_rand_bytes(16)),
      scope: root,
      anchor: anchor,
      target: key,
      total: total,
      offset: 0,
      digest: ""
    }

    :ok = d.store.start_upload(d.tx, p, u)
    u
  end

  defp size_limit(nil, root) when not is_nil(root), do: :ok
  defp size_limit(n, _) when is_integer(n) and n > @max_size, do: {:error, :too_large}
  defp size_limit(n, _), do: valid(is_integer(n) and n >= 0)

  # A copy follows its original to another folder and takes the next free name
  # there, so only the original pins the transfer.
  defp fingerprint(target, total, dest) do
    # The name beside an original is free only until the publication chooses it.
    dest = if elem(target, 0) == :beside, do: nil, else: dest
    :crypto.hash(:sha256, :erlang.term_to_binary({target, total, dest}, [:deterministic]))
  end

  def chunk(d, s, id, offset, bytes, root \\ nil) do
    run_for_all(d, s, root, fn d, p ->
      with :ok <- valid(Input.node_id?(id) and is_integer(offset) and offset >= 0),
           :ok <- Input.bytes(bytes),
           %{} = u <- d.store.staging(d.tx, p, root, {:id, id}),
           {:ok, _} <- access(d, p, u.anchor, :any, :write),
           true <- u.offset == offset,
           next = offset + byte_size(bytes),
           :ok <- size_limit(next, root),
           :ok <-
             valid(
               rem(offset, @block) == 0 and bytes != "" and
                 (u.total == nil or next <= u.total) and
                 (byte_size(bytes) == @block or next == u.total or u.total == nil)
             ),
           :ok <- space(d, byte_size(bytes)),
           :ok <- accept(d, p, :part, byte_size(bytes)),
           digest = :crypto.hash(:sha256, [u.digest, bytes]),
           :ok <- d.store.stage(d.tx, p, u, bytes, digest) do
        {:ok, next}
      else
        nil -> {:error, :not_found}
        false -> {:error, :conflict}
        error -> error
      end
    end)
  end

  # Discard only an unpublished transfer of the current principal, under the same conditions
  # as another part would come. What it was meant for may have changed since or be taken: just
  # then nobody needs it any more.
  def abandon(d, s, {kind, _, _}, _, id) when kind in [:new, :version],
    do: run_for_all(d, s, &drop(&1, &2, nil, id))

  def abandon(d, s, {:beside, _}, _, id), do: run_for_all(d, s, &drop(&1, &2, nil, id))

  # WebDAV never resumes. A failed transfer would only take space until it expires.
  # The blocks belong to this device, whatever it may do by now.
  def abandon(d, s, {:dav, root, _, _}, _, id) do
    run(d, s, root, fn d, p ->
      with :ok <- valid(Input.node_id?(id)),
           %{} = u <- d.store.staging(d.tx, p, root, {:id, id}) do
        d.store.discard(d.tx, p, u)
      else
        nil -> {:error, :not_found}
        error -> error
      end
    end)
  end

  defp drop(d, p, root, id) do
    with :ok <- valid(Input.node_id?(id)),
         %{} = u <- d.store.staging(d.tx, p, root, {:id, id}),
         {:ok, _} <- access(d, p, u.anchor, :any, :write) do
      d.store.discard(d.tx, p, u)
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  # `modified` keeps the date a file had before it was brought here (Unix seconds).
  def publish(d, s, target, total, id, modified \\ nil) do
    root = scope(target)

    run_for_all(d, s, root, fn d, p ->
      with :ok <- valid(Input.node_id?(id) and date?(modified)),
           {:ok, dest} <- destination(d, p, target),
           %{} = u <- d.store.staging(d.tx, p, root, {:id, id}),
           true <-
             u.target == fingerprint(target, total, dest) and (total == nil or total == u.offset) do
        data =
          case u.offset do
            0 -> ""
            size when size <= @block -> d.store.block(d.tx, p, u.id, 0)
            size -> {:blob, u.id, size}
          end

        :ok = d.store.seal(d.tx, p, u)

        saved =
          case dest do
            # The destination has just been checked for room.
            {:create, parent, name} -> insert_node(d, p, parent, name, nil, data)
            {:append, n} -> append(d, p, n, data)
          end

        with {:ok, n} <- saved,
             :ok <- keep(d, p, target, n),
             :ok <- if(modified, do: d.store.date(d.tx, p, n, modified), else: :ok),
             {:ok, n} <- stored(d, p, n, kind(target, dest), u.offset, u.id),
             do: {:ok, shown(d, p, n)}
      else
        nil -> {:error, :not_found}
        false -> {:error, :conflict}
        err -> err
      end
    end)
  end

  defp kind({:beside, _}, _), do: :copy
  defp kind(_, {:append, _}), do: :version
  defp kind(_, _), do: :new

  # Who has put a copy beside which file. In a folder where they may not write it is hidden
  # and takes no place of the others, see `nearest_room/3`.
  defp keep(d, %{external: true} = p, {:beside, %{id: file}}, copy) do
    folder = if not writes?(d, p, copy.parent_id), do: copy.parent_id
    d.store.keep(d.tx, p, file, copy, folder)
  end

  defp keep(_, _, _, _), do: :ok

  # A copy beside a file may lie where its author sees nothing. Then it comes back without
  # its folder, which could tell that the nearer one is full.
  defp shown(d, %{external: true} = p, n),
    do: if(d.store.node(d.tx, p, n.id), do: n, else: %{n | parent_id: nil})

  defp shown(_, _, n), do: n

  # Up to the year 9999: later dates have no HTTP form.
  defp date?(nil), do: true
  defp date?(n), do: is_integer(n) and n in 0..253_402_300_799

  defp destination(d, p, {:new, parent, raw}) do
    with {:ok, name} <- Input.name(raw),
         {:ok, folder} <- access(d, p, parent, :folder, :write),
         :ok <- writable(d, p, folder, nil),
         nil <- d.store.child(d.tx, p, parent, name),
         :ok <- room(d, p, folder) do
      {:ok, {:create, folder, name}}
    else
      %{} -> {:error, :already_exists}
      error -> error
    end
  end

  defp destination(d, p, {:version, id, expected}) do
    with :ok <- version(expected),
         {:ok, n} <- access(d, p, id, :file, :write),
         :ok <- writable(d, p, n, nil),
         :ok <- check_head(n, expected),
         do: {:ok, {:append, n}}
  end

  defp destination(d, p, {:dav, root, parts, c}) do
    with {:ok, %{root_id: ^root} = base} <- access(d, p, root, :folder, :write),
         :ok <- valid(conditions?(c) and c[:collection] != true),
         {:ok, path} <- normalize(parts),
         {:ok, parent, name, n, _} <- locate(d, p, base, path),
         :ok <- preconditions(n, c),
         :ok <- writable(d, p, n || parent, c[:token]) do
      case n do
        nil ->
          with :ok <- room(d, p, parent), do: {:ok, {:create, parent, name}}

        %{kind: :file} ->
          with :ok <- file_condition(n, c),
               :ok <- check_head(n, n.version),
               do: {:ok, {:append, n}}

        _ ->
          {:error, :conflict}
      end
    else
      {:ok, _} -> {:error, :not_found}
      error -> error
    end
  end

  # A new sibling for content based on `old`, a node that has since been renamed,
  # moved or replaced by a newer version. The original is only read. Its folder
  # and a free name are resolved afresh by every call, including publication.
  # A full folder must not cost anyone an edit: the copy then goes to the nearest
  # folder above that has room.
  #
  # The right to write the file is enough. Employees have it in the whole tree. Somebody
  # from outside may have it for this file only: the edit is kept for the company, in its
  # folder, and its author gets no right on the copy by that. Whoever sees a folder above
  # sees this one too, so nobody else from outside sees more than before either.
  #
  # They need nobody else for a conflict, so the number of their copies has an end.
  defp destination(d, p, {:beside, %{id: id, name: name} = old}) do
    with :ok <- version(old.version),
         {:ok, n} <- access(d, p, id, :file, :write),
         true <- n != old and old.version <= n.version and extension(n.name) == extension(name),
         :ok <- few(d, p, id),
         [folder | _] = above = d.store.above(d.tx, p, n),
         :ok <- writable(d, p, folder, nil),
         {:ok, folder} <- nearest_room(d, p, above),
         {:ok, copy} <- copy_name(d, p, folder, name) do
      {:ok, {:create, folder, copy}}
    else
      false -> {:error, :conflict}
      error -> error
    end
  end

  # A new file of another type, made from exactly this version of the original. It is made
  # to be opened, so it needs the right on the folder. No edit is lost by a refusal.
  defp destination(d, p, {:beside, %{id: id, name: name} = old, ext}) do
    with :ok <- valid(is_binary(ext) and ext =~ ~r/\A[a-z0-9]{1,8}\z/i),
         {:ok, n} <- access(d, p, id, :file, :write),
         true <- n == old and extension(name) != "." <> String.downcase(ext, :ascii),
         {:ok, folder} <- access(d, p, n.parent_id, :folder, :write),
         :ok <- writable(d, p, folder, nil),
         :ok <- room(d, p, folder),
         new = Path.rootname(name) <> "." <> ext,
         {:ok, new} <- free_name(d, p, folder, new) do
      {:ok, {:create, folder, new}}
    else
      false -> {:error, :conflict}
      error -> error
    end
  end

  defp destination(_, _, _), do: @invalid

  # A lock on a folder above covers this one too, so it was already checked. There is always
  # room for a hidden copy: it does not count in the folder, and nobody learns how many
  # entries that has.
  defp nearest_room(d, p, folders) do
    case Enum.find(folders, &(not writes?(d, p, &1.id) or room(d, p, &1) == :ok)) do
      nil -> {:error, :too_many}
      folder -> {:ok, folder}
    end
  end

  # An employee who may write the file may write in every folder above it.
  defp writes?(_, %{external: false}, _), do: true

  defp writes?(d, p, folder),
    do: match?({_, level} when level in [:owner, :write], d.store.node(d.tx, p, folder))

  defp few(d, %{external: true} = p, file) do
    if d.store.kept(d.tx, p, file, @max_copies) < @max_copies and
         d.store.kept(d.tx, p, nil, @max_all_copies) < @max_all_copies,
       do: :ok,
       else: {:error, :too_many_copies}
  end

  defp few(_, _, _), do: :ok

  defp free_name(d, p, folder, name) do
    with {:ok, name} <- Input.name(name),
         nil <- d.store.child(d.tx, p, folder.id, name),
         do: {:ok, name},
         else: (_ -> copy_name(d, p, folder, name))
  end

  defp extension(name), do: name |> Path.extname() |> String.downcase(:ascii)

  # The unique sibling index remains the final guard against replacement.
  defp copy_name(d, p, folder, current) do
    ext = Path.extname(current)
    stem = binary_part(current, 0, byte_size(current) - byte_size(ext))

    now = if d.copy_clock, do: d.copy_clock.(), else: DateTime.utc_now()
    stamp = Calendar.strftime(now, "%Y-%m-%d_%H-%M-%S")

    author = Input.person(p.display_name || "")

    author = if author == "", do: p.account_id, else: author

    Enum.find_value(1..100, {:error, :already_exists}, fn n ->
      serial = if n == 1, do: "", else: "_#{n}"
      suffix = "_#{author}_#{stamp}#{serial}" <> ext

      with {:ok, name} <- Input.name(Input.clip(stem, 255 - byte_size(suffix)) <> suffix) do
        if not d.store.taken?(d.tx, p, folder.id, name), do: {:ok, name}
      end
    end)
  end

  def trash(d, s, id, expected) do
    run(d, s, fn d, p ->
      with {:ok, n} <- access(d, p, id, :any, :write),
           :ok <- root_owner(d, p, n),
           true <- n.version == expected,
           :ok <- writable(d, p, n, nil),
           :ok <- descendants(d, p, n),
           :ok <- d.store.remove(d.tx, p, n) do
        {:ok, n}
      else
        false -> {:error, :conflict}
        err -> err
      end
    end)
  end

  defp root_owner(d, p, %{parent_id: nil, id: id}) do
    with {:ok, _} <- access(d, p, id, :folder, :owner), do: :ok
  end

  defp root_owner(_, _, _), do: :ok

  def bin(d, s, cursor \\ nil) do
    read(d, s, fn d, p ->
      with :ok <- valid(cursor == nil or Input.node_id?(cursor)),
           do: {:ok, d.store.bin(d.tx, p, cursor || "")}
    end)
  end

  @doc """
  Takes something out of the bin. The answer has the `viewers`: who from outside sees it
  again, as `viewers/3` tells it. A hidden copy needs no room in its folder, as before.

  `shown` has the `level` of everybody whom the person was told of. If somebody else would
  see it, or more of it, nothing happens: `:new_viewers`.
  """
  def undelete(d, s, id, shown \\ nil) do
    run(d, s, fn d, p ->
      with :ok <- valid(Input.node_id?(id)),
           %{} = n <- d.store.deleted(d.tx, p, id),
           {:ok, parent} <- parent(d, p, n.parent_id, :write),
           :ok <- writable(d, p, parent, nil),
           :ok <- if(d.store.hidden?(d.tx, p, n), do: :ok, else: room(d, p, parent)),
           :ok <- d.store.undelete(d.tx, p, n),
           viewers = seen_by(d, p, n),
           true <- shown == nil or Enum.all?(viewers, &(shown[&1.account_id] == &1.level)) do
        :ok = returned(d, p, n, for(viewer <- viewers, do: viewer.account_id))
        {:ok, Map.put(n, :viewers, viewers)}
      else
        false -> {:error, :new_viewers}
        nil -> {:error, :not_found}
        err -> err
      end
    end)
  end

  @doc "The `viewers` of `undelete/3` before it is done, for everybody who may do it."
  def undelete_preview(d, s, id) do
    read(d, s, fn d, p ->
      with :ok <- valid(Input.node_id?(id)),
           %{} = n <- d.store.deleted(d.tx, p, id),
           {:ok, _} <- parent(d, p, n.parent_id, :write) do
        # What went with it comes back with it.
        {:ok, seen_by(d, p, Map.put(n, :batch, id))}
      else
        nil -> {:error, :not_found}
        error -> error
      end
    end)
  end

  def versions(d, session, file, cursor \\ 0) do
    read(d, session, fn d, p ->
      with :ok <- valid(is_integer(cursor) and cursor in 0..@max_version),
           {:ok, node} <- access(d, p, file, :file, :read) do
        {:ok, d.store.versions(d.tx, p, node, cursor)}
      end
    end)
  end

  def list(d, session, parent_id \\ nil, cursor \\ nil) do
    read_for_all(d, session, fn d, p ->
      with {:ok, _} <- parent(d, p, parent_id, :read) do
        page(d, p, {:children, parent_id}, cursor)
      end
    end)
  end

  @doc """
  What `list/4` has, in the order in which people read it: folders first, then files, by
  name, and numbers in it as numbers. Each has the `level` of the person. `from` is nil or the `kind`, `name` and `id` of the last
  one of the part before, which may be gone since. `more` says whether anything comes after.
  """
  def browse(d, session, parent_id, from \\ nil) do
    read_for_all(d, session, fn d, p ->
      with :ok <- valid(place?(from)),
           {:ok, _} <- parent(d, p, parent_id, :read) do
        # A folder has only so many entries.
        rest =
          for {n, level} <- d.store.children(d.tx, p, parent_id, @max_children),
              place = {n.kind == :file, Input.order(n.name), n.id},
              from == nil or place > {from.kind == :file, Input.order(from.name), from.id},
              do: {place, Map.put(n, :level, level)}

        {page, rest} = rest |> Enum.sort_by(&elem(&1, 0)) |> Enum.split(@page)
        {:ok, %{nodes: Enum.map(page, &elem(&1, 1)), more: rest != []}}
      end
    end)
  end

  defp place?(nil), do: true

  defp place?(%{kind: kind, name: name, id: id}),
    do: kind in [:folder, :file] and match?({:ok, _}, Input.name(name)) and Input.node_id?(id)

  defp place?(_), do: false

  @doc "What has this name in a folder where the person may write."
  def named(d, session, folder_id, name) do
    read_for_all(d, session, fn d, p ->
      with {:ok, name} <- Input.name(name),
           {:ok, _} <- access(d, p, folder_id, :folder, :write) do
        case d.store.child(d.tx, p, folder_id, name) do
          nil -> {:error, :not_found}
          node -> {:ok, node}
        end
      end
    end)
  end

  @doc """
  The files in a folder, or the file itself, whose names end with a date and a time as those
  of copies do. The name of an author stands before it. Not more than fifty, and none by one
  of the authors `except`.
  """
  def dated(d, session, id, except \\ []) do
    read(d, session, fn d, p ->
      with :ok <- valid(is_list(except) and Enum.all?(except, &is_binary/1)),
           {:ok, node} <- access(d, p, id, :any, :read),
           do: {:ok, d.store.dated(d.tx, p, node, except, @page)}
    end)
  end

  def linked_folders(d, session, link, cursor \\ nil) do
    read(d, session, fn d, p ->
      with :ok <- valid(Input.link?(link)), do: page(d, p, {:link, link}, cursor)
    end)
  end

  def search(d, session, query, cursor \\ nil) do
    read_for_all(d, session, fn d, p ->
      with :ok <- valid(Input.query?(query)), do: page(d, p, {:search, Input.key(query)}, cursor)
    end)
  end

  @doc """
  Finds words in names and in the text of documents, the best matches first.

  `index` says where the text is, see `PerimetrDrive.Search.find/5`. The answer has the `total`
  number, how many visible files still are `waiting` for their text to be read, and
  one page of `items`. Every item has its `path` from the top folder and a `snippet`,
  the text of a document: escape it.
  """
  def find(d, session, index, question, page \\ 1) do
    result =
      read_for_all(d, session, fn d, p ->
        with :ok <- valid(Input.query?(question) and page in 1..Search.pages()),
             do: {:ok, Search.find(d.tx, p, index, question, page)}
      end)

    # Nobody has to wait for the extracts.
    with {:ok, {found, plan}} <- result, do: {:ok, Search.show(found, plan)}
  end

  defp page(d, p, scope, cursor) do
    with :ok <- valid(is_nil(cursor) or Input.node_id?(cursor)) do
      {:ok, d.store.page(d.tx, p, scope, cursor || "")}
    end
  end

  # Employees get a whole top folder, people from outside single nodes below it. Only the
  # owner of the top folder gives and takes either of them.
  def grant(d, session, id, target, role), do: share(d, session, id, target, {:grant, role})
  def revoke(d, session, id, target), do: share(d, session, id, target, :revoke)

  defp share(d, session, id, target, action) do
    run(d, session, fn d, p ->
      with {:ok, _} <- access(d, p, id, :folder, :owner),
           :ok <- valid(Input.identifier?(target)),
           :ok <- recipient(d, p, target, action) do
        :ok = d.store.share(d.tx, p, id, target, action)
      else
        refused -> open(d, p, id, target, action, refused)
      end
    end)
  end

  # Everybody but a person from outside is refused here in the words of a share.
  # Nothing is opened in the bin, but a right in there can be taken back.
  defp open(d, p, id, target, action, refused) do
    found = if action == :revoke, do: owned_or_binned(d, p, id), else: owned(d, p, id)

    with {:ok, %{parent_id: above} = node} when above != nil <- found,
         true <- Input.identifier?(target),
         true <-
           external?(d, p, target) or
             (action == :revoke and d.store.given?(d.tx, p, node, target)) do
      with :ok <- valid(action in [:revoke, {:grant, :read}, {:grant, :write}]),
           :ok <- d.store.put(d.tx, p, node, target, action),
           do: if(d.outside, do: d.outside.shared(p, node, target, action), else: :ok)
    else
      _ -> refused
    end
  end

  defp external?(d, p, id), do: Base.account?(d.base, d.repo, p.workspace_id, id, true)

  # Of the own top folders, with everything in them.
  defp owned(d, p, id) do
    with {:ok, node} <- access(d, p, id, :any, :read) do
      case d.store.node(d.tx, p, id) do
        {^node, :owner} -> {:ok, node}
        _ -> {:error, :forbidden}
      end
    end
  end

  defp owned_or_binned(d, p, id) do
    with {:error, :not_found} = gone <- owned(d, p, id) do
      if node = d.store.binned(d.tx, p, id), do: {:ok, node}, else: gone
    end
  end

  @doc """
  Who from outside sees this node, for the owner of the top folder: the `level`, that is
  `:write`, `:read` or `:path` for the name only, and `from` which rights it comes. For
  `:path` these are the ones below. Who is not `active` now sees nothing, but will again.
  Nobody sees what is in the bin. Of that it says who will once it is back.
  """
  def viewers(d, session, id) do
    read(d, session, fn d, p ->
      with {:ok, node} <- owned_or_binned(d, p, id), do: {:ok, seen_by(d, p, node)}
    end)
  end

  defp seen_by(d, p, node) do
    for {account, rights} <- by_account(touching(d, p, node)) do
      level = level(rights)
      where = if level == :path, do: :below, else: :above
      from = for %{where: ^where} = r <- rights, do: Map.take(r, [:id, :name, :level])
      %{account_id: account, active: external?(d, p, account), level: level, from: from}
    end
  end

  defp touching(d, p, node), do: touching(d, p, node, d.store.inside(d.tx, p, node.root_id))

  defp touching(d, p, node, inside),
    do: Guests.touching(inside, node, Enum.map(d.store.above(d.tx, p, node), & &1.id))

  defp by_account(rights), do: rights |> Enum.group_by(& &1.account_id) |> Enum.sort()

  defp level([]), do: nil

  defp level(rights) do
    levels = for %{where: :above, level: level} <- rights, do: level

    cond do
      :write in levels -> :write
      :read in levels -> :read
      true -> :path
    end
  end

  @doc """
  Every right of one person in the top folders of the caller. An item has the `level` and
  the `path`, the names from the top folder down. What is `removed` lies in the bin: it is
  open to nobody now, and will be again when it comes back.
  """
  def openings(d, session, account) do
    read(d, session, fn d, p ->
      with :ok <- valid(Input.identifier?(account)),
           do: {:ok, Enum.map(d.store.openings(d.tx, p, account), &opening/1)}
    end)
  end

  defp opening(right) do
    right
    |> Map.take([:id, :root_id, :parent_id, :name, :version, :kind, :level, :path])
    |> Map.put(:removed, right.batch != nil)
  end

  @doc """
  What a move would change for people from outside: who will `gain` the sight of the content,
  who will `lose` it, and whose level will only `change`. Every employee who may do the move
  can ask.

  `to` is a folder, where the node gets the `name` or keeps its own, or a file. With a file
  of that name in the folder the move can only replace it. Then `replaces` is its number,
  and those who see that file will see the content.

  `names` says who will see the names of which `folders` for the first time, because the way
  to something that stays open to them leads through these.
  """
  def move_preview(d, session, id, to, name \\ nil) do
    read(d, session, fn d, p ->
      with {:ok, %{parent_id: above} = node} when above != nil <- access(d, p, id, :any, :write),
           {:ok, to} <- access(d, p, to, :any, :write),
           {:ok, name} <- Input.name(name || node.name),
           {:ok, place} <- landing(d, p, node, to, name) do
        {:ok, consequences(d, p, node, place)}
      else
        {:ok, _} -> {:error, :forbidden}
        error -> error
      end
    end)
  end

  # `place` is the folder it goes to, or the file that it replaces.
  defp consequences(d, p, node, place) do
    inside = d.store.inside(d.tx, p, node.root_id)
    now = touching(d, p, node, inside)
    there = touching(d, p, place, inside)

    # Its own rights and those inside go along. A replaced file keeps its own instead.
    own = Enum.filter(now, &(&1.id == node.id or &1.where == :below))
    inherited = Enum.filter(there, &(&1.where == :above))
    file = place.kind == :file
    later = if file, do: there, else: own ++ inherited

    d
    |> effect(p, by_account(now), by_account(later))
    |> Map.merge(%{
      replaces: if(file, do: place.id),
      names: if(file, do: [], else: names(d, p, own, place, inside))
    })
  end

  defp returned(d, p, node, accounts) do
    if d.outside, do: d.outside.returned(p, node, accounts), else: :ok
  end

  # Base learns of every move to another place that works, with those who see more by it.
  defp moved(d, p, node, new) do
    if d.outside, do: d.outside.moved(p, node, new), else: :ok
  end

  # A move by which somebody from outside sees more than before, or may change what they only
  # read, needs an employee who knows it: `shown` has the accounts that they were told. Neither
  # a network drive nor the program can ask, so from there it is refused. A new name in the
  # same folder opens nothing, and neither does a program that saves a file.
  defp seen_through(_, _, %{parent_id: same}, %{id: same}, _), do: {:ok, []}

  defp seen_through(d, p, node, place, c) do
    if saved?(d, p, node, place) do
      {:ok, []}
    else
      e = consequences(d, p, node, place)
      raised = for %{before: :read, after: :write} = person <- e.change, do: person
      new = accounts(e.gain ++ e.names)

      if accounts(e.gain ++ e.names ++ raised) -- (c[:shown] || []) == [],
        do: {:ok, new},
        else: {:error, :new_viewers}
    end
  end

  defp accounts(people), do: people |> Enum.map(& &1.account_id) |> Enum.uniq()

  # Programs save by putting a new file in the place of the old one. Most write it beside that
  # one, and macOS in a folder that it makes there for this: "a.docx.sb-1f2e3d4c-AbCdEf".
  defp saved?(_, _, %{parent_id: same}, %{parent_id: same, kind: :file}), do: true

  defp saved?(d, p, node, %{kind: :file, parent_id: folder, name: name}) do
    case d.store.above(d.tx, p, node) do
      [%{parent_id: ^folder, name: side} | _] -> String.starts_with?(side, name <> ".sb-")
      _ -> false
    end
  end

  defp saved?(_, _, _, _), do: false

  defp names(d, p, own, place, inside) do
    line = Enum.reverse([place | d.store.above(d.tx, p, place)])

    for {account, _} <- by_account(own),
        [_ | _] = new <- [Guests.unseen(inside, account, line)],
        do: %{
          account_id: account,
          active: external?(d, p, account),
          folders: Enum.map(new, &Map.take(&1, [:id, :name]))
        }
  end

  # The folder, or the file that has to make way.
  defp landing(d, p, node, to, name) do
    there = if to.kind == :folder, do: d.store.child(d.tx, p, to.id, name)

    cond do
      to.root_id != node.root_id or to.id == node.id -> {:error, :conflict}
      node.id in Enum.map(d.store.above(d.tx, p, to), & &1.id) -> {:error, :conflict}
      to.kind == :folder and (there == nil or there.id == node.id) -> {:ok, to}
      node.kind == :file and (there || to).kind == :file -> {:ok, there || to}
      true -> {:error, :already_exists}
    end
  end

  defp effect(d, p, now, later) do
    {now, later} = {Map.new(now), Map.new(later)}

    # A level may be nil, which a plain assignment in here would drop.
    people =
      for account <- Enum.sort(Map.keys(Map.merge(now, later))),
          {before, next} <- [{level(now[account] || []), level(later[account] || [])}],
          before != next,
          do: %{
            account_id: account,
            active: external?(d, p, account),
            before: before,
            after: next
          }

    groups =
      Enum.group_by(people, fn person ->
        case {person.before in [:read, :write], person.after in [:read, :write]} do
          {false, true} -> :gain
          {true, false} -> :lose
          _ -> :change
        end
      end)

    Map.merge(%{gain: [], lose: [], change: []}, groups)
  end

  defp recipient(_, %{account_id: id}, id, _), do: {:error, :invalid_account}
  defp recipient(_, _, _, :revoke), do: :ok

  defp recipient(d, %{workspace_id: w}, id, {:grant, role}) when role in [:read, :write] do
    if Base.account?(d.base, d.repo, w, id, false), do: :ok, else: {:error, :invalid_account}
  end

  defp recipient(_, _, _, _), do: @invalid

  defp parent(_, _, nil, _), do: {:ok, nil}
  defp parent(d, p, id, level), do: access(d, p, id, :folder, level)

  defp access(d, p, id, kind, level) do
    with :ok <- valid(Input.node_id?(id)) do
      case d.store.node(d.tx, p, id) do
        {%{kind: actual, root_id: root} = node, right}
        when right in [:path, :read, :write, :owner] and (kind == :any or kind == actual) ->
          cond do
            level == :read -> {:ok, node}
            level == :write and right in [:owner, :write] -> {:ok, node}
            level == :owner and right == :owner and id == root -> {:ok, node}
            true -> {:error, :forbidden}
          end

        _ ->
          {:error, :not_found}
      end
    end
  end

  defp hex(bytes), do: Elixir.Base.encode16(bytes, case: :lower)
  defp version(n), do: valid(is_integer(n) and n in 1..@max_version)
  defp valid(true), do: :ok
  defp valid(false), do: @invalid

  # `run` excludes every other operation of the workspace. `read` is only for
  # operations that change nothing. Both are for employees. An operation that is also for
  # people from outside has to say so, and has to be safe for whoever sees only a part.
  defp run(d, session, scope \\ nil, operation),
    do: locked(d, session, scope, :lock, for_employees(operation))

  defp read(d, session, scope \\ nil, operation),
    do: locked(d, session, scope, :lock_shared, for_employees(operation))

  defp run_for_all(d, session, scope \\ nil, operation),
    do: locked(d, session, scope, :lock, for_all(scope, operation))

  defp read_for_all(d, session, scope \\ nil, operation),
    do: locked(d, session, scope, :lock_shared, for_all(scope, operation))

  defp for_employees(operation) do
    fn
      d, %{external: false} = p -> operation.(d, p)
      _, _ -> {:error, :forbidden}
    end
  end

  # A scope is the connection of a computer. Only employees have one.
  defp for_all(nil, operation),
    do: fn d, p -> operation.(d, Base.hosted(d.base, d.repo, d.store, d.tx, p)) end

  defp for_all(_, operation), do: for_employees(operation)

  defp locked(%__MODULE__{} = d, session, scope, lock, operation)
       when is_binary(session) and byte_size(session) > 0 do
    if d.base.interface() === interface() do
      d.store.transaction(d.repo, fn tx ->
        # Resolve again after waiting. Never switch workspace or account under a lock.
        with {:ok, p} <- principal(d, session),
             true <- is_nil(p.scope) or p.scope == scope,
             :ok <- apply(d.store, lock, [tx, p.workspace_id]),
             {:ok, ^p} <- principal(d, session) do
          operation.(%{d | tx: tx}, p)
        else
          _ -> @denied
        end
      end)
    else
      @denied
    end
  catch
    _, reason -> {:error, if(no_space?(reason), do: :no_space, else: :unavailable)}
  end

  defp locked(_, _, _, _, _), do: @denied

  @doc """
  Whether a failure of the database means that the disk or its quota is full.

  PostgreSQL has no code of its own for a quota. The transaction is rolled back,
  so nothing new was stored. That is not certain when the server itself stopped.
  """
  def no_space?(%{postgres: %{severity: severity}}) when severity in ["PANIC", "FATAL"],
    do: false

  def no_space?(%{postgres: %{code: :disk_full}}), do: true

  def no_space?(%{postgres: %{message: text}}) when is_binary(text),
    do: String.contains?(text, "Disk quota exceeded")

  def no_space?(_), do: false

  defp principal(d, session) do
    with :error <- Base.person(d.base, d.repo, session), do: @denied
  end

  def device(d, s, root, action) do
    run(d, s, fn d, p ->
      with {:ok, %{root_id: ^root}} <- access(d, p, root, :folder, :read),
           :ok <-
             valid(
               action == :disconnect or
                 (is_binary(action) and Regex.match?(~r/\A[A-F0-9]{64}\z/, action))
             ) do
        d.store.device(d.tx, p, root, action)
      else
        {:ok, _} -> {:error, :forbidden}
        error -> error
      end
    end)
  end

  # The level `:path` is for a folder that somebody from outside may only pass.
  def rights(d, s, id) do
    read_for_all(d, s, fn d, p ->
      with :ok <- valid(Input.node_id?(id)) do
        case d.store.node(d.tx, p, id) do
          {n, level} when level in [:owner, :write, :read, :path] -> {:ok, {n, level}}
          _ -> {:error, :not_found}
        end
      end
    end)
  end

  @doc """
  Whether anybody from outside may see this node now, or would again once they are admitted.
  Whoever is from outside learns nothing by it: they see the node themselves.
  """
  def shown_outside?(d, s, id) do
    read_for_all(d, s, fn d, p ->
      with {:ok, n} <- access(d, p, id, :any, :read),
           do: {:ok, p.external or touching(d, p, n) != []}
    end)
  end

  def stat(d, s, id), do: read_for_all(d, s, fn d, p -> access(d, p, id, :any, :read) end)

  def etag(n), do: ~s("#{n.id}-#{n.version || 0}")

  # Path resolution and the action share one authorization, transaction and
  # workspace lock. A device principal may only enter via its exact root.
  def path(d, s, root, parts, action, conditions \\ %{}) do
    level = if action in [:stat, :get, :properties, :children], do: :read, else: :write

    operation = fn d, p ->
      with {:ok, %{root_id: ^root} = base} <- access(d, p, root, :folder, level),
           :ok <- valid(conditions?(conditions)),
           {:ok, path} <- normalize(parts),
           {:ok, parent, name, node, _} <- locate(d, p, base, path),
           :ok <- preconditions(node, conditions) do
        perform(d, p, base, parent, name, node, action, conditions)
      else
        {:ok, _} -> {:error, :not_found}
        error -> error
      end
    end

    if level == :read, do: read(d, s, root, operation), else: run(d, s, root, operation)
  end

  defp normalize(parts) when is_list(parts) and length(parts) <= 64 do
    Enum.reduce_while(parts, {:ok, []}, fn raw, {:ok, acc} ->
      case Input.name(raw) do
        {:ok, name} -> {:cont, {:ok, acc ++ [name]}}
        err -> {:halt, err}
      end
    end)
  end

  defp normalize(_), do: @invalid

  defp locate(_, _, base, []), do: {:ok, nil, nil, base, []}
  defp locate(d, p, base, parts), do: walk(d, p, base, parts, [base.id])

  defp walk(d, p, parent, [name | rest], ancestors) do
    child = d.store.child(d.tx, p, parent.id, name)

    case {rest, child} do
      {[], _} -> {:ok, parent, name, child, ancestors}
      {_, %{kind: :folder}} -> walk(d, p, child, rest, [child.id | ancestors])
      _ -> {:error, :missing_parent}
    end
  end

  defp conditions?(c) do
    is_map(c) and
      Map.keys(c) --
        [
          :token,
          :match,
          :none,
          :collection,
          :depth,
          :destination_token,
          :destination_match,
          :overwrite,
          :shown
        ] == [] and
      (c[:shown] == nil or (is_list(c.shown) and Enum.all?(c.shown, &is_binary/1))) and
      c[:collection] in [nil, true, false] and c[:overwrite] in [nil, true, false] and
      c[:depth] in [nil, "0", "infinity"] and
      (is_nil(c[:match]) or is_nil(c[:none])) and
      Enum.all?([c[:match], c[:none], c[:destination_match]], fn t ->
        t in [nil, "*"] or (is_binary(t) and Regex.match?(~r/\A"[0-9a-f]{32}-[0-9]{1,10}"\z/, t))
      end) and
      Enum.all?([c[:token], c[:destination_token]], fn token ->
        is_nil(token) or
          (is_binary(token) and Regex.match?(~r/\Aopaquelocktoken:[0-9a-f]{48}\z/, token))
      end)
  end

  defp preconditions(n, c) do
    cond do
      c[:collection] == true and n != nil and n.kind != :folder -> {:error, :not_found}
      c[:match] != nil and (is_nil(n) or c.match not in ["*", etag(n)]) -> {:error, :precondition}
      c[:none] != nil and n != nil and c.none in ["*", etag(n)] -> {:error, :precondition}
      true -> :ok
    end
  end

  defp writable(_, _, nil, nil), do: :ok

  defp writable(d, p, node, token) do
    case d.store.covering(d.tx, p, node) do
      nil when is_nil(token) -> :ok
      nil -> {:error, :precondition}
      {_, owner, ^token} when owner == p.account_id -> :ok
      _ -> {:error, :locked}
    end
  end

  # Call after writable/4 has verified any supplied token against the covering lock.
  defp file_condition(%{kind: :folder}, _), do: :ok

  defp file_condition(n, c) do
    if c[:match] == etag(n) or c[:token] != nil, do: :ok, else: {:error, :precondition}
  end

  defp descendants(d, p, n) do
    if n.kind == :folder and d.store.locked_below?(d.tx, p, n), do: {:error, :locked}, else: :ok
  end

  defp perform(d, p, _, _, _, n, action, c)
       when action in [:stat, :get, :properties, :children] and not is_nil(n) do
    with :ok <- if(c[:token], do: writable(d, p, n, c.token), else: :ok) do
      case action do
        :stat ->
          {:ok, n}

        :get when n.kind == :file ->
          with {:ok, bytes} <- fetch(d, p, n, n.version), do: {:ok, %{node: n, bytes: bytes}}

        :get ->
          {:error, :forbidden}

        _ ->
          nodes = [n | if(action == :children, do: children(d, p, n, [], ""), else: [])]
          info = d.store.metadata(d.tx, p, nodes)
          {:ok, Enum.map(nodes, &Map.merge(&1, Map.fetch!(info, &1.id)))}
      end
    end
  end

  defp perform(d, p, _, parent, name, nil, :mkdir, c) do
    with :ok <- writable(d, p, parent, c[:token]),
         do: add(d, p, parent, name, nil, nil)
  end

  defp perform(_, _, _, _, _, _, :mkdir, _), do: {:error, :already_exists}

  defp perform(d, p, _, parent, name, nil, {:put, bytes}, c) do
    with :ok <- valid(c[:collection] != true),
         :ok <- Input.bytes(bytes),
         :ok <- writable(d, p, parent, c[:token]),
         do: add(d, p, parent, name, nil, bytes)
  end

  defp perform(d, p, _, _, _, %{kind: :file} = n, {:put, bytes}, c) do
    with :ok <- Input.bytes(bytes),
         :ok <- writable(d, p, n, c[:token]),
         :ok <- check_head(n, n.version),
         :ok <- file_condition(n, c),
         :ok <- space(d, byte_size(bytes)) do
      append(d, p, n, bytes)
    end
  end

  defp perform(_, _, _, _, _, _, {:put, _}, _), do: {:error, :conflict}

  defp perform(d, p, _, parent, name, node, :lock, c) do
    with :ok <- valid(is_nil(c[:token]) and (node != nil or c[:collection] != true)),
         :ok <- valid(not (c[:depth] == "0" and node != nil and node.kind == :folder)),
         :ok <- writable(d, p, node || parent, nil),
         {:ok, n} <- if(node, do: {:ok, node}, else: add(d, p, parent, name, nil, "")),
         :ok <- descendants(d, p, n) do
      token = "opaquelocktoken:" <> hex(:crypto.strong_rand_bytes(24))
      :ok = d.store.lease(d.tx, p, n, token)
      {:ok, %{token: token, created: is_nil(node), node: n}}
    end
  end

  defp perform(_, _, _, _, _, nil, _, _), do: {:error, :not_found}

  defp perform(d, p, _, _, _, n, action, c) when action in [:unlock, :refresh] do
    with {id, owner, token} when id == n.id and owner == p.account_id <-
           d.store.covering(d.tx, p, n),
         true <- token == c[:token] do
      if action == :unlock do
        d.store.unlock(d.tx, p, n)
      else
        :ok = d.store.lease(d.tx, p, n, token)
        {:ok, %{token: token, created: false, node: n}}
      end
    else
      _ -> {:error, :precondition}
    end
  end

  defp perform(_, _, _, nil, _, _, _, _), do: {:error, :forbidden}

  defp perform(d, p, _, _, _, n, :delete, c) do
    with :ok <- writable(d, p, n, c[:token]),
         :ok <- file_condition(n, c),
         :ok <- descendants(d, p, n) do
      if n.kind == :folder and is_nil(c[:token]) and
           d.store.page(d.tx, p, {:children, n.id}, "") != [],
         do: {:error, :conflict},
         else: d.store.remove(d.tx, p, n)
    end
  end

  defp perform(d, p, base, _, _, n, {:move, parts}, c) do
    with :ok <- writable(d, p, n, c[:token]),
         :ok <- descendants(d, p, n),
         {:ok, [_ | _] = path} <- normalize(parts),
         {:ok, parent, name, other, ancestors} <- locate(d, p, base, path) do
      cond do
        n.id in ancestors ->
          {:error, :conflict}

        other != nil and other.id != n.id ->
          replace_destination(d, p, n, other, c)

        c[:destination_token] != nil or c[:destination_match] != nil ->
          {:error, :precondition}

        true ->
          case d.store.covering(d.tx, p, parent) do
            nil ->
              relocate(d, p, n, parent, name, c)

            {_, owner, token} when owner == p.account_id ->
              if token == c[:token],
                do: relocate(d, p, n, parent, name, c),
                else: {:error, :locked}

            _ ->
              {:error, :locked}
          end
      end
    else
      {:ok, []} -> {:error, :forbidden}
      error -> error
    end
  end

  defp perform(_, _, _, _, _, _, _, _), do: @invalid

  # A source If-Match alone never authorizes a destination overwrite.
  defp replace_destination(
         d,
         p,
         %{kind: :file} = src,
         %{kind: :file} = dst,
         %{overwrite: true} = c
       ) do
    guard = %{token: c[:destination_token], match: c[:destination_match]}

    with :ok <- preconditions(dst, guard),
         :ok <- writable(d, p, dst, guard.token),
         :ok <- file_condition(dst, guard),
         :ok <- check_head(dst, dst.version),
         {:ok, new} <- seen_through(d, p, src, dst, c),
         {:ok, data} <- object(d, p, src, src.version),
         {:ok, next} <- append(d, p, dst, data),
         :ok <- d.store.remove(d.tx, p, src),
         :ok <- moved(d, p, next, new) do
      {:ok, next}
    end
  end

  defp replace_destination(_, _, _, _, _), do: {:error, :already_exists}

  defp relocate(d, p, n, parent, name, c) do
    with :ok <- if(n.parent_id == parent.id, do: :ok, else: room(d, p, parent)),
         {:ok, new} <- seen_through(d, p, n, parent, c) do
      there = %{n | parent_id: parent.id, name: name}
      :ok = d.store.move(d.tx, p, there)
      :ok = if(n.parent_id == parent.id, do: :ok, else: moved(d, p, there, new))
      {:ok, there}
    end
  end

  # Always the whole folder, also one filled beyond the limit by an older server.
  # A client that keeps a copy would take a missing part of the list for deletions.
  # Nothing can grow such a folder any more, so the list needs no limit of its own.
  defp children(_, _, %{kind: :file}, _, _), do: []

  defp children(d, p, n, pages, cursor) do
    page = d.store.page(d.tx, p, {:children, n.id}, cursor)

    if length(page) < 50,
      do: [page | pages] |> Enum.reverse() |> Enum.concat(),
      else: children(d, p, n, [page | pages], List.last(page).id)
  end
end
