defmodule PerimetrBase.DataFiles do
  @moduledoc false
  alias PerimetrBase.WindowsACL

  def prepare!(dir) do
    dir =
      case :os.type() do
        {:win32, _} ->
          dir = WindowsACL.directory!(dir)
          WindowsACL.check!(dir, :startup)
          %File.Stat{type: :directory} = File.lstat!(dir)
          regular_file(Path.join(dir, "setup.code"))
          dir

        {:unix, _} ->
          unless Path.type(dir) == :absolute and Path.expand(dir) == dir, do: fail!()

          case File.lstat(dir) do
            {:ok, %{type: :directory, mode: mode}} when Bitwise.band(mode, 0o7777) == 0o700 -> dir
            _ -> fail!()
          end
      end

    marker = Path.join(dir, "RESTORE")
    marker_info = regular_file(marker)
    if marker_info && marker_info.size != 0, do: fail!()
    %{code: Path.join(dir, "setup.code"), marker: marker, restore: not is_nil(marker_info)}
  end

  def read_code(path) do
    dir = Path.dirname(path)

    unless Path.type(dir) == :absolute and path == Path.join(dir, "setup.code"), do: fail!()

    with %{size: 65, mode: mode} <- regular_file(path),
         true <- private_code?(dir, mode),
         {:ok, <<code::binary-size(64), "\n">>} <- File.read(path) do
      code
    else
      _ -> nil
    end
  end

  def port_path(dir), do: Path.join(dir, "docs.port")

  # Rename into place, so a reader finds either no file or a complete port.
  def publish_port!(dir, port) do
    clear_port!(dir)
    temp = port_path(dir) <> ".tmp"
    File.write!(temp, "#{port}\n", [:exclusive])
    File.chmod!(temp, 0o600)
    File.rename!(temp, port_path(dir))
  end

  def clear_port!(dir) do
    for path <- [port_path(dir), port_path(dir) <> ".tmp"], regular_file(path), do: File.rm!(path)
    :ok
  end

  defp private_code?(dir, mode) do
    case :os.type() do
      {:unix, _} -> Bitwise.band(mode, 0o7777) == 0o600
      {:win32, _} -> WindowsACL.check!(dir, :read) == :ok
    end
  end

  defp regular_file(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, links: 1} = info} -> info
      {:error, :enoent} -> nil
      _ -> fail!()
    end
  end

  defp fail!, do: raise("unsafe or incomplete BASE_DATA")
end
