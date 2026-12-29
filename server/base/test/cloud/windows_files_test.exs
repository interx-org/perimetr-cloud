defmodule PerimetrCloud.WindowsFilesTest do
  use ExUnit.Case, async: true
  alias PerimetrCloud.{Files, Refused, System}

  @moduletag :windows
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Elixir.System.get_env("SystemRoot", "C:/Windows") |> String.replace("\\", "/")
    %{dir: Path.expand(dir), system: root <> "/System32/"}
  end

  test "a file is replaced whole and without leftovers", %{dir: dir} do
    path = Path.join(dir, "a.json")
    assert Files.atomic!(path, "one") == :ok
    assert Files.atomic!(path, ["t", "wo"]) == :ok
    assert Files.read!(path, 10) == "two"
    assert File.ls!(dir) == ["a.json"]
  end

  test "a new folder is private, and so is a folder inside it", %{dir: dir} do
    path = Path.join(dir, "закрытая папка")
    assert Files.mkdir!(path) == :ok
    assert Files.private!(path) == :ok
    assert Files.mkdir!(Path.join(path, "in")) == :ok
    assert_raise Refused, fn -> Files.mkdir!(path) end
  end

  test "an ordinary folder is not private", %{dir: dir} do
    path = Path.join(dir, "ordinary")
    File.mkdir!(path)
    assert_raise Refused, fn -> Files.private!(path) end
  end

  test "a folder opened to everyone is refused", %{dir: dir, system: system} do
    path = Path.join(dir, "open")
    Files.mkdir!(path)
    System.run!(system <> "icacls.exe", [native(path), "/grant", "*S-1-1-0:(OI)(CI)R"])
    assert_raise Refused, fn -> Files.private!(path) end
  end

  test "a junction on the way is refused", %{dir: dir, system: system} do
    path = Path.join(dir, "real")
    Files.mkdir!(path)
    Files.mkdir!(Path.join(path, "in"))
    link = Path.join(dir, "alias")
    System.run!(system <> "cmd.exe", ["/c", "mklink", "/J", native(link), native(path)])
    assert_raise Refused, fn -> Files.private!(link) end
    assert_raise Refused, fn -> Files.private!(Path.join(link, "in")) end
  end

  defp native(path), do: String.replace(path, "/", "\\")
end
