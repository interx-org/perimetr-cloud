defmodule PerimetrCloud.Office.VendorTest do
  # A tiny package with programs that only leave files, in the real sandbox.
  use ExUnit.Case, async: false
  alias PerimetrCloud.{Files, Refused}
  alias PerimetrCloud.Office.Vendor

  @moduletag :linux

  @root "var/www/onlyoffice/documentserver"

  setup do
    top = Path.join(System.tmp_dir!(), "v" <> Files.random(4))
    for name <- ["", "home", "package"], do: Files.mkdir!(Path.join(top, name))
    on_exit(fn -> File.rm_rf!(top) end)
    home = Path.join(top, "home")
    %{top: top, home: home, package: Path.join(top, "package")}
  end

  defp deb(ctx, changes \\ %{}) do
    # The programs find out where they write from their own options.
    fonts = ~S"""
    #!/bin/sh
    echo "$@" >"$(dirname "$0")/asked"
    for a; do case $a in
      --allfonts*=*|--selection=*) echo x >"${a#*=}" ;;
      --output-web=*) echo font >"${a#*=}/000" ;;
    esac; done
    """

    files =
      %{
        "DEBIAN/control" =>
          "Package: p81\nVersion: 1\nArchitecture: all\nMaintainer: a <a@b>\nDescription: a\n",
        "DEBIAN/postinst" => "#!/bin/sh\ntouch #{ctx.top}/postinst\n",
        "etc/onlyoffice/documentserver/default.json" => "{}",
        "#{@root}/core-fonts/a.ttf" => "a",
        "#{@root}/server/tools/allfontsgen" => fonts,
        "#{@root}/server/tools/allthemesgen" =>
          "#!/bin/sh\necho drawn >>#{"/" <> @root}/sdkjs/slide/themes/themes.js\n" <>
            "echo x >/#{@root}/sdkjs/common/Images/themes_thumbnail.png\n",
        "#{@root}/server/FileConverter/bin/x2t" =>
          "#!/bin/sh\nfor k in word cell slide; do echo x >/#{@root}/sdkjs/$k/sdk-all.cache; done\n",
        "#{@root}/web-apps/apps/api/documents/api.js.tpl" => "const ver = '/1-{{HASH_POSTFIX}}';",
        "#{@root}/sdkjs/common/Images/a" => "",
        "#{@root}/sdkjs/slide/themes/a" => "",
        "#{@root}/sdkjs/word/a" => "",
        "#{@root}/sdkjs/cell/a" => ""
      }
      |> Map.merge(changes)

    tree = Path.join(ctx.top, "tree")

    for {name, text} <- files do
      path = Path.join(tree, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
      File.chmod!(path, if(text =~ ~r/\A#!/, do: 0o755, else: 0o644))
    end

    for dir <- Path.wildcard(Path.join(tree, "**")), File.dir?(dir), do: File.chmod!(dir, 0o755)
    File.chmod!(tree, 0o755)
    deb = Path.join(ctx.top, "editor.deb")

    {_, 0} =
      System.cmd("dpkg-deb", ["--root-owner-group", "-b", tree, deb], stderr_to_stdout: true)

    File.rm_rf!(tree)
    {deb, %{size: File.stat!(deb).size, sha256: Files.sha256_file!(deb)}}
  end

  defp engines(ctx), do: ctx.home |> Path.join("engine") |> File.ls!() |> Enum.sort()

  test "the pinned package is the one of the vendor" do
    assert Vendor.name() =~ ~r/\A10\.0\.0-[0-9a-f]{12}\z/
    assert Vendor.source().size == 557_621_524
    assert Vendor.source().sha256 =~ ~r/\Ac841776e[0-9a-f]{56}\z/
    for url <- Vendor.source().urls, do: assert(url =~ ~r{\Ahttps://.*onlyoffice.*\.deb\z})
  end

  test "is prepared once, completely, with the fonts of the package only", ctx do
    {deb, source} = deb(ctx)
    refute Vendor.ready?(ctx.home)
    assert Vendor.prepare!(ctx.home, ctx.package, deb, source) == :prepared
    assert Vendor.ready?(ctx.home)
    assert engines(ctx) == [Vendor.name()]
    root = Path.join(Vendor.folder(ctx.home), @root)
    asked = File.read!(Path.join(root, "server/tools/asked"))
    assert asked =~ "--use-system=false" and asked =~ "/core-fonts"
    api = File.read!(Path.join(root, "web-apps/apps/api/documents/api.js"))
    assert api =~ ~r/'\/1-[0-9a-f]{32}'/
    # The place for the settings of a start, which are mounted over it.
    assert File.exists?(Path.join(root, "../../../../etc/onlyoffice/documentserver/local.json"))
    # Three sizes were drawn; no script of the package ran.
    assert File.read!(Path.join(root, "sdkjs/slide/themes/themes.js")) == "drawn\ndrawn\ndrawn\n"
    refute File.exists?(Path.join(ctx.top, "postinst"))
    # Known already: the file is not even opened.
    assert Vendor.prepare!(ctx.home, ctx.package, "/nowhere", source) == :kept
  end

  test "takes ready pictures of the themes from our package", ctx do
    {deb, source} = deb(ctx)
    themes = Path.join(ctx.top, "sdkjs")
    File.mkdir_p!(Path.join(themes, "slide/themes"))
    File.mkdir_p!(Path.join(themes, "common/Images"))
    File.write!(Path.join(themes, "slide/themes/themes.js"), "ready")
    File.write!(Path.join(themes, "common/Images/themes_thumbnail.png"), "ready")
    tar = Path.join(ctx.package, "office-themes.tar")
    {_, 0} = System.cmd("tar", ["-cf", tar, "-C", ctx.top, "sdkjs"])
    Vendor.prepare!(ctx.home, ctx.package, deb, source)
    root = Path.join(Vendor.folder(ctx.home), @root)
    assert File.read!(Path.join(root, "sdkjs/slide/themes/themes.js")) == "ready"
  end

  test "another file is refused before anything is unpacked", ctx do
    {deb, source} = deb(ctx)
    size = source.size

    for {bad, text} <- [
          {%{source | size: size + 1}, "#{size} of #{size + 1} bytes"},
          {%{source | sha256: String.duplicate("0", 64)}, "not the package of the vendor"}
        ] do
      assert_raise Refused, ~r/#{text}/, fn ->
        Vendor.prepare!(ctx.home, ctx.package, deb, bad)
      end

      refute Vendor.ready?(ctx.home)
      refute File.exists?(Path.join(ctx.home, "engine"))
    end

    assert_raise Refused, ~r/there is no file/, fn ->
      Vendor.prepare!(ctx.home, ctx.package, "/nowhere/a.deb", source)
    end
  end

  test "a preparation that fails or was cut off leaves nothing half ready", ctx do
    {deb, source} = deb(ctx, %{"#{@root}/server/FileConverter/bin/x2t" => "#!/bin/sh\nexit 7\n"})
    assert_raise Refused, fn -> Vendor.prepare!(ctx.home, ctx.package, deb, source) end
    refute Vendor.ready?(ctx.home)
    assert engines(ctx) == []
    # As after a power cut.
    File.mkdir_p!(Path.join(ctx.home, "engine/.new-00/x"))
    {deb, source} = deb(ctx)
    Vendor.prepare!(ctx.home, ctx.package, deb, source)
    assert engines(ctx) == [Vendor.name()]
  end

  test "only engines that a release names are kept", ctx do
    for name <- ["1.0.0-aaaaaaaaaaaa", "2.0.0-bbbbbbbbbbbb", "3.0.0-cccccccccccc", "notes"],
        do: File.mkdir_p!(Path.join([ctx.home, "engine", name]))

    for {release, name} <- [
          {"aaaaaaaaaaaa", "1.0.0-aaaaaaaaaaaa"},
          {"bbbbbbbbbbbb", "3.0.0-cccccccccccc"}
        ] do
      dir = Path.join([ctx.home, "releases", release])
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "office-engine"), name <> "\n")
    end

    # A release from before has no such file.
    File.mkdir_p!(Path.join(ctx.home, "releases/cccccccccccc"))
    Vendor.prune(ctx.home)
    assert engines(ctx) == ["1.0.0-aaaaaaaaaaaa", "3.0.0-cccccccccccc", "notes"]
  end

  test "releases may stand apart from the data, and the present engine always stays", ctx do
    for name <- ["1.0.0-aaaaaaaaaaaa", "2.0.0-bbbbbbbbbbbb", Vendor.name(), ".new-00"],
        do: File.mkdir_p!(Path.join([ctx.home, "engine", name]))

    previous = Path.join(ctx.top, "programs/releases/aaaaaaaaaaaa")
    File.mkdir_p!(previous)
    File.write!(Path.join(previous, "office-engine"), "1.0.0-aaaaaaaaaaaa\n")
    Vendor.prune(ctx.home, Path.dirname(previous))
    assert engines(ctx) == ["1.0.0-aaaaaaaaaaaa", Vendor.name()]
  end
end
