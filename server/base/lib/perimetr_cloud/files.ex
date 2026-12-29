defmodule PerimetrCloud.Refused do
  @moduledoc "Stops an operation with a plain message for the person who started it."
  defexception [:message]

  def need!(value, message) do
    if value, do: :ok, else: raise(__MODULE__, message: message)
  end
end

defmodule PerimetrCloud.Files do
  @moduledoc "Private files of one installation: no links, no partial content, no foreign access."
  import Bitwise, only: [band: 2]
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.Refused

  @limit 128 * 1024 * 1024
  @block 1024 * 1024

  def read!(path, limit \\ @limit) do
    info = lstat(path)

    need!(
      info != nil and info.type == :regular and info.links == 1 and info.size <= limit,
      "unsafe or missing input: " <> Path.basename(path)
    )

    File.read!(path)
  end

  @doc "Readers see the old content or the new one, also after a power cut."
  def atomic!(path, data, mode \\ 0o600) do
    temp = Path.join(Path.dirname(path), "." <> random(12))

    try do
      File.open!(temp, [:write, :exclusive, :raw], fn file ->
        File.chmod!(temp, mode)
        :ok = :file.write(file, data)
        :ok = :file.sync(file)
      end)

      File.rename!(temp, path)
    after
      File.rm(temp)
    end

    sync_dir!(Path.dirname(path))
  end

  def sync_dir!(path) do
    # Windows flushes a folder only through a handle that may add to it; with :write
    # Erlang opens the folder, but the flush is refused. Drivers for exFAT may refuse
    # flushing a folder handle altogether after the file itself was flushed.
    add = if windows?(), do: [:append], else: []

    case :file.open(path, [:read, :raw, :directory | add]) do
      {:ok, dir} ->
        try do
          case :file.sync(dir) do
            :ok -> :ok
            {:error, r} when r in [:einval, :enotsup, :eacces, :eperm] -> :ok
            {:error, r} -> raise Refused, "cannot sync #{path}: #{:file.format_error(r)}"
          end
        after
          :file.close(dir)
        end

      {:error, r} when r in [:einval, :enotsup, :eacces, :eperm] ->
        :ok

      {:error, r} ->
        raise Refused, "cannot open #{path}: #{:file.format_error(r)}"
    end
  end

  def mkdir!(path) do
    case File.mkdir(path) do
      :ok -> protect!(path)
      {:error, reason} -> raise Refused, "cannot create #{path}: #{:file.format_error(reason)}"
    end

    private!(path)
  end

  def private!(path) do
    info = lstat(path)
    need!(info != nil and info.type == :directory and real?(path), "not a plain folder: " <> path)

    if windows?() do
      need!(
        folder("private", path),
        "folder must be on a local NTFS disk and open only to this user: " <> path
      )
    else
      need!(
        info.uid == uid() and band(info.mode, 0o7777) == 0o700,
        "folder must belong to this user with mode 0700: " <> path
      )
    end
  end

  @doc "Closes a folder that somebody else made for this user, such as the installer."
  def close!(path) do
    protect!(path)
    private!(path)
  end

  defp protect!(path) do
    if windows?(),
      do: need!(folder("protect", path), "cannot close the folder to others: " <> path),
      else: File.chmod!(path, 0o700)
  end

  # Unix modes mean nothing on Windows: access is decided by the list on the folder.
  defp folder(action, path) do
    args = [action, "x" <> Base.encode64(path)]
    match?({_, 0}, System.cmd(PerimetrCloud.System.helper(), args, stderr_to_stdout: true))
  end

  @doc false
  def windows?, do: match?({:win32, _}, :os.type())

  @doc false
  def mac?, do: :os.type() == {:unix, :darwin}

  @doc "An absolute path without links or dots on the way."
  def real?(path) do
    Path.type(path) == :absolute and Path.expand(path) == path and
      path
      |> Path.split()
      |> Enum.scan(&Path.join(&2, &1))
      |> Enum.all?(&(not link?(&1)))
  end

  def plain!(path) do
    need!(not link?(path), "unexpected link: " <> path)
    path
  end

  def relative!(name) do
    need!(is_binary(name) and String.valid?(name), "unsafe path")

    for part <- String.split(name, "/") do
      need!(
        part not in ["", ".", ".."] and not String.ends_with?(part, [" ", "."]) and
          not Regex.match?(~r/[\\:\x00-\x1f]/, part),
        "unsafe path"
      )
    end

    name
  end

  def sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  def sha256_file!(path) do
    path
    |> File.stream!(@block)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  def random(bytes), do: Base.encode16(:crypto.strong_rand_bytes(bytes), case: :lower)

  def uid do
    if mac?() do
      PerimetrCloud.Mac.uid()
    else
      [_, uid] = Regex.run(~r/^Uid:\s+(\d+)/m, File.read!("/proc/self/status"))
      String.to_integer(uid)
    end
  end

  defp link?(path), do: match?(%{type: :symlink}, lstat(path))

  defp lstat(path) do
    case File.lstat(path) do
      {:ok, info} -> info
      _ -> nil
    end
  end
end
