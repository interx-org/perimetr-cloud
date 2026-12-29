defmodule PerimetrCloud.Office.VendorWindows do
  @moduledoc """
  The preparation of the vendor's package on Windows, see `Vendor`.

  The setup program of the vendor never runs: `innoextract` from our package takes
  the files out of it. The tools of the vendor then run in a container that is used
  only for this, so the container of the editor has no right to write here.
  """
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Refused}
  alias PerimetrCloud.Office.Container

  # A change of the preparation gives the folder of the editor another name.
  @external_resource __ENV__.file
  @code Files.sha256(String.replace(File.read!(__ENV__.file), "\r\n", "\n"))

  # Not its database, web server, examples and services.
  @parts ~w(server sdkjs web-apps core-fonts dictionaries config document-formats
            document-templates license LICENSE.txt 3rd-Party.txt)

  @bin "server/FileConverter/bin"
  @api "web-apps/apps/api/documents/api.js"
  @made [
    "#{@bin}/AllFonts.js",
    "#{@bin}/font_selection.bin",
    "sdkjs/common/AllFonts.js",
    "sdkjs/slide/themes/themes.js",
    "sdkjs/common/Images/themes_thumbnail.png",
    "sdkjs/word/sdk-all.cache",
    "sdkjs/cell/sdk-all.cache",
    "sdkjs/slide/sdk-all.cache",
    @api
  ]

  # All paths are relative to server/DocService, where the editor runs too. So the
  # name of the user does not get into the files.
  @fonts [
    ~S(--input=..\..\core-fonts),
    ~S(--allfonts-web=..\..\sdkjs\common\AllFonts.js),
    ~S(--allfonts=..\FileConverter\bin\AllFonts.js),
    ~S(--images=..\..\sdkjs\common\Images),
    ~S(--selection=..\FileConverter\bin\font_selection.bin),
    ~S(--output-web=..\..\fonts),
    "--use-system=false",
    "--use-system-user-fonts=false"
  ]
  @themes [
    ~S(--converter-dir=..\FileConverter\bin),
    ~S(--src=..\..\sdkjs\slide\themes),
    ~S(--output=..\..\sdkjs\common\Images)
  ]
  @sizes [
    [],
    ["--postfix=ios", "--params=280,224"],
    ["--postfix=android", "--params=280,224"]
  ]

  def code, do: @code

  @doc "Fills the folder `new`, which does not exist yet. `build` names the content."
  def fill!(new, package, setup, build) do
    Files.mkdir!(new)
    app = Path.join(new, "app")
    tools = Path.join(package, "office-tools")
    unpack!(new, tools, setup)

    # The runtime of Microsoft, which the setup program would install for everybody.
    for dll <- Path.wildcard(Path.join(tools, "*.dll")),
        do: File.cp!(dll, Path.join([app, @bin, Path.basename(dll)]))

    # The build prefix of all addresses, see prepare.sh.
    api = Path.join(app, @api)
    text = File.read!(api <> ".tpl")
    File.write!(api, String.replace(text, "{{HASH_POSTFIX}}", build))

    File.mkdir_p!(Path.join(app, "fonts"))
    themes = Path.join(package, "office-themes.tar")
    ready = File.exists?(themes)

    if ready do
      result = :erl_tar.extract(String.to_charlist(themes), cwd: String.to_charlist(app))
      need!(result == :ok, "the pictures of the themes could not be unpacked")
    end

    try do
      tool!(new, "server/tools/allfontsgen.exe", @fonts)

      unless ready,
        do: for(size <- @sizes, do: tool!(new, "server/tools/allthemesgen.exe", @themes ++ size))

      tool!(new, "#{@bin}/x2t.exe", ["-create-js-cache"])
    after
      Container.forget(new)
    end

    # What Windows made for the container.
    with {:error, reason} <- Container.erase(Path.join(new, "Packages")),
         do: raise(Refused, "the editor could not be prepared: #{reason}")

    for name <- @made do
      made = File.lstat(Path.join(app, name))

      need!(
        match?({:ok, %{type: :regular, size: size}} when size > 0, made),
        "the editor could not be prepared: there is no " <> name
      )
    end

    sync!(new)
  end

  defp unpack!(new, tools, setup) do
    parts = Enum.flat_map(@parts, &["--include", "app\\" <> &1])
    args = ["--silent", "--extract", "--output-dir", native(new)] ++ parts ++ [native(setup)]
    program = Path.join(tools, "innoextract.exe")
    need!(File.regular?(program), "there is no file " <> program)
    PerimetrCloud.System.run!(program, args, timeout: 1_800_000)
  end

  # `new` in the place of the installation: a container with a name of its own.
  defp tool!(new, program, args) do
    app = Path.join(new, "app")
    root = System.fetch_env!("SystemRoot")
    path = [Path.join(app, @bin), Path.join(root, "System32"), root]

    places = [
      work: new,
      cd: Path.join(app, "server/DocService"),
      env: [{"PATH", Enum.map_join(path, ";", &native/1)}]
    ]

    command = [Path.join(app, program) | args]

    case Container.once(new, places, command, merge: true, timeout: 3_600_000) do
      {_, 0} ->
        :ok

      {output, status} ->
        detail = output |> String.trim() |> String.slice(-300..-1//1)
        raise Refused, "the editor could not be prepared (#{status}): #{detail}"
    end
  end

  # Windows has no command for one folder, and for a disk only an administrator may.
  defp sync!(folder) do
    folder
    |> files()
    |> Task.async_stream(&sync_file!/1, max_concurrency: 16, ordered: false, timeout: 600_000)
    |> Stream.run()
  end

  defp files(folder) do
    Enum.flat_map(File.ls!(folder), fn name ->
      path = Path.join(folder, name)

      case File.lstat!(path).type do
        :directory -> files(path)
        :regular -> [path]
        _ -> raise Refused, "the editor could not be prepared: a link at " <> path
      end
    end)
  end

  defp sync_file!(path) do
    {:ok, file} = :file.open(path, [:append, :raw, :binary])
    :ok = :file.sync(file)
    :ok = :file.close(file)
  end

  defp native(path), do: String.replace(path, "/", "\\")
end
