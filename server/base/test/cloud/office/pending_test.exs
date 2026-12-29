Code.require_file("../office_fixtures.exs", __DIR__)

defmodule PerimetrCloud.Office.PendingTest do
  use ExUnit.Case, async: true
  alias PerimetrCloud.Files
  alias PerimetrCloud.Office.{Package, Pending}
  import Bitwise
  import PerimetrCloud.OfficeFixtures

  @moduletag :tmp_dir

  # A record that the Python version wrote with the key 00 01 .. 1f.
  @old_name "86b49d5497eb8e7ee78daf9a712d24838596c5e5e2ab6332aee9b8c1e7dfd8a5"
  @old "ZTU0ODM1OGFjZTZkMzFlYzJmMWE1YWUwMTEwOGM0YzFjODgzNWZjOGZiNTUyMTM0OTQxZDliYjMwMTQ4YjUxMiB7ImF1dGhvcnMiOlsiMyIsIjciXSwiZGlnZXN0IjoiZWQ0NGQ0N2FiNmIxODEwOGE2NzUzYzUxNmFlMmQ1ZDk5NGRmODQ5ZThjN2ViZDU0YTAzYjQ0ZWQxMjkyM2I2MCIsImV4dCI6ImRvY3giLCJmaWxlIjoiMGEwYTBhMGEwYTBhMGEwYTBhMGEwYTBhMGEwYTBhMGEiLCJmb3JtYXQiOjEsIm9yaWdpbmFsX25hbWUiOiLQntGC0YfRkdGCLmRvY3giLCJzdWJtaXR0ZXIiOiI3IiwidXBsb2FkIjoiMGIwYjBiMGIwYjBiMGIwYjBiMGIwYjBiMGIwYjBiMGIiLCJ2ZXJzaW9uIjo0fQpQSwMEFAAAAAAAAAAhAMccFzwIAAAACAAAABMAAABbQ29udGVudF9UeXBlc10ueG1sPFR5cGVzLz5QSwMEFAAAAAAAAAAhAILZHNUQAAAAEAAAAAsAAABfcmVscy8ucmVsczxSZWxhdGlvbnNoaXBzLz5QSwMEFAAAAAAAAAAhAENs1YkLAAAACwAAABEAAAB3b3JkL2RvY3VtZW50LnhtbDx3PnRleHQ8L3c+UEsBAhQDFAAAAAAAAAAhAMccFzwIAAAACAAAABMAAAAAAAAAAAAAAIABAAAAAFtDb250ZW50X1R5cGVzXS54bWxQSwECFAMUAAAAAAAAACEAgtkc1RAAAAAQAAAACwAAAAAAAAAAAAAAgAE5AAAAX3JlbHMvLnJlbHNQSwECFAMUAAAAAAAAACEAQ2zViQsAAAALAAAAEQAAAAAAAAAAAAAAgAFyAAAAd29yZC9kb2N1bWVudC54bWxQSwUGAAAAAAMAAwC5AAAArAAAAAAA"

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    {:ok, state: dir, dir: Path.join(dir, "pending-docs")}
  end

  defp export(change \\ %{}),
    do:
      Map.merge(
        %{
          authors: ["7", "3"],
          submitter: "7",
          file: "f1",
          version: 4,
          ext: "docx",
          upload: nil,
          name: "Отчёт.docx"
        },
        change
      )

  defp write(state, text, change \\ %{}, not_sent \\ nil) do
    data = docx(text)
    {:ok, parts} = Package.parts("docx", data)
    Pending.write(state, export(change), data, parts, not_sent)
  end

  defp key!(state, key \\ :binary.list_to_bin(Enum.to_list(0..31))) do
    File.write!(Path.join(state, "docs-recovery.key"), key)
    File.chmod!(Path.join(state, "docs-recovery.key"), 0o600)
  end

  test "a record of the Python version is read, and the same save has the same name", ctx do
    key!(ctx.state)
    Files.mkdir!(ctx.dir)
    path = Path.join(ctx.dir, @old_name <> ".pending")
    File.write!(path, Base.decode64!(@old))
    assert Pending.inventory(ctx.state) == [path]
    assert {:ok, meta, raw} = Pending.read(ctx.state, path)

    assert %{"authors" => ["3", "7"], "submitter" => "7", "version" => 4, "ext" => "docx"} = meta
    assert meta["original_name"] == "Отчёт.docx"
    {:ok, parts} = Package.parts("docx", raw)

    old = export(%{file: String.duplicate("0a", 16), upload: String.duplicate("0b", 16)})
    assert Pending.write(ctx.state, old, raw, parts) == {:ok, path}
    assert File.read!(path) == Base.decode64!(@old)
  end

  test "private files, one per logical save", ctx do
    {:ok, path} = write(ctx.state, "a")
    assert Files.private!(ctx.dir) == :ok

    # On Windows the files inherit the access of the folder.
    unless Files.windows?() do
      assert band(File.stat!(path).mode, 0o777) == 0o600
      assert band(File.stat!(Path.join(ctx.state, "docs-recovery.key")).mode, 0o777) == 0o600
    end

    # Only the ZIP timestamps differ.
    data = docx("a", time: 99)
    {:ok, parts} = Package.parts("docx", data)
    assert {:ok, ^path} = Pending.write(ctx.state, export(), data, parts)
    assert {:ok, _, ^data} = Pending.read(ctx.state, path)

    for change <- [%{version: 5}, %{submitter: "3"}, %{file: "f2"}, %{authors: ["7"]}],
        do: assert({:ok, _} = write(ctx.state, "a", change))

    assert {:ok, _} = write(ctx.state, "b")
    assert length(Pending.inventory(ctx.state)) == 6
    assert :ok = Pending.delete(path)
    assert length(File.ls!(ctx.dir)) == 5
  end

  test "a record that names an upload is never replaced by an unidentified one", ctx do
    {:ok, path} = write(ctx.state, "a", %{upload: "u1"})
    before = File.read!(path)
    assert write(ctx.state, "a") == {:error, :refused}
    assert write(ctx.state, "a", %{upload: "u2"}) == {:error, :refused}
    assert write(ctx.state, "a", %{upload: "u2"}, {path, "other"}) == {:error, :refused}
    assert File.read!(path) == before
    # The first upload was provably never finished.
    assert {:ok, ^path} = write(ctx.state, "a", %{upload: "u2"}, {path, "u1"})
    assert {:ok, %{"upload" => "u2"}, _} = Pending.read(ctx.state, path)
  end

  test "an unnamed record is upgraded with the upload before the finish", ctx do
    {:ok, path} = write(ctx.state, "a")
    assert {:ok, ^path} = write(ctx.state, "a", %{upload: "u1"})
    assert {:ok, %{"upload" => "u1"}, _} = Pending.read(ctx.state, path)
  end

  test "changed, unsigned or foreign records are refused and kept", ctx do
    {:ok, path} = write(ctx.state, "a")
    good = File.read!(path)

    for bad <- [
          good <> "x",
          "0" <> good,
          binary_part(good, 0, 200),
          "",
          String.replace(good, ~s("version":4), ~s("version":5))
        ] do
      File.write!(path, bad)
      assert Pending.read(ctx.state, path) == :error
      assert write(ctx.state, "a") == {:error, :refused}
      assert File.read!(path) == bad
    end

    File.write!(path, good)
    File.ln!(path, path <> "2")
    assert Pending.read(ctx.state, path) == :error
  end

  test "authors: at most two different ones, and the submitter is one of them", ctx do
    for change <- [%{submitter: "9"}, %{authors: ["7", "7"]}, %{authors: ["1", "3", "7"]}],
        do: assert(write(ctx.state, "a", change) == {:error, :refused})
  end

  test "a write cut short is completed only if it is whole", ctx do
    {:ok, path} = write(ctx.state, "a")
    good = File.read!(path)
    [whole, torn] = for c <- ["a", "b"], do: Path.join(ctx.dir, String.duplicate(c, 32))
    File.rename!(path, whole <> ".partial")
    File.write!(torn <> ".partial", binary_part(good, 0, 300))
    File.write!(Path.join(ctx.dir, "x.prefix"), "old")
    # Another document may be writing right now, so a listing touches nothing.
    assert Pending.inventory(ctx.state) == []
    assert File.exists?(whole <> ".partial")

    assert Pending.prepare!(ctx.state) == :ok
    assert Pending.inventory(ctx.state) == [whole <> ".pending"]
    assert File.read!(torn <> ".incomplete") == binary_part(good, 0, 300)
    assert Pending.prefixes(ctx.state) == 1
    assert Pending.prepare!(ctx.state) == :ok
    assert length(File.ls!(ctx.dir)) == 3
  end

  test "a PDF that a crash cut short is completed too", ctx do
    data = pdf("a")
    {:ok, parts} = Package.parts("pdf", data)
    {:ok, path} = Pending.write(ctx.state, export(%{ext: "pdf"}), data, parts)
    whole = Path.join(ctx.dir, String.duplicate("a", 32))
    File.rename!(path, whole <> ".partial")
    assert Pending.prepare!(ctx.state) == :ok
    assert Pending.inventory(ctx.state) == [whole <> ".pending"]
  end

  test "a lost key is never replaced while signed records exist", ctx do
    {:ok, path} = write(ctx.state, "a")
    File.rm!(Path.join(ctx.state, "docs-recovery.key"))
    assert_raise PerimetrCloud.Refused, fn -> Pending.prepare!(ctx.state) end
    assert write(ctx.state, "b") == {:error, :refused}
    assert File.exists?(path)
    refute File.exists?(Path.join(ctx.state, "docs-recovery.key"))
    key!(ctx.state, "short")
    assert Pending.read(ctx.state, path) == :error
  end

  test "no space: the caller learns the reason and nothing is left behind", ctx do
    {:ok, path} = write(ctx.state, "a")
    # A sparse file fills the store without using the disk.
    filler = Path.join(ctx.dir, "filler")
    {:ok, file} = :file.open(filler, [:write, :raw])
    {:ok, _} = :file.position(file, 2 * 1024 * 1_048_576)
    :ok = :file.truncate(file)
    :file.close(file)
    assert write(ctx.state, "b") == {:error, :full}
    assert Enum.sort(File.ls!(ctx.dir)) == Enum.sort(["filler", Path.basename(path)])
    assert Pending.free(ctx.dir) > 0
  end
end
