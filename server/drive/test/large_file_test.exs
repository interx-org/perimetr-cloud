defmodule PerimetrDrive.LargeFileTest do
  use ExUnit.Case
  alias PerimetrDrive, as: D

  test "DAV staging, range reads and version restore beyond 32-bit offsets" do
    repo = DriveQA.Memory.start()
    DriveQA.Base.start(repo, "space")
    d = %{D.new(repo, DriveQA.Base) | store: DriveQA.Memory}
    {:ok, root} = D.create_folder(d, "qa-one", nil, "root")
    {:ok, p} = DriveQA.Base.current_principal(repo, "qa-one")
    DriveQA.Base.put("device", {:ok, Map.put(p, :dav_root, root.id)})
    path = {:dav, root.id, ["large"], %{none: "*"}}
    size = 4_294_967_299
    assert {:error, :too_large} = D.begin_upload(d, "device", path, D.max_size() + 1)
    assert {:ok, %{id: id}} = D.begin_upload(d, "device", path, size)
    assert {:error, :unauthorized} = D.chunk(d, "device", id, 0, "a")

    # Share one reference-counted binary in the test store. Every chunk still
    # goes through offset validation, authentication and the digest chain.
    block = :binary.copy("x", D.block_size())

    pos =
      Enum.reduce(1..4096, 0, fn _, offset ->
        {:ok, next} = D.chunk(d, "device", id, offset, block, root.id)
        next
      end)

    assert pos == 4_294_967_296
    assert {:ok, ^size} = D.chunk(d, "device", id, pos, "end", root.id)
    assert {:ok, %{id: file}} = D.publish(d, "device", path, size, id)
    assert {:ok, [%{size: ^size}]} = D.path(d, "device", root.id, ["large"], :properties)
    assert {:ok, "end"} = D.read_chunk(d, "device", file, 1, pos, 3, root.id)
    assert {:ok, _} = D.upload_version(d, "qa-one", file, 1, "small")
    assert {:ok, _} = D.restore(d, "qa-one", file, 1, 2)
    assert {:ok, "nd"} = D.read_chunk(d, "device", file, 3, pos + 1, 2, root.id)
    DriveQA.Base.put("device", {:error, :denied})
    assert {:error, :unauthorized} = D.read_chunk(d, "device", file, 3, pos, 3, root.id)
  end
end
