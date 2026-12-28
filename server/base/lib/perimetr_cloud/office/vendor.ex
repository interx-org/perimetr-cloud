defmodule PerimetrCloud.Office.Vendor do
  @moduledoc """
  The editor itself: ONLYOFFICE Docs, the unchanged package of its vendor.

      <home>/engine/<version>-<digest>   unpacked and prepared once, then only read

  Our package does not contain it. `install.sh` downloads it from the vendor and
  `prepare!/4` puts it in place. The digest names the package and our preparation,
  so releases that need the same editor share one folder.
  """
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Refused, System}
  alias PerimetrCloud.Office.Sandbox

  @version "10.0.0"
  @source %{
    size: 557_621_524,
    sha256: "c841776e56f4987d38516f5718d7b87b89263436178a03a4bee29fd748a11c20",
    urls: [
      "https://github.com/ONLYOFFICE/DocumentServer/releases/download/v#{@version}/onlyoffice-documentserver_amd64.deb",
      "https://download.onlyoffice.com/repo/debian/pool/main/o/onlyoffice-documentserver/onlyoffice-documentserver_#{@version}_amd64.deb"
    ]
  }

  @script_path Path.join(__DIR__, "prepare.sh")
  @external_resource @script_path
  @script File.read!(@script_path)
  @digest Files.sha256(@source.sha256 <> @script)
  @name @version <> "-" <> String.slice(@digest, 0, 12)

  # What the editor needs from the package. The rest is for a system-wide service.
  @parts ["var/www/onlyoffice", "etc/onlyoffice"]
  @settings "etc/onlyoffice/documentserver/local.json"

  def source, do: @source
  def name, do: @name
  def folder(home), do: Path.join([home, "engine", @name])
  def ready?(home), do: File.dir?(folder(home))

  @doc "Options of the sandbox that show the editor, read-only, with these settings."
  def binds(home, settings) do
    Enum.flat_map(@parts, &["--ro-bind", Path.join(folder(home), &1), "/" <> &1]) ++
      ["--ro-bind", settings, "/" <> @settings]
  end

  @doc """
  Checks the package of the vendor, unpacks and prepares it. `:kept` if this was
  done before. The folder appears complete or not at all, also after a power cut.
  """
  def prepare!(home, package, deb, source \\ @source) do
    if ready?(home) do
      :kept
    else
      check!(deb, source)
      top = Path.join(home, "engine")
      unless File.exists?(top), do: Files.mkdir!(top)
      Files.private!(top)
      # Left by a preparation that was cut off.
      for name <- File.ls!(top), String.starts_with?(name, ".new-"), do: remove(top, name)
      new = ".new-" <> Files.random(6)

      try do
        fill!(Path.join(top, new), package, deb)
        File.rename!(Path.join(top, new), folder(home))
        Files.sync_dir!(top)
      rescue
        error ->
          remove(top, new)
          reraise error, __STACKTRACE__
      end

      :prepared
    end
  end

  defp check!(deb, %{size: size, sha256: sha256}) do
    need!(File.regular?(deb), "there is no file " <> deb)
    found = File.stat!(deb).size
    need!(found == size, "the package of the editor has #{found} of #{size} bytes")

    need!(
      Files.sha256_file!(deb) == sha256,
      "this file is not the package of the vendor: its SHA-256 is wrong"
    )
  end

  defp fill!(new, package, deb) do
    # Only the files. No script of the package ever runs.
    System.run!("dpkg-deb", ["-x", deb, new], timeout: 1_800_000)
    System.run!("chmod", ["-R", "u+rwX,go-w", new])
    File.chmod!(new, 0o700)
    # The settings of a start are mounted over this one.
    File.write!(Path.join(new, @settings), "{}\n")

    [site, _] = @parts
    themes = Path.join(package, "office-themes.tar")

    binds =
      ["--bind", Path.join(new, site), "/" <> site] ++
        if(File.exists?(themes), do: ["--ro-bind", themes, "/themes.tar"], else: [])

    command = ["/bin/bash", "-c", @script, "prepare", String.slice(@digest, 0, 32)]

    case Sandbox.once(binds, command, merge: true, timeout: 3_600_000) do
      {_, 0} ->
        :ok

      {output, status} ->
        detail = output |> String.trim() |> String.slice(-300..-1//1)
        raise Refused, "the editor could not be prepared (#{status}): #{detail}"
    end

    System.run!("sync", ["-f", new], timeout: 1_800_000)
  end

  @doc "Removes the editors that no release in this folder names."
  def prune(home) do
    used =
      for path <- Path.wildcard(Path.join(home, "releases/*/office-engine")),
          do: path |> File.read!() |> String.trim()

    top = Path.join(home, "engine")

    for name <- if(File.dir?(top), do: File.ls!(top), else: []),
        name =~ ~r/\A[0-9]+\.[0-9]+\.[0-9]+-[0-9a-f]{12}\z/ and name not in used,
        do: remove(top, name)

    :ok
  end

  # Under a name that no start uses, so that a half removed one is never taken.
  defp remove(top, ".new-" <> _ = name), do: File.rm_rf!(Path.join(top, name))

  defp remove(top, name) do
    old = ".new-" <> Files.random(6)
    File.rename!(Path.join(top, name), Path.join(top, old))
    remove(top, old)
  end
end
