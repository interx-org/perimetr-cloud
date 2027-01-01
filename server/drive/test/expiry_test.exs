defmodule PerimetrDrive.ExpiryTest do
  use ExUnit.Case
  alias PerimetrDrive, as: D

  test "expired upload cannot receive or publish and cleanup never removes a sealed blob" do
    repo = DriveQA.Memory.start()
    DriveQA.Base.start(repo, "space")
    d = %{D.new(repo, DriveQA.Base) | store: DriveQA.Memory}
    s = "qa-one"
    {:ok, root} = D.create_folder(d, s, nil, "folder")
    t = {:new, root.id, "a"}
    {:ok, %{id: id}} = D.begin_upload(d, s, t, 1)
    {:ok, 1} = D.chunk(d, s, id, 0, "x")
    DriveQA.Memory.expire(repo, id)
    assert {:error, :not_found} = D.publish(d, s, t, 1, id)
    assert {:error, :not_found} = D.chunk(d, s, id, 1, "y")
    assert {:ok, %{id: fresh, offset: 0}} = D.begin_upload(d, s, t, 1)
    refute fresh == id
    assert Agent.get(repo, &map_size(&1.chunks)) == 0
    {:ok, 1} = D.chunk(d, s, fresh, 0, "a")
    {:ok, n} = D.publish(d, s, t, 1, fresh)
    {:ok, _} = D.begin_upload(d, s, {:version, n.id, 1}, 1)
    assert {:ok, %{bytes: "a"}} = D.download(d, s, n.id)
  end

  test "an upload that begins anew takes the place of the ones before it, and only of these" do
    repo = DriveQA.Memory.start()
    DriveQA.Base.start(repo, "space")
    d = %{D.new(repo, DriveQA.Base) | store: DriveQA.Memory}
    s = "qa-one"
    {:ok, folder} = D.create_folder(d, s, nil, "folder")
    {:ok, file} = D.upload(d, s, folder.id, "file", "x")

    begin = fn target, size, mode ->
      {:ok, %{id: id}} = D.begin_upload(d, s, target, size, mode)
      id
    end

    left = fn ->
      repo |> Agent.get(& &1.uploads) |> Enum.map(fn {_, u} -> u.id end) |> Enum.sort()
    end

    a = {:new, folder.id, "a"}
    other = begin.({:new, folder.id, "b"}, 1, :replace)
    version = begin.({:version, file.id, 1}, 1, :replace)
    for size <- 1..3, do: begin.(a, size, :fresh)
    last = begin.(a, 1, :replace)
    assert left.() == Enum.sort([other, version, last])
    version = begin.({:version, file.id, 1}, 5, :replace)
    assert left.() == Enum.sort([other, version, last])
    # The connection of a computer has its own way to end an upload.
    assert {:error, :invalid_input} =
             D.begin_upload(d, s, {:dav, folder.id, ["a"], %{}}, 1, :replace)
  end
end
