defmodule DriveQA.Rules do
  @moduledoc "What Base adds for people from outside, as the tests want it."
  @behaviour PerimetrDrive.Outside
  alias DriveQA.Base, as: Identity

  # `limit` is a function of the step and the bytes.
  def limit(fun), do: Identity.put(:limit, fun)

  @doc "What was told since the last question, the first thing first."
  def told do
    all = :ets.take(Identity, :told)
    for {:told, list} <- all, thing <- Enum.reverse(list), do: thing
  end

  @impl true
  def accept(p, step, bytes) do
    case :ets.lookup(Identity, :limit) do
      [{_, limit}] -> limit.(p.account_id, step, bytes)
      [] -> :ok
    end
  end

  @impl true
  def stored(p, node, kind, size, upload) do
    Identity.put(:brought, upload)
    tell({p.account_id, kind, node.name, node.version, size})
  end

  @impl true
  def shared(p, node, account, action), do: tell({p.account_id, action, node.name, account})

  @impl true
  def moved(p, node, accounts), do: tell({p.account_id, :moved, node.name, accounts})
  @impl true
  def returned(p, node, accounts), do: tell({p.account_id, :returned, node.name, accounts})

  @impl true
  def seal(text), do: :crypto.mac(:hmac, :sha256, "key", text) |> Base.encode16()

  defp tell(thing) do
    before = for {:told, list} <- :ets.lookup(Identity, :told), do: list
    Identity.put(:told, [thing | List.first(before) || []])
    :ok
  end
end

defmodule DriveQA.Outside do
  @moduledoc "What people from outside may do. For both stores."
  use ExUnit.CaseTemplate

  using do
    quote do
      alias PerimetrDrive, as: D
      alias DriveQA.Base, as: Identity

      # Two people of one client and one of another.
      @books "qa-books"
      @goods "qa-goods"
      @other "qa-other"
      @nowhere String.duplicate("0", 32)
      @closed {:error, :not_found}
      @refused {:error, :forbidden}

      # The folder of a client as in the example of the customer.
      defp romashka(%{drive: d}) do
        folder = fn parent, name ->
          {:ok, n} = D.create_folder(d, @owner, parent, name, %{type: "client", id: "17"})
          n.id
        end

        file = fn parent, name ->
          {:ok, n} = D.upload(d, @owner, parent, name, "text of " <> name)
          n.id
        end

        top = folder.(nil, "Ромашка")
        books = folder.(top, "Бухгалтерия")
        bills = folder.(books, "Счета")
        goods = folder.(top, "Логистика")
        common = folder.(top, "Общее")
        inner = folder.(top, "Внутреннее")

        t = %{
          top: top,
          books: books,
          bills: bills,
          goods: goods,
          common: common,
          inner: inner,
          act: file.(books, "Акт.txt"),
          bill: file.(bills, "Счёт.txt"),
          route: file.(goods, "Маршрут.txt"),
          rules: file.(common, "Правила.txt"),
          draft: file.(inner, "Черновик.txt"),
          contract: file.(top, "Договор.docx")
        }

        for {id, who, level} <- [
              {books, "bookkeeper", :write},
              {common, "bookkeeper", :read},
              {t.contract, "bookkeeper", :read},
              {goods, "logistician", :write},
              {common, "logistician", :read}
            ],
            do: :ok = D.grant(d, @owner, id, who, level)

        t
      end

      defp names(d, who, folder) do
        {:ok, nodes} = D.list(d, who, folder)
        nodes |> Enum.map(& &1.name) |> Enum.sort()
      end

      # Of an employee who was told who will see it.
      @told %{shown: ~w(bookkeeper logistician stranger)}
      defp move(d, root, from, to), do: D.path(d, @owner, root, from, {:move, to}, @told)

      defp send_file(d, who, target, bytes) do
        with {:ok, %{id: id}} <- D.begin_upload(d, who, target, byte_size(bytes), :fresh),
             {:ok, _} <- D.chunk(d, who, id, 0, bytes),
             do: D.publish(d, who, target, byte_size(bytes), id)
      end

      defp set(session, change) do
        {:ok, was} = Identity.current_principal(Identity.repo(), session)
        Identity.put(session, {:ok, Map.merge(was, change)})
      end

      ## What is seen

      test "everyone of a client sees only what is open, another client not even the name", c do
        d = c.drive
        t = romashka(c)

        assert names(d, @books, nil) == ["Ромашка"]
        assert names(d, @books, t.top) == ["Бухгалтерия", "Договор.docx", "Общее"]
        assert names(d, @books, t.books) == ["Акт.txt", "Счета"]
        assert names(d, @books, t.bills) == ["Счёт.txt"]
        assert names(d, @goods, t.top) == ["Логистика", "Общее"]
        assert names(d, @goods, t.common) == ["Правила.txt"]
        assert {:ok, %{bytes: "text of Договор.docx"}} = D.download(d, @books, t.contract)
        assert @closed == D.download(d, @goods, t.contract)

        assert {:ok, []} = D.list(d, @other)
        for id <- Map.values(t), do: assert(@closed == D.stat(d, @other, id))
        assert {:ok, []} = D.search(d, @other, "ромашка")

        # The employees see all of it as always.
        assert names(d, @owner, t.top) ==
                 ["Бухгалтерия", "Внутреннее", "Договор.docx", "Логистика", "Общее"]
      end

      test "a new file is there at once for the one and not for the other, a move turns it", c do
        d = c.drive
        t = romashka(c)
        {:ok, new} = D.upload(d, @owner, t.bills, "Новый.txt", "new")
        assert {:ok, %{bytes: "new"}} = D.download(d, @books, new.id)
        assert {:ok, [%{id: found}]} = D.search(d, @books, "новый")
        assert found == new.id
        assert @closed == D.download(d, @goods, new.id)

        {:ok, _} =
          move(d, t.top, ["Бухгалтерия", "Счета", "Новый.txt"], ["Логистика", "Новый.txt"])

        assert @closed == D.download(d, @books, new.id)
        assert {:ok, []} = D.search(d, @books, "новый")
        assert "Новый.txt" not in names(d, @books, t.bills)
        assert {:ok, %{bytes: "new"}} = D.download(d, @goods, new.id)
        assert {:ok, {_, :write}} = D.rights(d, @goods, new.id)
      end

      test "a folder on the way tells its name and nothing about the others in it", c do
        d = c.drive
        t = romashka(c)
        assert {:ok, {%{name: "Ромашка", link: nil}, :path}} = D.rights(d, @goods, t.top)
        assert {:ok, %{kind: :folder, link: nil}} = D.stat(d, @goods, t.top)
        # A link belongs to the company, also on an open folder.
        assert {:ok, {%{link: nil}, :write}} = D.rights(d, @goods, t.goods)
        assert {:ok, [_, _]} = before = D.list(d, @goods, t.top)

        # Nothing that happens beside it shows, neither an entry nor a full folder.
        {:ok, _} = D.upload(d, @owner, t.top, "Секрет.txt", "x")
        assert D.list(d, @goods, t.top) == before

        for id <- [t.books, t.inner, t.contract, t.act],
            do: assert(@closed == D.stat(d, @goods, id))

        # The same refusal for a name that is taken and for one that is free.
        for name <- ["Секрет.txt", "Нет такого.txt"] do
          assert @refused == D.upload(d, @goods, t.top, name, "x")
          assert @refused == D.begin_upload(d, @goods, {:new, t.top, name}, 1)
        end

        # It is no result of a search: it is only passed.
        assert {:ok, []} = D.search(d, @goods, "ромашка")
        assert {:ok, []} = D.search(d, @goods, "секрет")
        assert {:ok, [_]} = D.search(d, @goods, "маршрут")
      end

      test "what is closed answers like what never was", c do
        d = c.drive
        t = romashka(c)
        {:ok, gone} = D.upload(d, @owner, t.goods, "Удалён.txt", "x")
        {:ok, _} = D.trash(d, @owner, gone.id, 1)
        file = %{id: nil, root_id: t.top, parent_id: t.top, kind: :file, version: 1, link: nil}
        old = &Map.merge(file, %{id: &1, name: "Договор.docx", version: 9})

        for id <- [t.books, t.act, t.contract, t.inner, t.draft, gone.id, c.f, c.i, @nowhere] do
          for answer <- [
                D.list(d, @goods, id),
                D.stat(d, @goods, id),
                D.rights(d, @goods, id),
                D.download(d, @goods, id),
                D.download(d, @goods, id, 1),
                D.open_file(d, @goods, id),
                D.read_chunk(d, @goods, id, 1, 0, 10),
                D.upload(d, @goods, id, "x", "x"),
                D.upload_version(d, @goods, id, 1, "x"),
                D.begin_upload(d, @goods, {:new, id, "x"}, 1),
                D.begin_upload(d, @goods, {:version, id, 1}, 1),
                D.begin_upload(d, @goods, {:beside, old.(id)}, 1, :fresh),
                D.begin_upload(d, @goods, {:beside, old.(id), "txt"}, 1, :fresh),
                D.abandon(d, @goods, {:version, id, 1}, 1, @nowhere)
              ],
              do: assert(answer == @closed)
        end
      end

      ## How a right counts

      test "the strongest right counts, on a folder for all inside, there is no prohibition", c do
        d = c.drive
        t = romashka(c)
        level = fn id -> with {:ok, {_, level}} <- D.rights(d, @books, id), do: level end

        :ok = D.grant(d, @owner, t.books, "bookkeeper", :read)
        :ok = D.grant(d, @owner, t.bill, "bookkeeper", :write)
        assert {level.(t.books), level.(t.act), level.(t.bill)} == {:read, :read, :write}
        assert {:ok, [%{id: id}]} = D.list(d, @books, t.bills)
        assert id == t.bill
        assert {:ok, %{version: 2}} = D.upload_version(d, @books, t.bill, 1, "two")
        assert @refused == D.upload_version(d, @books, t.act, 1, "two")
        assert @refused == D.upload(d, @books, t.bills, "new", "x")

        # A weaker right below a stronger one takes nothing away.
        :ok = D.grant(d, @owner, t.books, "bookkeeper", :write)
        :ok = D.grant(d, @owner, t.bill, "bookkeeper", :read)
        assert level.(t.bill) == :write

        # The last word for one place counts, and each place is closed on its own.
        :ok = D.revoke(d, @owner, t.books, "bookkeeper")
        assert {level.(t.books), level.(t.act), level.(t.bill)} == {:path, @closed, :read}
        assert names(d, @books, t.books) == ["Счета"]
        :ok = D.revoke(d, @owner, t.bill, "bookkeeper")
        assert {level.(t.books), level.(t.bill)} == {@closed, @closed}
        assert level.(t.common) == :read

        # One person loses it, the other keeps it.
        :ok = D.revoke(d, @owner, t.common, "bookkeeper")
        assert level.(t.common) == @closed
        assert {:ok, {_, :read}} = D.rights(d, @goods, t.common)
      end

      test "a right on a file stays with new versions, a new name and another place", c do
        d = c.drive
        t = romashka(c)
        {:ok, _} = D.upload_version(d, @owner, t.contract, 1, "two")
        {:ok, _} = move(d, t.top, ["Договор.docx"], ["Внутреннее", "Договор 2.docx"])
        assert {:ok, %{name: "Договор 2.docx", bytes: "two"}} = D.download(d, @books, t.contract)
        # Now this folder has to be passed, and shows nothing else.
        assert "Внутреннее" in names(d, @books, t.top)
        assert names(d, @books, t.inner) == ["Договор 2.docx"]
        assert @closed == D.stat(d, @books, t.draft)
      end

      test "a moved folder keeps its own rights and changes the inherited ones", c do
        d = c.drive
        t = romashka(c)
        :ok = D.grant(d, @owner, t.bills, "stranger", :read)
        {:ok, _} = move(d, t.top, ["Бухгалтерия", "Счета"], ["Логистика", "Счета"])
        assert {:ok, {_, :read}} = D.rights(d, @other, t.bill)
        assert @closed == D.stat(d, @books, t.bill)
        assert {:ok, {_, :write}} = D.rights(d, @goods, t.bill)
        assert names(d, @other, t.top) == ["Логистика"]
        assert names(d, @other, t.goods) == ["Счета"]
      end

      test "the bin closes at once, what comes back is open as before", c do
        d = c.drive
        t = romashka(c)
        {:ok, _} = D.trash(d, @owner, t.contract, 1)
        {:ok, _} = D.trash(d, @owner, t.books, nil)
        assert names(d, @books, t.top) == ["Общее"]

        for id <- [t.contract, t.books, t.act, t.bill],
            do: assert(@closed == D.stat(d, @books, id))

        assert {:ok, []} = D.search(d, @books, "акт")
        {:ok, _} = D.undelete(d, @owner, t.books)
        {:ok, _} = D.undelete(d, @owner, t.contract)
        assert {:ok, {_, :write}} = D.rights(d, @books, t.bill)
        assert {:ok, {_, :read}} = D.rights(d, @books, t.contract)

        # The whole folder of the client. The employees lose their shares, as before.
        :ok = D.grant(d, @owner, t.top, "reader", :read)
        {:ok, _} = D.trash(d, @owner, t.top, nil)
        assert {:ok, []} = D.list(d, @books)
        {:ok, _} = D.undelete(d, @owner, t.top)
        assert names(d, @books, t.top) == ["Бухгалтерия", "Договор.docx", "Общее"]
        assert @closed == D.stat(d, @reader, t.top)
      end

      test "a file that replaces another one takes over who sees that one", c do
        d = c.drive
        t = romashka(c)
        :ok = D.grant(d, @owner, t.draft, "stranger", :read)
        {:ok, to} = D.stat(d, @owner, t.contract)
        over = Map.merge(@told, %{overwrite: true, destination_match: D.etag(to)})
        from = ["Внутреннее", "Черновик.txt"]
        assert {:ok, effect} = D.move_preview(d, @owner, t.draft, t.contract)

        assert {:ok, %{id: id, version: 2}} =
                 D.path(d, @owner, t.top, from, {:move, ["Договор.docx"]}, over)

        assert id == t.contract
        assert {:ok, %{bytes: "text of Черновик.txt"}} = D.download(d, @books, t.contract)
        assert @closed == D.stat(d, @other, t.contract)
        assert @closed == D.stat(d, @other, t.draft)
        assert [%{account_id: "bookkeeper", before: nil, after: :read}] = effect.gain
        assert [%{account_id: "stranger", before: :read, after: nil}] = effect.lose

        # Out of the bin it is a file with its own right again.
        {:ok, _} = D.undelete(d, @owner, t.draft)
        assert {:ok, _} = D.stat(d, @other, t.draft)
        assert @closed == D.stat(d, @books, t.draft)
      end

      ## Who opens and closes

      test "only the owner opens a subfolder or a file, and only to people from outside", c do
        d = c.drive
        t = romashka(c)
        :ok = D.grant(d, @owner, t.top, "editor", :write)

        # The answers to employees are those of before, for a file too.
        for {id, answer} <- [{t.inner, @refused}, {t.draft, @closed}] do
          # Not a colleague who may write, nobody from outside, nobody who does not see it.
          assert answer == D.grant(d, @editor, id, "stranger", :read)
          assert @refused == D.grant(d, @books, id, "stranger", :read)
          assert @closed == D.grant(d, @reader, id, "stranger", :read)
          assert answer == D.revoke(d, @editor, id, "stranger")
          assert @refused == D.revoke(d, @books, id, "stranger")
          assert {:error, :invalid_input} = D.grant(d, @owner, id, "stranger", :owner)
        end

        # To employees nothing below the top folder, in the words of before.
        for who <- ["reader", "owner", "inactive", "unknown", "unclear"] do
          assert @refused == D.grant(d, @owner, t.inner, who, :read)
          assert @closed == D.grant(d, @owner, t.draft, who, :read)
          assert @refused == D.revoke(d, @owner, t.inner, who)
        end

        assert @closed == D.stat(d, @reader, t.inner)
        assert @closed == D.grant(d, @owner, @nowhere, "stranger", :read)

        # The top folder is for employees only.
        assert {:error, :invalid_account} = D.grant(d, @owner, t.top, "stranger", :read)
        assert {:ok, []} = D.list(d, @other)

        # What is in the bin cannot be opened.
        {:ok, _} = D.trash(d, @owner, t.draft, 1)
        assert @closed == D.grant(d, @owner, t.draft, "stranger", :read)
      end

      test "a right can be taken back also from someone Base does not know any more", c do
        d = c.drive
        t = romashka(c)
        set(@books, %{active: false})
        assert :ok = D.revoke(d, @owner, t.books, "bookkeeper")
        set(@books, %{active: true})
        assert names(d, @books, t.top) == ["Договор.docx", "Общее"]
        # Taking back what was never given is no failure.
        assert :ok = D.revoke(d, @owner, t.books, "bookkeeper")
      end

      test "Base says who is from outside, not the kind of the right", c do
        d = c.drive
        t = romashka(c)
        :ok = D.grant(d, @owner, t.top, "reader", :write)

        # Someone with a right of the other kind gets nothing out of it.
        set(@reader, %{external: true})
        set(@books, %{external: false})
        for id <- [t.top, t.books, t.act], do: assert(@closed == D.stat(d, @reader, id))
        assert {:ok, []} = D.list(d, @reader)
        for id <- [t.top, t.books, t.act], do: assert(@closed == D.stat(d, @books, id))
        assert {:ok, []} = D.list(d, @books)
        # Not even the top folders that were made before.
        set(@owner, %{external: true})
        assert {:ok, []} = D.list(d, @owner)

        # No clear answer, no access: neither to the Drive nor to a right.
        set(@owner, %{external: false})

        for answer <- [nil, "false", :unknown, 0] do
          set(@reader, %{external: answer})
          assert {:error, :unauthorized} = D.list(d, @reader)
          assert {:error, :invalid_account} = D.grant(d, @owner, t.top, "reader", :read)
          assert @refused == D.grant(d, @owner, t.inner, "reader", :read)
        end

        # An outsider never comes with the key of a computer.
        set(@books, %{external: true, dav_root: t.top})
        assert {:error, :unauthorized} = D.path(d, @books, t.top, [], :children)
      end

      test "while the owner of the folder is blocked it is closed, then open as before", c do
        d = c.drive
        t = romashka(c)
        all = fn -> for id <- Map.values(t), do: D.rights(d, @books, id) end
        before = all.()
        {:ok, %{id: up}} = D.begin_upload(d, @books, {:new, t.books, "new"}, 3, :fresh)

        for change <- [%{active: false}, %{member: false}, %{external: true}, %{external: nil}] do
          {:ok, was} = Identity.current_principal(d.repo, @owner)
          set(@owner, change)
          assert {:ok, []} = D.list(d, @books)
          assert {:ok, []} = D.search(d, @books, "акт")
          assert Enum.uniq(all.()) == [@closed]
          assert @closed == D.chunk(d, @books, up, 0, "abc")
          Identity.put(@owner, {:ok, was})
          assert all.() == before
        end

        assert {:ok, 3} = D.chunk(d, @books, up, 0, "abc")
      end

      ## What they may do

      test "a file goes only into a folder with the right to write", c do
        d = c.drive
        t = romashka(c)

        assert {:ok, %{parent_id: folder} = small} =
                 D.upload(d, @books, t.bills, "a.txt", "small")

        assert folder == t.bills
        large = :binary.copy("x", 1_048_576) <> "end"
        target = {:new, t.books, "large.bin"}
        {:ok, %{id: up}} = D.begin_upload(d, @books, target, byte_size(large))
        {:ok, _} = D.chunk(d, @books, up, 0, binary_part(large, 0, 1_048_576))

        assert {:ok, %{id: ^up, offset: 1_048_576}} =
                 D.begin_upload(d, @books, target, byte_size(large))

        {:ok, _} = D.chunk(d, @books, up, 1_048_576, "end")
        assert {:ok, %{id: big}} = D.publish(d, @books, target, byte_size(large), up)
        assert {:ok, "end"} = D.read_chunk(d, @books, big, 1, 1_048_576, 3)
        assert {:error, :already_exists} = D.upload(d, @books, t.bills, "A.TXT", "again")
        assert {:ok, %{bytes: "small"}} = D.download(d, @owner, small.id)

        for {folder, answer} <- [{t.common, @refused}, {t.top, @refused}, {t.goods, @closed}] do
          assert answer == D.upload(d, @books, folder, "x", "x")
          assert answer == send_file(d, @books, {:new, folder, "x"}, "x")
        end
      end

      test "only the current version can be read, the older ones may hold drafts", c do
        d = c.drive
        t = romashka(c)
        {:ok, _} = D.upload_version(d, @owner, t.act, 1, "second")
        assert {:ok, %{bytes: "second", version: 2}} = D.download(d, @books, t.act)
        assert {:ok, %{bytes: "second"}} = D.download(d, @books, t.act, 2)
        assert {:ok, %{version: 2, size: 6}} = D.open_file(d, @books, t.act)
        assert {:ok, "second"} = D.read_chunk(d, @books, t.act, 2, 0, 10)

        for version <- [1, 3] do
          assert @closed == D.download(d, @books, t.act, version)
          assert @closed == D.open_file(d, @books, t.act, version)
          assert @closed == D.read_chunk(d, @books, t.act, version, 0, 10)
        end

        # Reading stops when somebody saves meanwhile.
        {:ok, _} = D.upload_version(d, @owner, t.act, 2, "third")
        assert @closed == D.read_chunk(d, @books, t.act, 2, 0, 10)
        assert {:ok, "text"} = D.read_chunk(d, @owner, t.act, 1, 0, 4)
      end

      test "a download that has begun goes on to its end when somebody saves meanwhile", c do
        d = %{c.drive | outside: DriveQA.Rules}
        t = romashka(c)
        {:ok, file} = D.open_file(d, @books, t.act)
        read = fn who, v, pin -> D.read_chunk(d, who, t.act, v, 0, 100, nil, pin) end
        assert {:ok, "text of Акт.txt"} == read.(@books, 1, file.pin)

        {:ok, _} = D.upload_version(d, @owner, t.act, 1, "second")
        # The rest of the first version, whole and not mixed, also after a break.
        assert {:ok, "text of Акт.txt"} == read.(@books, 1, file.pin)
        assert {:ok, %{version: 1, size: size}} = D.open_file(d, @books, t.act, {1, file.pin})
        assert size == file.size
        assert {:ok, %{version: 2, pin: next}} = D.open_file(d, @books, t.act)

        # Only this version of this file, only for this person, and only with the seal.
        {:ok, _} = D.upload_version(d, @owner, t.act, 2, "third")
        [until, code] = String.split(file.pin, ".")
        later = Integer.to_string(String.to_integer(until) + 1)

        for {who, v, pin} <- [
              {@books, 1, nil},
              {@books, 1, ""},
              {@books, 1, next},
              {@books, 2, file.pin},
              {@books, 1, later <> "." <> code},
              {@books, 1, until <> "." <> String.reverse(code)},
              {@books, 1, "1." <> code},
              {@books, 1, until}
            ] do
          assert @closed == read.(who, v, pin)
          assert @closed == D.open_file(d, who, t.act, {v, pin})
        end

        # It ends after a day, also with the right seal, and nobody can have a longer one.
        sealed = fn time ->
          {:ok, %{workspace_id: w}} = D.Base.person(d.base, d.repo, @books)
          text = Enum.join(["pin", w, "bookkeeper", t.act, 1, time], " ")
          "#{time}.#{DriveQA.Rules.seal(text)}"
        end

        assert file.pin == sealed.(until)
        now = System.system_time(:second)
        assert {:ok, "text of Акт.txt"} == read.(@books, 1, sealed.(now + 60))

        for time <- [now - 1, now + 90_000],
            do: assert(@closed == read.(@books, 1, sealed.(time)))

        assert {:ok, "second"} == read.(@books, 2, next)
        :ok = D.grant(d, @owner, t.act, "stranger", :read)
        assert @closed == read.(@other, 1, file.pin)
        assert {:ok, "third"} == read.(@other, 3, nil)

        # The right is asked for every part.
        for {close, open, answer} <- [
              {fn -> D.revoke(d, @owner, t.books, "bookkeeper") end,
               fn -> D.grant(d, @owner, t.books, "bookkeeper", :read) end, @closed},
              {fn -> set(@books, %{active: false}) end, fn -> set(@books, %{active: true}) end,
               {:error, :unauthorized}},
              {fn -> set(@owner, %{active: false}) end, fn -> set(@owner, %{active: true}) end,
               @closed},
              {fn -> D.trash(d, @owner, t.act, 3) end, fn -> D.undelete(d, @owner, t.act) end,
               @closed}
            ] do
          close.()
          assert answer == read.(@books, 1, file.pin)
          assert answer == D.open_file(d, @books, t.act, {1, file.pin})
          open.()
          assert {:ok, "text of Акт.txt"} == read.(@books, 1, file.pin)
        end

        # Employees read every version without it, and without the rules there is no pin.
        assert {:ok, %{pin: nil}} = D.open_file(d, @owner, t.act)
        assert {:ok, "second"} == read.(@owner, 2, nil)
        assert {:ok, %{pin: nil}} = D.open_file(c.drive, @books, t.act)
        assert @closed == D.read_chunk(c.drive, @books, t.act, 1, 0, 9, nil, file.pin)
      end

      test "a new file that is not wanted any more takes no room", c do
        d = c.drive
        t = romashka(c)
        target = {:new, t.books, "a.txt"}
        {:ok, %{id: id}} = D.begin_upload(d, @books, target, 3, :fresh)
        {:ok, 3} = D.chunk(d, @books, id, 0, "abc")
        assert @closed == D.abandon(d, @other, target, 3, id)
        assert @closed == D.abandon(d, @owner, target, 3, id)
        assert {:error, :invalid_input} = D.abandon(d, @books, target, 3, "x")
        assert :ok == D.abandon(d, @books, target, 3, id)
        assert @closed == D.abandon(d, @books, target, 3, id)
        assert {:error, _} = D.publish(d, @books, target, 3, id)
        assert names(d, @books, t.books) == ["Акт.txt", "Счета"]

        # A new version goes as well, also when the file has another one by now.
        target = {:version, t.act, 1}
        {:ok, %{id: id}} = D.begin_upload(d, @books, target, 3, :fresh)
        {:ok, 3} = D.chunk(d, @books, id, 0, "abc")
        {:ok, _} = D.upload_version(d, @owner, t.act, 1, "two")
        assert @closed == D.abandon(d, @owner, target, 3, id)
        assert :ok == D.abandon(d, @books, target, 3, id)
        assert @closed == D.abandon(d, @books, target, 3, id)
      end

      ## What Base adds

      test "Base can refuse what comes in, and learns what was stored", c do
        d = %{c.drive | outside: DriveQA.Rules}
        t = romashka(c)
        full = {:error, :client_full}
        {:ok, act} = D.stat(d, @books, t.act)

        # Nothing of a refused file stays, and employees are not asked.
        DriveQA.Rules.limit(fn "bookkeeper", _, bytes -> if bytes > 3, do: full, else: :ok end)

        for who <- [@books, @owner], answer = if(who == @books, do: full, else: nil) do
          for result <- [
                D.upload(d, who, t.books, "a.txt", "long"),
                D.upload_version(d, who, t.act, 1, "long"),
                send_file(d, who, {:new, t.books, "b.txt"}, "long"),
                send_file(d, who, {:version, t.act, 1}, "long")
              ],
              do: assert(result == answer)
        end

        assert {:ok, _} = D.upload(d, @owner, t.books, "long.txt", "long")
        assert names(d, @books, t.books) == ["long.txt", "Акт.txt", "Счета"]
        assert DriveQA.Rules.told() == []

        assert {:ok, _} = D.upload(d, @books, t.books, "a.txt", "one")
        assert {:ok, _} = D.upload_version(d, @books, t.act, 1, "two")
        assert {:ok, _} = send_file(d, @books, {:version, t.act, 2}, "3")
        assert {:ok, _} = send_file(d, @books, {:new, t.books, "b.txt"}, "5")
        assert {:ok, %{name: copy}} = send_file(d, @books, {:beside, act}, "4")
        # What did not happen is not told.
        assert {:error, :already_exists} = D.upload(d, @books, t.books, "a.txt", "one")
        assert {:error, :conflict} = D.upload_version(d, @books, t.act, 1, "two")

        assert DriveQA.Rules.told() == [
                 {"bookkeeper", :new, "a.txt", 1, 3},
                 {"bookkeeper", :version, "Акт.txt", 2, 3},
                 {"bookkeeper", :version, "Акт.txt", 3, 1},
                 {"bookkeeper", :new, "b.txt", 1, 1},
                 {"bookkeeper", :copy, copy, 1, 1}
               ]

        # The parts are counted too, so a wrong size at the beginning helps nobody.
        target = {:new, t.books, "c.txt"}
        DriveQA.Rules.limit(fn _, step, _ -> if step == :part, do: full, else: :ok end)
        {:ok, %{id: id}} = D.begin_upload(d, @books, target, 3, :fresh)
        assert full == D.chunk(d, @books, id, 0, "abc")
        assert {:error, _} = D.publish(d, @books, target, 3, id)

        # Rights that an employee gives and takes. A share among employees is not one.
        :ok = D.grant(d, @owner, t.act, "stranger", :read)
        :ok = D.revoke(d, @owner, t.act, "stranger")
        :ok = D.grant(d, @owner, t.top, "reader", :read)
        assert @refused == D.grant(d, @books, t.act, "stranger", :read)

        assert DriveQA.Rules.told() == [
                 {"owner", {:grant, :read}, "Акт.txt", "stranger"},
                 {"owner", :revoke, "Акт.txt", "stranger"}
               ]
      end

      ## Moves that nobody was asked about

      test "a move from a network drive gives nobody more than they had", c do
        d = c.drive
        t = romashka(c)
        go = fn from, to, c -> D.path(d, @owner, t.top, from, {:move, to}, c) end
        stop = {:error, :new_viewers}

        over = fn id ->
          {:ok, node} = D.stat(d, @owner, id)
          %{overwrite: true, destination_match: D.etag(node)}
        end

        # Until now the bookkeeper only reads these, and there they could change them.
        {:ok, old} = D.create_folder(d, @owner, t.common, "Старое")
        {:ok, deep} = D.upload(d, @owner, old.id, "Акт 2025.txt", "old")
        assert stop == go.(["Общее", "Правила.txt"], ["Бухгалтерия", "Правила.txt"], %{})
        assert stop == go.(["Общее", "Старое"], ["Бухгалтерия", "Счета", "Старое"], %{})
        assert stop == go.(["Договор.docx"], ["Бухгалтерия", "Договор.docx"], %{})
        rules = ["Общее", "Правила.txt"]
        assert stop == go.(rules, ["Бухгалтерия", "Акт.txt"], over.(t.act))

        for id <- [t.act, t.rules, deep.id],
            do: assert({:ok, %{version: 1}} = D.stat(d, @owner, id))

        for id <- [t.rules, deep.id, t.contract],
            do: assert(@refused == D.upload_version(d, @books, id, 1, "theirs"))

        # On the site somebody is told, and agrees.
        {:ok, %{gain: [], change: [raised]}} = D.move_preview(d, @owner, t.rules, t.books)
        assert %{account_id: "bookkeeper", before: :read, after: :write} = raised
        told = %{shown: ["bookkeeper"]}
        assert {:ok, _} = go.(rules, ["Бухгалтерия", "Правила.txt"], told)
        assert {:ok, %{version: 2}} = D.upload_version(d, @books, t.rules, 1, "theirs")

        # Less than before, or the same, needs no question.
        {:ok, %{id: shelf}} = D.create_folder(d, @owner, t.top, "Архив")
        :ok = D.grant(d, @owner, shelf, "bookkeeper", :read)
        assert {:ok, _} = go.(["Бухгалтерия", "Счета"], ["Архив", "Счета"], %{})
        assert @refused == D.upload_version(d, @books, t.bill, 1, "theirs")
        assert {:ok, _} = go.(["Архив", "Счета"], ["Счета"], %{})
        {:ok, _} = D.create_folder(d, @owner, t.books, "Ещё")
        assert {:ok, _} = go.(["Бухгалтерия", "Акт.txt"], ["Бухгалтерия", "Ещё", "А.txt"], %{})
        assert {:ok, _} = go.(["Бухгалтерия", "Ещё", "А.txt"], ["Бухгалтерия", "Акт.txt"], %{})
      end

      test "programs save through another file as before, wherever a client may write", c do
        d = c.drive
        t = romashka(c)
        move = fn from, to, c -> D.path(d, @owner, t.top, from, {:move, to}, c) end

        put = fn path, text ->
          assert {:ok, _} = D.path(d, @owner, t.top, path, {:put, text}, %{})
        end

        # In a folder where they may write, and a file of their own in one where they read.
        :ok = D.grant(d, @owner, t.rules, "bookkeeper", :write)

        for {folder, name, id} <- [
              {"Бухгалтерия", "Акт.txt", t.act},
              {"Общее", "Правила.txt", t.rules}
            ] do
          over = fn ->
            {:ok, node} = D.stat(d, @owner, id)
            %{overwrite: true, destination_match: D.etag(node)}
          end

          # Most programs, and macOS from a folder that it makes beside the file.
          put.([folder, "~new.tmp"], "one")

          assert {:ok, %{id: ^id, version: 2}} =
                   move.([folder, "~new.tmp"], [folder, name], over.())

          side = name <> ".sb-1f2e3d4c-AbCdEf"
          assert {:ok, _} = D.path(d, @owner, t.top, [folder, side], :mkdir, %{})
          put.([folder, side, name], "two")

          assert {:ok, %{id: ^id, version: 3}} =
                   move.([folder, side, name], [folder, name], over.())

          assert {:ok, %{bytes: "two"}} = D.download(d, @books, id)
          assert {:ok, %{version: 4}} = D.upload_version(d, @books, id, 3, "theirs")
        end

        # Word and Excel rename the old one first. Both keep the rights of the folder.
        act = ["Бухгалтерия", "Акт.txt"]
        put.(["Бухгалтерия", "1F2E3D4C"], "three")
        assert {:ok, _} = move.(act, ["Бухгалтерия", "~WRL0001.tmp"], %{})
        assert {:ok, new} = move.(["Бухгалтерия", "1F2E3D4C"], act, %{})
        assert {:ok, %{bytes: "three"}} = D.download(d, @books, new.id)
        assert {:ok, %{version: 2}} = D.upload_version(d, @books, new.id, 1, "theirs")

        # Another folder beside the file is no such folder, whatever lies in it.
        {:ok, %{id: side}} = D.create_folder(d, @owner, t.common, "Правила.txt.old")
        {:ok, _} = D.upload(d, @owner, side, "Правила.txt", "secret")
        {:ok, rules} = D.stat(d, @owner, t.rules)
        over = %{overwrite: true, destination_match: D.etag(rules)}
        from = ["Общее", "Правила.txt.old", "Правила.txt"]
        assert {:error, :new_viewers} == move.(from, ["Общее", "Правила.txt"], over)
      end

      test "a move from a network drive opens nothing to somebody new", c do
        d = c.drive
        t = romashka(c)
        go = fn from, to, c -> D.path(d, @owner, t.top, from, {:move, to}, c) end
        stop = {:error, :new_viewers}

        # Into a folder that is open, as a file, as a folder, and onto a file that is open.
        assert stop == go.(["Внутреннее", "Черновик.txt"], ["Общее", "Черновик.txt"], %{})
        assert stop == go.(["Внутреннее"], ["Логистика", "Внутреннее"], %{})
        assert stop == go.(["Бухгалтерия", "Акт.txt"], ["Логистика", "Акт.txt"], %{})
        {:ok, contract} = D.stat(d, @owner, t.contract)
        over = %{overwrite: true, destination_match: D.etag(contract)}
        assert stop == go.(["Внутреннее", "Черновик.txt"], ["Договор.docx"], over)
        # Out of the folder of one person into what another one of the client sees.
        assert stop == go.(["Бухгалтерия", "Акт.txt"], ["Общее", "Акт.txt"], %{})
        # A closed folder that would show its name on the way to an open file.
        assert stop == go.(["Договор.docx"], ["Внутреннее", "Договор.docx"], %{})
        # Also for somebody who is blocked now: they come back with their rights.
        set(@goods, %{active: false})
        assert stop == go.(["Внутреннее", "Черновик.txt"], ["Логистика", "Ч.txt"], %{})
        set(@goods, %{active: true})

        # Nothing was changed by any of it.
        for id <- [t.act, t.draft, t.contract],
            do: assert({:ok, %{version: 1}} = D.stat(d, @owner, id))

        assert names(d, @goods, t.common) == ["Правила.txt"]
        assert {:ok, %{bytes: "text of Договор.docx"}} = D.download(d, @books, t.contract)

        # As before: a new name in the same place, and every move without new viewers.
        assert {:ok, _} = go.(["Бухгалтерия", "Акт.txt"], ["Бухгалтерия", "Акт 2.txt"], %{})
        assert {:ok, _} = go.(["Бухгалтерия"], ["Бухгалтерия и налоги"], %{})
        assert {:ok, _} = go.(["Бухгалтерия и налоги", "Акт 2.txt"], ["Акт.txt"], %{})
        assert {:ok, _} = go.(["Акт.txt"], ["Внутреннее", "Акт.txt"], %{})
        assert {:ok, _} = go.(["Логистика", "Маршрут.txt"], ["Внутреннее", "М.txt"], %{})
        assert @closed == D.stat(d, @goods, t.route)

        # A program that saves puts a new file in the place of the old one. That is a save,
        # and whoever sees the file sees its new version.
        {:ok, _} = D.upload(d, @owner, t.top, "~new.tmp", "saved")
        assert {:ok, %{version: 2}} = go.(["~new.tmp"], ["Договор.docx"], over)
        assert {:ok, %{bytes: "saved"}} = D.download(d, @books, t.contract)

        # Whoever was told may do it, but only for those who were named.
        to = ["Общее", "Черновик.txt"]
        from = ["Внутреннее", "Черновик.txt"]
        assert {:ok, %{gain: gain}} = D.move_preview(d, @owner, t.draft, t.common)
        told = Enum.map(gain, & &1.account_id)
        assert told == ["bookkeeper", "logistician"]
        assert stop == go.(from, to, %{shown: ["bookkeeper"]})

        for bad <- ["bookkeeper", [1], %{}],
            do: assert({:error, :invalid_input} == go.(from, to, %{shown: bad}))

        DriveQA.Rules.told()
        d = %{d | outside: DriveQA.Rules}
        way = {:move, to}
        assert {:ok, _} = D.path(d, @owner, t.top, from, way, %{shown: ["stranger" | told]})
        assert {:ok, _} = D.stat(d, @goods, t.draft)
        # Base learns who sees more, and of every other move to a new place.
        {:ok, _} = D.path(d, @owner, t.top, to, {:move, ["Общее", "Ч.txt"]})
        {:ok, _} = D.path(d, @owner, t.top, ["Общее", "Ч.txt"], {:move, ["Ч.txt"]})

        assert DriveQA.Rules.told() == [
                 {"owner", :moved, "Черновик.txt", told},
                 {"owner", :moved, "Ч.txt", []}
               ]

        # The bin does the same. Its answer has the same people for the page.
        for {id, who} <- [{t.draft, []}, {t.act, []}, {t.books, ["bookkeeper"]}] do
          {:ok, %{version: version, name: name}} = D.stat(d, @owner, id)
          {:ok, _} = D.trash(d, @owner, id, version)
          assert {:ok, node} = D.undelete(d, @owner, id)
          assert Enum.map(node.viewers, & &1.account_id) == who
          assert [{"owner", :returned, ^name, ^who}] = DriveQA.Rules.told()
        end

        # Somebody else has got a right since the question, or a higher one: nothing happens.
        {:ok, %{version: version}} = D.stat(d, @owner, t.books)
        {:ok, _} = D.trash(d, @owner, t.books, version)

        for shown <- [%{}, %{"bookkeeper" => :path}, %{"stranger" => :read}] do
          assert {:error, :new_viewers} = D.undelete(d, @owner, t.books, shown)
          assert @closed == D.stat(d, @owner, t.books)
          assert {:ok, [_ | _]} = D.undelete_preview(d, @owner, t.books)
          assert DriveQA.Rules.told() == []
        end

        {:ok, viewers} = D.undelete_preview(d, @owner, t.books)
        shown = Map.new(viewers, &{&1.account_id, &1.level})
        assert {:ok, _} = D.undelete(d, @owner, t.books, shown)
      end

      test "whether anybody outside sees a file, now or once they are back", c do
        d = c.drive
        t = romashka(c)
        shown = fn who, id -> D.shown_outside?(d, who, id) end

        for id <- [t.act, t.bill, t.books, t.contract, t.rules],
            do: assert({:ok, true} == shown.(@owner, id))

        assert {:ok, false} == shown.(@owner, t.draft)
        # Who is from outside learns nothing new, and a closed file stays unknown.
        assert {:ok, true} == shown.(@books, t.act)
        assert @closed == shown.(@books, t.draft)
        set(@books, %{active: false})
        set(@goods, %{active: false})
        assert {:ok, true} == shown.(@owner, t.act)
        :ok = D.revoke(d, @owner, t.books, "bookkeeper")
        assert {:ok, false} == shown.(@owner, t.act)
      end

      test "a folder is read by names in parts, and nothing is left out or shown twice", c do
        d = c.drive
        t = romashka(c)
        folders = for n <- 1..30, do: "Акт #{n}"
        files = for n <- 1..70, do: "акт #{n}.txt"

        for name <- Enum.shuffle(folders),
            do: {:ok, _} = D.create_folder(d, @owner, t.books, name)

        for name <- Enum.shuffle(files), do: {:ok, _} = D.upload(d, @owner, t.books, name, "x")

        # Folders first, then files, numbers as numbers. The own names of the example are there.
        order = folders ++ ["Счета"] ++ files ++ ["Акт.txt"]

        read = fn read, who, from ->
          {:ok, %{nodes: nodes, more: more}} = D.browse(d, who, t.books, from)
          last = List.last(nodes)
          rest = if more, do: read.(read, who, Map.take(last, [:kind, :name, :id])), else: []
          assert not more or length(nodes) == 50
          Enum.map(nodes, & &1.name) ++ rest
        end

        for who <- [@books, @owner],
            do: assert(Enum.sort(read.(read, who, nil)) == Enum.sort(order))

        assert read.(read, @books, nil) -- ["Акт.txt"] == order -- ["Акт.txt"]

        # What the first part ended with goes away, something new comes before it.
        {:ok, %{nodes: first}} = D.browse(d, @books, t.books)
        last = List.last(first)
        {:ok, _} = D.trash(d, @owner, last.id, last.version)
        {:ok, _} = D.create_folder(d, @owner, t.books, "Акт 0")
        {:ok, %{nodes: next}} = D.browse(d, @books, t.books, Map.take(last, [:kind, :name, :id]))
        assert Enum.map(next, & &1.name) == Enum.slice(order, 50, 50)

        # The top shows the way, a closed folder nothing.
        assert {:ok, %{nodes: [%{name: "Ромашка"}], more: false}} = D.browse(d, @books, nil)
        assert {:ok, %{nodes: nodes}} = D.browse(d, @books, t.top)
        assert Enum.map(nodes, & &1.name) == ["Бухгалтерия", "Общее", "Договор.docx"]
        assert @closed == D.browse(d, @books, t.inner)
        assert Enum.map(nodes, & &1.level) == [:write, :read, :read]
        {:ok, %{nodes: nodes}} = D.browse(d, @goods, t.top)
        assert Enum.map(nodes, &{&1.name, &1.level}) == [{"Логистика", :write}, {"Общее", :read}]

        for bad <- [
              "x",
              %{},
              %{kind: :file, name: "a/b", id: t.act},
              %{kind: 1, name: "a", id: "x"}
            ],
            do: assert({:error, :invalid_input} == D.browse(d, @books, t.books, bad))
      end

      test "a cut upload goes on, and only one is kept for a place", c do
        d = c.drive
        t = romashka(c)
        rules = fn -> %{d | outside: DriveQA.Rules} end
        block = D.block_size()
        big = :binary.copy("x", block)
        size = block + 3
        new = {:new, t.books, "Большой.bin"}
        {:ok, %{id: old, offset: 0}} = D.begin_upload(d, @books, new, size + 1, :only)
        {:ok, %{id: id, offset: 0}} = D.begin_upload(d, @books, new, size, :only)
        assert id != old
        assert @closed == D.chunk(d, @books, old, 0, big)
        {:ok, ^block} = D.chunk(d, @books, id, 0, big)

        # What was sent is counted already, so only the rest has to fit.
        test = self()

        DriveQA.Rules.limit(fn _, step, bytes ->
          send(test, {step, bytes})
          :ok
        end)

        assert {:ok, %{id: ^id, offset: ^block, digest: digest}} =
                 D.begin_upload(rules.(), @books, new, size, :only)

        assert digest == Base.encode16(:crypto.hash(:sha256, big), case: :lower)
        assert_received {:part, 3}
        refute_received {:begin, _}
        {:ok, _} = D.chunk(d, @books, id, block, "end")
        {:ok, %{id: file}} = D.publish(d, @books, new, size, id)

        # The name is taken then, by a file that the person can see.
        assert {:error, :already_exists} == D.begin_upload(d, @books, new, size, :only)
        assert {:ok, %{id: ^file, version: 1}} = D.named(d, @books, t.books, "большой.BIN")
        assert @closed == D.named(d, @books, t.books, "Другой.bin")
        assert {:error, :invalid_name} == D.named(d, @books, t.books, "a/b")
        assert @refused == D.named(d, @books, t.common, "Правила.txt")
        assert @closed == D.named(d, @books, t.inner, "Черновик.txt")
      end

      test "who will see something again is known before it leaves the bin", c do
        d = c.drive
        t = romashka(c)
        :ok = D.grant(d, @owner, t.top, "editor", :write)

        for {id, version, who} <- [
              {t.books, nil, ["bookkeeper"]},
              {t.act, 1, ["bookkeeper"]},
              {t.draft, 1, []}
            ] do
          {:ok, _} = D.trash(d, @owner, id, version)
          # A colleague who may bring it back learns the same as the owner.
          for employee <- [@owner, @editor] do
            assert {:ok, viewers} = D.undelete_preview(d, employee, id)
            assert Enum.map(viewers, & &1.account_id) == who
          end

          assert {:ok, viewers} = D.undelete_preview(d, @owner, id)
          assert {:ok, %{viewers: ^viewers}} = D.undelete(d, @owner, id)
          # Only what is in the bin.
          assert @closed == D.undelete_preview(d, @owner, id)
        end
      end

      test "copies with a date in their names are found before a folder is opened", c do
        d = c.drive
        t = romashka(c)
        one = "План_Мария Петрова_2026-12-30_10-00-00.docx"
        two = "Счёт_Иван_2026-12-30_10-00-01_2.txt"
        {:ok, a} = D.upload(d, @owner, t.books, one, "x")
        {:ok, b} = D.upload(d, @owner, t.bills, two, "x")

        for name <- ["Отчёт_2026-12-30.txt", "a_b.txt"],
            do: {:ok, _} = D.upload(d, @owner, t.books, name, "x")

        {:ok, gone} = D.upload(d, @owner, t.bills, "Т" <> two, "x")
        {:ok, _} = D.trash(d, @owner, gone.id, 1)

        found = fn id ->
          with {:ok, nodes} <- D.dated(d, @owner, id), do: Enum.map(nodes, & &1.name)
        end

        assert Enum.sort(found.(t.books)) == Enum.sort([one, two])
        assert found.(t.bills) == [two]
        assert found.(a.id) == [one]
        assert found.(b.id) == [two]
        assert found.(t.common) == []
        assert found.(@nowhere) == @closed

        # Copies that name nobody are not meant.
        assert {:ok, [%{name: ^two}]} = D.dated(d, @owner, t.books, ["Анна", "Мария Петрова"])
        assert {:ok, [_, _]} = D.dated(d, @owner, t.books, ["Петрова", "%", ".*"])
      end

      ## A right on one file only

      test "an edit that met another one is kept beside the file, whoever may see it", c do
        d = %{c.drive | copy_clock: fn -> ~U[2026-12-30 10:00:00Z] end}
        t = romashka(c)
        :ok = D.grant(d, @owner, t.contract, "bookkeeper", :write)
        set(@books, %{display_name: "Анна Бух"})
        {:ok, seen} = D.stat(d, @books, t.contract)
        # Beside it nothing can be put, by no name.
        for name <- ["Договор.docx", "new"],
            do: assert(@refused == send_file(d, @books, {:new, t.top, name}, "x"))

        # No conflict, no copy.
        assert {:error, :conflict} = send_file(d, @books, {:beside, seen}, "mine")
        {:ok, _} = D.upload_version(d, @owner, t.contract, 1, "of the company")
        before = D.list(d, @books, t.top)
        assert {:ok, copy} = send_file(d, @books, {:beside, seen}, "mine")
        assert copy.name == "Договор_Анна Бух_2026-12-30_10-00-00.docx"
        assert copy.version == 1

        # The company has both. The person got no right and learns no more than the name.
        assert {:ok, %{parent_id: folder}} = D.stat(d, @owner, copy.id)
        assert folder == t.top
        assert {:ok, %{bytes: "mine"}} = D.download(d, @owner, copy.id)
        assert {:ok, %{bytes: "of the company"}} = D.download(d, @owner, t.contract)
        assert @closed == D.stat(d, @books, copy.id)
        assert D.list(d, @books, t.top) == before
        assert copy.parent_id == nil

        # A hidden file of that name is neither replaced nor an obstacle.
        {:ok, again} = send_file(d, @books, {:beside, seen}, "mine 2")
        assert {:ok, %{bytes: "mine 2"}} = D.download(d, @owner, again.id)
        assert {:ok, %{bytes: "mine"}} = D.download(d, @owner, copy.id)

        # Without the right to write there is no copy either.
        :ok = D.grant(d, @owner, t.contract, "bookkeeper", :read)
        assert @refused == send_file(d, @books, {:beside, seen}, "x")
        :ok = D.revoke(d, @owner, t.contract, "bookkeeper")
        assert @closed == send_file(d, @books, {:beside, seen}, "x")
      end

      test "a file of an old format gets no new one beside it with a right on the file only", c do
        d = c.drive
        t = romashka(c)
        {:ok, old} = D.upload(d, @owner, t.top, "Смета.xls", "old")
        :ok = D.grant(d, @owner, old.id, "bookkeeper", :write)
        # Whether the name is free or taken by a file that is not open.
        assert @refused == send_file(d, @books, {:beside, old, "xlsx"}, "new")
        {:ok, _} = D.upload(d, @owner, t.top, "Смета.xlsx", "hidden")
        assert @refused == send_file(d, @books, {:beside, old, "xlsx"}, "new")
        # The file itself can still be replaced by a new version.
        assert {:ok, %{version: 2}} = send_file(d, @books, {:version, old.id, 1}, "new")

        # With the right on the folder it goes as for an employee.
        {:ok, old} = D.upload(d, @owner, t.books, "Смета.xls", "old")

        assert {:ok, %{name: "Смета.xlsx", parent_id: folder}} =
                 send_file(d, @books, {:beside, old, "xlsx"}, "new")

        assert folder == t.books
      end

      @tag timeout: 240_000
      test "a full folder costs no edit, and a hidden one takes no place in it", c do
        d = c.drive
        t = romashka(c)
        :ok = D.grant(d, @owner, t.bill, "stranger", :write)
        {:ok, seen} = D.stat(d, @other, t.bill)
        {:ok, _} = D.upload_version(d, @owner, t.bill, 1, "other")
        copy = fn who -> send_file(d, who, {:beside, seen}, "mine") end

        where = fn {:ok, made} ->
          {:ok, %{parent_id: folder}} = D.stat(d, @owner, made.id)
          folder
        end

        # One place is left, and it is still there after three hidden copies.
        :ok = fill(d, t.bills, 1998)
        hidden = for _ <- 1..3, do: copy.(@other)
        for {:ok, made} <- hidden, do: assert(made.parent_id == nil)
        assert Enum.map(hidden, where) == List.duplicate(t.bills, 3)
        {:ok, last} = D.upload(d, @owner, t.bills, "work.txt", "work")
        assert {:error, :too_many} = D.upload(d, @owner, t.bills, "more.txt", "work")

        # Also in a folder without any place. Nothing tells the author that it is full.
        assert where.(copy.(@other)) == t.bills

        # One that an employee threw away comes back into a full folder, any other file not.
        {:ok, back} = hd(hidden)
        {:ok, _} = D.trash(d, @owner, back.id, 1)
        assert {:ok, %{parent_id: folder}} = D.undelete(d, @owner, back.id)
        assert {folder, where.({:ok, back})} == {t.bills, t.bills}
        {:ok, _} = D.trash(d, @owner, last.id, 1)
        {:ok, extra} = D.upload(d, @owner, t.bills, "extra.txt", "work")
        assert {:error, :too_many} = D.undelete(d, @owner, last.id)
        {:ok, _} = D.trash(d, @owner, extra.id, 1)
        assert {:ok, _} = D.undelete(d, @owner, last.id)
        assert {:error, :too_many} = D.upload(d, @owner, t.bills, "more.txt", "work")

        # One that somebody moves is an entry like any other in its new folder.
        {:ok, made} = hd(hidden)
        {:ok, %{name: name}} = D.stat(d, @owner, made.id)
        {:ok, _} = D.trash(d, @owner, last.id, 1)
        {:ok, _} = move(d, t.top, ["Бухгалтерия", "Счета", name], ["Бухгалтерия", name])
        :ok = fill(d, t.books, 1997)
        assert {:error, :too_many} = D.upload(d, @owner, t.books, "more.txt", "work")
        {:ok, _} = D.trash(d, @owner, made.id, 1)
        {:ok, %{id: taken}} = D.upload(d, @owner, t.books, "more.txt", "work")
        assert {:error, :too_many} = D.undelete(d, @owner, made.id)
        {:ok, _} = D.trash(d, @owner, taken, 1)
        assert {:ok, _} = D.undelete(d, @owner, made.id)
        {:ok, _} = D.upload(d, @owner, t.bills, "work.txt", "work")

        # Whoever may write in the folder takes a place there like an employee, and finds
        # the next folder above that has room. In a closed one it is a hidden copy again.
        assert {:ok, %{parent_id: nil}} = above = copy.(@books)
        assert where.(above) == t.top
        :ok = fill(d, t.top, 1995)
        assert where.(copy.(@books)) == t.top
        assert {:error, :too_many} = copy.(@owner)
      end

      test "copies beside a file have an end for everyone from outside", c do
        d = c.drive
        t = romashka(c)
        for id <- [t.bill, t.draft], do: :ok = D.grant(d, @owner, id, "stranger", :write)
        {:ok, seen} = D.stat(d, @other, t.bill)
        copy = fn who, old -> send_file(d, who, {:beside, old}, "mine") end

        # A version that the file never had is no conflict, for nobody.
        for who <- [@other, @books, @owner],
            old <- [2, 9, 0, nil, "1"],
            do: assert({:error, _} = copy.(who, %{seen | version: old}))

        assert {:ok, 1} =
                 with({:ok, nodes} <- D.list(d, @owner, t.bills), do: {:ok, length(nodes)})

        # Nobody else is needed for a conflict: an old page of the same person will do.
        {:ok, _} = D.upload_version(d, @other, t.bill, 1, "own")
        [first | _] = made = for _ <- 1..19, do: elem(copy.(@other, seen), 1).id
        target = {:beside, seen}
        {:ok, %{id: late}} = D.begin_upload(d, @other, target, 4, :fresh)
        {:ok, 4} = D.chunk(d, @other, late, 0, "late")
        assert {:ok, _} = copy.(@other, seen)
        full = {:error, :too_many_copies}
        assert full == copy.(@other, seen)
        assert full == D.begin_upload(d, @other, target, 4, :fresh)
        # Also for what began before.
        assert full == D.publish(d, @other, target, 4, late)
        assert length(Enum.uniq(made)) == 19

        # It is the limit of one person and one file. Employees have none.
        {:ok, draft} = D.stat(d, @other, t.draft)
        {:ok, _} = D.upload_version(d, @owner, t.draft, 1, "other")
        assert {:ok, _} = copy.(@other, draft)
        for _ <- 1..20, do: assert({:ok, _} = copy.(@books, seen))
        assert full == copy.(@books, seen)
        for _ <- 1..21, do: assert({:ok, _} = copy.(@owner, seen))
        # The file itself can still be saved.
        assert {:ok, %{version: 3}} = D.upload_version(d, @other, t.bill, 2, "next")

        # A copy that is moved still counts, one in the bin does not.
        {:ok, %{name: name}} = D.stat(d, @owner, first)
        {:ok, _} = move(d, t.top, ["Бухгалтерия", "Счета", name], [name])
        assert full == copy.(@other, seen)
        {:ok, _} = D.trash(d, @owner, first, 1)
        assert {:ok, _} = D.publish(d, @other, target, 4, late)
        assert full == copy.(@other, seen)
        {:ok, _} = D.undelete(d, @owner, first)
        {:ok, _} = D.trash(d, @owner, List.last(made), 1)
        assert full == copy.(@other, seen)
      end

      test "all copies of one person together have an end too", c do
        d = c.drive
        t = romashka(c)

        # New files are easy to make, so a limit for each of them stops nobody.
        copies = fn count ->
          {:ok, file} = D.upload(d, @books, t.books, "f#{System.unique_integer()}.txt", "1")
          {:ok, _} = D.upload_version(d, @books, file.id, 1, "2")
          for _ <- 1..count//1, do: send_file(d, @books, {:beside, file}, "mine")
        end

        made = for _ <- 1..5, result <- copies.(20), do: elem(result, 1).id
        assert length(made) == 100
        assert copies.(1) == [{:error, :too_many_copies}]
        # The others are not disturbed, and room comes from the bin.
        {:ok, _} = D.upload_version(d, @owner, t.route, 1, "2")
        {:ok, route} = D.stat(d, @goods, t.route)
        assert {:ok, _} = send_file(d, @goods, {:beside, %{route | version: 1}}, "x")
        {:ok, _} = D.trash(d, @owner, hd(made), 1)
        assert [{:ok, _}, {:error, :too_many_copies}] = copies.(2)
      end

      ## While they work

      test "nothing more is stored after a right is gone, by whatever way it went", c do
        d = c.drive
        t = romashka(c)
        {:ok, act} = D.stat(d, @books, t.act)

        for {lose, give_back, answer} <- [
              {fn -> D.revoke(d, @owner, t.books, "bookkeeper") end,
               fn -> D.grant(d, @owner, t.books, "bookkeeper", :write) end, @closed},
              {fn -> D.grant(d, @owner, t.books, "bookkeeper", :read) end,
               fn -> D.grant(d, @owner, t.books, "bookkeeper", :write) end, @refused},
              {fn -> move(d, t.top, ["Бухгалтерия", "Акт.txt"], ["Акт.txt"]) end,
               fn -> move(d, t.top, ["Акт.txt"], ["Бухгалтерия", "Акт.txt"]) end, @closed},
              {fn -> D.trash(d, @owner, t.act, 1) end, fn -> D.undelete(d, @owner, t.act) end,
               @closed},
              {fn -> set(@books, %{active: false}) end, fn -> set(@books, %{active: true}) end,
               {:error, :unauthorized}},
              {fn -> set(@owner, %{active: false}) end, fn -> set(@owner, %{active: true}) end,
               @closed}
            ] do
          target = {:version, t.act, 1}
          {:ok, %{id: first}} = D.begin_upload(d, @books, target, 3, :fresh)
          {:ok, %{id: second}} = D.begin_upload(d, @books, target, 3, :fresh)
          {:ok, 3} = D.chunk(d, @books, second, 0, "new")
          lose.()
          assert answer == D.chunk(d, @books, first, 0, "new")
          assert answer == D.publish(d, @books, target, 3, second)
          assert answer == D.upload_version(d, @books, t.act, 1, "new")
          assert answer == D.begin_upload(d, @books, {:beside, %{act | version: 7}}, 3, :fresh)
          assert answer == D.abandon(d, @books, target, 3, second)

          if answer != @refused,
            do: assert(answer == D.read_chunk(d, @books, t.act, 1, 0, 3))

          give_back.()
          assert {:ok, %{version: 1}} = D.stat(d, @books, t.act)
          assert {:ok, "tex"} = D.read_chunk(d, @books, t.act, 1, 0, 3)
        end

        # Everything is back, and the last upload can be finished.
        assert {:ok, %{version: 2}} = send_file(d, @books, {:version, t.act, 1}, "new")
      end

      test "an upload into a folder goes on where the right goes, not where it was", c do
        d = c.drive
        t = romashka(c)
        own = {:new, t.books, "own"}
        inherited = {:new, t.bills, "inherited"}
        {:ok, %{id: one}} = D.begin_upload(d, @books, own, 1)
        {:ok, %{id: two}} = D.begin_upload(d, @books, inherited, 1)
        {:ok, _} = move(d, t.top, ["Бухгалтерия", "Счета"], ["Внутреннее", "Счета"])
        {:ok, _} = move(d, t.top, ["Бухгалтерия"], ["Внутреннее", "Бухгалтерия"])
        assert @closed == D.chunk(d, @books, two, 0, "x")
        assert {:ok, 1} = D.chunk(d, @books, one, 0, "x")
      end

      ## For the windows to come

      test "the owner sees who sees a file or a folder, and why", c do
        d = c.drive
        t = romashka(c)
        :ok = D.grant(d, @owner, t.bill, "bookkeeper", :read)
        :ok = D.grant(d, @owner, t.bill, "stranger", :read)

        assert {:ok, [books, other]} = D.viewers(d, @owner, t.bill)
        assert %{account_id: "bookkeeper", active: true, level: :write, from: from} = books
        assert [%{name: "Бухгалтерия", level: :write}, %{name: "Счёт.txt", level: :read}] = from
        assert Enum.map(from, & &1.id) == [t.books, t.bill]
        assert %{account_id: "stranger", level: :read, from: [%{name: "Счёт.txt"}]} = other

        # Of a folder on the way they see the name, because of what lies below.
        assert {:ok, top} = D.viewers(d, @owner, t.top)

        assert Enum.map(top, &{&1.account_id, &1.level}) ==
                 [{"bookkeeper", :path}, {"logistician", :path}, {"stranger", :path}]

        assert [%{from: [%{name: "Счёт.txt"}]}] = Enum.filter(top, &(&1.account_id == "stranger"))
        assert {:ok, []} = D.viewers(d, @owner, t.draft)

        # Someone who is switched off keeps the right and does not use it.
        set(@other, %{active: false})
        assert {:ok, [_, %{account_id: "stranger", active: false}]} = D.viewers(d, @owner, t.bill)

        :ok = D.grant(d, @owner, t.top, "editor", :write)
        assert @refused == D.viewers(d, @editor, t.bill)
        assert @closed == D.viewers(d, @reader, t.bill)
        assert @refused == D.viewers(d, @books, t.bill)
      end

      test "the owner sees all that is open to one person in the own folders", c do
        d = c.drive
        t = romashka(c)
        {:ok, foreign} = D.create_folder(d, @editor, nil, "Чужое")
        {:ok, inside} = D.create_folder(d, @editor, foreign.id, "Внутри")
        :ok = D.grant(d, @editor, inside.id, "bookkeeper", :read)

        assert {:ok, open} = D.openings(d, @owner, "bookkeeper")

        assert Enum.map(open, &{&1.path, &1.level}) == [
                 {["Ромашка", "Бухгалтерия"], :write},
                 {["Ромашка", "Договор.docx"], :read},
                 {["Ромашка", "Общее"], :read}
               ]

        assert %{kind: :file, version: 1, id: id} = Enum.at(open, 1)
        assert id == t.contract
        assert {:ok, [%{path: ["Чужое", "Внутри"]}]} = D.openings(d, @editor, "bookkeeper")
        assert {:ok, []} = D.openings(d, @reader, "bookkeeper")
        assert {:ok, []} = D.openings(d, @owner, "stranger")
        assert @refused == D.openings(d, @books, "bookkeeper")
        assert {:error, :invalid_input} = D.openings(d, @owner, "a'b")
      end

      test "a right in the bin is shown to the owner, can be taken back, and stays away", c do
        d = c.drive
        t = romashka(c)
        :ok = D.grant(d, @owner, t.bill, "bookkeeper", :read)
        :ok = D.grant(d, @owner, t.bill, "stranger", :read)
        :ok = D.grant(d, @owner, t.top, "editor", :write)
        {:ok, _} = D.trash(d, @owner, t.contract, 1)
        # A file inside goes into the bin with its folder.
        {:ok, _} = D.trash(d, @owner, t.books, nil)
        assert {:ok, open} = D.openings(d, @owner, "bookkeeper")

        assert Enum.map(open, &{&1.path, &1.level, &1.removed}) == [
                 {["Ромашка", "Бухгалтерия"], :write, true},
                 {["Ромашка", "Бухгалтерия", "Счета", "Счёт.txt"], :read, true},
                 {["Ромашка", "Договор.docx"], :read, true},
                 {["Ромашка", "Общее"], :read, false}
               ]

        # Who will see it once it is back: the owner is told, nobody else.
        who = fn {:ok, people} -> Enum.map(people, &{&1.account_id, &1.level}) end
        assert who.(D.viewers(d, @owner, t.contract)) == [{"bookkeeper", :read}]
        both = [{"bookkeeper", :write}, {"stranger", :read}]
        assert who.(D.viewers(d, @owner, t.bill)) == both

        assert who.(D.viewers(d, @owner, t.books)) == [
                 {"bookkeeper", :write},
                 {"stranger", :path}
               ]

        assert who.(D.viewers(d, @owner, t.bills)) == [
                 {"bookkeeper", :write},
                 {"stranger", :path}
               ]

        for s <- [@editor, @reader] do
          assert @closed == D.viewers(d, s, t.contract)
          assert @closed == D.revoke(d, s, t.contract, "bookkeeper")
        end

        # In the bin it is open to nobody, and nothing can be opened there.
        assert names(d, @books, t.top) == ["Общее"]
        assert @closed == D.grant(d, @owner, t.contract, "bookkeeper", :write)
        assert @closed == D.revoke(d, @owner, t.contract, "reader")

        # All that was shown is taken back. Nothing comes back with the files.
        for n <- open, do: assert(:ok = D.revoke(d, @owner, n.id, "bookkeeper"))
        assert {:ok, []} = D.openings(d, @owner, "bookkeeper")
        assert {:ok, %{viewers: []}} = D.undelete(d, @owner, t.contract)
        assert {:ok, %{viewers: [_]}} = D.undelete(d, @owner, t.books)
        assert {:ok, []} = D.list(d, @books)
        for id <- Map.values(t), do: assert(@closed == D.stat(d, @books, id))
      end

      test "whoever takes something out of the bin learns who sees it again", c do
        d = c.drive
        t = romashka(c)
        :ok = D.grant(d, @owner, t.bill, "stranger", :read)
        :ok = D.grant(d, @owner, t.top, "editor", :write)
        # The file went first, so it does not come back with the folder.
        {:ok, _} = D.trash(d, @owner, t.act, 1)
        :ok = D.grant(d, @owner, t.bills, "logistician", :read)
        {:ok, _} = D.trash(d, @owner, t.bill, 1)
        {:ok, _} = D.trash(d, @owner, t.books, nil)
        who = fn people -> Enum.map(people, &{&1.account_id, &1.level}) end
        assert {:ok, %{viewers: seen} = back} = D.undelete(d, @editor, t.books)
        assert who.(seen) == [{"bookkeeper", :write}, {"logistician", :path}]
        assert %{id: id, name: "Бухгалтерия", kind: :folder} = back
        assert id == t.books
        assert @closed == D.stat(d, @other, t.books)

        # Exactly these see it now.
        assert {:ok, now} = D.viewers(d, @owner, t.books)
        assert now == seen
        assert {:ok, %{viewers: seen}} = D.undelete(d, @owner, t.bill)
        assert {"stranger", :read} in who.(seen)
        assert {:ok, _} = D.stat(d, @other, t.bill)

        # The whole folder of the client.
        {:ok, _} = D.trash(d, @owner, t.top, nil)
        assert {:ok, [_ | _] = open} = D.openings(d, @owner, "bookkeeper")
        assert Enum.all?(open, & &1.removed)
        assert {:ok, %{viewers: [_, _, _]}} = D.undelete(d, @owner, t.top)
      end

      test "the owner learns before a move who will see it and who will not", c do
        d = c.drive
        t = romashka(c)
        who = fn list -> Enum.map(list, &{&1.account_id, &1.before, &1.after}) end

        assert {:ok, e} = D.move_preview(d, @owner, t.act, t.goods)
        assert who.(e.gain) == [{"logistician", nil, :write}]
        assert who.(e.lose) == [{"bookkeeper", :write, nil}]
        assert e.change == []

        assert {:ok, e} = D.move_preview(d, @owner, t.rules, t.books)
        assert who.(e.change) == [{"bookkeeper", :read, :write}]
        assert who.(e.lose) == [{"logistician", :read, nil}]

        # An own right goes along, and what is open inside of a folder still leads to it.
        assert {:ok, e} = D.move_preview(d, @owner, t.contract, t.inner)
        assert %{gain: [], lose: [], change: [], replaces: nil} = e
        :ok = D.grant(d, @owner, t.bill, "bookkeeper", :read)
        assert {:ok, e} = D.move_preview(d, @owner, t.bills, t.goods)
        assert who.(e.lose) == [{"bookkeeper", :write, :path}]

        # What is told is what happens.
        for {id, from, to, folder} <- [
              {t.bills, ["Бухгалтерия", "Счета"], ["Логистика", "Счета"], t.goods},
              {t.rules, ["Общее", "Правила.txt"], ["Правила.txt"], t.top}
            ] do
          sessions = [{"bookkeeper", @books}, {"logistician", @goods}, {"stranger", @other}]

          see = fn ->
            for {a, s} <- sessions, into: %{} do
              {a, with({:ok, {_, level}} <- D.rights(d, s, id), do: level, else: (_ -> nil))}
            end
          end

          {:ok, e} = D.move_preview(d, @owner, id, folder)
          was = see.()
          {:ok, _} = move(d, t.top, from, to)
          now = see.()

          for {a, _} <- sessions do
            told = Enum.find(e.gain ++ e.lose ++ e.change, &(&1.account_id == a))

            assert {was[a], now[a]} ==
                     if(told, do: {told.before, told.after}, else: {was[a], was[a]})
          end
        end

        {:ok, else_} = D.create_folder(d, @owner, nil, "Другая")
        assert {:error, :conflict} = D.move_preview(d, @owner, t.act, else_.id)
        assert {:error, :conflict} = D.move_preview(d, @owner, t.books, t.books)
        assert {:error, :already_exists} = D.move_preview(d, @owner, t.books, t.contract)
        assert @refused == D.move_preview(d, @owner, t.top, t.books)
        assert @closed == D.move_preview(d, @owner, t.act, @nowhere)
      end

      test "a move that shows the name of a closed folder says so", c do
        d = c.drive
        t = romashka(c)
        {:ok, %{id: case_}} = D.create_folder(d, @owner, t.inner, "Иск к Ромашке")
        {:ok, %{id: deep}} = D.create_folder(d, @owner, case_, "Черновики")
        :ok = D.grant(d, @owner, t.contract, "stranger", :read)
        :ok = D.grant(d, @owner, case_, "stranger", :read)
        names = fn e -> for n <- e.names, do: {n.account_id, Enum.map(n.folders, & &1.name)} end

        # The file stays open to both, and leads the one of them through closed folders.
        assert {:ok, e} = D.move_preview(d, @owner, t.contract, deep)
        assert %{gain: [], lose: [], change: []} = e
        assert names.(e) == [{"bookkeeper", ["Внутреннее", "Иск к Ромашке", "Черновики"]}]
        assert [%{active: true, folders: [%{id: first} | _]}] = e.names
        assert first == t.inner

        # A folder with something open in it does the same. What they see already is not told.
        :ok = D.grant(d, @owner, t.draft, "bookkeeper", :read)
        :ok = D.grant(d, @owner, t.bill, "logistician", :read)
        assert {:ok, e} = D.move_preview(d, @owner, t.bills, deep)
        all = {"logistician", ["Внутреннее", "Иск к Ромашке", "Черновики"]}
        assert names.(e) == [all]
        assert {:ok, e} = D.move_preview(d, @owner, t.contract, case_)
        assert names.(e) == [{"bookkeeper", ["Иск к Ромашке"]}]
        # What lies in the bin shows no way to it now.
        {:ok, %{id: gone}} = D.upload(d, @owner, case_, "Старое.txt", "x")
        :ok = D.grant(d, @owner, gone, "bookkeeper", :read)
        assert {:ok, %{names: []}} = D.move_preview(d, @owner, t.contract, case_)
        {:ok, _} = D.trash(d, @owner, gone, 1)
        assert {:ok, e} = D.move_preview(d, @owner, t.contract, case_)
        assert names.(e) == [{"bookkeeper", ["Иск к Ромашке"]}]
        # Nothing new for whoever sees nothing of it, or takes the place of a file.
        assert {:ok, %{names: []}} = D.move_preview(d, @owner, t.rules, deep)
        assert {:ok, %{names: []}} = D.move_preview(d, @owner, t.contract, t.top)
        assert {:ok, %{names: []}} = D.move_preview(d, @owner, t.contract, t.draft)

        to = ["Внутреннее", "Иск к Ромашке", "Договор.docx"]
        {:ok, _} = move(d, t.top, ["Договор.docx"], to)
        assert "Иск к Ромашке" in names(d, @books, t.inner)
      end

      test "every employee who can move it is told the same as the owner", c do
        d = c.drive
        t = romashka(c)
        {:ok, %{id: same}} = D.upload(d, @owner, t.goods, "Черновик.txt", "old")
        :ok = D.grant(d, @owner, same, "stranger", :read)
        moves = [{t.act, t.goods}, {t.draft, t.goods}, {t.bills, t.common}, {t.draft, same}]
        asked = fn who -> for {id, to} <- moves, do: D.move_preview(d, who, id, to) end
        told = asked.(@owner)
        assert Enum.all?(told, &match?({:ok, %{gain: [_ | _]}}, &1))

        # Without the right to write there is no move, and nothing to know.
        assert Enum.uniq(asked.(@editor)) == [@closed]
        :ok = D.grant(d, @owner, t.top, "editor", :read)
        assert Enum.uniq(asked.(@editor)) == [@refused]
        :ok = D.grant(d, @owner, t.top, "editor", :write)
        assert asked.(@editor) == told
        assert @refused == D.move_preview(d, @editor, t.top, t.goods)

        # Who else sees what stays with the owner.
        assert @refused == D.viewers(d, @editor, t.act)
        assert {:ok, []} = D.openings(d, @editor, "bookkeeper")
        for {id, to} <- moves, do: assert(@refused == D.move_preview(d, @books, id, to))

        {:ok, _} =
          D.path(
            d,
            @editor,
            t.top,
            ["Бухгалтерия", "Акт.txt"],
            {:move, ["Логистика", "Акт.txt"]},
            @told
          )

        assert {:ok, _} = D.stat(d, @goods, t.act)
      end

      test "a move onto a name that is taken is told as what it is", c do
        d = c.drive
        t = romashka(c)
        {:ok, %{id: same}} = D.upload(d, @owner, t.goods, "ЧЕРНОВИК.txt", "old")
        :ok = D.grant(d, @owner, same, "stranger", :read)
        :ok = D.grant(d, @owner, t.draft, "bookkeeper", :read)
        who = fn list -> Enum.map(list, &{&1.account_id, &1.before, &1.after}) end

        # The folder and the file in it are the same answer: the content goes there.
        assert {:ok, e} = D.move_preview(d, @owner, t.draft, t.goods)
        assert e.replaces == same
        assert who.(e.gain) == [{"logistician", nil, :write}, {"stranger", nil, :read}]
        assert who.(e.lose) == [{"bookkeeper", :read, nil}]
        assert {:ok, ^e} = D.move_preview(d, @owner, t.draft, same)

        # Under another name nothing is replaced, and a new name can be taken as well.
        assert {:ok, new} = D.move_preview(d, @owner, t.draft, t.goods, "Новый.txt")
        assert new.replaces == nil
        assert who.(new.gain) == [{"logistician", nil, :write}]
        assert new.lose == []
        assert {:ok, ^e} = D.move_preview(d, @owner, t.draft, t.goods, "черновик.TXT")

        assert {:ok, %{replaces: route}} =
                 D.move_preview(d, @owner, t.draft, t.goods, "Маршрут.txt")

        assert route == t.route
        assert {:error, :invalid_name} = D.move_preview(d, @owner, t.draft, t.goods, "a/b")

        # A new name in the same place changes nothing, one that is taken there does.
        assert {:ok, %{replaces: nil, gain: [], lose: [], change: []}} =
                 D.move_preview(d, @owner, t.contract, t.top, "Договор 2.docx")

        assert {:ok, %{replaces: nil, gain: []}} = D.move_preview(d, @owner, t.contract, t.top)

        # What cannot be done has no answer: a folder replaces nothing and is not replaced.
        {:ok, folder} = D.create_folder(d, @owner, t.goods, "Счета")
        assert {:error, :already_exists} = D.move_preview(d, @owner, t.bills, t.goods)
        assert {:error, :already_exists} = D.move_preview(d, @owner, t.draft, t.goods, "Счета")
        assert {:ok, _} = D.move_preview(d, @owner, folder.id, t.inner)

        {:ok, target} = D.stat(d, @owner, same)
        over = Map.merge(@told, %{overwrite: true, destination_match: D.etag(target)})
        to = {:move, ["Логистика", "Черновик.txt"]}
        {:ok, _} = D.path(d, @owner, t.top, ["Внутреннее", "Черновик.txt"], to, over)
        assert {:ok, %{bytes: "text of Черновик.txt"}} = D.download(d, @other, same)
        assert @closed == D.stat(d, @books, t.draft)
      end

      ## Every function there is

      test "every function has a line here that says what a person from outside gets", c do
        d = c.drive
        t = romashka(c)
        digest = String.duplicate("A", 64)
        {:ok, _} = D.upload_version(d, @owner, t.act, 1, "two")
        {:ok, gone} = D.upload(d, @owner, t.books, "gone", "x")
        {:ok, _} = D.trash(d, @owner, gone.id, 1)
        dav = {:dav, t.top, ["Бухгалтерия", "new"], %{}}
        {:ok, act} = D.stat(d, @books, t.act)

        table = %{
          # Asks nothing about any file.
          interface: {[0], :pure},
          new: {[2], :pure},
          block_size: {[0], :pure},
          max_size: {[0], :pure},
          max_children: {[0], :pure},
          max_copies: {[0], :pure},
          etag: {[1], :pure},
          no_space?: {[1], :pure},
          # For a timer. Nobody calls it with a session.
          clean: {[1], :pure},
          # Closed, even for what is open with the right to write.
          create_folder:
            {[4, 5],
             [
               fn -> D.create_folder(d, @books, t.books, "new") end,
               fn -> D.create_folder(d, @books, nil, "new") end
             ]},
          restore: {[5], [fn -> D.restore(d, @books, t.act, 1, 2) end]},
          versions: {[3, 4], [fn -> D.versions(d, @books, t.act) end]},
          trash:
            {[4],
             [
               fn -> D.trash(d, @books, t.act, 2) end,
               fn -> D.trash(d, @books, t.bills, nil) end
             ]},
          bin: {[2, 3], [fn -> D.bin(d, @books) end]},
          undelete:
            {[3, 4],
             [
               fn -> D.undelete(d, @books, gone.id) end,
               fn -> D.undelete(d, @books, gone.id, %{}) end
             ]},
          undelete_preview: {[3], [fn -> D.undelete_preview(d, @books, gone.id) end]},
          dated: {[3, 4], [fn -> D.dated(d, @books, t.books) end]},
          linked_folders:
            {[3, 4], [fn -> D.linked_folders(d, @books, %{type: "client", id: "17"}) end]},
          grant: {[5], [fn -> D.grant(d, @books, t.act, "stranger", :read) end]},
          revoke: {[4], [fn -> D.revoke(d, @books, t.act, "bookkeeper") end]},
          viewers: {[3], [fn -> D.viewers(d, @books, t.act) end]},
          openings: {[3], [fn -> D.openings(d, @books, "bookkeeper") end]},
          move_preview: {[4, 5], [fn -> D.move_preview(d, @books, t.act, t.bills) end]},
          device:
            {[4],
             [
               fn -> D.device(d, @books, t.top, digest) end,
               fn -> D.device(d, @books, t.books, :disconnect) end
             ]},
          path:
            {[5, 6],
             for {parts, action, conditions} <- [
                   {[], :stat, %{}},
                   {[], :children, %{}},
                   {["Акт.txt"], :properties, %{}},
                   {["Акт.txt"], :get, %{}},
                   {["Акт.txt"], {:put, "x"}, %{match: D.etag(act)}},
                   {["Акт.txt"], {:move, ["Имя.txt"]}, %{}},
                   {["Акт.txt"], :delete, %{match: D.etag(act)}},
                   {["Акт.txt"], :lock, %{}},
                   {["new"], :mkdir, %{}}
                 ],
                 root <- [t.top, t.books] do
               fn -> D.path(d, @books, root, parts, action, conditions) end
             end},
          # Open for what the person may see or change: checked one by one above.
          list: {[2, 3, 4], :open},
          browse: {[3, 4], :open},
          named: {[4], :open},
          stat: {[3], :open},
          shown_outside?: {[3], :open},
          rights: {[3], :open},
          download: {[3, 4], :open},
          open_file: {[3, 4], :open},
          search: {[3, 4], :open},
          find: {[4, 5], :open},
          upload: {[5], :open},
          upload_version: {[5], :open},
          read_chunk:
            {[6, 7, 8], [fn -> D.read_chunk(d, @books, t.act, 2, 0, 3, t.top) end], :open},
          begin_upload:
            {[4, 5],
             [
               fn -> D.begin_upload(d, @books, dav, nil) end,
               fn -> D.begin_upload(d, @books, dav, 3, :fresh) end
             ], :open},
          chunk: {[5, 6], [fn -> D.chunk(d, @books, @nowhere, 0, "x", t.top) end], :open},
          publish: {[5, 6], [fn -> D.publish(d, @books, dav, nil, @nowhere) end], :open},
          abandon: {[5], [fn -> D.abandon(d, @books, dav, nil, @nowhere) end], :open}
        }

        there =
          for {name, arity} <- D.__info__(:functions), name != :__struct__ do
            {name, arity}
          end

        known = for {name, row} <- table, arity <- elem(row, 0), do: {name, arity}
        assert Enum.sort(there) == Enum.sort(known)

        for {name, row} <- table, is_list(elem(row, 1)), call <- elem(row, 1) do
          assert {name, @refused} == {name, call.()}
        end

        # Nothing came of it.
        assert {:ok, %{version: 2, name: "Акт.txt"}} = D.stat(d, @books, t.act)
        assert names(d, @owner, t.books) == ["Акт.txt", "Счета"]
      end

      test "a refusal does not depend on what is there", c do
        d = c.drive
        t = romashka(c)

        for id <- [t.act, t.draft, t.books, t.inner, t.top, c.i, @nowhere, "bad"] do
          for answer <- [
                D.trash(d, @books, id, 1),
                D.undelete(d, @books, id),
                D.undelete_preview(d, @books, id),
                D.dated(d, @books, id),
                D.versions(d, @books, id),
                D.restore(d, @books, id, 1, 1),
                D.create_folder(d, @books, id, "x"),
                D.grant(d, @books, id, "stranger", :read),
                D.viewers(d, @books, id),
                D.move_preview(d, @books, id, t.bills),
                D.move_preview(d, @books, t.act, id),
                D.device(d, @books, id, :disconnect),
                D.path(d, @books, id, ["x"], :stat)
              ],
              do: assert(answer == @refused)
        end
      end
    end
  end
end
