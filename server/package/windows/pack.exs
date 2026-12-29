# Build step of build.ps1: names the content of the package and puts it in its place.
alias PerimetrCloud.Files
alias PerimetrCloud.Office.Vendor
{:ok, _} = Application.ensure_all_started(:crypto)
{:ok, _} = Application.ensure_all_started(:jason)
stage = Path.expand(System.fetch_env!("PERIMETR_STAGE"))
part = Path.join(stage, "releases/part")
File.write!(Path.join(part, "office-engine"), Vendor.name() <> "\n")

files =
  for path <- Path.wildcard(part <> "/**", match_dot: true), File.regular?(path), into: %{},
    do: {Path.relative_to(path, part), Files.sha256_file!(path)}

for name <- Map.keys(files),
    Path.basename(name) in ~w(COOKIE setup.code credentials.json) or Path.extname(name) == ".key",
    do: raise("a file that must not be in the package: " <> name)

version = System.fetch_env!("PERIMETR_VERSION")
raw = Jason.encode!(%{format: 1, target: "windows-amd64", version: version, files: files})
File.write!(Path.join(part, "manifest.json"), raw)
name = raw |> Files.sha256() |> String.slice(0, 12)
package = Path.join([stage, "releases", name])
:ok = File.rename(part, package)
File.mkdir_p!(Path.join(stage, "service"))
File.write!(Path.join(stage, "service/release"), name)
source = Vendor.source()

for {key, value} <- [
      Build: name,
      EditorUrl: hd(source.urls),
      EditorSize: source.size,
      EditorHash: source.sha256,
      EditorName: Path.basename(Vendor.supplied(package))
    ],
    do: IO.puts("FIELD #{key}=#{value}")
