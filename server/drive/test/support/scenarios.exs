defmodule DriveQA.Scenarios do
  use ExUnit.CaseTemplate

  using do
    quote do
      alias PerimetrDrive, as: D
      alias DriveQA.Base, as: Identity
      @owner "qa-one"
      @reader "qa-two"
      @editor "qa-three"
      @link %{type: "task", id: "qa_17"}

      setup do
        d = build_drive()
        {:ok, root} = D.create_folder(d, @owner, nil, "QA", @link)
        {:ok, folder} = D.create_folder(d, @owner, root.id, "Ёлка", @link)
        {:ok, file} = D.upload(d, @owner, folder.id, "Отчёт.txt", "Москва")
        %{drive: d, r: root.id, f: folder.id, i: file.id}
      end

      test "linked tree and case insensitive literal search of current names and short text", %{
        drive: d,
        r: r,
        f: f,
        i: i
      } do
        assert {:ok,
                [%{id: ^r, root_id: ^r, parent_id: nil, kind: :folder, version: nil, link: @link}]} =
                 D.list(d, @owner)

        assert {:ok, [%{id: ^f, root_id: ^r, parent_id: ^r}]} = D.list(d, @owner, r)
        assert {:ok, [node]} = D.list(d, @owner, f)

        assert node == %{
                 id: i,
                 root_id: r,
                 parent_id: f,
                 kind: :file,
                 version: 1,
                 link: nil,
                 name: "Отчёт.txt"
               }

        assert {:ok, linked} = D.linked_folders(d, @owner, @link)
        assert Enum.sort(Enum.map(linked, & &1.id)) == Enum.sort([r, f])
        assert {:ok, [%{id: ^f}]} = D.search(d, @owner, "ёлК")
        assert {:ok, [^node]} = D.search(d, @owner, "ОТЧЁТ")
        assert {:ok, [^node]} = D.search(d, @owner, "МОск")

        for q <- ["%", "_", "' OR true --"] do
          assert {:ok, []} = D.search(d, @owner, q)
        end

        assert {:ok, %{version: 2}} = D.upload_version(d, @owner, i, 1, <<0, 255>>)
        assert {:ok, []} = D.search(d, @owner, "Москва")
        assert {:ok, %{bytes: <<0, 255>>, version: 2}} = D.download(d, @owner, i)
      end

      test "server identity, workspace isolation and revocation cover every read and mutation", %{
        drive: d,
        r: r,
        f: f,
        i: i
      } do
        denied = fn token ->
          assert {:ok, []} = D.list(d, token)
          assert {:ok, []} = D.search(d, token, "Отчёт")
          assert {:ok, []} = D.linked_folders(d, token, @link)
          assert {:error, :not_found} = D.list(d, token, f)
          assert {:error, :not_found} = D.download(d, token, i)
          assert {:error, :not_found} = D.download(d, token, i, 1)
          assert {:error, :not_found} = D.versions(d, token, i)
          assert {:error, :not_found} = D.upload(d, token, f, "no", "x")
          assert {:error, :not_found} = D.create_folder(d, token, f, "no")
          assert {:error, :not_found} = D.upload_version(d, token, i, 1, "x")
          assert {:error, :not_found} = D.restore(d, token, i, 1, 1)
          assert {:error, :not_found} = D.grant(d, token, r, "editor", :write)
          assert {:error, :not_found} = D.revoke(d, token, r, "editor")
        end

        denied.(@reader)
        denied.("qa-away")
        assert :ok = D.grant(d, @owner, r, "reader", :write)
        assert {:ok, [%{id: ^i}]} = D.list(d, @reader, f)
        assert {:ok, [%{id: ^i}]} = D.search(d, @reader, "Москва")
        assert {:ok, %{bytes: "Москва"}} = D.download(d, @reader, i, 1)
        assert {:error, :forbidden} = D.grant(d, @reader, r, "editor", :read)
        assert {:error, :forbidden} = D.revoke(d, @reader, r, "reader")
        assert :ok = D.grant(d, @owner, r, "reader", :read)
        assert {:error, :forbidden} = D.upload_version(d, @reader, i, 1, "x")
        assert {:error, :forbidden} = D.restore(d, @reader, i, 1, 1)
        assert {:error, :forbidden} = D.create_folder(d, @reader, f, "x")
        assert {:error, :forbidden} = D.upload(d, @reader, f, "x", "x")
        assert :ok = D.revoke(d, @owner, r, "reader")
        assert {:ok, _} = D.upload_version(d, @owner, i, 1, "private")
        denied.(@reader)
        assert {:error, :not_found} = D.download(d, @reader, i, 2)
      end

      test "active users only, root grants only, no owner delegation", %{
        drive: d,
        r: r,
        f: f,
        i: i
      } do
        assert {:error, :invalid_account} = D.grant(d, @owner, r, "inactive", :write)
        assert {:error, :invalid_account} = D.grant(d, @owner, r, "owner", :write)
        assert {:error, :invalid_input} = D.grant(d, @owner, r, "reader", :owner)
        assert {:error, :forbidden} = D.grant(d, @owner, f, "reader", :read)
        assert :ok = D.grant(d, @owner, r, "editor", :write)
        assert {:ok, %{id: new}} = D.create_folder(d, @editor, f, "new")
        assert {:ok, _} = D.upload(d, @editor, new, "foo", "bar")
        assert {:ok, _} = D.upload_version(d, @editor, i, 1, "edit")
        assert {:ok, _} = D.restore(d, @editor, i, 1, 2)
        {:ok, actor} = Identity.current_principal(d.repo, @editor)
        Identity.put(@editor, {:ok, %{actor | active: false}})
        assert {:error, :unauthorized} = D.download(d, @editor, i)
        assert :ok = D.revoke(d, @owner, r, "editor")
        Identity.put(@editor, {:ok, actor})
        assert {:error, :not_found} = D.list(d, @editor, new)
      end

      test "fail closed on every call, even after a successful lookup", %{
        drive: d,
        r: r,
        f: f,
        i: i
      } do
        for bad <- [
              nil,
              {:ok, %{role: :admin}},
              {:ok, %{account_id: "", workspace_id: "x", active: true, member: true}},
              {:error, :down}
            ] do
          Identity.put(@owner, bad)

          for result <- [
                D.create_folder(d, @owner, nil, "bad"),
                D.upload(d, @owner, f, "bad", ""),
                D.list(d, @owner),
                D.linked_folders(d, @owner, @link),
                D.download(d, @owner, i),
                D.versions(d, @owner, i),
                D.restore(d, @owner, i, 1, 1),
                D.upload_version(d, @owner, i, 1, ""),
                D.search(d, @owner, "a"),
                D.grant(d, @owner, r, "reader", :read),
                D.revoke(d, @owner, r, "reader")
              ] do
            assert {:error, :unauthorized} = result
          end
        end

        for failure <- [
              fn -> raise "sensitive" end,
              fn -> exit(:timeout) end,
              fn -> throw(:oops) end
            ] do
          Identity.put(@owner, failure)
          assert {:error, :unavailable} = D.download(d, @owner, i)
        end
      end

      test "re-check session after waiting for writer lock", %{drive: d, i: i} do
        ok = Identity.current_principal(d.repo, @owner)

        Identity.put(@owner, fn ->
          Identity.put(@owner, {:error, :denied})
          ok
        end)

        assert {:error, :unauthorized} = D.upload_version(d, @owner, i, 1, "bad")
        Identity.put(@owner, ok)
        assert {:ok, %{version: 1}} = D.download(d, @owner, i)
      end

      test "a live session cannot switch to another authorized writer while waiting", %{
        drive: d,
        r: r,
        i: i
      } do
        :ok = D.grant(d, @owner, r, "editor", :write)
        original = Identity.current_principal(d.repo, @owner)
        editor = Identity.current_principal(d.repo, @editor)

        Identity.put(@owner, fn ->
          Identity.put(@owner, editor)
          original
        end)

        assert {:error, :unauthorized} = D.upload_version(d, @owner, i, 1, "switched")
        assert {:ok, [%{version: 1}]} = D.versions(d, @editor, i)
      end

      test "read-only grant includes old bytes and history, then closes on membership loss", %{
        drive: d,
        r: r,
        i: i
      } do
        {:ok, _} = D.upload_version(d, @owner, i, 1, "later")
        :ok = D.grant(d, @owner, r, "reader", :read)
        assert {:ok, [%{version: 1}, %{version: 2}]} = D.versions(d, @reader, i)
        assert {:ok, %{bytes: "Москва"}} = D.download(d, @reader, i, 1)
        {:ok, actor} = Identity.current_principal(d.repo, @reader)
        Identity.put(@reader, {:ok, %{actor | member: false}})
        assert {:error, :unauthorized} = D.download(d, @reader, i, 1)
        assert {:error, :unauthorized} = D.search(d, @reader, "later")
      end

      test "immutable versions, compare and swap, restore appends", %{drive: d, i: i} do
        assert {:ok, %{version: 2}} = D.upload_version(d, @owner, i, 1, "v2")
        assert {:error, :conflict} = D.upload_version(d, @owner, i, 1, "wrong")
        assert {:error, :conflict} = D.restore(d, @owner, i, 1, 1)
        assert {:error, :not_found} = D.restore(d, @owner, i, 4, 2)
        assert {:ok, %{version: 3}} = D.restore(d, @owner, i, 1, 2)
        assert {:ok, %{bytes: "Москва", version: 3}} = D.download(d, @owner, i)
        assert {:ok, %{bytes: "v2", version: 2}} = D.download(d, @owner, i, 2)

        assert {:ok, [%{version: 1, size: 12}, %{version: 2, size: 2}, %{version: 3, size: 12}]} =
                 D.versions(d, @owner, i)

        assert {:ok, [%{version: 3}]} = D.versions(d, @owner, i, 2)
      end

      test "racing writers share a lock for restore and upload and sibling creation", %{
        drive: d,
        i: i,
        f: f
      } do
        race = fn a, b ->
          tasks = [Task.async(a), Task.async(b)]
          Task.await_many(tasks, 10000) |> Enum.sort()
        end

        assert [{:error, :conflict}, {:ok, %{version: 2}}] =
                 race.(fn -> D.restore(d, @owner, i, 1, 1) end, fn ->
                   D.upload_version(d, @owner, i, 1, "v2")
                 end)

        assert [{:error, :already_exists}, {:ok, _}] =
                 race.(fn -> D.upload(d, @owner, f, "X", "") end, fn ->
                   D.create_folder(d, @owner, f, "x")
                 end)
      end

      test "safe single components, normalized collisions, hard byte bound", %{
        drive: d,
        r: r,
        f: f,
        i: i
      } do
        for name <- [
              nil,
              "",
              ".",
              "..",
              " x",
              "x ",
              "x.",
              "a/b",
              "a\\b",
              "C:evil",
              "a\0b",
              "a\nb",
              "CON.txt",
              "CONIN$",
              "conout$.txt",
              "CLOCK$",
              "private\uE000",
              "noncharacter\uFFFF",
              "Lpt1",
              "bad\u202Etxt",
              "x\u200By",
              <<255>>,
              String.duplicate("ы", 128)
            ] do
          assert {:error, :invalid_name} = D.upload(d, @owner, f, name, "x")
          assert {:error, :invalid_name} = D.create_folder(d, @owner, nil, name)
        end

        assert {:error, :already_exists} = D.create_folder(d, @owner, r, "Е\u0308ЛКА")
        assert {:error, :already_exists} = D.upload(d, @owner, f, "ОТЧЁТ.txt", "changed")
        assert {:error, :already_exists} = D.create_folder(d, @owner, nil, "qa")
        bytes = :binary.copy(<<255>>, 1_048_576)
        assert {:ok, %{id: id}} = D.upload(d, @owner, f, "📎.bin", bytes)
        assert {:ok, %{bytes: ^bytes}} = D.download(d, @owner, id)
        assert {:error, :too_large} = D.upload(d, @owner, f, "big", bytes <> "x")
        assert {:error, :too_large} = D.upload_version(d, @owner, i, 1, bytes <> "x")
        assert {:ok, %{version: 1}} = D.download(d, @owner, i)
      end

      test "reject malformed inputs and wrong node kinds", %{drive: d, r: r, i: i} do
        assert {:error, :invalid_input} =
                 D.create_folder(d, @owner, nil, "test", %{type: "x", id: "../", owner: true})

        assert {:error, :invalid_input} = D.linked_folders(d, @owner, nil)
        assert {:error, :invalid_input} = D.upload(d, @owner, r, "f", %{path: "/tmp"})
        assert {:error, :invalid_input} = D.upload_version(d, @owner, i, 1.0, "x")
        assert {:error, :invalid_input} = D.download(d, @owner, i, 0)
        assert {:error, :invalid_input} = D.list(d, @owner, "' OR TRUE --")
        assert {:error, :not_found} = D.upload(d, @owner, i, "nested", "")
        assert {:error, :not_found} = D.versions(d, @owner, r)

        for q <- ["", " ", "abc\0", <<255>>, nil] do
          assert {:error, :invalid_input} = D.search(d, @owner, q)
        end
      end

      test "creating a root cannot probe another owner's private names", %{drive: d} do
        assert {:ok, _} = D.create_folder(d, @editor, nil, "QA")
        assert {:ok, [_]} = D.list(d, @editor)
        assert {:ok, [_]} = D.list(d, @owner)
      end

      test "only complete small UTF-8 bodies are searchable, with no hidden old content", %{
        drive: d,
        i: i
      } do
        small = "ёж" <> :binary.copy("x", 4092)
        assert {:ok, _} = D.upload_version(d, @owner, i, 1, small)
        assert {:ok, [%{id: ^i}]} = D.search(d, @owner, "ЁЖ")

        for {bytes, head} <- [{small <> "x", 2}, {"ёж" <> <<0>>, 3}, {"ёж" <> <<255>>, 4}] do
          assert {:ok, _} = D.upload_version(d, @owner, i, head, bytes)
          assert {:ok, []} = D.search(d, @owner, "ЁЖ")
        end

        assert {:ok, _} = D.restore(d, @owner, i, 2, 5)
        assert {:ok, [%{id: ^i}]} = D.search(d, @owner, "ЁЖ")
      end

      test "bounded pages use keyset cursors", %{drive: d, f: f} do
        for n <- 1..51 do
          assert {:ok, _} = D.create_folder(d, @owner, f, "page-#{n}")
        end

        {:ok, page} = D.search(d, @owner, "page-")
        assert length(page) == 50
        ids = Enum.map(page, & &1.id)
        assert ids == Enum.sort(ids)
        assert {:ok, [%{id: last}]} = D.search(d, @owner, "page-", List.last(ids))
        assert last > List.last(ids)
      end
    end
  end
end
