if match?({:win32, _}, :os.type()) do
  defmodule PerimetrBase.WindowsACLTest do
    use ExUnit.Case, async: true
    alias PerimetrBase.DataFiles
    @moduletag :tmp_dir

    defp fixture(dir, script) do
      shell =
        Path.join(
          System.fetch_env!("SystemRoot"),
          "System32/WindowsPowerShell/v1.0/powershell.exe"
        )

      script = "$ErrorActionPreference = 'Stop'\n$dir = $env:QA_FIXTURE\n" <> script
      encoded = :unicode.characters_to_binary(script, :utf8, {:utf16, :little}) |> Base.encode64()

      {_, 0} =
        System.cmd(shell, ["-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
          env: [{"QA_FIXTURE", dir}, {"BASE_PG_PASSWORD", nil}]
        )
    end

    setup %{tmp_dir: tmp} do
      dir = Path.join(tmp, "QA data")
      File.mkdir!(dir)

      fixture(dir, """
      $acl = [Security.AccessControl.DirectorySecurity]::new()
      $acl.SetAccessRuleProtection($true, $false)
      $user = [Security.Principal.WindowsIdentity]::GetCurrent().User
      $acl.SetOwner($user)
      foreach ($sid in @($user, [Security.Principal.SecurityIdentifier]::new('S-1-5-18'))) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
          $sid, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
      }
      [IO.Directory]::SetAccessControl($dir, $acl)
      """)

      %{dir: dir}
    end

    test "private inheritance is checked again before reading a changed file", %{dir: dir} do
      %{code: code} = DataFiles.prepare!(String.replace(dir, "/", "\\"))
      value = String.duplicate("0", 64)
      File.write!(code, value <> "\n")
      assert DataFiles.read_code(code) == value

      fixture(dir, """
      $path = [IO.Path]::Combine($dir, 'setup.code')
      $acl = [IO.File]::GetAccessControl($path)
      $acl.SetAccessRuleProtection($true, $true)
      [IO.File]::SetAccessControl($path, $acl)
      """)

      assert_raise RuntimeError, fn -> DataFiles.read_code(code) end
      assert_raise RuntimeError, fn -> DataFiles.prepare!(dir) end
    end

    test "a broad directory grant is rejected", %{dir: dir} do
      fixture(dir, """
      $acl = [IO.Directory]::GetAccessControl($dir)
      $everyone = [Security.Principal.SecurityIdentifier]::new('S-1-1-0')
      $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        $everyone, 'Read', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
      [IO.Directory]::SetAccessControl($dir, $acl)
      """)

      assert_raise RuntimeError, fn -> DataFiles.prepare!(dir) end
    end

    test "a junction to a private directory is rejected", %{dir: dir} do
      fixture(dir, """
      New-Item -ItemType Junction -Path ($dir + '-link') -Target $dir | Out-Null
      """)

      assert_raise RuntimeError, fn -> DataFiles.prepare!(dir <> "-link") end
    end
  end
end
