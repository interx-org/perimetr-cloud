defmodule DriveQA.DataPlane do
  use ExUnit.CaseTemplate

  using do
    quote do
      alias PerimetrDrive, as: D
      @block 1_048_576
      test "bounded offset resume, immutable snapshot, restore and size", %{drive: d, f: f} do
        t = {:new, f, "large"}
        size = @block + 3
        assert {:ok, %{id: id, offset: 0}} = D.begin_upload(d, @owner, t, size)
        assert {:error, :conflict} = D.chunk(d, @owner, id, 1, "abc")
        assert {:error, :invalid_input} = D.chunk(d, @owner, id, 0, "abc")
        block = :binary.copy("x", @block)
        assert {:error, :too_large} = D.chunk(d, @owner, id, 0, block <> "x")
        assert {:ok, @block} = D.chunk(d, @owner, id, 0, block)
        assert {:error, :conflict} = D.chunk(d, @owner, id, 0, block)

        assert {:ok, %{id: ^id, offset: @block, digest: digest}} =
                 D.begin_upload(d, @owner, t, size)

        assert digest == Base.encode16(:crypto.hash(:sha256, block), case: :lower)
        assert {:error, :conflict} = D.publish(d, @owner, t, size, id)
        assert {:ok, []} = D.search(d, @owner, "large")
        assert {:ok, ^size} = D.chunk(d, @owner, id, @block, "end")
        assert {:error, _} = D.publish(d, @owner, {:new, f, "changed"}, size, id)
        assert {:ok, %{id: file}} = D.publish(d, @owner, t, size, id)
        assert {:error, _} = D.chunk(d, @owner, id, size, "x")
        assert {:error, :too_large} = D.download(d, @owner, file)
        assert {:ok, %{size: ^size, version: 1}} = D.open_file(d, @owner, file)
        assert {:ok, _} = D.upload_version(d, @owner, file, 1, "new")
        assert {:ok, "x"} = D.read_chunk(d, @owner, file, 1, @block - 1, 4)
        assert {:ok, "end"} = D.read_chunk(d, @owner, file, 1, @block, 3)
        assert {:ok, %{version: 3}} = D.restore(d, @owner, file, 1, 2)
        assert {:ok, "en"} = D.read_chunk(d, @owner, file, 3, @block, 2)
        assert {:ok, [%{size: ^size}, %{size: 3}, %{size: ^size}]} = D.versions(d, @owner, file)
      end

      test "publish rechecks head, actor, rights, path and locks", %{drive: d, r: r, i: i} do
        :ok = D.grant(d, @owner, r, "editor", :write)
        t = {:version, i, 1}
        assert {:ok, %{id: id}} = D.begin_upload(d, @editor, t, 3)
        assert {:error, _} = D.chunk(d, @owner, id, 0, "bad")
        assert {:ok, 3} = D.chunk(d, @editor, id, 0, "new")
        assert {:ok, %{token: tok}} = D.path(d, @owner, r, [], :lock)
        assert {:error, :locked} = D.publish(d, @editor, t, 3, id)
        assert :ok = D.path(d, @owner, r, [], :unlock, %{token: tok})
        assert :ok = D.revoke(d, @owner, r, "editor")
        assert {:error, :not_found} = D.publish(d, @editor, t, 3, id)
        assert {:error, :not_found} = D.read_chunk(d, @editor, i, 1, 0, 3)
        :ok = D.grant(d, @owner, r, "editor", :write)
        assert {:ok, _} = D.upload_version(d, @owner, i, 1, "other")
        assert {:error, :conflict} = D.publish(d, @editor, t, 3, id)
        path = {:dav, r, ["new"], %{}}
        assert {:ok, %{id: up}} = D.begin_upload(d, @owner, path, nil)
        assert {:ok, 3} = D.chunk(d, @owner, up, 0, "abc", r)
        assert {:ok, _} = D.upload(d, @owner, r, "new", "safe")
        assert {:error, :precondition} = D.publish(d, @owner, path, nil, up)
      end

      test "a copy beside a changed original follows it, never replaces and rechecks rights", %{
        drive: d,
        r: r,
        f: f
      } do
        :ok = D.grant(d, @owner, r, "editor", :write)
        {:ok, old} = D.upload(d, @owner, f, "doc.txt", "old")
        t = {:beside, old}
        assert {:error, :conflict} = D.begin_upload(d, @editor, t, 3, :fresh)
        assert {:ok, _} = D.upload_version(d, @owner, old.id, 1, "other")
        assert {:ok, %{id: id}} = D.begin_upload(d, @editor, t, 3, :fresh)
        assert {:error, :conflict} = D.publish(d, @editor, t, 3, id)
        assert {:ok, 3} = D.chunk(d, @editor, id, 0, "new")

        d = %{d | copy_clock: fn -> ~U[2026-03-04 05:06:07Z] end}
        # The original moves and the first free name is taken while staged.
        assert {:ok, _} = D.upload(d, @owner, r, "doc_editor_2026-03-04_05-06-07.txt", "taken")
        move = &D.path(d, @owner, r, &1, {:move, &2})
        assert {:ok, _} = move.(["Ёлка", "doc.txt"], ["moved.txt"])

        assert {:error, :not_found} = D.publish(d, @owner, t, 3, id)
        assert {:error, :conflict} = D.publish(d, @editor, {:new, r, "other.txt"}, 3, id)
        another = {:beside, %{old | name: "a.txt"}}
        assert {:error, :conflict} = D.publish(d, @editor, another, 3, id)
        assert {:ok, %{token: token}} = D.path(d, @owner, r, [], :lock)
        assert {:error, :locked} = D.publish(d, @editor, t, 3, id)
        assert :ok = D.path(d, @owner, r, [], :unlock, %{token: token})
        :ok = D.grant(d, @owner, r, "editor", :read)
        assert {:error, :forbidden} = D.publish(d, @editor, t, 3, id)
        :ok = D.revoke(d, @owner, r, "editor")
        assert {:error, :not_found} = D.publish(d, @editor, t, 3, id)
        :ok = D.grant(d, @owner, r, "editor", :write)
        assert {:ok, _} = move.(["moved.txt"], ["moved.md"])
        assert {:error, :conflict} = D.publish(d, @editor, t, 3, id)
        assert {:ok, _} = move.(["moved.md"], ["moved.txt"])

        assert {:ok, %{id: copy, version: 1, parent_id: ^r, name: actual}} =
                 D.publish(d, @editor, t, 3, id)

        assert actual == "doc_editor_2026-03-04_05-06-07_2.txt"
        assert copy != old.id
        assert {:error, :not_found} = D.publish(d, @editor, t, 3, id)
        assert {:ok, %{bytes: "new"}} = D.download(d, @owner, copy)
        assert {:ok, %{version: 2, bytes: "other"}} = D.download(d, @owner, old.id)
        assert {:ok, _} = D.trash(d, @owner, old.id, 2)
        assert {:error, :not_found} = D.begin_upload(d, @editor, t, 3, :fresh)
      end

      test "a file of another type beside an unchanged original takes its name or a free one", %{
        drive: d,
        r: r
      } do
        d = %{d | copy_clock: fn -> ~U[2026-03-04 05:06:07Z] end}
        :ok = D.grant(d, @owner, r, "editor", :write)
        {:ok, old} = D.upload(d, @owner, r, "Счёт.1.DOC", "old")
        t = {:beside, old, "docx"}

        make = fn who, t ->
          with {:ok, %{id: id}} <- D.begin_upload(d, who, t, 3, :fresh),
               {:ok, 3} <- D.chunk(d, who, id, 0, "new"),
               do: D.publish(d, who, t, 3, id)
        end

        assert {:ok, %{name: "Счёт.1.docx", version: 1, parent_id: ^r, root_id: ^r} = new} =
                 make.(@owner, t)

        assert {:ok, %{bytes: "new"}} = D.download(d, @owner, new.id)
        # Taken, also in other letters: never replaced.
        assert {:ok, %{name: "Счёт.1_editor_2026-03-04_05-06-07.docx"}} = make.(@editor, t)
        assert {:ok, %{name: "Счёт.1_editor_2026-03-04_05-06-07_2.docx"}} = make.(@editor, t)
        assert {:ok, %{version: 1, bytes: "new"}} = D.download(d, @owner, new.id)
        assert {:ok, %{version: 1, bytes: "old"}} = D.download(d, @owner, old.id)

        # The name may be taken, and everything may change, while the file is staged.
        {:ok, %{id: id}} = D.begin_upload(d, @editor, t, 3, :fresh)
        assert {:ok, 3} = D.chunk(d, @editor, id, 0, "new")
        :ok = D.grant(d, @owner, r, "editor", :read)
        assert {:error, :forbidden} = D.publish(d, @editor, t, 3, id)
        :ok = D.revoke(d, @owner, r, "editor")
        assert {:error, :not_found} = D.publish(d, @editor, t, 3, id)
        :ok = D.grant(d, @owner, r, "editor", :write)
        assert {:ok, %{token: token}} = D.path(d, @owner, r, [], :lock)
        assert {:error, :locked} = D.publish(d, @editor, t, 3, id)
        assert :ok = D.path(d, @owner, r, [], :unlock, %{token: token})
        assert {:ok, _} = D.upload_version(d, @owner, old.id, 1, "other")
        assert {:error, :conflict} = D.publish(d, @editor, t, 3, id)
        assert {:error, :conflict} = make.(@owner, t)
        assert {:error, :conflict} = make.(@owner, {:beside, %{old | version: 2}, "DOC"})
        assert {:error, :invalid_input} = make.(@owner, {:beside, %{old | version: 2}, "a/b"})
        assert {:ok, _} = make.(@owner, {:beside, %{old | version: 2}, "docx"})

        # A name that has no room for the longer extension becomes shorter.
        {:ok, long} = D.upload(d, @owner, r, String.duplicate("Ё", 125) <> "a.doc", "old")
        assert {:ok, %{name: name}} = make.(@owner, {:beside, long, "docx"})
        assert byte_size(name) <= 255 and String.ends_with?(name, ".docx")
      end

      test "conflict uses a portable profile name and original compound stem", %{drive: d, r: r} do
        {:ok, principal} = DriveQA.Base.current_principal(d.repo, @owner)
        DriveQA.Base.put(@owner, {:ok, Map.put(principal, :display_name, " Иван / Иванов: ")})
        d = %{d | copy_clock: fn -> ~U[2026-12-23 14:35:07Z] end}
        {:ok, old} = D.upload(d, @owner, r, "Договор.1.DOCX", "old")
        {:ok, _} = D.upload_version(d, @owner, old.id, 1, "external")
        {:ok, %{id: id}} = D.begin_upload(d, @owner, {:beside, old}, 3, :fresh)
        {:ok, 3} = D.chunk(d, @owner, id, 0, "new")

        assert {:ok, %{name: "Договор.1_Иван Иванов_2026-12-23_14-35-07.DOCX"}} =
                 D.publish(d, @owner, {:beside, old}, 3, id)

        assert {:ok, %{bytes: "external"}} = D.download(d, @owner, old.id)
      end

      test "a copy of a long name stays within the limit without splitting characters", %{
        drive: d,
        r: r
      } do
        name = String.duplicate("Ё", 125) <> ".docx"
        assert byte_size(name) == 255
        {:ok, old} = D.upload(d, @owner, r, name, "old")
        {:ok, _} = D.upload_version(d, @owner, old.id, 1, "other")
        {:ok, %{id: id}} = D.begin_upload(d, @owner, {:beside, old}, 3, :fresh)
        {:ok, 3} = D.chunk(d, @owner, id, 0, "new")
        assert {:ok, %{name: copy}} = D.publish(d, @owner, {:beside, old}, 3, id)
        assert byte_size(copy) in 254..255
        assert copy =~ ~r/^Ё+_owner_[0-9-]{10}_[0-9-]{8}[.]docx$/u
      end

      test "revoked root cannot accept further chunks and an ancestor lock fences restore", %{
        drive: d,
        r: r,
        i: i
      } do
        :ok = D.grant(d, @owner, r, "editor", :write)
        {:ok, u} = D.begin_upload(d, @editor, {:version, i, 1}, 1)
        :ok = D.revoke(d, @owner, r, "editor")
        assert {:error, :not_found} = D.chunk(d, @editor, u.id, 0, "x")
        {:ok, _} = D.trash(d, @owner, i, 1)
        {:ok, %{token: token}} = D.path(d, @owner, r, [], :lock)
        assert {:error, :locked} = D.undelete(d, @owner, i)
        assert :ok = D.path(d, @owner, r, [], :unlock, %{token: token})
        assert {:ok, _} = D.undelete(d, @owner, i)
      end

      test "recursive DAV delete requires a lock, protects nested locks and restores the live tree",
           %{drive: d, r: r, f: f, i: i} do
        path = ["Ёлка"]
        {:ok, %{token: child}} = D.path(d, @owner, r, path ++ ["Отчёт.txt"], :lock)
        assert {:error, :locked} = D.trash(d, @owner, f, nil)
        :ok = D.path(d, @owner, r, path ++ ["Отчёт.txt"], :unlock, %{token: child})
        assert {:error, :conflict} = D.path(d, @owner, r, path, :delete)
        {:ok, %{token: lock}} = D.path(d, @owner, r, path, :lock)
        assert :ok = D.path(d, @owner, r, path, :delete, %{token: lock})
        assert {:error, :not_found} = D.stat(d, @owner, i)
        assert {:ok, [%{id: ^f}]} = D.bin(d, @owner)
        assert {:ok, _} = D.undelete(d, @owner, f)
        assert {:ok, %{bytes: "Москва"}} = D.download(d, @owner, i)
      end

      test "bin preserves independent tombstones, inherited rights and case collisions", %{
        drive: d,
        r: r,
        f: f,
        i: i
      } do
        :ok = D.grant(d, @owner, r, "reader", :read)
        :ok = D.grant(d, @owner, r, "editor", :write)
        assert {:error, :forbidden} = D.trash(d, @reader, f, nil)
        assert {:error, :forbidden} = D.trash(d, @editor, r, nil)
        assert {:error, :conflict} = D.trash(d, @owner, i, 2)
        assert {:ok, _} = D.trash(d, @editor, i, 1)
        assert {:ok, _} = D.trash(d, @editor, f, nil)
        assert {:error, _} = D.undelete(d, @editor, i)
        assert {:ok, []} = D.bin(d, @reader)
        assert {:ok, [%{id: ^f}]} = D.bin(d, @editor)
        assert {:ok, []} = D.search(d, @owner, "Москва")
        assert {:ok, other} = D.create_folder(d, @owner, r, "ёлКА")
        assert {:error, :already_exists} = D.undelete(d, @owner, f)
        assert {:ok, _} = D.trash(d, @owner, other.id, nil)
        :ok = D.revoke(d, @owner, r, "editor")
        assert {:error, _} = D.undelete(d, @editor, f)
        assert {:ok, _} = D.undelete(d, @owner, f)
        assert {:error, :not_found} = D.stat(d, @owner, i)
        assert {:ok, _} = D.undelete(d, @owner, i)
        assert {:ok, _} = D.trash(d, @owner, r, nil)
        assert {:error, :not_found} = D.stat(d, @reader, i)
        assert {:ok, _} = D.undelete(d, @owner, r)
        assert {:error, :not_found} = D.stat(d, @reader, i)
        assert {:ok, %{bytes: "Москва"}} = D.download(d, @owner, i)
      end

      test "temporary save needs destination evidence, preserves history and enforces lock ownership",
           %{drive: d, r: r} do
        {:ok, dst} = D.upload(d, @owner, r, "doc", "old")
        {:ok, tmp} = D.upload(d, @owner, r, "tmp", "next")
        action = {:move, ["doc"]}
        assert {:error, _} = D.path(d, @owner, r, ["tmp"], action, %{match: D.etag(tmp)})
        {:ok, %{token: token}} = D.path(d, @owner, r, ["doc"], :lock)
        c = %{destination_token: token, overwrite: true}
        :ok = D.grant(d, @owner, r, "editor", :write)
        assert {:error, :locked} = D.path(d, @editor, r, ["tmp"], action, c)
        assert {:error, _} = D.path(d, @owner, r, ["tmp"], action, %{c | overwrite: false})
        assert {:ok, %{version: 2}} = D.path(d, @owner, r, ["tmp"], action, c)
        assert {:ok, %{bytes: "old"}} = D.download(d, @owner, dst.id, 1)
        assert {:ok, %{bytes: "next"}} = D.download(d, @owner, dst.id)
        assert {:error, :not_found} = D.stat(d, @owner, tmp.id)
        assert :ok = D.path(d, @owner, r, ["doc"], :unlock, %{token: token})
      end

      # Entries that no interface created: folders of older servers hold more than the limit.
      defp fill(d, folder, count) do
        {:ok, p} = DriveQA.Base.current_principal(d.repo, @owner)

        for part <- Enum.chunk_every(1..count, 100) do
          :ok =
            d.store.transaction(d.repo, fn tx ->
              :ok = d.store.lock(tx, p.workspace_id)
              {%{root_id: root}, :owner} = d.store.node(tx, p, folder)

              for n <- part do
                id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
                node = %{id: id, root_id: root, parent_id: folder, name: "fill-#{n}"}
                node = Map.merge(node, %{kind: :folder, version: nil, link: nil})
                :ok = d.store.insert(tx, p, node, nil)
              end

              :ok
            end)
        end

        :ok
      end

      @tag timeout: 240_000
      test "every way to add an entry stops at the limit, new versions never do", %{
        drive: d,
        r: r,
        f: f,
        i: i
      } do
        dir = "Ёлка"
        {:ok, gone} = D.upload(d, @owner, f, "gone", "x")
        {:ok, _} = D.trash(d, @owner, gone.id, 1)
        {:ok, outside} = D.upload(d, @owner, r, "outside", "from outside")
        :ok = fill(d, f, 1998)

        # Started while there was room.
        early = {:new, f, "early"}
        {:ok, %{id: up}} = D.begin_upload(d, @owner, early, 3)
        {:ok, 3} = D.chunk(d, @owner, up, 0, "abc")

        # Two writers and one free place.
        race = [
          Task.async(fn -> D.upload(d, @owner, f, "one", "1") end),
          Task.async(fn -> D.path(d, @owner, r, [dir, "two"], {:put, "2"}) end)
        ]

        assert [{:error, :too_many}, {:ok, _}] = race |> Task.await_many(20_000) |> Enum.sort()

        full = {:error, :too_many}
        assert full == D.publish(d, @owner, early, 3, up)
        assert full == D.begin_upload(d, @owner, {:new, f, "late"}, 3)
        assert full == D.begin_upload(d, @owner, {:dav, r, [dir, "late"], %{}}, nil)
        assert full == D.upload(d, @owner, f, "late", "x")
        assert full == D.create_folder(d, @owner, f, "late")
        assert full == D.path(d, @owner, r, [dir, "late"], :mkdir)
        assert full == D.path(d, @owner, r, [dir, "late"], {:put, "x"})
        assert full == D.path(d, @owner, r, [dir, "late"], :lock)
        assert full == D.path(d, @owner, r, ["outside"], {:move, [dir, "late"]})
        assert full == D.undelete(d, @owner, gone.id)
        assert {:ok, %{parent_id: ^r}} = D.stat(d, @owner, outside.id)
        assert {:ok, []} = D.search(d, @owner, "late")

        # The files that are there stay editable, by each way to write a version.
        assert {:ok, %{version: 2}} = D.upload_version(d, @owner, i, 1, "two")
        file = [dir, "Отчёт.txt"]
        {:ok, n} = D.stat(d, @owner, i)
        tag = &%{match: D.etag(%{n | version: &1})}
        assert {:ok, %{version: 3}} = D.path(d, @owner, r, file, {:put, "three"}, tag.(2))
        {:ok, %{id: next}} = D.begin_upload(d, @owner, {:version, i, 3}, 4)
        {:ok, 4} = D.chunk(d, @owner, next, 0, "four")
        assert {:ok, %{version: 4}} = D.publish(d, @owner, {:version, i, 3}, 4, next)
        assert {:ok, %{version: 5}} = D.restore(d, @owner, i, 1, 4)
        over = %{overwrite: true, destination_match: tag.(5).match}
        assert {:ok, %{version: 6}} = D.path(d, @owner, r, ["outside"], {:move, file}, over)
        assert {:ok, %{bytes: "from outside"}} = D.download(d, @owner, i)

        # A new name in the same folder is no new entry. A move out makes room.
        assert {:ok, _} = D.path(d, @owner, r, file, {:move, [dir, "renamed"]})
        assert {:ok, _} = D.path(d, @owner, r, [dir, "renamed"], {:move, ["renamed"]})
        assert {:ok, %{version: 1}} = D.publish(d, @owner, early, 3, up)
        assert full == D.undelete(d, @owner, gone.id)
        assert {:ok, _} = D.path(d, @owner, r, [dir, "early"], {:move, ["early"]})
        assert {:ok, _} = D.undelete(d, @owner, gone.id)
        assert full == D.upload(d, @owner, f, "late", "x")
      end

      @tag timeout: 240_000
      test "a folder over the limit opens completely, and its files can be moved out", %{
        drive: d,
        r: r,
        f: f,
        i: i
      } do
        :ok = fill(d, f, 2002)
        assert {:ok, [%{id: ^f} | all]} = D.path(d, @owner, r, ["Ёлка"], :children)
        ids = Enum.map(all, & &1.id)
        assert length(all) == 2003
        assert ids == Enum.sort(ids) and ids == Enum.uniq(ids) and i in ids

        paged =
          Stream.unfold(nil, fn cursor ->
            {:ok, page} = D.list(d, @owner, f, cursor)
            if page != [], do: {Enum.map(page, & &1.id), List.last(page).id}
          end)

        assert Enum.concat(paged) == ids

        move = &D.path(d, @owner, r, ["Ёлка", &1], {:move, [&1]})
        for n <- 1..3, do: assert({:ok, _} = move.("fill-#{n}"))
        assert {:error, :too_many} = D.create_folder(d, @owner, f, "late")
        assert {:ok, _} = move.("fill-4")
        assert {:ok, _} = D.create_folder(d, @owner, f, "late")
        assert {:error, :too_many} = D.create_folder(d, @owner, f, "later")
      end

      @tag timeout: 240_000
      test "a copy of a conflict leaves a full folder for the nearest one above with room", %{
        drive: d,
        r: r,
        f: f
      } do
        {:ok, deep} = D.create_folder(d, @owner, f, "deep")
        {:ok, old} = D.upload(d, @owner, deep.id, "doc.txt", "old")
        {:ok, _} = D.upload_version(d, @owner, old.id, 1, "other")
        t = {:beside, old}

        stage = fn ->
          {:ok, %{id: id}} = D.begin_upload(d, @owner, t, 3, :fresh)
          {:ok, 3} = D.chunk(d, @owner, id, 0, "new")
          id
        end

        # The folders fill up after the upload began.
        [first, second, third] = for _ <- 1..3, do: stage.()
        {:ok, now} = D.stat(d, @owner, old.id)
        format = {:beside, now, "md"}
        {:ok, %{id: other}} = D.begin_upload(d, @owner, format, 3, :fresh)
        {:ok, 3} = D.chunk(d, @owner, other, 0, "new")
        :ok = fill(d, deep.id, 1999)
        # A file of a new format is made to be found there, so it goes nowhere else.
        assert {:error, :too_many} = D.publish(d, @owner, format, 3, other)
        assert {:error, :too_many} = D.begin_upload(d, @owner, format, 3, :fresh)
        assert {:ok, %{parent_id: ^f, version: 1}} = D.publish(d, @owner, t, 3, first)
        :ok = fill(d, f, 1997)
        assert {:ok, %{parent_id: ^r, id: copy}} = D.publish(d, @owner, t, 3, second)
        assert {:ok, %{bytes: "new"}} = D.download(d, @owner, copy)

        # No room up to the top: refused, and the blocks wait for the next attempt.
        :ok = fill(d, r, 1998)
        assert {:error, :too_many} = D.publish(d, @owner, t, 3, third)
        assert {:error, :too_many} = D.begin_upload(d, @owner, t, 3, :fresh)
        {:ok, _} = D.trash(d, @owner, copy, 1)
        assert {:ok, %{parent_id: ^r}} = D.publish(d, @owner, t, 3, third)
        assert {:ok, %{version: 2, bytes: "other"}} = D.download(d, @owner, old.id)
      end

      test "without space new data is refused, the rest works and a transfer can go on", %{
        drive: d,
        r: r,
        f: f,
        i: i
      } do
        free = :atomics.new(1, [])
        :atomics.put(free, 1, 10)
        d = %{d | space: fn bytes -> :atomics.get(free, 1) >= bytes end}
        full = {:error, :no_space}
        t = {:new, f, "new"}
        assert full == D.begin_upload(d, @owner, t, 11)
        assert {:ok, %{id: id}} = D.begin_upload(d, @owner, t, 3)
        :atomics.put(free, 1, -1)
        assert full == D.chunk(d, @owner, id, 0, "abc")
        assert full == D.begin_upload(d, @owner, t, 3)
        assert full == D.begin_upload(d, @owner, {:dav, r, ["new"], %{}}, nil)
        assert full == D.upload(d, @owner, f, "x", "")
        assert full == D.create_folder(d, @owner, nil, "x")
        assert full == D.path(d, @owner, r, ["x"], :mkdir)
        assert full == D.path(d, @owner, r, ["x"], :lock)
        assert full == D.path(d, @owner, r, ["x"], {:put, "x"})
        assert full == D.upload_version(d, @owner, i, 1, "x")
        {:ok, n} = D.stat(d, @owner, i)
        file = ["Ёлка", "Отчёт.txt"]
        assert full == D.path(d, @owner, r, file, {:put, "x"}, %{match: D.etag(n)})

        # Whoever may not write learns nothing about the disk.
        assert {:error, :not_found} = D.upload(d, @editor, f, "x", "")
        assert {:ok, %{version: 1, bytes: "Москва"}} = D.download(d, @owner, i)
        assert {:ok, _} = D.path(d, @owner, r, file, {:move, ["moved"]})
        assert {:ok, _} = D.trash(d, @owner, i, 1)
        assert {:ok, _} = D.undelete(d, @owner, i)

        # What was stored before may still be published: it needs no more room.
        :atomics.put(free, 1, 3)
        assert {:ok, 3} = D.chunk(d, @owner, id, 0, "abc")
        :atomics.put(free, 1, -1)
        assert {:ok, %{version: 1}} = D.publish(d, @owner, t, 3, id)
      end

      test "an unfinished transfer can be dropped only by the one who began it", %{
        drive: d,
        r: r
      } do
        :ok = D.grant(d, @owner, r, "editor", :write)
        t = {:dav, r, ["new"], %{}}
        {:ok, %{id: id}} = D.begin_upload(d, @owner, t, 3)
        {:ok, 3} = D.chunk(d, @owner, id, 0, "abc", r)
        assert {:error, :not_found} = D.abandon(d, @editor, t, 3, id)
        assert :ok = D.abandon(d, @owner, t, 3, id)
        assert {:error, :not_found} = D.publish(d, @owner, t, 3, id)
        assert {:error, :not_found} = D.abandon(d, @owner, t, 3, id)
      end
    end
  end
end
