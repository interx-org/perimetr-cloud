defmodule PerimetrDrive do
  @moduledoc """
  Experimental built-in Drive. Construct on the server with new/2. Every
  operation resolves a live Base session. See docs/interface.md for the API.
  """
  alias PerimetrDrive.Input
  @enforce_keys [:repo, :base]
  # `space`, if set, says whether so many new bytes still fit on the disk.
  defstruct [:repo, :base, :tx, :copy_clock, :space, store: PerimetrDrive.Postgres]

  @max_version 2_147_483_647
  @max_children 2000
  @invalid {:error, :invalid_input}
  @denied {:error, :unauthorized}

  def interface, do: "perimetr.base.drive/0.1.0-qa.1"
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
    run(d, session, fn d, p ->
      with :ok <- Input.bytes(bytes),
           {:ok, name} <- Input.name(name),
           {:ok, folder} <- access(d, p, folder_id, :folder, :write) do
        insert(d, p, folder, name, nil, bytes)
      end
    end)
  end

  defp insert(d, p, parent, name, link, bytes) do
    with :ok <- writable(d, p, parent, nil), do: add(d, p, parent, name, link, bytes)
  end

  # A new entry with new content. A publication stored its content before.
  defp add(d, p, parent, name, link, bytes) do
    with :ok <- space(d, byte_size(bytes || "")),
         do: insert_unlocked(d, p, parent, name, link, bytes)
  end

  # Every new entry passes here or through relocate/5 or undelete/3.
  defp insert_unlocked(d, p, parent, name, link, bytes) do
    with :ok <- room(d, p, parent), do: insert_node(d, p, parent, name, link, bytes)
  end

  defp insert_node(d, p, parent, name, link, bytes) do
    id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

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
    change(d, session, file, expected, fn _d, _p, _node ->
      with :ok <- Input.bytes(bytes), do: {:ok, bytes}
    end)
  end

  def restore(d, session, file, source, expected) do
    change(d, session, file, expected, fn d, p, node -> object(d, p, node, source) end)
  end

  defp change(d, session, file, expected, source) do
    run(d, session, fn d, p ->
      with :ok <- version(expected),
           {:ok, node} <- access(d, p, file, :file, :write),
           :ok <- writable(d, p, node, nil),
           :ok <- check_head(node, expected),
           {:ok, bytes} <- source.(d, p, node),
           :ok <- space(d, if(is_binary(bytes), do: byte_size(bytes), else: 0)) do
        append(d, p, node, bytes)
      end
    end)
  end

  defp append(d, p, node, bytes) do
    case d.store.append(d.tx, p, node, bytes) do
      :ok -> {:ok, %{node | version: node.version + 1}}
      :stale -> {:error, :conflict}
    end
  end

  defp check_head(%{version: n}, n) when n < @max_version, do: :ok
  defp check_head(_, _), do: {:error, :conflict}

  def download(d, session, file, which \\ :latest) do
    read(d, session, fn d, p ->
      with {:ok, node} <- access(d, p, file, :file, :read),
           n = if(which == :latest, do: node.version, else: which),
           {:ok, bytes} <- fetch(d, p, node, n) do
        {:ok, %{name: node.name, version: n, bytes: bytes}}
      end
    end)
  end

  defp fetch(d, p, node, n) do
    case object(d, p, node, n) do
      {:ok, {:blob, _, _}} -> {:error, :too_large}
      result -> result
    end
  end

  defp object(d, p, node, n) do
    with :ok <- version(n) do
      case d.store.fetch(d.tx, p, node, n) do
        nil -> {:error, :not_found}
        bytes -> {:ok, bytes}
      end
    end
  end

  @block 1_048_576
  @max_size 1_099_511_627_776
  def block_size, do: @block
  def max_size, do: @max_size
  def max_children, do: @max_children

  def open_file(d, s, file, which \\ :latest) do
    read(d, s, fn d, p ->
      with {:ok, n} <- access(d, p, file, :file, :read),
           v = if(which == :latest, do: n.version, else: which),
           :ok <- version(v),
           size when is_integer(size) <- d.store.size(d.tx, p, n, v) do
        {:ok, Map.put(%{n | version: v}, :size, size)}
      else
        nil -> {:error, :not_found}
        error -> error
      end
    end)
  end

  # The descriptor pins an immutable version, never a reusable authorization.
  def read_chunk(d, s, file, v, offset, count, scope \\ nil) do
    read(d, s, scope, fn d, p ->
      with :ok <-
             valid(
               is_integer(offset) and offset in 0..@max_size and
                 is_integer(count) and count in 1..@block
             ),
           {:ok, n} <- access(d, p, file, :file, :read),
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

  def begin_upload(d, s, target, total, mode \\ :resume) do
    root = scope(target)

    with {:error, :no_space} = full <- start(d, s, root, target, total, mode) do
      # Expired transfers of others may be what fills the disk.
      run(d, s, root, fn d, p -> d.store.cleanup(d.tx, p) end)
      full
    end
  end

  defp start(d, s, root, target, total, mode) do
    run(d, s, root, fn d, p ->
      with :ok <- valid(mode in [:resume, :fresh]),
           :ok <- size_limit(total, root),
           {:ok, dest} <- destination(d, p, target) do
        :ok = d.store.cleanup(d.tx, p)
        key = fingerprint(target, total, dest)

        prior =
          if root == nil and mode == :resume, do: d.store.staging(d.tx, p, nil, {:target, key})

        with :ok <- space(d, (total || 0) - if(prior, do: prior.offset, else: 0)) do
          u = prior || new_upload(d, p, root, key, total, anchor(target, dest))
          {:ok, %{id: u.id, offset: u.offset, digest: Base.encode16(u.digest, case: :lower)}}
        end
      end
    end)
  end

  # Every chunk rechecks write access to the anchor.
  defp anchor({:beside, original}, _), do: original.id
  defp anchor({:beside, original, _}, _), do: original.id
  defp anchor(_, dest), do: elem(dest, 1).id

  defp new_upload(d, p, root, key, total, anchor) do
    u = %{
      id: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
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
    run(d, s, root, fn d, p ->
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

  # Discard only an unpublished transfer for the current principal and descriptor.
  def abandon(d, s, {:version, _, _} = target, total, id) do
    run(d, s, fn d, p ->
      with :ok <- valid(Input.node_id?(id)),
           {:ok, dest} <- destination(d, p, target),
           %{} = u <- d.store.staging(d.tx, p, nil, {:id, id}),
           true <- u.target == fingerprint(target, total, dest) do
        d.store.discard(d.tx, p, u)
      else
        nil -> {:error, :not_found}
        false -> {:error, :conflict}
        err -> err
      end
    end)
  end

  # WebDAV never resumes. A failed transfer would only take space until it expires.
  # The destination may have changed since, but the blocks belong to this device.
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

  # `modified` keeps the date a file had before it was brought here (Unix seconds).
  def publish(d, s, target, total, id, modified \\ nil) do
    root = scope(target)

    run(d, s, root, fn d, p ->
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
            {:create, parent, name} -> insert_unlocked(d, p, parent, name, nil, data)
            {:append, n} -> append(d, p, n, data)
          end

        with {:ok, n} when modified != nil <- saved,
             :ok <- d.store.date(d.tx, p, n, modified),
             do: {:ok, n}
      else
        nil -> {:error, :not_found}
        false -> {:error, :conflict}
        err -> err
      end
    end)
  end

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
  # folder above that has room. Rights are the same in the whole tree.
  defp destination(d, p, {:beside, %{id: id, name: name} = old}) do
    with {:ok, n} <- access(d, p, id, :file, :write),
         true <- n != old and extension(n.name) == extension(name),
         {:ok, folder} <- access(d, p, n.parent_id, :folder, :write),
         :ok <- writable(d, p, folder, nil),
         {:ok, folder} <- nearest_room(d, p, folder),
         {:ok, copy} <- copy_name(d, p, folder, name) do
      {:ok, {:create, folder, copy}}
    else
      false -> {:error, :conflict}
      error -> error
    end
  end

  # A new file of another type, made from exactly this version of the original.
  defp destination(d, p, {:beside, %{id: id, name: name} = old, ext}) do
    with :ok <- valid(is_binary(ext) and ext =~ ~r/\A[a-z0-9]{1,8}\z/i),
         {:ok, n} <- access(d, p, id, :file, :write),
         true <- n == old and extension(name) != "." <> String.downcase(ext, :ascii),
         {:ok, folder} <- access(d, p, n.parent_id, :folder, :write),
         :ok <- writable(d, p, folder, nil),
         new = Path.rootname(name) <> "." <> ext,
         {:ok, new} <- free_name(d, p, folder, new) do
      {:ok, {:create, folder, new}}
    else
      false -> {:error, :conflict}
      error -> error
    end
  end

  defp destination(_, _, _), do: @invalid

  # A lock on a folder above covers this one too, so it was already checked.
  defp nearest_room(d, p, folder) do
    with {:error, :too_many} = full <- room(d, p, folder) do
      case folder.parent_id && access(d, p, folder.parent_id, :folder, :write) do
        nil -> full
        {:ok, above} -> nearest_room(d, p, above)
        error -> error
      end
    else
      :ok -> {:ok, folder}
    end
  end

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
        if is_nil(d.store.child(d.tx, p, folder.id, name)), do: {:ok, name}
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

  def undelete(d, s, id) do
    run(d, s, fn d, p ->
      with :ok <- valid(Input.node_id?(id)),
           %{} = n <- d.store.deleted(d.tx, p, id),
           {:ok, parent} <- parent(d, p, n.parent_id, :write),
           :ok <- writable(d, p, parent, nil),
           :ok <- room(d, p, parent),
           :ok <- d.store.undelete(d.tx, p, n) do
        {:ok, n}
      else
        nil -> {:error, :not_found}
        err -> err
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
    read(d, session, fn d, p ->
      with {:ok, _} <- parent(d, p, parent_id, :read) do
        page(d, p, {:children, parent_id}, cursor)
      end
    end)
  end

  def linked_folders(d, session, link, cursor \\ nil) do
    read(d, session, fn d, p ->
      with :ok <- valid(Input.link?(link)), do: page(d, p, {:link, link}, cursor)
    end)
  end

  def search(d, session, query, cursor \\ nil) do
    read(d, session, fn d, p ->
      with :ok <- valid(Input.query?(query)), do: page(d, p, {:search, Input.key(query)}, cursor)
    end)
  end

  defp page(d, p, scope, cursor) do
    with :ok <- valid(is_nil(cursor) or Input.node_id?(cursor)) do
      {:ok, d.store.page(d.tx, p, scope, cursor || "")}
    end
  end

  def grant(d, session, root, target, role), do: share(d, session, root, target, {:grant, role})
  def revoke(d, session, root, target), do: share(d, session, root, target, :revoke)

  defp share(d, session, root, target, action) do
    run(d, session, fn d, p ->
      with {:ok, _} <- access(d, p, root, :folder, :owner),
           :ok <- valid(Input.identifier?(target)),
           :ok <- recipient(d, p, target, action) do
        :ok = d.store.share(d.tx, p, root, target, action)
      end
    end)
  end

  defp recipient(_, %{account_id: id}, id, _), do: {:error, :invalid_account}
  defp recipient(_, _, _, :revoke), do: :ok

  defp recipient(d, %{workspace_id: w}, id, {:grant, role}) when role in [:read, :write] do
    case d.base.active_account(d.repo, w, id) do
      {:ok, %{account_id: ^id, workspace_id: ^w, active: true, member: true}} -> :ok
      _ -> {:error, :invalid_account}
    end
  end

  defp recipient(_, _, _, _), do: @invalid

  defp parent(_, _, nil, _), do: {:ok, nil}
  defp parent(d, p, id, level), do: access(d, p, id, :folder, level)

  defp access(d, p, id, kind, level) do
    with :ok <- valid(Input.node_id?(id)) do
      case d.store.node(d.tx, p, id) do
        {%{kind: actual, root_id: root} = node, right}
        when right in [:read, :write, :owner] and (kind == :any or kind == actual) ->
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

  defp version(n), do: valid(is_integer(n) and n in 1..@max_version)
  defp valid(true), do: :ok
  defp valid(false), do: @invalid

  # `run` excludes every other operation of the workspace. `read` is only for
  # operations that change nothing.
  defp run(d, session, scope \\ nil, operation), do: locked(d, session, scope, :lock, operation)

  defp read(d, session, scope \\ nil, operation),
    do: locked(d, session, scope, :lock_shared, operation)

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
    case d.base.current_principal(d.repo, session) do
      {:ok, %{workspace_id: w, account_id: a, active: true, member: true} = principal} ->
        scope = Map.get(principal, :dav_root)

        if (is_nil(scope) or Input.node_id?(scope)) and Input.identifier?(w) and
             Input.identifier?(a),
           do:
             {:ok,
              %{
                workspace_id: w,
                account_id: a,
                scope: scope,
                display_name: principal[:display_name]
              }},
           else: @denied

      _ ->
        @denied
    end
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

  def rights(d, s, id) do
    read(d, s, fn d, p ->
      with :ok <- valid(Input.node_id?(id)) do
        case d.store.node(d.tx, p, id) do
          {n, level} when level in [:owner, :write, :read] -> {:ok, {n, level}}
          _ -> {:error, :not_found}
        end
      end
    end)
  end

  def stat(d, s, id), do: read(d, s, fn d, p -> access(d, p, id, :any, :read) end)

  def etag(n), do: ~s("#{n.id}-#{n.version || 0}")

  # Path resolution and the action share one authorization, transaction and
  # workspace lock. A device principal may only enter via its exact root.
  def path(d, s, root, parts, action, conditions \\ %{}) do
    level = if action in [:stat, :get, :properties, :children], do: :read, else: :write
    lock = if level == :read, do: :lock_shared, else: :lock

    locked(d, s, root, lock, fn d, p ->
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
    end)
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
          :overwrite
        ] == [] and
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
      token = "opaquelocktoken:" <> Base.encode16(:crypto.strong_rand_bytes(24), case: :lower)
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
              relocate(d, p, n, parent, name)

            {_, owner, token} when owner == p.account_id ->
              if token == c[:token], do: relocate(d, p, n, parent, name), else: {:error, :locked}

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
         {:ok, data} <- object(d, p, src, src.version),
         {:ok, next} <- append(d, p, dst, data),
         :ok <- d.store.remove(d.tx, p, src) do
      {:ok, next}
    end
  end

  defp replace_destination(_, _, _, _, _), do: {:error, :already_exists}

  defp relocate(d, p, n, parent, name) do
    with :ok <- if(n.parent_id == parent.id, do: :ok, else: room(d, p, parent)) do
      moved = %{n | parent_id: parent.id, name: name}
      :ok = d.store.move(d.tx, p, moved)
      {:ok, moved}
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
