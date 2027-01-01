support = Path.expand("../../drive/test/support", __DIR__)

for name <- ~w(outside model random base data_plane scenarios),
    do: Code.require_file(name <> ".exs", support)

defmodule PerimetrBase.DriveRightsTest do
  # The rules of the Drive in the real database: for employees as before, and for people
  # from outside, whom only the Base of the tests knows so far.
  use DriveQA.Scenarios
  use DriveQA.DataPlane
  use DriveQA.Outside
  alias PerimetrBase.{DatabaseConfig, DB, Repo}

  @moduletag :tmp_dir
  @moduletag :drive_qa
  if System.get_env("BASE_DRIVE_QA") != "1", do: @moduletag(:skip)

  setup_all do
    if System.get_env("BASE_DRIVE_QA") == "1" do
      dir = Path.join(System.tmp_dir!(), "drive-rights-" <> hex())
      File.mkdir!(dir)
      File.chmod!(dir, 0o700)
      code = Path.join(dir, "setup.code")
      File.write!(code, hex() <> hex() <> "\n")
      File.chmod!(code, 0o600)
      schema = "qa_test_" <> hex()
      start_supervised!({PerimetrBase, dir: dir, http: false, qa_schema: schema})

      on_exit(fn ->
        File.rm_rf!(dir)
        {:ok, repo} = Repo.start_link(qa_schema: DatabaseConfig.schema!(false, schema))

        parts =
          ~w(_clients _computers _structure _personnel _positions _catalog _org _search) ++ [""]

        for part <- parts, do: DB.run(Repo, "DROP SCHEMA IF EXISTS #{schema}#{part} CASCADE")
        Supervisor.stop(repo)
      end)
    end

    :ok
  end

  defp hex, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  # Every test has a workspace of its own.
  defp build_drive do
    if :ets.whereis(Identity) != :undefined, do: :ets.delete(Identity)
    Identity.start(Repo, hex())
    D.new(Repo, Identity)
  end

  defp find(d, session, question, page \\ 1) do
    index = %{schema: DB.search_schema!(Repo), kinds: ["docx"]}
    D.find(d, session, index, question, page)
  end

  test "the search for documents tells nothing about what is closed", c do
    d = c.drive
    t = romashka(c)
    {:ok, _} = D.upload(d, @owner, t.inner, "Тайна.docx", "x")
    # Nothing has been read yet. How much is waiting would tell that there is more.
    assert {:ok, %{total: 1, waiting: 2}} = find(d, @owner, "Договор")
    assert {:ok, %{total: 1, waiting: 1, items: [item]}} = find(d, @books, "Договор")
    assert item.path == ["Ромашка", "Договор.docx"]
    assert {:ok, %{total: 0, waiting: 0, items: []}} = find(d, @goods, "Договор")
    assert {:ok, %{total: 0, waiting: 0, items: []}} = find(d, @other, "Договор")
    assert {:ok, %{total: 0, items: []}} = find(d, @goods, "Черновик")
    # A folder that is only passed is no result, an open one is.
    assert {:ok, %{total: 0}} = find(d, @goods, "Ромашка")
    assert {:ok, %{total: 1, items: [%{kind: :folder}]}} = find(d, @goods, "Логистика")

    # The text of a document that was read, and the extract of it.
    {:ok, p} = Identity.current_principal(Repo, @owner)
    words = "Секретная премия начисляется ежемесячно"
    file = %{workspace_id: p.workspace_id, id: t.contract, version: 1}
    schema = DB.search_schema!(Repo)

    :ok =
      D.Postgres.transaction(Repo, fn q -> D.Search.put(q, schema, file, {:ok, words}) end)

    assert {:ok, %{total: 1, waiting: 0, items: [%{snippet: [_ | _]}]}} =
             find(d, @books, "премия")

    assert {:ok, %{total: 0, waiting: 0, items: []}} = find(d, @goods, "премия")
    :ok = D.revoke(d, @owner, t.contract, "bookkeeper")
    assert {:ok, %{total: 0, waiting: 0, items: []}} = find(d, @books, "премия")
  end

  test "a right counts in its own workspace only, also for a node of the same number", c do
    d = c.drive
    t = romashka(c)
    {:ok, p} = Identity.current_principal(Repo, @owner)
    {:ok, guest} = Identity.current_principal(Repo, @books)
    other = %{p | workspace_id: hex()}

    # There the same person has a right too, on another folder of the same owner.
    :ok =
      D.Postgres.transaction(Repo, fn q ->
        for {id, parent} <- [{t.top, nil}, {t.books, t.top}, {t.goods, t.top}] do
          node = %{id: id, root_id: t.top, parent_id: parent, name: id, version: nil, link: nil}
          :ok = D.Postgres.insert(q, other, node, nil)
        end

        D.Postgres.put(q, other, %{id: t.goods}, "bookkeeper", {:grant, :read})
      end)

    Identity.put("qa-there", {:ok, other})
    Identity.put(@books, {:ok, %{guest | workspace_id: other.workspace_id}})
    assert {:ok, [%{id: only}]} = D.list(d, @books, t.top)
    assert only == t.goods
    assert @closed == D.stat(d, @books, t.books)
    assert {:ok, []} = D.search(d, @books, t.books)
    Identity.put(@books, {:ok, guest})
    assert {:ok, {_, :write}} = D.rights(d, @books, t.books)
  end

  test "a change waits for all who read, and who reads waits for a change", c do
    d = c.drive
    t = romashka(c)
    {:ok, %{workspace_id: workspace}} = Identity.current_principal(Repo, @owner)

    changes = [
      grant: fn -> D.grant(d, @owner, t.bills, "stranger", :read) end,
      revoke: fn -> D.revoke(d, @owner, t.common, "logistician") end,
      share: fn -> D.grant(d, @owner, t.top, "reader", :read) end,
      upload: fn -> D.upload(d, @books, t.books, "new.txt", "new") end,
      save: fn -> D.upload_version(d, @books, t.act, 1, "new") end,
      begin: fn -> D.begin_upload(d, @books, {:version, t.bill, 1}, 3, :fresh) end,
      move: fn -> move(d, t.top, ["Внутреннее"], ["Другое"]) end,
      trash: fn -> D.trash(d, @owner, t.rules, 1) end
    ]

    reads = [
      list: fn -> D.list(d, @books, t.books) end,
      stat: fn -> D.stat(d, @books, t.act) end,
      download: fn -> D.download(d, @books, t.bill) end,
      search: fn -> D.search(d, @books, "акт") end,
      find: fn -> find(d, @books, "Акт") end,
      viewers: fn -> D.viewers(d, @owner, t.act) end,
      openings: fn -> D.openings(d, @owner, "bookkeeper") end,
      move_preview: fn -> D.move_preview(d, @owner, t.act, t.goods) end
    ]

    assert waiting(workspace, :lock_shared, reads) == []
    assert waiting(workspace, :lock_shared, changes) == Keyword.keys(changes)
    assert waiting(workspace, :lock, reads) == Keyword.keys(reads)
  end

  # Which of the calls do not end while somebody holds the lock of the workspace. All of them
  # end well once it is free.
  defp waiting(workspace, lock, calls) do
    for {name, call} <- calls, held?(workspace, lock, call), do: name
  end

  defp held?(workspace, lock, call) do
    me = self()

    holder =
      Task.async(fn ->
        D.Postgres.transaction(Repo, fn query ->
          :ok = apply(D.Postgres, lock, [query, workspace])
          send(me, :held)
          receive do: (:go -> :ok)
        end)
      end)

    receive do: (:held -> :ok)
    task = Task.async(call)
    early = Task.yield(task, 400)
    send(holder.pid, :go)
    :ok = Task.await(holder)
    result = if early, do: elem(early, 1), else: Task.await(task)
    assert result == :ok or elem(result, 0) == :ok
    early == nil
  end

  @tag timeout: 900_000
  test "random trees and rights give exactly what the plain rules say" do
    DriveQA.Random.run(&build_drive/0, 6, 40, fn session, question, page ->
      find(D.new(Repo, Identity), session, question, page)
    end)
  end

  test "somebody whose kind is not clear reaches no query of the store", c do
    t = romashka(c)
    {:ok, p} = Identity.current_principal(Repo, @books)

    # Without the word of Base and without the hosts there is an error, not an answer.
    for p <- [Map.delete(p, :external), %{p | external: nil}, p] do
      for ask <- [
            &D.Postgres.node(&1, p, t.books),
            &D.Postgres.child(&1, p, t.top, "Логистика"),
            &D.Postgres.page(&1, p, {:children, nil}, ""),
            &D.Postgres.page(&1, p, {:search, "а"}, "")
          ] do
        assert {:error, _} =
                 D.Postgres.transaction(Repo, fn q ->
                   try do
                     {:ok, ask.(q)}
                   rescue
                     error in [FunctionClauseError, KeyError] -> {:error, error.__struct__}
                   end
                 end)
      end
    end
  end
end
