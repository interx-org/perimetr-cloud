defmodule DriveQA.Memory do
  @moduledoc false
  alias PerimetrDrive.Input

  # Test-only reference store. Run the entire transaction on the Agent so
  # parallel clients serialize and only the selected result leaves the store.
  def start do
    {:ok, pid} =
      Agent.start_link(fn ->
        %{
          nodes: %{},
          grants: %{},
          data: %{},
          owners: %{},
          locks: %{},
          trash: %{},
          uploads: %{},
          chunks: %{}
        }
      end)

    pid
  end

  def transaction(pid, fun) do
    Agent.get_and_update(pid, fn state ->
      Process.put(__MODULE__, state)

      try do
        case fun.(pid) do
          {:error, _} = error -> {error, state}
          result -> {result, db()}
        end
      catch
        _, _ -> {{:error, :unavailable}, state}
      after
        Process.delete(__MODULE__)
      end
    end)
  end

  # Remembered by the Agent, so that a folder with thousands of names stays quick.
  defp key(name) do
    Process.get({:key, name}) ||
      Input.key(name) |> tap(&Process.put({:key, name}, &1))
  end

  def lock(_, _), do: :ok
  def lock_shared(_, _), do: :ok
  defp db, do: Process.get(__MODULE__)

  defp save(state) do
    Process.put(__MODULE__, state)
    :ok
  end

  def node(_, p, id) do
    w = p.workspace_id

    with node when not is_nil(node) <- db().nodes[{w, id}],
         root = node.root_id,
         access when not is_nil(access) <-
           if(db().owners[{w, root}] == p.account_id,
             do: :owner,
             else: db().grants[{w, root, p.account_id}]
           ) do
      {node, access}
    end
  end

  def page(repo, p, scope, cursor) do
    for {{w, id}, n} <- db().nodes,
        w == p.workspace_id,
        id > cursor,
        node(repo, p, id) != nil,
        matches?(repo, p, n, scope) do
      n
    end
    |> Enum.sort_by(& &1.id)
    |> Enum.take(50)
  end

  def count(_, p, folder, limit) do
    entries = for {{w, _}, %{parent_id: ^folder}} <- db().nodes, w == p.workspace_id, do: 1
    min(length(entries), limit)
  end

  defp matches?(_, _, n, {:children, id}), do: n.parent_id == id
  defp matches?(_, _, n, {:link, link}), do: n.link == link

  defp matches?(repo, p, n, {:search, q}) do
    String.contains?(Input.key(n.name), q) or
      String.contains?(Input.content_key(fetch(repo, p, n, n.version)), q)
  end

  def insert(_, p, n, bytes) do
    w = p.workspace_id
    state = db()
    key = key(n.name)

    if Enum.any?(state.nodes, fn {{space, _}, other} ->
         space == w and other.parent_id == n.parent_id and
           (not is_nil(n.parent_id) or state.owners[{w, other.id}] == p.account_id) and
           key(other.name) == key
       end) do
      :duplicate
    else
      state = put_in(state.nodes[{w, n.id}], n)
      state = if n.parent_id, do: state, else: put_in(state.owners[{w, n.id}], p.account_id)
      save(if bytes, do: put_in(state.data[{w, n.id, 1}], bytes), else: state)
    end
  end

  def append(_, p, n, bytes) do
    state = db()
    w = p.workspace_id
    next = n.version + 1
    state = put_in(state.nodes[{w, n.id}], %{n | version: next})
    save(put_in(state.data[{w, n.id, next}], bytes))
  end

  def fetch(_, p, n, v), do: db().data[{p.workspace_id, n.id, v}]

  def versions(_, p, n, cursor) do
    for {{w, id, v}, b} <- db().data, w == p.workspace_id, id == n.id, v > cursor do
      %{version: v, size: bytes(b)}
    end
    |> Enum.sort_by(& &1.version)
    |> Enum.take(50)
  end

  def share(_, p, root, target, action) do
    state = db()
    key = {p.workspace_id, root, target}

    case action do
      :revoke -> save(%{state | grants: Map.delete(state.grants, key)})
      {:grant, role} -> save(put_in(state.grants[key], role))
    end
  end

  def child(repo, p, id, name) do
    Enum.find_value(db().nodes, fn {{w, _}, n} ->
      if w == p.workspace_id and n.parent_id == id and key(n.name) == key(name) and
           node(repo, p, n.id) != nil,
         do: n
    end)
  end

  def metadata(repo, p, nodes) do
    Map.new(nodes, fn n ->
      {n.id,
       %{
         locked: covering(repo, p, n) != nil,
         modified: Map.get(Map.get(db(), :dates, %{}), {p.workspace_id, n.id}, 0),
         size: bytes(fetch(repo, p, n, n.version) || "")
       }}
    end)
  end

  def date(_, p, n, seconds) do
    s = db()
    save(Map.put(s, :dates, Map.put(Map.get(s, :dates, %{}), {p.workspace_id, n.id}, seconds)))
  end

  def move(_, p, n) do
    s = db()
    save(put_in(s.nodes[{p.workspace_id, n.id}], n))
  end

  def remove(repo, p, n) do
    unlock(repo, p, n)
    w = p.workspace_id
    tombstone(w, n, n.id)

    if n.parent_id == nil do
      save(%{
        db()
        | grants: Map.reject(db().grants, fn {{space, r, _}, _} -> space == w and r == n.id end)
      })
    end

    :ok
  end

  defp tombstone(w, n, batch) do
    s = db()

    save(%{
      s
      | nodes: Map.delete(s.nodes, {w, n.id}),
        trash: Map.put(s.trash, {w, n.id}, {batch, n})
    })

    for {{space, _}, child} <- s.nodes,
        space == w and child.parent_id == n.id,
        do: tombstone(w, child, batch)
  end

  def deleted(repo, p, id) do
    case db().trash[{p.workspace_id, id}] do
      {^id, %{parent_id: nil} = n} ->
        if db().owners[{p.workspace_id, id}] == p.account_id, do: n

      {^id, n} ->
        case node(repo, p, n.parent_id) do
          {_, right} when right in [:owner, :write] -> n
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def bin(repo, p, cursor) do
    for(
      {{w, id}, _} <- db().trash,
      w == p.workspace_id,
      id > cursor,
      n = deleted(repo, p, id),
      do: n
    )
    |> Enum.sort_by(& &1.id)
    |> Enum.take(50)
  end

  def undelete(_, p, n) do
    s = db()
    w = p.workspace_id

    if Enum.any?(s.nodes, fn {{space, id}, other} ->
         space == w and n.parent_id == other.parent_id and
           key(n.name) == key(other.name) and
           (n.parent_id != nil or s.owners[{w, id}] == p.account_id)
       end) do
      {:error, :already_exists}
    else
      Enum.reduce(s.trash, s, fn
        {{^w, _} = key, {batch, node}}, state when batch == n.id ->
          %{state | nodes: Map.put(state.nodes, key, node), trash: Map.delete(state.trash, key)}

        _, state ->
          state
      end)
      |> save()
    end
  end

  defp bytes({:blob, _, size}), do: size
  defp bytes(data), do: byte_size(data)

  def size(repo, p, n, v) do
    if data = fetch(repo, p, n, v), do: bytes(data)
  end

  def expire(repo, id) do
    Agent.update(repo, fn s ->
      %{
        s
        | uploads: Map.new(s.uploads, fn {key, u} -> {key, Map.put(u, :expired, u.id == id)} end)
      }
    end)
  end

  def cleanup(_, p) do
    s = db()

    expired =
      for {{w, _, id}, u} <- s.uploads, w == p.workspace_id and u[:expired] == true, do: id

    save(%{
      s
      | uploads: Map.reject(s.uploads, fn {{_, _, id}, _} -> id in expired end),
        chunks: Map.reject(s.chunks, fn {{_, id, _}, _} -> id in expired end)
    })
  end

  def start_upload(_, p, u) do
    s = db()
    save(put_in(s.uploads[{p.workspace_id, p.account_id, u.id}], u))
  end

  def staging(_, p, scope, key) do
    Enum.find_value(db().uploads, fn {{w, a, _}, u} ->
      if w == p.workspace_id and a == p.account_id and u.scope == scope and u[:expired] != true and
           key in [{:id, u.id}, {:target, u.target}],
         do: u
    end)
  end

  def stage(repo, p, u, data, digest) do
    s = db()
    save(put_in(s.chunks[{p.workspace_id, u.id, u.offset}], data))
    start_upload(repo, p, %{u | offset: u.offset + byte_size(data), digest: digest})
  end

  def discard(_, p, u) do
    s = db()

    save(%{
      s
      | uploads: Map.delete(s.uploads, {p.workspace_id, p.account_id, u.id}),
        chunks: Map.reject(s.chunks, fn {{_, id, _}, _} -> id == u.id end)
    })
  end

  def seal(_, p, u) do
    save(%{db() | uploads: Map.delete(db().uploads, {p.workspace_id, p.account_id, u.id})})
  end

  def block(_, p, id, start), do: db().chunks[{p.workspace_id, id, start}]

  def covering(repo, p, n) do
    db().locks[{p.workspace_id, n.id}] ||
      if n.parent_id, do: covering(repo, p, db().nodes[{p.workspace_id, n.parent_id}])
  end

  def locked_below?(repo, p, n) do
    Enum.any?(page(repo, p, {:children, n.id}, ""), fn c ->
      db().locks[{p.workspace_id, c.id}] != nil or locked_below?(repo, p, c)
    end)
  end

  def lease(_, p, n, t) do
    s = db()
    save(put_in(s.locks[{p.workspace_id, n.id}], {n.id, p.account_id, t}))
  end

  def unlock(_, p, n), do: save(%{db() | locks: Map.delete(db().locks, {p.workspace_id, n.id})})
end
