defmodule PerimetrBase.WindowsACL do
  @moduledoc false

  @external_resource Path.expand("../../priv/check_data_acl.ps1", __DIR__)
  @command @external_resource
           |> File.read!()
           |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
           |> Base.encode64()

  # Windows accepts both separators and Elixir normalizes the drive to lowercase.
  # Exclude UNC, device names, alternate streams and ambiguous Win32 components.
  def directory!(path) do
    case String.replace(path, "\\", "/") do
      <<drive, ":/", rest::binary>> when drive in ?A..?Z or drive in ?a..?z ->
        Enum.each(String.split(rest, "/"), fn part ->
          if part == "" or String.ends_with?(part, [".", " "]) or
               Regex.match?(~r/[\x00-\x1f<>:"|?*]/, part) or
               Regex.match?(~r/\A(?:con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³]) *(?:\.|\z)/iu, part),
             do: fail!()
        end)

        String.downcase(<<drive>>) <> ":/" <> rest

      _ ->
        fail!()
    end
  end

  def check!(dir, phase) do
    ^dir = directory!(dir)
    root = System.fetch_env!("SystemRoot") |> directory!()
    exe = Path.join(root, "System32/WindowsPowerShell/v1.0/powershell.exe")
    args = ["-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", @command]

    # Never interpolate a path into executable text or pass credentials to the helper.
    env = [
      {"BASE_PG_PASSWORD", nil},
      {"BASE_ACL_DIRECTORY", String.replace(dir, "/", "\\")},
      {"BASE_ACL_PHASE", Atom.to_string(phase)}
    ]

    case System.cmd(exe, args, env: env, stderr_to_stdout: true) do
      {"OK", 0} -> :ok
      _ -> fail!()
    end
  rescue
    _ -> fail!()
  end

  defp fail!, do: raise("unsafe or unverifiable Windows BASE_DATA")
end
