defmodule PerimetrDrive.PathTest do
  use ExUnit.Case
  alias PerimetrDrive, as: D

  setup do
    repo = DriveQA.Memory.start()
    DriveQA.Base.start(repo, "space")
    d = %{D.new(repo, DriveQA.Base) | store: DriveQA.Memory}
    {:ok, root} = D.create_folder(d, "qa-one", nil, "Работа")
    %{d: d, root: root.id}
  end

  test "atomic conditional writes, NFC lookup, browser conflicts and invisible tombstones", %{
    d: d,
    root: r
  } do
    path = ["Кафе", "е\u0308.txt"]
    assert {:ok, _} = D.path(d, "qa-one", r, ["Кафе"], :mkdir)

    assert {:ok, %{version: 1, name: "ё.txt"} = file} =
             D.path(d, "qa-one", r, path, {:put, "one"}, %{none: "*"})

    assert {:ok, ^file} = D.stat(d, "qa-one", file.id)
    assert {:error, :precondition} = D.path(d, "qa-one", r, path, {:put, "lost"}, %{none: "*"})

    assert {:ok, %{version: 2}} =
             D.path(d, "qa-one", r, path, {:put, "two"}, %{match: D.etag(file)})

    assert {:error, :precondition} = D.path(d, "qa-one", r, path, :delete, %{match: D.etag(file)})
    assert {:error, :conflict} = D.upload_version(d, "qa-one", file.id, 1, "stale")
    assert {:error, :conflict} = D.path(d, "qa-one", r, ["Кафе"], :delete)
    assert {:ok, moved} = D.path(d, "qa-one", r, ["кафе", "Ё.txt"], {:move, ["готово"]})
    assert moved.id == file.id
    assert {:ok, %{bytes: "one"}} = D.download(d, "qa-one", file.id, 1)
    assert :ok = D.path(d, "qa-one", r, ["готово"], :delete, %{match: D.etag(moved)})
    assert {:error, :not_found} = D.stat(d, "qa-one", file.id)
    assert {:ok, []} = D.search(d, "qa-one", "two")
    assert {:ok, _} = D.upload(d, "qa-one", r, "готово", "new")
    assert Agent.get(d.repo, & &1.data[{"space", file.id, 1}]) == "one"
    assert Agent.get(d.repo, & &1.data[{"space", file.id, 2}]) == "two"
  end

  test "file delete requires the exact current tag unless locked by the caller", %{d: d, root: r} do
    {:ok, first} = D.upload(d, "qa-one", r, "a", "old")
    {:ok, current} = D.upload_version(d, "qa-one", first.id, 1, "new")

    for c <- [%{}, %{match: "*"}, %{match: D.etag(first)}, %{none: D.etag(first)}] do
      assert {:error, :precondition} = D.path(d, "qa-one", r, ["a"], :delete, c)
    end

    assert {:ok, %{bytes: "new"}} = D.path(d, "qa-one", r, ["a"], :get)
    :ok = D.grant(d, "qa-one", r, "reader", :read)
    match = %{match: D.etag(current)}
    assert {:error, :forbidden} = D.path(d, "qa-two", r, ["a"], :delete, match)
    assert {:ok, %{token: t}} = D.path(d, "qa-one", r, ["a"], :lock)
    assert {:error, :locked} = D.path(d, "qa-one", r, ["a"], :delete)
    assert {:error, :locked} = D.path(d, "qa-one", r, ["a"], :delete, match)

    assert {:error, :precondition} =
             D.path(d, "qa-one", r, ["a"], :delete, %{token: t, match: D.etag(first)})

    assert :ok = D.path(d, "qa-one", r, ["a"], :delete, %{token: t})
    assert {:error, :not_found} = D.path(d, "qa-one", r, ["a"], :delete)
  end

  test "exclusive lock binds token to actor and fences browser writes and restore", %{
    d: d,
    root: r
  } do
    :ok = D.grant(d, "qa-one", r, "editor", :write)
    {:ok, f} = D.upload(d, "qa-one", r, "a", "original")
    assert {:ok, %{token: t}} = D.path(d, "qa-three", r, ["a"], :lock)
    assert {:error, :locked} = D.restore(d, "qa-one", f.id, 1, 1)
    assert {:error, :locked} = D.upload_version(d, "qa-three", f.id, 1, "bad")
    assert {:error, :locked} = D.path(d, "qa-one", r, ["a"], {:put, "bad"}, %{token: t})
    assert {:error, :locked} = D.path(d, "qa-one", r, ["a"], :delete, %{token: t})
    assert {:ok, %{token: ^t}} = D.path(d, "qa-three", r, ["a"], :refresh, %{token: t})
    assert {:ok, %{version: 2}} = D.path(d, "qa-three", r, ["a"], {:put, "new"}, %{token: t})
    assert :ok = D.path(d, "qa-three", r, ["a"], :unlock, %{token: t})
    assert {:error, :precondition} = D.path(d, "qa-three", r, ["a"], :delete, %{token: t})
    assert {:error, :precondition} = D.path(d, "qa-three", r, ["a"], {:put, "blind"})
    :ok = D.revoke(d, "qa-one", r, "editor")
    assert {:error, :not_found} = D.path(d, "qa-three", r, ["a"], :get)
    assert {:ok, %{bytes: "new"}} = D.path(d, "qa-one", r, ["a"], :get)
  end

  test "root boundary, permissions, unsafe names, overwrite and cycles", %{d: d, root: r} do
    :ok = D.grant(d, "qa-one", r, "reader", :read)

    for name <- ["../x", "..", <<255>>, "x\u0000", "x\u202E", "a/b"] do
      assert {:error, :invalid_name} = D.path(d, "qa-one", r, [name], :mkdir)
    end

    assert {:error, :forbidden} = D.path(d, "qa-two", r, ["x"], :mkdir)
    assert {:error, :not_found} = D.path(d, "qa-away", r, [], :stat)
    assert {:ok, _} = D.path(d, "qa-one", r, ["a"], :mkdir)
    assert {:ok, _} = D.path(d, "qa-one", r, ["b"], :mkdir)
    assert {:error, :already_exists} = D.path(d, "qa-one", r, ["a"], {:move, ["b"]})
    assert {:error, :conflict} = D.path(d, "qa-one", r, ["a"], {:move, ["a", "b"]})
    assert {:error, :forbidden} = D.path(d, "qa-one", r, [], :delete)
  end

  test "device principals cannot enter unscoped APIs or a second root", %{d: d, root: r} do
    {:ok, other} = D.create_folder(d, "qa-one", nil, "other")

    DriveQA.Base.put(
      "device",
      {:ok,
       %{
         account_id: "owner",
         workspace_id: "space",
         active: true,
         member: true,
         external: false,
         dav_root: r
       }}
    )

    assert {:error, :unauthorized} = D.list(d, "device")
    assert {:error, :unauthorized} = D.stat(d, "device", r)
    assert {:error, :unauthorized} = D.grant(d, "device", r, "reader", :write)
    assert {:error, :unauthorized} = D.path(d, "device", other.id, [], :stat)
    assert {:ok, %{id: ^r}} = D.path(d, "device", r, [], :stat)
  end

  test "collection lock fences all channels, is discoverable and blocks moving ancestors", %{
    d: d,
    root: r
  } do
    {:ok, f} = D.create_folder(d, "qa-one", r, "sub")
    {:ok, child} = D.create_folder(d, "qa-one", f.id, "child")
    {:ok, %{token: t}} = D.path(d, "qa-one", r, ["sub", "child"], :lock)
    assert {:error, :locked} = D.path(d, "qa-one", r, ["sub"], {:move, ["elsewhere"]})
    assert {:error, :locked} = D.path(d, "qa-one", r, [], :lock)
    assert {:error, :locked} = D.upload(d, "qa-one", child.id, "x", "")
    assert {:error, :locked} = D.create_folder(d, "qa-one", child.id, "blocked")
    assert {:ok, _} = D.path(d, "qa-one", r, ["sub", "child", "x"], {:put, "x"}, %{token: t})

    assert {:ok, [%{locked: true}, %{locked: true, size: 1}]} =
             D.path(d, "qa-one", r, ["sub", "child"], :children)

    assert :ok = D.path(d, "qa-one", r, ["sub", "child", "x"], :delete, %{token: t})
    assert :ok = D.path(d, "qa-one", r, ["sub", "child"], :unlock, %{token: t})
    assert {:ok, [%{locked: false}]} = D.path(d, "qa-one", r, ["sub", "child"], :properties)
    assert :ok = D.path(d, "qa-one", r, ["sub", "child"], :delete)
  end

  test "missing parents, malformed conditions and stale tokens fail before mutation", %{
    d: d,
    root: r
  } do
    assert {:error, :missing_parent} = D.path(d, "qa-one", r, ["x", "y"], :mkdir)
    assert {:error, :invalid_input} = D.path(d, "qa-one", r, ["x"], :mkdir, %{none: 12})

    assert {:error, :invalid_input} =
             D.path(d, "qa-one", r, ["x"], :mkdir, %{match: "*", none: "*"})

    assert {:error, :precondition} =
             D.path(d, "qa-one", r, ["x"], {:put, "old"}, %{
               token: "opaquelocktoken:" <> String.duplicate("b", 48)
             })

    assert {:ok, %{created: true, token: t}} = D.path(d, "qa-one", r, ["x"], :lock)
    assert {:ok, %{version: 2}} = D.path(d, "qa-one", r, ["x"], {:put, <<0, 255>>}, %{token: t})
    assert {:ok, %{bytes: <<0, 255>>}} = D.path(d, "qa-one", r, ["x"], :get)
  end

  test "a large folder is listed whole and takes no entry beyond the limit", %{d: d, root: r} do
    put = fn n -> {:ok, _} = D.upload(d, "qa-one", r, "f#{n}", "") end
    Enum.each(1..1201, put)
    assert {:ok, [_ | children]} = D.path(d, "qa-one", r, [], :children)
    assert children |> Enum.map(& &1.id) |> Enum.uniq() |> length() == 1201
    Enum.each(1202..2000, put)
    assert {:ok, list} = D.path(d, "qa-one", r, [], :children)
    assert length(list) == 2001
    assert {:error, :too_many} = D.upload(d, "qa-one", r, "f2001", "")
    assert {:ok, ^list} = D.path(d, "qa-one", r, [], :children)
  end

  test "a published file can keep the date it had elsewhere", %{d: d, root: r} do
    send_file = fn bytes, c, date ->
      target = {:dav, r, ["old.txt"], c}
      size = byte_size(bytes)
      {:ok, %{id: id}} = D.begin_upload(d, "qa-one", target, size)
      {:ok, ^size} = D.chunk(d, "qa-one", id, 0, bytes, r)
      D.publish(d, "qa-one", target, size, id, date)
    end

    date = fn ->
      {:ok, [n]} = D.path(d, "qa-one", r, ["old.txt"], :properties)
      n.modified
    end

    assert {:ok, first} = send_file.("one", %{none: "*"}, 1_500_000_000)
    assert date.() == 1_500_000_000
    assert {:ok, %{version: 2}} = send_file.("two", %{match: D.etag(first)}, 1_600_000_000)
    assert date.() == 1_600_000_000
    {:ok, [n]} = D.path(d, "qa-one", r, ["old.txt"], :properties)

    for bad <- [-1, 253_402_300_800, "1", 1.5] do
      assert {:error, :invalid_input} = send_file.("bad", %{match: D.etag(n)}, bad)
    end

    assert {:ok, %{bytes: "two"}} = D.path(d, "qa-one", r, ["old.txt"], :get)
  end
end
