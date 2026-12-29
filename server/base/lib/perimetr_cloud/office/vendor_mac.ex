defmodule PerimetrCloud.Office.VendorMac do
  @moduledoc """
  The preparation of the vendor's package on macOS, see `Vendor`.

  The vendor has no server for macOS. The pages for browsers, fonts and dictionaries
  come from its package for Linux, which `tar` of the system unpacks. Our own package
  brings the rest in `office-tools`:

      node         the runtime of the server
      server.tar   the server, built from the source of the vendor, and the converter
                   of its desktop editors for macOS
      fonts/       the lists of the fonts, made by the tools of the vendor on Linux

  No program of either package runs here.
  """
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, System}

  # A change of the preparation gives the folder of the editor another name, and so
  # does a change of these files, from which `office-tools` is built.
  @external_resource __ENV__.file
  @code Files.sha256(File.read!(__ENV__.file))
  @sources %{
    node: "a729e07b7a04780eaf657544ab0a6d6c25a64a06f835cbc4caf50d9fe4126e14",
    server: "6658c860e330c0c0e89394e217aa493fb1d675e9caea53fc86fbc9679e6004ae",
    desktop: "9095cc8c46f1206237d690c7e146fada0d72dbf7f40c035cd5fd218b680c2deb"
  }

  @tar "/usr/bin/tar"
  @site "/var/www/onlyoffice/documentserver"
  @settings "/etc/onlyoffice/documentserver"
  @parts ~w(sdkjs web-apps core-fonts dictionaries document-formats document-templates)

  @bin "server/FileConverter/bin"
  @api "web-apps/apps/api/documents/api.js"
  @made [
    "server/DocService/docservice",
    "server/DocService/sources/server.js",
    "#{@bin}/x2t",
    "#{@bin}/AllFonts.js",
    "#{@bin}/font_selection.bin",
    "sdkjs/common/AllFonts.js",
    "sdkjs/slide/themes/themes.js",
    "sdkjs/common/Images/themes_thumbnail.png",
    "sdkjs/common/Images/fonts_thumbnail.png",
    "config/default.json",
    "config/production-mac.json",
    @api
  ]

  # Where the lists of our package say that the fonts are.
  @listed "/e/server/tools/../../core-fonts"
  # The pages expect the first 32 bytes of a font changed with this, twice.
  @key Base.decode16!("a066d620149647fa9569b850b0414948", case: :lower)

  def code, do: @code

  @doc "The SHA-256 of the files from which `office-tools` is built."
  def sources, do: @sources

  @doc """
  Fills the folder `new`, which does not exist yet and will be renamed to `final`.
  `build` names the content.
  """
  def fill!(new, final, package, deb, build) do
    tools = Path.join(package, "office-tools")
    themes = Path.join(package, "office-themes.tar")

    for path <- [Path.join(tools, "node"), Path.join(tools, "server.tar"), themes],
        do: need!(File.regular?(path), "there is no file " <> path)

    Files.mkdir!(new)
    app = Path.join(new, "app")
    for name <- ["", "config", "Data", "fonts"], do: Files.mkdir!(Path.join(app, name))

    unpack!(new, app, deb)
    for tar <- [Path.join(tools, "server.tar"), themes], do: tar!(["-xf", tar, "-C", app])

    # A copy of its own for every installation: `SandboxMac` finds the editor by it.
    node = Path.join(app, "server/DocService/docservice")
    System.run!("/bin/cp", ["-c", Path.join(tools, "node"), node])

    last = Path.join(final, "app")
    fonts!(app, Path.join(tools, "fonts"), Path.join(last, "core-fonts"))
    settings!(app, last)

    # The build prefix of all addresses, see prepare.sh.
    api = Path.join(app, @api)
    File.write!(api, String.replace(File.read!(api <> ".tpl"), "{{HASH_POSTFIX}}", build))

    for name <- @made do
      made = File.stat(Path.join(app, name))

      need!(
        match?({:ok, %{type: :regular, size: size}} when size > 0, made),
        "the editor could not be prepared: there is no " <> name
      )
    end

    System.run!("/bin/chmod", ["-R", "u+rwX,go-rwx", new])
    System.run!("/bin/sync", [], timeout: 1_800_000)
  end

  # A package of Debian holds an archive with the files. No script of it ever runs.
  defp unpack!(new, app, deb) do
    data = Path.join(new, "data.tar.xz")
    tar!(["-xf", deb, "-C", new, "data.tar.xz"])
    parts = for part <- @parts, do: ".#{@site}/#{part}"
    tar!(["-xf", data, "-C", app, "--strip-components", "5" | parts])
    config = Path.join(app, "config")
    tar!(["-xf", data, "-C", config, "--strip-components", "4", "." <> @settings])
    File.rm!(data)
  end

  defp tar!(args), do: System.run!(@tar, args, timeout: 1_800_000)

  defp fonts!(app, lists, place) do
    list = File.read!(Path.join(lists, "converter.js"))
    browser = File.read!(Path.join(lists, "browser.js"))
    fonts = names(list, ~r/^"#{Regex.escape(@listed)}\/([^"]+)"/m)
    numbers = names(browser, ~r/^"([0-9]+)"/m)

    need!(
      fonts != [] and length(fonts) == length(numbers),
      "the lists of the fonts do not belong together"
    )

    for {font, number} <- Enum.zip(fonts, numbers) do
      path = Path.join([app, "core-fonts", Files.relative!(font)])
      need!(File.regular?(path), "the editor could not be prepared: there is no font " <> font)
      <<head::binary-32, rest::binary>> = File.read!(path)
      changed = :crypto.exor(head, @key <> @key)
      File.write!(Path.join([app, "fonts", number]), [changed, rest])
    end

    # The path is part of a script here, in quotes.
    quoted = place |> Jason.encode!() |> String.slice(1..-2//1)
    File.write!(Path.join([app, @bin, "AllFonts.js"]), String.replace(list, @listed, quoted))
    File.write!(Path.join(app, "sdkjs/common/AllFonts.js"), browser)
    selection = File.read!(Path.join(lists, "font_selection.bin"))
    File.write!(Path.join([app, @bin, "font_selection.bin"]), counted!(selection, place))

    images = Path.join(lists, "images")
    to = Path.join(app, "sdkjs/common/Images")
    for name <- File.ls!(images), do: File.cp!(Path.join(images, name), Path.join(to, name))
  end

  # Only the list of the files: later lists name other things.
  defp names(list, pattern) do
    [files | _] = String.split(list, ~s(window["__fonts_infos"]), parts: 2)
    for [_, name] <- Regex.scan(pattern, files), do: name
  end

  # Before every path stands its length, 4 bytes.
  defp counted!(data, place) do
    [first | rest] = :binary.split(data, @listed, [:global])
    need!(rest != [], "the selection of the fonts names no font")
    change = byte_size(place) - byte_size(@listed)

    {last, made} =
      Enum.reduce(rest, {first, []}, fn part, {before, made} ->
        size = byte_size(before) - 4
        need!(size >= 0, "the selection of the fonts has another form")
        <<kept::binary-size(^size), count::little-32>> = before
        name = count - byte_size(@listed)

        need!(
          name in 1..1000 and name <= byte_size(part),
          "the selection of the fonts has another form"
        )

        {part, [made, kept, <<count + change::little-32>>, place]}
      end)

    [made, last]
  end

  # The settings for Linux with the folders of this installation.
  defp settings!(app, last) do
    config = Path.join(app, "config")
    linux = config |> Path.join("production-linux.json") |> File.read!() |> Jason.decode!()
    mac = Jason.encode!(moved(linux, last), pretty: true)
    File.write!(Path.join(config, "production-mac.json"), mac)
  end

  defp moved(%{} = map, last), do: Map.new(map, fn {k, v} -> {k, moved(v, last)} end)
  defp moved(list, last) when is_list(list), do: Enum.map(list, &moved(&1, last))

  defp moved(text, last) when is_binary(text) do
    cond do
      rest = after_prefix(text, @site <> "/../Data") -> last <> "/Data" <> rest
      rest = after_prefix(text, @site) -> last <> rest
      rest = after_prefix(text, @settings) -> last <> "/config" <> rest
      true -> text
    end
  end

  defp moved(other, _), do: other

  defp after_prefix(text, prefix) do
    if String.starts_with?(text, prefix <> "/"),
      do: binary_part(text, byte_size(prefix), byte_size(text) - byte_size(prefix))
  end
end
