defmodule PerimetrCloud.Outside do
  @moduledoc """
  Encrypted copies outside this server: on another disk or on another computer over SSH.

  Archives are standard OpenPGP AES-256 `tar.gpg` files, so a copy can be opened
  anywhere with `gpg -d | tar -x` without Perimetr. On Windows they are created
  directly without needing an external `gpg` installation.
  """
  import Kernel, except: [send: 2]
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Backup, Files, PGP, Refused}

  @path "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
  @ssh ~w(ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=20 -o ServerAliveInterval=30)
  @packages %{"gpg" => "gnupg", "ssh" => "openssh-client"}
  @packages_mac %{"gpg" => "gnupg", "ssh" => "openssh"}
  @day 86_400_000
  @digest "(if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi)"

  # Arguments: folder for the digests, copies, copy, key file, then the receiving command.
  # The digest is taken here, from the very bytes that leave this server.
  @pipeline """
  work=$1 copies=$2 tag=$3 key=$4; shift 4
  sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; }
  mkfifo "$work/pipe" || exit 1
  sha <"$work/pipe" >"$work/here" &
  COPYFILE_DISABLE=1 tar -C "$copies" -c "$tag" |
    gpg --batch --pinentry-mode loopback --passphrase-file "$key" \
      --symmetric --cipher-algo AES256 -o - |
    tee "$work/pipe" |
    "$@" >"$work/there"
  status=$?
  wait
  exit $status
  """

  @doc "Makes a copy now, sends it to `target` and only then remembers the place for every night."
  def configure(cfg, target, options \\ []) do
    cfg = plain(cfg)
    state = Path.join(cfg["home"], "state")
    need!(not File.exists?(Path.join(state, "data/setup.code")), "finish the first setup first")
    cfg = Map.put(cfg, "outside", target)
    # A wrong place must not cost a local copy.
    if builtin?(options), do: check_builtin!(cfg, options), else: check!(cfg, options)
    {:ok, done} = Keyword.get(options, :create, &Backup.create/2).(state, cfg["copies"])
    IO.puts("Copy ready: " <> done)
    Backup.prune(cfg["copies"], cfg["keep"])
    send(cfg, Path.basename(done), options)

    config = Path.join(cfg["home"], "config.json")
    kept = if File.exists?(config), do: config |> Files.read!(8192) |> Jason.decode!(), else: %{}
    Files.atomic!(config, Jason.encode!(Map.put(kept, "outside", target), pretty: true))
    IO.puts("Every nightly copy now also goes to " <> target)

    IO.puts(
      "Keep the password from #{key_path(cfg)} away from this server: " <>
        "without it these copies cannot be opened"
    )
  end

  @doc """
  Encrypts one finished copy and stores it outside. It appears there under its
  own name only after the checksum of the stored file matches.
  """
  def send(cfg, tag, options \\ []) do
    cfg = plain(cfg)
    need!(Backup.tag?(tag), "invalid copy name")
    if builtin?(options), do: send_builtin(cfg, tag, options), else: send_unix(cfg, tag, options)
  end

  defp builtin?(options),
    do: options[:engine] == :builtin or (options[:engine] == nil and Files.windows?())

  defp send_unix(cfg, tag, options) do
    %{run: run, folder: folder, path: path, where: where, there: there} = check!(cfg, options)

    series = "cloud-#{cluster(cfg)}-"
    name = "#{series}#{tag}.tar.gpg"
    part = ".part-" <> name
    there.("rm -f .part-#{series}*")

    store =
      "umask 077 && cat > #{part} && (sync -d #{part} 2>/dev/null || sync) && #{@digest} < #{part}"

    {program, args} = command(run, "cd #{folder} && " <> store)

    if not same_digest?(cfg, tag, [program | args], path, where) do
      there.("rm -f #{part}")
      raise Refused, where <> "damaged on the way"
    end

    there.("mv #{part} #{name} && (sync -d . 2>/dev/null || sync)")
    prune(there, series, cfg["keep"])
    record_outside!(cfg, name)
  end

  defp send_builtin(cfg, tag, options) do
    %{folder: folder, where: where} = check_builtin!(cfg, options)
    series = "cloud-#{cluster(cfg)}-"
    name = "#{series}#{tag}.tar.gpg"
    part = Path.join(folder, ".part-" <> name)
    final = Path.join(folder, name)

    for old <- File.ls!(folder),
        String.starts_with?(old, ".part-" <> series),
        do: File.rm(Path.join(folder, old))

    secret = cfg |> key!() |> Files.read!(4096)
    {:ok, sent_digest} = PGP.pack_and_encrypt!(cfg["copies"], tag, part, secret)
    if not Files.windows?(), do: File.chmod!(part, 0o600)

    stored_digest = Files.sha256_file!(part)

    if stored_digest != sent_digest do
      File.rm(part)
      raise Refused, where <> "damaged on the way"
    end

    File.rename!(part, final)
    Files.sync_dir!(folder)
    prune_builtin(folder, series, cfg["keep"])
    record_outside!(cfg, name)
  end

  defp record_outside!(cfg, name) do
    record = Jason.encode!(%{target: cfg["outside"], name: name})
    Files.atomic!(Path.join(cfg["home"], "outside.json"), record)
    IO.puts("Outside copy ready: " <> name)
  end

  defp check_builtin!(cfg, options) do
    target = cfg["outside"]
    where = "outside copy to #{target}: "

    need!(
      is_binary(target) and Path.type(target) == :absolute,
      "give the full path of the outside folder"
    )

    folder = Path.expand(target)
    need!(File.dir?(folder), where <> "folder does not exist")

    probe = Path.join(folder, ".probe-" <> Files.random(6))

    case File.write(probe, "") do
      :ok ->
        File.rm(probe)

      {:error, reason} ->
        raise Refused, where <> "cannot write to folder (#{:file.format_error(reason)})"
    end

    default_same = if Files.windows?(), do: &windows_same_disk?/2, else: &same_disk?/2
    same? = Keyword.get(options, :same_disk, default_same)

    need!(
      not same?.(folder, cfg["copies"]),
      "this folder is on the same disk as the server data; connect another disk"
    )

    %{folder: folder, where: where}
  end

  defp prune_builtin(folder, series, keep) when is_integer(keep) and keep > 0 do
    own = ~r/\A#{Regex.escape(series)}(.+)\.tar\.gpg\z/

    done =
      for line <- Enum.sort(File.ls!(folder)),
          [_, tag] <- [Regex.run(own, line)],
          Backup.tag?(tag),
          do: line

    for old <- Enum.drop(done, -keep), do: File.rm(Path.join(folder, old))
    :ok
  end

  # The place answers, can be written to and is not on the disk of the data.
  defp check!(cfg, options) do
    target = cfg["outside"]
    {run, folder} = place(target)
    path = options[:path] || @path
    where = "outside copy to #{target}: "
    for tool <- ["gpg", hd(run)], do: tool!(tool, path)

    there = fn command ->
      {program, args} = command(run, "cd #{folder} && " <> command)
      run!(program, args, path, where, 600_000)
    end

    there.("test -w .")
    same? = Keyword.get(options, :same_disk, &same_disk?/2)

    need!(
      hd(run) == "ssh" or not same?.(folder, cfg["copies"]),
      "this folder is on the same disk as the server data; " <>
        "connect another disk or use user@host:/folder"
    )

    %{run: run, folder: folder, path: path, where: where, there: there}
  end

  defp same_digest?(cfg, tag, receiver, path, where) do
    work = Path.join(cfg["home"], ".send-" <> Files.random(8))
    Files.mkdir!(work)

    try do
      args = ["-o", "pipefail", "-c", @pipeline, "-", work, cfg["copies"], tag, key!(cfg)]
      run!("bash", args ++ receiver, path, where, @day)
      [here, there] = for name <- ~w(here there), do: File.read!(Path.join(work, name))
      digest = here |> String.split() |> List.first()
      digest =~ ~r/\A[0-9a-f]{64}\z/ and List.first(String.split(there)) == digest
    after
      File.rm_rf!(work)
    end
  end

  defp prune(there, series, keep) when is_integer(keep) and keep > 0 do
    own = ~r/\A#{Regex.escape(series)}(.+)\.tar\.gpg\z/

    done =
      for line <- Enum.sort(String.split(there.("ls"), "\n")),
          [_, tag] <- [Regex.run(own, line)],
          Backup.tag?(tag),
          do: line

    case Enum.drop(done, -keep) do
      [] -> :ok
      old -> there.("rm -f " <> Enum.join(old, " "))
    end
  end

  @doc """
  `/folder` on another disk or `[user@]host:/folder` over SSH.
  Returns how to run a command there, and the folder.
  """
  def place(target) do
    host = "((?:[A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9][A-Za-z0-9.-]*):"

    case Regex.run(~r/\A(?:#{host})?(\/[A-Za-z0-9_.\/+-]+)\z/, target) do
      [_, "", folder] ->
        {["sh", "-c"], folder}

      [_, host, folder] ->
        {@ssh ++ [host], folder}

      nil ->
        raise Refused,
              "use /folder or user@host:/folder with plain Latin letters, digits and . _ + -"
    end
  end

  @doc "Whether two Windows paths reside on the same volume root."
  def windows_same_disk?(a, b) do
    volume_root(a) == volume_root(b)
  end

  defp volume_root(path) do
    norm = path |> to_string() |> String.replace("\\", "/") |> String.downcase()

    case Regex.run(~r/\A([a-z]:|\/\/[^\/]+\/[^\/]+)/, norm) do
      [_, root] -> root
      _ -> Path.split(Path.expand(path)) |> List.first() |> to_string() |> String.downcase()
    end
  end

  defp command([program | args], command), do: {program, args ++ [command]}

  defp run!(program, args, path, where, timeout) do
    options = [env: [{"PATH", path}], timeout: timeout, merge: true]

    case PerimetrCloud.System.run(program, args, options) do
      {output, 0} ->
        output

      {output, status} ->
        detail = output |> String.replace_invalid() |> String.trim() |> String.slice(-300..-1//1)
        reason = if status == :timeout, do: "no answer in time", else: "failed"
        raise Refused, where <> if(detail == "", do: reason, else: detail)
    end
  end

  defp tool!(tool, path) do
    install =
      if Files.mac?(),
        do: "brew install #{@packages_mac[tool] || tool}",
        else: "sudo apt install #{@packages[tool] || tool}"

    need!(
      :os.find_executable(to_charlist(tool), to_charlist(path)),
      "#{tool} is missing: #{install}"
    )
  end

  defp key_path(cfg), do: Path.join(cfg["home"], "copies.key")

  defp key!(cfg) do
    key = key_path(cfg)

    unless File.exists?(key) do
      secret = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      Files.atomic!(key, secret <> "\n")
    end

    key
  end

  defp cluster(cfg) do
    path = Path.join(cfg["home"], "state/installation.json")
    ident = path |> Files.read!(4096) |> Jason.decode!() |> Map.get("cluster")
    need!(is_binary(ident) and ident =~ ~r/\A[0-9A-Za-z]{1,40}\z/, "invalid copy name")
    ident
  end

  defp same_disk?(a, b), do: File.stat!(a).major_device == File.stat!(b).major_device
  defp plain(cfg), do: Map.new(cfg, fn {key, value} -> {to_string(key), value} end)
end
