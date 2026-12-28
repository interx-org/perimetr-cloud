defmodule PerimetrCloud.PublicTest do
  # What the public repository and the people who use a server get to see.
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @source "https://github.com/interx-org/perimetr-cloud"

  test "no released file names the private repository" do
    folders =
      ~w(server/package server/base/lib server/base/priv server/base/config server/base/rel
                 server/base/mix.exs server/drive/lib server/drive/priv server/drive/mix.exs)

    files =
      for folder <- folders,
          path = Path.join(@root, folder),
          file <-
            if(File.dir?(path), do: Path.wildcard(path <> "/**", match_dot: true), else: [path]),
          File.regular?(file),
          do: file

    files = [Path.join(@root, "README.md"), Path.join(@root, "LICENSE") | files]
    assert length(files) > 50

    for file <- files, text = File.read!(file) do
      refute text =~ "github.com/interx-org/perimetr/", file
      # The import from Nextcloud was cancelled.
      refute text =~ ~r/nextcloud|perimetr import/i, file
    end

    assert File.read!(Path.join(@root, "server/package/build.sh")) =~ @source <> "/releases/"
    assert File.read!(Path.join(@root, "README.md")) =~ @source <> "/releases/"
  end

  test "the server needs no container engine, only its build does" do
    files =
      for folder <- ~w(server/base/lib server/base/config server/base/rel server/package),
          file <- Path.wildcard(Path.join([@root, folder, "**"]), match_dot: true),
          File.regular?(file),
          Path.basename(file) not in ["build.sh", "ui-static.json"],
          do: file

    for file <- files,
        do: refute(File.read!(file) =~ ~r/docker|containerd|podman/i, file)

    [guide, build] = @root |> Path.join("README.md") |> File.read!() |> String.split("## Сборка")
    refute guide =~ ~r/docker/i
    assert build =~ "Docker"
  end

  test "the editor of another company is named, with its licence and source" do
    text = File.read!(Path.join(@root, "server/package/THIRD-PARTY-NOTICES.md"))

    for part <- [
          "unmodified",
          "ONLYOFFICE",
          "AGPL-3.0",
          "https://github.com/ONLYOFFICE/DocumentServer/tree/v10.0.0"
        ],
        do: assert(text =~ part)
  end

  test "every page links to the source code, also before the sign-in" do
    for {view, data} <- [entry: "active", live: "", drive: "", error: {404, "error.home"}] do
      html = PerimetrBase.HTML.render(view, data, nil, nil, "", "", nil, "/")
      [_, footer] = String.split(html, "<footer>")
      assert footer =~ ~s(<a href="#{@source}")
      assert footer =~ "AGPL-3.0"
    end
  end
end
