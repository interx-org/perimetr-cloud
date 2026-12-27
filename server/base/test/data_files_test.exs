defmodule PerimetrBase.DataFilesTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.{DataFiles, WindowsACL}

  test "drive-qualified Windows paths normalize separator and drive case only" do
    assert WindowsACL.directory!(~S(C:\QA data\База)) == "c:/QA data/База"
    assert WindowsACL.directory!("c:/QA data/База") == "c:/QA data/База"

    for unsafe <- [
          "",
          "data",
          "C:",
          "C:/",
          "C:data",
          "/data",
          ~S(\data),
          ~S(\\server\share),
          ~S(\\?\C:\data),
          "c:/a//b",
          "c:/a/./b",
          "c:/a/../b",
          "c:/a./b",
          "c:/a /b",
          "c:/a:b",
          "C:/nul.txt",
          "C:/COM1",
          "c:/data\n"
        ] do
      assert_raise RuntimeError, fn -> WindowsACL.directory!(unsafe) end
    end
  end

  if match?({:unix, _}, :os.type()) do
    @tag :tmp_dir
    test "POSIX requires normalized absolute paths, 0700 and single-link 0600 codes", %{
      tmp_dir: dir
    } do
      for mode <- [0o750, 0o770, 0o2700] do
        File.chmod!(dir, mode)
        assert_raise RuntimeError, fn -> DataFiles.prepare!(dir) end
      end

      File.chmod!(dir, 0o700)

      for path <- [Path.relative_to_cwd(dir), dir <> "/.", dir <> "/../" <> Path.basename(dir)] do
        assert_raise RuntimeError, fn -> DataFiles.prepare!(path) end
      end

      %{code: code, marker: marker, restore: false} = DataFiles.prepare!(dir)
      assert DataFiles.read_code(code) == nil
      value = String.duplicate("0", 64)
      File.write!(code, value <> "\n")
      File.chmod!(code, 0o644)
      assert DataFiles.read_code(code) == nil
      File.chmod!(code, 0o600)
      assert DataFiles.read_code(code) == value
      File.write!(code, value <> "\r\n")
      assert DataFiles.read_code(code) == nil

      File.ln!(code, marker)
      assert_raise RuntimeError, fn -> DataFiles.read_code(code) end
      assert_raise RuntimeError, fn -> DataFiles.prepare!(dir) end
      File.rm!(code)
      File.ln_s!(marker, code)
      assert_raise RuntimeError, fn -> DataFiles.read_code(code) end
      File.rm!(code)
      assert_raise RuntimeError, fn -> DataFiles.prepare!(dir) end
      File.write!(marker, "")
      assert DataFiles.prepare!(dir).restore
    end
  end
end
