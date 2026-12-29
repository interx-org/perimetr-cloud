defmodule PerimetrCloud.Restore do
  @moduledoc """
  Puts a copy in the place of the data of an installed server without systemd.

  `<home>/service/restore.json` names either a local copy from `<home>/copies`
  (`{"copy": TAG}`) or a staged encrypted outside archive in `<home>/service/`
  (`{"archive": FILE, "key": PASSWORD}`); the starting service does the work.
  The present data may be damaged, so it is not read but kept beside as
  `state-replaced-*`, and it returns when the copy is refused. Then the reason
  is in `service/restore-failed.txt` and the service goes on.
  """
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Backup, Files, Install, PGP, Refused}

  @request "service/restore.json"
  @failed "service/restore-failed.txt"

  def take!(home, package, revision) do
    path = Path.join(home, @request)
    if File.exists?(path), do: take!(home, path, package, revision)
    :ok
  end

  defp take!(home, path, package, revision) do
    state = Path.join(home, "state")
    File.rm(Path.join(home, @failed))
    asked = path |> Files.read!(4096) |> Jason.decode!()
    archive = archive_path(home, asked["archive"])
    unpacked_dir = Path.join(home, ".outside-restore-" <> Files.random(6))

    try do
      copy =
        if archive do
          Files.mkdir!(unpacked_dir)
          unpacked = PGP.decrypt_and_unpack!(archive, unpacked_dir, asked["key"] || "")
          need!(Backup.tag?(Path.basename(unpacked)), "invalid copy name in archive")
          unpacked
        else
          copy!(home, asked["copy"])
        end

      # Never persist the encryption password when recording `aside` for crash recovery.
      safe_asked = Map.delete(asked, "key")
      aside = Path.join(home, aside!(path, safe_asked))

      try do
        # Both exist when only the end of an earlier attempt is missing.
        unless File.exists?(state) and File.exists?(aside) do
          if File.exists?(state), do: File.rename!(state, aside)
          clean!(home)
          :ok = Backup.restore(copy, state, package)
        end

        Install.adopt!(state, revision, address(aside))
        IO.puts("Restored: " <> Path.basename(copy))
      rescue
        error ->
          back!(state, aside)
          reraise error, __STACKTRACE__
      end
    rescue
      error in Refused -> File.write!(Path.join(home, @failed), error.message)
      error -> File.write!(Path.join(home, @failed), "failed: #{inspect(error.__struct__)}")
    after
      if archive, do: File.rm(archive)
      File.rm_rf(unpacked_dir)
      File.rm(path)
    end
  end

  defp archive_path(_home, nil), do: nil

  defp archive_path(home, name) when is_binary(name) do
    need!(name == Path.basename(name) and name not in ["", ".", ".."], "unsafe archive path")
    path = Path.join([home, "service", name])
    need!(File.regular?(path), "outside archive file is missing")
    path
  end

  defp archive_path(_, _), do: raise(Refused, "unsafe archive path")

  defp copy!(home, name) do
    copy = Path.join([home, "copies", to_string(name)])
    need!(is_binary(name) and Backup.tag?(name) and File.dir?(copy), "there is no such copy")
    copy
  end

  # Written down before the data moves, so that a power cut never loses its place.
  defp aside!(path, asked) do
    name = asked["aside"] || "state-replaced-" <> Files.random(8)
    need!(name =~ ~r/\Astate-replaced-[0-9a-f]{16}\z/, "the request is damaged")
    unless asked["aside"], do: Files.atomic!(path, Jason.encode!(Map.put(asked, "aside", name)))
    name
  end

  # What stands in the place of the data while `aside` exists came from the copy.
  defp back!(state, aside) do
    if File.exists?(aside) do
      File.rm_rf!(state)
      File.rename!(aside, state)
    end
  end

  # The computer keeps its address, also when the copy came from another one.
  defp address(aside) do
    with {:ok, raw} <- File.read(Path.join(aside, "installation.json")),
         {:ok, %{"host" => ip, "clients" => clients, "port" => port}} <- Jason.decode(raw) do
      [ip: ip, clients: clients, port: port]
    else
      _ -> []
    end
  end

  defp clean!(home) do
    for name <- File.ls!(home),
        String.starts_with?(name, ".restore-"),
        do: File.rm_rf!(Path.join(home, name))
  end
end
