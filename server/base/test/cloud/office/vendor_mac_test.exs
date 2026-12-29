defmodule PerimetrCloud.Office.VendorMacTest do
  # A tiny package of the vendor, unpacked by the programs of this Mac.
  use ExUnit.Case, async: false
  alias PerimetrCloud.{Files, Refused}
  alias PerimetrCloud.Office.Vendor

  @moduletag :mac

  @root "var/www/onlyoffice/documentserver"
  @old "/e/server/tools/../../core-fonts"
  @key Base.decode16!("a066d620149647fa9569b850b0414948", case: :lower)

  setup do
    # A space, as in "Application Support".
    top = Path.join(System.tmp_dir!(), "v " <> Files.random(4))
    for name <- ["", "home", "package"], do: Files.mkdir!(Path.join(top, name))
    on_exit(fn -> File.rm_rf!(top) end)
    ctx = %{top: top, home: Path.join(top, "home"), package: Path.join(top, "package")}
    package(ctx)
    ctx
  end

  defp write(folder, files) do
    for {name, text} <- files do
      path = Path.join(folder, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end
  end

  defp tar(args), do: {_, 0} = System.cmd("/usr/bin/tar", args, stderr_to_stdout: true)

  defp font(letter), do: String.duplicate(letter, 100)
  defp counted(text), do: <<byte_size(text)::little-32, text::binary>>

  # What our own package brings.
  defp package(ctx) do
    tools = Path.join(ctx.package, "office-tools")
    tree = Path.join(ctx.top, "ours")

    write(tree, %{
      "server/DocService/sources/server.js" => "server",
      "server/FileConverter/bin/a.framework/Versions/A/a" => "library",
      "server/FileConverter/bin/x2t" => "converter"
    })

    File.chmod!(Path.join(tree, "server/FileConverter/bin/x2t"), 0o755)
    File.ln_s!("Versions/A/a", Path.join(tree, "server/FileConverter/bin/a.framework/a"))

    write(tools, %{
      "node" => "node",
      "fonts/converter.js" =>
        ~s(window["__fonts_files"] = [\n"#{@old}/a.ttf",\n"#{@old}/b/b.ttc"\n];\nwindow["__fonts_infos"] = [\n["A",0]\n];\n),
      "fonts/browser.js" =>
        ~s(window["__fonts_files"] = [\n"000",\n"001"\n];\nwindow["__fonts_infos"] = [\n["A",0]\n];\n),
      "fonts/font_selection.bin" =>
        <<2::little-32>> <>
          counted("A") <>
          counted(@old <> "/a.ttf") <>
          <<7, 0>> <> counted("B") <> counted(@old <> "/b/b.ttc") <> <<9>>,
      "fonts/images/fonts_thumbnail.png" => "picture"
    })

    File.chmod!(Path.join(tools, "node"), 0o755)
    tar(["-cf", Path.join(tools, "server.tar"), "-C", tree, "server"])

    write(tree, %{
      "sdkjs/slide/themes/themes.js" => "ready",
      "sdkjs/common/Images/themes_thumbnail.png" => "ready"
    })

    tar(["-cf", Path.join(ctx.package, "office-themes.tar"), "-C", tree, "sdkjs"])
  end

  defp deb(ctx, changes \\ %{}) do
    tree = Path.join(ctx.top, "tree")
    site = "/var/www/onlyoffice/documentserver"

    settings = %{
      "log" => %{"filePath" => "/etc/onlyoffice/documentserver/log4js/production.json"},
      "runtimeConfig" => %{"filePath" => site <> "/../Data/runtime.json"},
      "static" => [%{"path" => site <> "/fonts", "age" => 7}]
    }

    files =
      Map.merge(
        %{
          "etc/onlyoffice/documentserver/default.json" => "{}",
          "etc/onlyoffice/documentserver/production-linux.json" => Jason.encode!(settings),
          "etc/onlyoffice/documentserver/log4js/production.json" => "{}",
          "#{@root}/core-fonts/a.ttf" => font("a"),
          "#{@root}/core-fonts/b/b.ttc" => font("b"),
          "#{@root}/server/DocService/docservice" => "for Linux",
          "#{@root}/web-apps/apps/api/documents/api.js.tpl" =>
            "const ver = '/1-{{HASH_POSTFIX}}';",
          "#{@root}/sdkjs/common/a" => "a",
          "#{@root}/dictionaries/a" => "a",
          "#{@root}/document-formats/a" => "a",
          "#{@root}/document-templates/a" => "a",
          "usr/bin/other" => "other"
        },
        changes
      )

    write(tree, for({name, text} <- files, text != nil, do: {name, text}))
    data = Path.join(ctx.top, "data.tar.xz")
    tar(["-cJf", data, "-C", tree, "."])
    File.write!(Path.join(ctx.top, "debian-binary"), "2.0\n")
    deb = Path.join(ctx.top, "editor.deb")
    tar(["--format=ar", "-cf", deb, "-C", ctx.top, "debian-binary", "data.tar.xz"])
    File.rm_rf!(tree)
    {deb, %{size: File.stat!(deb).size, sha256: Files.sha256_file!(deb)}}
  end

  defp engines(ctx), do: ctx.home |> Path.join("engine") |> File.ls!() |> Enum.sort()

  test "the package is the one for Linux, the preparation has a name of its own" do
    assert Vendor.source().size == 557_621_524
    assert Vendor.source().sha256 =~ ~r/\Ac841776e[0-9a-f]{56}\z/
    assert Vendor.name() =~ ~r/\A10\.0\.0-[0-9a-f]{12}\z/
  end

  test "both packages become one editor", ctx do
    {deb, source} = deb(ctx)
    assert Vendor.prepare!(ctx.home, ctx.package, deb, source) == :prepared
    assert engines(ctx) == [Vendor.name()]
    app = Path.join(Vendor.folder(ctx.home), "app")
    read = &File.read!(Path.join(app, &1))

    # The server and the converter are ours, the pages are those of the vendor.
    assert read.("server/DocService/docservice") == "node"
    assert read.("server/DocService/sources/server.js") == "server"
    assert read.("server/FileConverter/bin/a.framework/a") == "library"
    assert read.("sdkjs/common/a") == "a"
    assert read.("sdkjs/slide/themes/themes.js") == "ready"
    assert read.("sdkjs/common/Images/fonts_thumbnail.png") == "picture"
    assert read.("web-apps/apps/api/documents/api.js") =~ ~r/'\/1-[0-9a-f]{32}'/
    assert File.stat!(Path.join(app, "server/DocService/docservice")).mode |> rem(0o1000) == 0o700
    refute File.exists?(Path.join(Vendor.folder(ctx.home), "data.tar.xz"))

    # The lists name the fonts at their last place, not where they were made.
    fonts = Path.join(app, "core-fonts")
    list = read.("server/FileConverter/bin/AllFonts.js")
    assert list =~ ~s("#{fonts}/a.ttf") and list =~ ~s("#{fonts}/b/b.ttc")
    refute list =~ @old

    assert read.("server/FileConverter/bin/font_selection.bin") ==
             <<2::little-32>> <>
               counted("A") <>
               counted(fonts <> "/a.ttf") <>
               <<7, 0>> <> counted("B") <> counted(fonts <> "/b/b.ttc") <> <<9>>

    # Browsers get the fonts with a changed start.
    for {name, letter} <- [{"000", "a"}, {"001", "b"}] do
      <<head::binary-32, rest::binary>> = read.("fonts/" <> name)
      assert :crypto.exor(head, @key <> @key) <> rest == font(letter)
    end

    assert Jason.decode!(read.("config/production-mac.json")) == %{
             "log" => %{"filePath" => app <> "/config/log4js/production.json"},
             "runtimeConfig" => %{"filePath" => app <> "/Data/runtime.json"},
             "static" => [%{"path" => app <> "/fonts", "age" => 7}]
           }

    assert File.dir?(Path.join(app, "Data"))
    # Known already: the file is not even opened.
    assert Vendor.prepare!(ctx.home, ctx.package, "/nowhere", source) == :kept
  end

  test "another file is refused before anything is unpacked", ctx do
    {deb, source} = deb(ctx)

    assert_raise Refused, ~r/not the package of the vendor/, fn ->
      Vendor.prepare!(ctx.home, ctx.package, deb, %{source | sha256: String.duplicate("0", 64)})
    end

    refute File.exists?(Path.join(ctx.home, "engine"))
  end

  test "a missing part leaves nothing half ready", ctx do
    {deb, source} = deb(ctx, %{"#{@root}/core-fonts/b/b.ttc" => nil})
    assert_raise Refused, ~r/b\.ttc/, fn -> prepare(ctx, deb, source) end
    assert engines(ctx) == []

    # A selection that this preparation does not understand is not guessed.
    {deb, source} = deb(ctx)
    selection = Path.join(ctx.package, "office-tools/fonts/font_selection.bin")
    good = File.read!(selection)
    File.write!(selection, <<1::little-32>> <> @old <> "/a.ttf")
    assert_raise Refused, ~r/font/, fn -> prepare(ctx, deb, source) end
    assert engines(ctx) == []
    File.write!(selection, good)

    for name <- ["office-tools/server.tar", "office-themes.tar"] do
      path = Path.join(ctx.package, name)
      File.rename!(path, path <> ".away")
      assert_raise Refused, ~r/#{Path.basename(name)}/, fn -> prepare(ctx, deb, source) end
      assert engines(ctx) == []
      File.rename!(path <> ".away", path)
    end

    # As after a power cut.
    File.mkdir_p!(Path.join(ctx.home, "engine/.new-00/x"))
    assert prepare(ctx, deb, source) == :prepared
    assert engines(ctx) == [Vendor.name()]
  end

  defp prepare(ctx, deb, source), do: Vendor.prepare!(ctx.home, ctx.package, deb, source)
end
