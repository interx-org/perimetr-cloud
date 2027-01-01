defmodule PerimetrCloud.Office.Pending do
  @moduledoc """
  Exports whose publication is not confirmed yet, as private signed files.

  An export is written here, with its folder entry, before the Drive is asked
  to publish it, and leaves only after a receipt. The format is the one of the
  Python version: `<hmac> <json>\\n<file>` in `pending-docs/<hmac>.pending`.
  """
  alias PerimetrCloud.{Files, Refused}
  alias PerimetrCloud.Office.Package

  @output 200 * 1_048_576
  @header 4096
  @limit 2 * 1024 * 1_048_576
  @reserve 256 * 1_048_576

  @doc "Largest result of the engine."
  def max, do: @output

  def dir(state), do: Path.join(state, "pending-docs")

  @doc """
  Before any document opens. A write that a crash cut short is completed if it is
  whole; otherwise it stays as `.incomplete` for investigation and is never
  published. Later such a file can be a write in progress.
  """
  def prepare!(state) do
    dir = dir(state)

    if File.exists?(dir) do
      Files.private!(dir)

      for name <- names(dir),
          name =~ ~r/\A[a-f0-9]{32}\.partial\z/,
          do: settle(state, Path.join(dir, name))
    end

    key!(state)
    :ok
  end

  @doc "Unresolved exports, the oldest first."
  def inventory(state) do
    dir = dir(state)

    for(name <- names(dir), String.ends_with?(name, ".pending"), do: Path.join(dir, name))
    |> Enum.sort_by(&{written(&1), &1})
  end

  # Another room may have settled it since.
  defp written(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %{mtime: time}} -> time
      _ -> 0
    end
  end

  @doc """
  Whether a record may stay for longer. Every save needs a place here for a moment, so what
  waits for something gets half of the space at most, and one client half of that.
  """
  def roomy?(state, clients) do
    used(dir(state)) * 2 <= @limit and
      Enum.all?(clients, fn client ->
        sizes =
          for %{size: size, meta: %{"clients" => all}} <- heads(state), client in all, do: size

        Enum.sum(sizes) * 4 <= @limit
      end)
  end

  @doc "Every record without its file: the path, what it says, the size and when it was written."
  def heads(state) do
    for path <- inventory(state), {:ok, meta, size} <- [head(state, path)] do
      %{path: path, meta: meta, size: size, written: written(path)}
    end
  end

  defp head(state, path) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        with {:ok, start} <- :file.read(file, @header),
             [line, _] <- :binary.split(start, "\n"),
             {:ok, meta} <- signed(state, line),
             {:ok, size} <- :file.position(file, :eof),
             do: {:ok, meta, size},
             else: (_ -> :error)
      after
        :file.close(file)
      end
    end
  end

  @doc "Blocks of cut exports that only the Python version wrote. They stay untouched."
  def prefixes(state),
    do: state |> dir() |> names() |> Enum.count(&String.ends_with?(&1, ".prefix"))

  @doc "`{:ok, meta, file}` if the record is complete and carries our signature."
  def read(state, path) do
    dir = dir(state)
    ^dir = Path.dirname(path)
    Files.private!(dir)

    with [line, raw] <- :binary.split(Files.read!(path, @output + @header), "\n"),
         true <- byte_size(line) < @header and byte_size(raw) in 1..@output,
         {:ok, meta} <- signed(state, line),
         true <- meta["digest"] == Files.sha256(raw) do
      {:ok, meta, raw}
    else
      _ -> :error
    end
  rescue
    _ in [Refused, File.Error, MatchError] -> :error
  end

  defp signed(state, line) do
    with [signature, body] <- :binary.split(line, " "),
         true <- Plug.Crypto.secure_compare(signature, sign(state, body)),
         {:ok, %{"format" => 1} = meta} <- Jason.decode(body),
         do: {:ok, meta},
         else: (_ -> :error)
  end

  @doc """
  Stores an export durably and returns `{:ok, path}`.

  `export` has the file, version, type, original name, the accounts of all
  authors and the one who submitted it, and the numbers of the clients that some of
  them belong to. The same edits always get the same file.
  A record that names an upload is replaced only by the same upload, or if
  `not_sent` proves that its own upload was never finished.
  """
  def write(state, export, payload, parts, not_sent \\ nil) do
    dir = dir(state)

    unless File.exists?(dir) do
      Files.mkdir!(dir)
      Files.sync_dir!(state)
    end

    Files.private!(dir)
    authors = Enum.sort(export.authors)
    true = export.submitter in authors and Enum.uniq(authors) == authors and length(authors) <= 2

    meta = %{
      "format" => 1,
      "authors" => authors,
      "submitter" => export.submitter,
      "file" => export.file,
      "version" => export.version,
      "ext" => export.ext,
      "upload" => export.upload,
      "original_name" => export.name,
      "digest" => Files.sha256(payload)
    }

    # An earlier release does not look at this, and never wrote it.
    clients = Enum.sort(export[:clients] || [])
    meta = if clients == [], do: meta, else: Map.put(meta, "clients", clients)

    path = Path.join(dir, name(state, meta, parts) <> ".pending")

    case File.exists?(path) && read(state, path) do
      {:ok, ^meta, ^payload} ->
        Files.sync_dir!(dir)
        {:ok, path}

      {:ok, %{"upload" => old}, _} when is_binary(old) ->
        if old == export.upload or (export.upload != nil and not_sent == {path, old}),
          do: store(state, dir, path, meta, payload),
          else: {:error, :refused}

      :error ->
        {:error, :refused}

      _ ->
        store(state, dir, path, meta, payload)
    end
  rescue
    _ in [Refused, MatchError, File.Error] -> {:error, :refused}
  end

  def delete(path) do
    with :ok <- File.rm(path), do: Files.sync_dir!(Path.dirname(path))
  end

  # The name of the same logical save, computed exactly as the Python version did.
  defp name(state, meta, parts) do
    fields =
      Enum.map(~w(file version ext authors submitter), &meta[&1]) ++ [Package.request_id(parts)]

    sign(state, spaced(fields))
  end

  defp spaced(list) when is_list(list), do: "[" <> Enum.map_join(list, ", ", &spaced/1) <> "]"
  defp spaced(value), do: Jason.encode!(value)

  defp store(state, dir, path, meta, payload) do
    body = meta |> Enum.sort() |> Jason.OrderedObject.new() |> Jason.encode!()
    header = [sign(state, body), " ", body, "\n"]
    true = IO.iodata_length(header) <= @header
    size = IO.iodata_length(header) + byte_size(payload)
    temp = Path.join(dir, Files.random(16) <> ".partial")

    try do
      with :ok <- room(dir, path, size),
           :ok <- write_file(temp, [header, payload]),
           :ok <- File.rename(temp, path) do
        Files.sync_dir!(dir)
        {:ok, path}
      else
        {:error, reason} when reason in [:enospc, :edquot] -> {:error, :full}
        _ -> {:error, :refused}
      end
    after
      File.rm(temp)
    end
  end

  defp write_file(path, data) do
    with {:ok, file} <- :file.open(path, [:write, :exclusive, :raw]) do
      try do
        with :ok <- File.chmod(path, 0o600), :ok <- :file.write(file, data), do: :file.sync(file)
      after
        :file.close(file)
      end
    end
  end

  defp room(dir, path, size) do
    if used(dir, path) + size > @limit or free(dir) < size + @reserve,
      do: {:error, :enospc},
      else: :ok
  end

  defp used(dir, except \\ nil) do
    for name <- names(dir), file = Path.join(dir, name), file != except, reduce: 0 do
      sum -> sum + File.lstat!(file).size
    end
  end

  @doc "Free bytes for this user in the file system of a folder."
  defdelegate free(dir), to: PerimetrCloud.System, as: :free!

  defp settle(state, path) do
    whole =
      with {:ok, %{"ext" => ext}, raw} when ext in ~w(docx xlsx pptx pdf) <- read(state, path),
           {:ok, _} <- Package.parts(ext, raw),
           do: true,
           else: (_ -> false)

    to = Path.rootname(path) <> if(whole, do: ".pending", else: ".incomplete")

    if match?({:ok, %{type: :regular}}, File.lstat(path)) and not File.exists?(to) do
      File.rename!(path, to)
      Files.sync_dir!(Path.dirname(path))
    end
  end

  defp sign(state, body),
    do: :crypto.mac(:hmac, :sha256, key!(state), body) |> Base.encode16(case: :lower)

  # A new key next to signed records would make them unreadable for ever.
  defp key!(state) do
    path = Path.join(state, "docs-recovery.key")

    unless File.exists?(path) do
      Refused.need!(
        not Enum.any?(names(dir(state)), &(&1 =~ ~r/\.prefix\z|\A.{64}\.pending\z/)),
        "docs-recovery.key is missing"
      )

      Files.atomic!(path, :crypto.strong_rand_bytes(32))
    end

    key = Files.read!(path, 32)
    Refused.need!(byte_size(key) == 32, "docs-recovery.key is damaged")
    key
  end

  defp names(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.sort(names)
      _ -> []
    end
  end
end
