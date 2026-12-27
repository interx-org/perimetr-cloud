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
    end
  end
end
