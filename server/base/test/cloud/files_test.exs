defmodule PerimetrCloud.FilesTest do
  use ExUnit.Case, async: true
  alias PerimetrCloud.{Files, Refused}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    %{dir: dir}
  end

  # The Windows counterparts are in windows_files_test.exs.
  @tag :unix
  test "a file is replaced whole, private and without leftovers", %{dir: dir} do
    path = Path.join(dir, "a.json")
    assert Files.atomic!(path, "one") == :ok
    assert Files.atomic!(path, ["t", "wo"]) == :ok
    assert Files.read!(path, 10) == "two"
    assert Bitwise.band(File.stat!(path).mode, 0o7777) == 0o600
    assert File.ls!(dir) == ["a.json"]
    Files.atomic!(path, "#!/bin/sh\n", 0o700)
    assert Bitwise.band(File.stat!(path).mode, 0o7777) == 0o700
  end

  test "a failed replacement keeps the old file and no partial one", %{dir: dir} do
    File.mkdir!(Path.join(dir, "taken"))
    assert_raise File.RenameError, fn -> Files.atomic!(Path.join(dir, "taken"), "x") end
    assert File.ls!(dir) == ["taken"]
  end

  test "links, folders, second names and large files are not read", %{dir: dir} do
    real = Path.join(dir, "real")
    File.write!(real, "12345")
    File.ln_s!(real, Path.join(dir, "link"))
    assert_raise Refused, fn -> Files.read!(real, 4) end
    assert Files.read!(real, 5) == "12345"

    for name <- ["link", "missing", "."],
        do: refused(fn -> Files.read!(Path.join(dir, name)) end)

    File.ln!(real, Path.join(dir, "second"))
    refused(fn -> Files.read!(real) end)
  end

  @tag :unix
  test "only an own folder with mode 0700 and no link on the way is private", %{dir: dir} do
    path = Path.join(dir, "state")
    assert Files.mkdir!(path) == :ok
    assert Files.private!(path) == :ok
    refused(fn -> Files.mkdir!(path) end)
    File.ln_s!(path, Path.join(dir, "alias"))
    refused(fn -> Files.private!(Path.join(dir, "alias")) end)
    Files.mkdir!(Path.join(path, "in"))
    refused(fn -> Files.private!(Path.join(dir, "alias/in")) end)
    refused(fn -> Files.private!(path <> "/../state") end)
    File.chmod!(path, 0o750)
    refused(fn -> Files.private!(path) end)
    refused(fn -> Files.private!("/root") end)
    refused(fn -> Files.private!("/usr") end)
  end

  test "names inside a package or a copy cannot leave it" do
    assert Files.relative!("db/base/1/1259_fsm") == "db/base/1/1259_fsm"

    for bad <- [
          "",
          "/etc",
          "a//b",
          "../a",
          "a/..",
          "a/./b",
          "a\\b",
          "a:b",
          "a\nb",
          "a ",
          "a.",
          <<255>>
        ],
        do: refused(fn -> Files.relative!(bad) end)
  end

  test "checksums are lower case and the same for a file and its bytes", %{dir: dir} do
    raw = :crypto.strong_rand_bytes(2_500_000)
    path = Path.join(dir, "big")
    File.write!(path, raw)
    assert Files.sha256("abc") =~ ~r/\Aba7816bf[0-9a-f]{56}\z/
    assert Files.sha256_file!(path) == Files.sha256(raw)
  end

  defp refused(fun), do: assert_raise(Refused, fun)
end
