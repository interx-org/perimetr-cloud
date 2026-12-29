defmodule PerimetrCloud.PGPTest do
  use ExUnit.Case, async: true
  alias PerimetrCloud.{Files, PGP, Refused}

  @tag_name "20261201T020000Z-00000001"
  @path "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

  setup do
    top = System.tmp_dir!() |> Path.join("pgp-" <> Files.random(6)) |> Path.expand()
    copies = Path.join(top, "copies")
    copy = Path.join(copies, @tag_name)
    files = Path.join(copy, "files")
    empty = Path.join(files, "db/pg_tblspc")
    out = Path.join(top, "out")
    for dir <- [top, copies, copy, files, empty, out], do: File.mkdir_p!(dir)
    for dir <- [top, copies, out], do: Files.close!(dir)
    on_exit(fn -> File.rm_rf!(top) end)

    blob = :crypto.strong_rand_bytes(1_300_000)
    File.write!(Path.join(copy, "manifest.json"), ~s({"format":1}))
    File.write!(Path.join(files, "contract.txt"), "СЕКРЕТНЫЙ ДОГОВОР 123")
    File.write!(Path.join(files, "segment.bin"), blob)

    key = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    key_file = Path.join(top, "copies.key")
    File.write!(key_file, key <> "\n")
    File.chmod!(key_file, 0o600)

    %{
      top: top,
      copies: copies,
      tag: @tag_name,
      out: out,
      key: key,
      key_file: key_file,
      blob: blob
    }
  end

  test "builtin encrypted archive opens with standard gpg and tar without Perimetr", c do
    gpg_path = Path.join(c.top, "archive.tar.gpg")
    {:ok, digest} = PGP.pack_and_encrypt!(c.copies, c.tag, gpg_path, c.key)
    assert digest == Files.sha256_file!(gpg_path)
    refute File.read!(gpg_path) =~ "СЕКРЕТНЫЙ ДОГОВОР"

    if :os.find_executable(~c"gpg", to_charlist(@path)) do
      unpacked = Path.join(c.top, "gpg-opened")
      File.mkdir_p!(unpacked)

      open =
        ~S(set -o pipefail; gpg --batch --pinentry-mode loopback --passphrase-file "$1" -d "$2" | tar -x -C "$3")

      assert {_, 0} =
               System.cmd("bash", ["-c", open, "-", c.key_file, gpg_path, unpacked],
                 env: [{"PATH", @path}],
                 stderr_to_stdout: true
               )

      assert File.read!(Path.join([unpacked, c.tag, "manifest.json"])) == ~s({"format":1})

      assert File.read!(Path.join([unpacked, c.tag, "files/contract.txt"])) ==
               "СЕКРЕТНЫЙ ДОГОВОР 123"

      assert File.read!(Path.join([unpacked, c.tag, "files/segment.bin"])) == c.blob
      assert File.dir?(Path.join([unpacked, c.tag, "files/db/pg_tblspc"]))
    end

    restored = PGP.decrypt_and_unpack!(gpg_path, c.out, c.key <> "\r\n")
    assert restored == Path.join(c.out, c.tag)
    assert Files.private!(restored) == :ok
    assert Files.private!(Path.join(restored, "files")) == :ok
    assert File.read!(Path.join(restored, "files/contract.txt")) == "СЕКРЕТНЫЙ ДОГОВОР 123"
    assert File.read!(Path.join(restored, "files/segment.bin")) == c.blob
    assert File.dir?(Path.join(restored, "files/db/pg_tblspc"))
  end

  test "decrypts and unpacks an archive created by system gpg --symmetric", c do
    if :os.find_executable(~c"gpg", to_charlist(@path)) do
      gpg_path = Path.join(c.top, "from-gnupg.tar.gpg")

      make =
        ~S(set -o pipefail; COPYFILE_DISABLE=1 tar -C "$1" -c "$2" | gpg --batch --pinentry-mode loopback --passphrase-file "$3" --symmetric --cipher-algo AES256 -o "$4")

      assert {_, 0} =
               System.cmd("bash", ["-c", make, "-", c.copies, c.tag, c.key_file, gpg_path],
                 env: [{"PATH", @path}],
                 stderr_to_stdout: true
               )

      restored = PGP.decrypt_and_unpack!(gpg_path, c.out, c.key)
      assert restored == Path.join(c.out, c.tag)
      assert Files.private!(restored) == :ok
      assert Files.private!(Path.join(restored, "files")) == :ok
      assert File.read!(Path.join(restored, "files/contract.txt")) == "СЕКРЕТНЫЙ ДОГОВОР 123"
      assert File.read!(Path.join(restored, "files/segment.bin")) == c.blob
      assert File.dir?(Path.join(restored, "files/db/pg_tblspc"))
    end
  end

  test "refuses wrong password and damaged or truncated ciphertext leaving nothing behind", c do
    gpg_path = Path.join(c.top, "archive.tar.gpg")
    {:ok, _} = PGP.pack_and_encrypt!(c.copies, c.tag, gpg_path, c.key)

    assert_raise Refused, ~r/password|key|cannot open/i, fn ->
      PGP.decrypt_and_unpack!(gpg_path, c.out, "wrong-password")
    end

    assert File.ls!(c.out) == []

    raw = File.read!(gpg_path)
    mid = div(byte_size(raw), 2)
    <<head::binary-size(^mid), byte, rest::binary>> = raw
    tampered = Path.join(c.top, "tampered.tar.gpg")
    File.write!(tampered, <<head::binary, Bitwise.bxor(byte, 0xFF), rest::binary>>)

    assert_raise Refused, fn ->
      PGP.decrypt_and_unpack!(tampered, c.out, c.key)
    end

    assert File.ls!(c.out) == []

    truncated = Path.join(c.top, "truncated.tar.gpg")
    File.write!(truncated, binary_part(raw, 0, byte_size(raw) - 5))

    assert_raise Refused, fn ->
      PGP.decrypt_and_unpack!(truncated, c.out, c.key)
    end

    assert File.ls!(c.out) == []
  end

  test "refuses unsafe tar entries such as traversal or symlinks", c do
    evil_tar =
      ustar_header("../escape.txt", ?0, 5) <>
        String.pad_trailing("owned", 512, <<0>>) <>
        <<0::8192>>

    gpg_path = Path.join(c.top, "evil.tar.gpg")
    PGP.encrypt_binary!(evil_tar, gpg_path, c.key)

    assert_raise Refused, fn ->
      PGP.decrypt_and_unpack!(gpg_path, c.out, c.key)
    end

    refute File.exists?(Path.join(c.top, "escape.txt"))
    assert File.ls!(c.out) == []

    link_tar = ustar_header("#{@tag_name}/files/link", ?2, 0) <> <<0::8192>>
    link_gpg = Path.join(c.top, "link.tar.gpg")
    PGP.encrypt_binary!(link_tar, link_gpg, c.key)

    assert_raise Refused, fn ->
      PGP.decrypt_and_unpack!(link_gpg, c.out, c.key)
    end

    assert File.ls!(c.out) == []
  end

  defp ustar_header(name, typeflag, size) do
    pad = fn s, len -> s <> :binary.copy(<<0>>, len - byte_size(s)) end
    oct = fn n, width -> String.pad_leading(Integer.to_string(n, 8), width - 1, "0") <> <<0>> end

    pre =
      pad.(name, 100) <>
        "0000600\0" <>
        "0000000\0" <>
        "0000000\0" <>
        oct.(size, 12) <>
        oct.(0, 12)

    post =
      <<typeflag>> <>
        :binary.copy(<<0>>, 100) <>
        "ustar\0" <>
        "00" <>
        :binary.copy(<<0>>, 247)

    blank = pre <> "        " <> post
    sum = for <<b <- blank>>, reduce: 0, do: (acc -> acc + b)
    chk = String.pad_leading(Integer.to_string(sum, 8), 6, "0") <> <<0, ?\s>>
    pre <> chk <> post
  end
end
