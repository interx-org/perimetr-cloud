defmodule DriveQA.Random do
  @moduledoc """
  Random trees, rights, moves, removals and withdrawals. After every step everything that
  somebody from outside can ask is compared with `DriveQA.Model`, which knows no SQL.

  What the model holds follows only from the steps that were done here, never from an
  answer about rights. A failure names the seed. The same seed gives the same steps:

      DRIVE_SEED=123 DRIVE_ROUNDS=1 mix test …
  """
  import ExUnit.Assertions
  alias DriveQA.{Base, Model}
  alias PerimetrDrive, as: D

  @owners [{"qa-one", "owner"}, {"qa-three", "editor"}]
  @guests [{"qa-books", "bookkeeper"}, {"qa-goods", "logistician"}, {"qa-other", "stranger"}]

  @doc "`find` searches as `PerimetrDrive.find/5` with a session, a question and a page."
  def run(build, rounds, steps, find \\ nil) do
    first = String.to_integer(System.get_env("DRIVE_SEED") || "#{:rand.uniform(1_000_000_000)}")
    rounds = String.to_integer(System.get_env("DRIVE_ROUNDS") || "#{rounds}")

    for seed <- first..(first + rounds - 1) do
      :rand.seed(:exsss, seed)
      state = %{d: build.(), find: find, n: 0, m: %Model{hosts: MapSet.new(["owner", "editor"])}}
      Process.put(:steps, [])

      try do
        Enum.reduce(1..steps, start(state), fn _, s ->
          s = step(s)
          check(s)
          s
        end)
      rescue
        error ->
          steps = Process.get(:steps) |> Enum.reverse() |> Enum.map_join("\n", &inspect/1)
          IO.puts("\nDRIVE_SEED=#{seed} DRIVE_ROUNDS=1\n#{steps}")
          reraise error, __STACKTRACE__
      end
    end
  end

  # Two top folders of one owner and one of another.
  defp start(s) do
    Enum.reduce(["owner", "owner", "editor"], s, fn owner, s ->
      {s, name} = name(s)
      {:ok, n} = D.create_folder(s.d, session(owner), nil, name)
      add(s, n, owner)
    end)
  end

  defp name(s), do: {%{s | n: s.n + 1}, "node #{s.n + 1}"}
  defp session(account), do: (@owners ++ @guests) |> List.keyfind(account, 1) |> elem(0)

  defp add(s, n, owner) do
    node = %{parent: n.parent_id, name: n.name, bin: false, owner: owner, file: n.kind == :file}
    put_in(s.m.nodes[n.id], node)
  end

  defp log(what), do: Process.put(:steps, [what | Process.get(:steps)])

  ## Steps

  defp step(s) do
    case :rand.uniform(100) do
      x when x <= 16 -> grow(s, :folder)
      x when x <= 32 -> grow(s, :file)
      x when x <= 50 -> grant(s)
      x when x <= 60 -> revoke(s)
      x when x <= 74 -> move(s)
      x when x <= 80 -> trash(s)
      x when x <= 87 -> undelete(s)
      x when x <= 91 -> switch(s)
      _ -> write(s)
    end
  end

  defp live(s, ok \\ fn _ -> true end) do
    for({id, n} <- s.m.nodes, Model.live?(s.m, id), ok.(n), do: id) |> Enum.sort()
  end

  defp pick([]), do: nil
  defp pick(list), do: Enum.random(list)
  defp root(s, id), do: List.last(Model.line(s.m, id))
  # The one who works on it, or nobody while blocked.
  defp owner(s, id) do
    account = s.m.nodes[root(s, id)].owner
    if account in s.m.hosts, do: session(account)
  end

  defp grow(s, kind) do
    # Deeper trees and not too many entries in one place.
    folder =
      s |> live(&(not &1.file)) |> Enum.sort_by(fn _ -> :rand.uniform() end) |> List.first()

    # Every folder may be in the bin.
    if session = folder && owner(s, folder) do
      {s, name} = name(s)
      log({kind, folder, name})

      {:ok, n} =
        if kind == :folder,
          do: D.create_folder(s.d, session, folder, name),
          else: D.upload(s.d, session, folder, name, "text")

      add(s, n, s.m.nodes[root(s, folder)].owner)
    else
      s
    end
  end

  defp below(s), do: live(s, &(&1.parent != nil))

  defp grant(s) do
    with id when id != nil <- pick(below(s)), session when session != nil <- owner(s, id) do
      {_, guest} = pick(@guests)
      level = pick([:read, :write])
      log({:grant, id, guest, level})
      :ok = D.grant(s.d, session, id, guest, level)
      put_in(s.m.rights[{guest, id}], level)
    else
      _ -> s
    end
  end

  defp revoke(s) do
    # Also of what is in the bin.
    given = Map.keys(s.m.rights)

    with {guest, id} <- pick(Enum.sort(given)), session when session != nil <- owner(s, id) do
      log({:revoke, id, guest})
      :ok = D.revoke(s.d, session, id, guest)
      %{s | m: %{s.m | rights: Map.delete(s.m.rights, {guest, id})}}
    else
      _ -> s
    end
  end

  defp path(s, id),
    do: s.m |> Model.line(id) |> Enum.reverse() |> tl() |> Enum.map(&s.m.nodes[&1].name)

  defp move(s) do
    with id when id != nil <- pick(below(s)), session when session != nil <- owner(s, id) do
      root = root(s, id)
      node = s.m.nodes[id]

      # A folder outside of the moved one, or sometimes a file that will be replaced.
      places =
        for to <- live(s, &(not &1.file or node.file)),
            root(s, to) == root and id not in Model.line(s.m, to),
            do: to

      to = pick(places)
      if to, do: relocate(s, session, root, id, node, to), else: s
    else
      _ -> s
    end
  end

  # The own name, a new one, or one that is taken in the folder.
  defp relocate(s, session, root, id, node, to) do
    beside = for o <- live(s, &(&1.parent == to)), o != id, do: s.m.nodes[o].name

    {s, name} =
      cond do
        s.m.nodes[to].file -> {s, nil}
        beside != [] and pick([true, false]) -> {s, pick(beside)}
        pick([true, false]) -> name(s)
        true -> {s, node.name}
      end

    other =
      if name,
        do: pick(live(s, &(&1.parent == to and &1.name == name)) -- [id]),
        else: to

    log({:move, id, to, name, other})
    # The caller may give the name of the node or leave it out.
    given = if name == node.name, do: pick([nil, name]), else: name
    told = D.move_preview(s.d, session, id, to, given)
    way = {:move, path(s, to) ++ List.wrap(name)}

    # Without knowing who sees more or may change more nobody can do it, and nothing changes
    # by the attempt.
    new =
      with {:ok, t} <- told,
           raised = for(%{before: :read, after: :write} = person <- t.change, do: person),
           do: for(%{account_id: a} <- t.gain ++ t.names ++ raised, do: a),
           else: (_ -> [])

    saved = other != nil and s.m.nodes[other].parent == node.parent
    go = &D.path(s.d, session, root, path(s, id), way, Map.put(&1, :shown, new))

    if new != [] and other == nil and to != node.parent,
      do: assert({:error, :new_viewers} == D.path(s.d, session, root, path(s, id), way))

    cond do
      other == nil ->
        moved = put_in(s.m.nodes[id], %{node | parent: to, name: name})
        {:ok, %{id: ^id}} = go.(%{})
        compare(s, moved, id, id, told, nil)

      node.file and s.m.nodes[other].file ->
        assert {:error, :already_exists} == go.(%{})
        {:ok, target} = D.stat(s.d, session, other)
        over = %{overwrite: true, destination_match: D.etag(target)}

        if new != [] and not saved,
          do: assert({:error, :new_viewers} == D.path(s.d, session, root, path(s, id), way, over))

        {:ok, %{id: ^other}} = go.(over)
        compare(s, put_in(s.m.nodes[id].bin, true), id, other, told, other)

      true ->
        assert {:error, :already_exists} == go.(%{overwrite: true, destination_match: "*"})
        assert {:error, :already_exists} == told
        s
    end
  end

  # What was told before is what became of the content.
  defp compare(was, s, id, seen, {:ok, told}, replaced) do
    assert told.replaces == replaced

    # Folders that show their name because the way to something open leads through them.
    names =
      for {_, a} <- Enum.sort_by(@guests, &elem(&1, 1)),
          line = s.m |> Model.line(seen) |> tl() |> Enum.reverse(),
          new = for(f <- line, Model.level(was.m, a, f) == nil, Model.level(s.m, a, f), do: f),
          new != [],
          do: {a, new}

    assert names == for(n <- told.names, do: {n.account_id, Enum.map(n.folders, & &1.id)})
    before = levels(was, id)
    later = levels(s, seen)
    open? = &(&1 in [:read, :write])

    for {_, guest} <- @guests, {was, now} = {before[guest], later[guest]} do
      group =
        cond do
          was == now -> nil
          open?.(now) and not open?.(was) -> :gain
          open?.(was) and not open?.(now) -> :lose
          true -> :change
        end

      for part <- [:gain, :lose, :change] do
        found = for %{account_id: ^guest} = x <- told[part], do: {x.before, x.after}
        assert found == if(part == group, do: [{was, now}], else: [])
      end
    end

    s
  end

  defp levels(s, id), do: for({_, a} <- @guests, into: %{}, do: {a, Model.level(s.m, a, id)})

  defp trash(s) do
    with id when id != nil <- pick(live(s)), session when session != nil <- owner(s, id) do
      # A round without anything left tells nothing.
      if s.m.nodes[id].parent == nil and pick([true, true, false]) do
        s
      else
        log({:trash, id})
        {:ok, %{version: version}} = D.stat(s.d, session, id)
        {:ok, _} = D.trash(s.d, session, id, version)
        put_in(s.m.nodes[id].bin, true)
      end
    else
      _ -> s
    end
  end

  defp undelete(s) do
    # The place above must be there.
    gone =
      for {id, %{bin: true, parent: parent}} <- s.m.nodes,
          parent == nil or Model.live?(s.m, parent),
          do: id

    with id when id != nil <- pick(Enum.sort(gone)),
         session when session != nil <- owner(s, id) do
      log({:undelete, id})
      {:ok, %{viewers: told}} = D.undelete(s.d, session, id)
      s = put_in(s.m.nodes[id].bin, false)
      assert Enum.map(told, &{&1.account_id, &1.level}) == seen(levels(s, id))
      s
    else
      _ -> s
    end
  end

  defp seen(levels), do: for({a, level} when level != nil <- Enum.sort(levels), do: {a, level})

  # An owner is blocked or comes back.
  defp switch(s) do
    {session, account} = pick(@owners)
    {:ok, was} = Base.current_principal(Base.repo(), session)
    log({:switch, account, not was.active})
    Base.put(session, {:ok, %{was | active: not was.active}})
    change = if was.active, do: &MapSet.delete/2, else: &MapSet.put/2
    %{s | m: %{s.m | hosts: change.(s.m.hosts, account)}}
  end

  # Somebody from outside works. Allowed is exactly what the model says.
  defp write(s) do
    {session, guest} = pick(@guests)
    id = pick(Enum.sort(Map.keys(s.m.nodes)))
    level = Model.level(s.m, guest, id)
    log({:write, guest, id, level})
    refused = {:error, if(level, do: :forbidden, else: :not_found)}

    if s.m.nodes[id].file do
      version = with {:ok, %{version: v}} <- D.stat(s.d, session, id), do: v, else: (_ -> 1)
      answer = D.upload_version(s.d, session, id, version, "text of a guest")
      if level == :write, do: assert({:ok, %{id: ^id}} = answer), else: assert(answer == refused)
      s
    else
      {s, name} = name(s)
      answer = D.upload(s.d, session, id, name, "text")

      if level == :write do
        assert {:ok, %{parent_id: ^id} = n} = answer
        add(s, n, s.m.nodes[root(s, id)].owner)
      else
        assert answer == refused
        s
      end
    end
  end

  ## What is compared

  defp check(s) do
    for guest <- @guests, do: outside(s, guest)
    for owner <- @owners, do: inside(s, owner)
  end

  defp outside(s, {session, a}) do
    %{d: d, m: m} = s
    closed = {:error, :not_found}

    for {id, n} <- m.nodes do
      level = Model.level(m, a, id)

      case D.rights(d, session, id) do
        {:ok, {%{name: name, parent_id: parent, link: nil}, found}} ->
          assert {id, level, n.name, n.parent} == {id, found, name, parent}

        other ->
          assert {id, level, other} == {id, nil, closed}
      end

      listed = D.list(d, session, id)

      cond do
        level == nil or n.file -> assert {id, listed} == {id, closed}
        true -> assert {id, ids(listed)} == {id, Model.children(m, a, id)}
      end

      if n.file, do: assert(match?({:ok, _}, D.download(d, session, id)) == (level != nil))
    end

    assert ids(D.list(d, session)) == Model.children(m, a, nil)
    open = Enum.sort(Model.open(m, a))
    # Every name has this word, also those that stay hidden.
    assert pages(&D.search(d, session, "node", &1)) == open

    if s.find do
      {:ok, found} = s.find.(session, "node", 1)
      assert {found.total, found.waiting} == {length(open), 0}
      assert found.items |> Enum.map(& &1.id) |> Enum.sort() == Enum.take(open, 50)
      # The path has the names of folders that may be passed, and only of them.
      for item <- found.items do
        line = Model.line(m, item.id)
        assert item.path == line |> Enum.reverse() |> Enum.map(&m.nodes[&1].name)
        assert Enum.all?(line, &Model.level(m, a, &1))
      end
    end
  end

  defp ids({:ok, nodes}), do: nodes |> Enum.map(& &1.id) |> Enum.sort()

  defp pages(ask, cursor \\ nil) do
    case ask.(cursor) do
      {:ok, []} -> []
      {:ok, found} -> ids({:ok, found}) ++ pages(ask, List.last(found).id)
    end
  end

  # An employee has the own folders and nothing of the others, and is told the truth.
  defp inside(%{d: d, m: m} = s, {session, account}) do
    if account in m.hosts do
      for {id, n} <- m.nodes do
        live = Model.live?(m, id)
        own = n.owner == account
        assert match?({:ok, {_, :owner}}, D.rights(d, session, id)) == (live and own)

        # Of what is in the bin: who will see it once it is back.
        with true <- own, {:ok, viewers} <- D.viewers(d, session, id) do
          back = for {_, a} <- @guests, do: {a, Model.returned(m, a, id)}
          if live, do: assert(Map.new(back) == levels(s, id))
          assert seen(back) == Enum.map(viewers, &{&1.account_id, &1.level})
        else
          other -> assert {own, other} == {false, false}
        end
      end

      for {_, guest} <- @guests do
        given =
          for {{^guest, id}, level} <- m.rights, m.nodes[id].owner == account do
            path = m |> Model.line(id) |> Enum.reverse() |> Enum.map(&m.nodes[&1].name)
            {id, level, path, not Model.live?(m, id)}
          end

        {:ok, told} = D.openings(d, session, guest)
        told = Enum.map(told, &{&1.id, &1.level, &1.path, &1.removed})
        assert Enum.sort(given) == Enum.sort(told)
      end
    end
  end
end
