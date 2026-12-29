defmodule PerimetrCloud.Office.VendorWindowsTest do
  # One small program in the place of all tools of the vendor, in the real container.
  use ExUnit.Case, async: false
  alias PerimetrCloud.{Files, Refused}
  alias PerimetrCloud.Office.{Container, Vendor}

  @moduletag :windows

  @tool ~S"""
  using System; using System.IO; using System.Linq;
  static class Tool
  {
      static int Main(string[] a)
      {
          string exe = System.Reflection.Assembly.GetExecutingAssembly().Location;
          string dir = Path.GetDirectoryName(exe);
          string name = Path.GetFileNameWithoutExtension(exe);
          if (name == "innoextract") return Unpack(exe, a);
          string app = Path.GetFullPath(Path.Combine(dir, name == "x2t" ? @"..\..\.." : @"..\.."));
          // The folder of the installation is three levels above and must stay closed.
          try { File.WriteAllText(Path.Combine(app, @"..\..\..\escaped-" + name), "x"); } catch (Exception) { }
          if (File.Exists(Path.Combine(app, "server", "fail-" + name))) { Console.WriteLine("no " + name); return 7; }
          if (name == "allfontsgen")
          {
              File.WriteAllLines(Path.Combine(dir, "asked"), a);
              if (!Directory.Exists(a[0].Substring("--input=".Length))) return 8;
              foreach (var one in a.Where(x => x.StartsWith("--allfonts") || x.StartsWith("--selection=")))
                  File.WriteAllText(one.Substring(one.IndexOf('=') + 1), "x");
              var web = a.First(x => x.StartsWith("--output-web="));
              File.WriteAllText(Path.Combine(web.Substring(web.IndexOf('=') + 1), "000"), "font");
          }
          if (name == "allthemesgen")
          {
              File.AppendAllText(Path.Combine(app, @"sdkjs\slide\themes\themes.js"), "drawn\n");
              File.WriteAllText(Path.Combine(app, @"sdkjs\common\Images\themes_thumbnail.png"), "x");
          }
          if (name == "x2t")
              foreach (var kind in new[] { "word", "cell", "slide" })
                  File.WriteAllText(Path.Combine(app, "sdkjs", kind, "sdk-all.cache"), File.ReadAllText(Path.Combine(dir, "msvcp140.dll")));
          return 0;
      }

      // The package is a list of `path|text`, where the text `@` stands for this program.
      static int Unpack(string exe, string[] a)
      {
          string to = a[Array.IndexOf(a, "--output-dir") + 1];
          var wanted = a.Where((x, i) => i > 0 && a[i - 1] == "--include").ToArray();
          foreach (var line in File.ReadAllLines(a.Last()))
          {
              var part = line.Split('|');
              if (!wanted.Any(w => part[0].StartsWith(w + "\\"))) continue;
              string path = Path.Combine(to, part[0]);
              Directory.CreateDirectory(Path.GetDirectoryName(path));
              if (part[1] == "@") File.Copy(exe, path); else File.WriteAllText(path, part[1]);
          }
          return 0;
      }
  }
  """

  setup_all do
    dir = Path.join(System.tmp_dir!(), "tool-" <> Files.random(4))
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "tool.cs"), @tool)

    csc =
      Path.join(System.fetch_env!("SystemRoot"), "Microsoft.NET/Framework64/v4.0.30319/csc.exe")

    {text, status} = System.cmd(csc, ["/nologo", "/out:tool.exe", "tool.cs"], cd: dir)
    assert {text, status} == {text, 0}
    %{tool: Path.join(dir, "tool.exe")}
  end

  setup ctx do
    top = System.tmp_dir!() |> Path.join("v" <> Files.random(4)) |> Path.expand()
    for name <- ["", "home", "package"], do: Files.mkdir!(Path.join(top, name))
    tools = Path.join(top, "package/office-tools")
    File.mkdir_p!(tools)
    File.cp!(ctx.tool, Path.join(tools, "innoextract.exe"))
    File.write!(Path.join(tools, "msvcp140.dll"), "runtime")
    home = Path.join(top, "home")

    on_exit(fn ->
      Container.forget(home)
      File.rm_rf!(top)
    end)

    %{top: top, home: home, package: Path.join(top, "package")}
  end

  defp setup_exe(ctx, more \\ []) do
    lines =
      [
        "app\\server\\tools\\allfontsgen.exe|@",
        "app\\server\\tools\\allthemesgen.exe|@",
        "app\\server\\FileConverter\\bin\\x2t.exe|@",
        "app\\server\\DocService\\docservice.exe|editor",
        "app\\config\\default.json|{}",
        "app\\core-fonts\\a.ttf|a",
        "app\\web-apps\\apps\\api\\documents\\api.js.tpl|const ver = '/1-{{HASH_POSTFIX}}';",
        "app\\sdkjs\\common\\Images\\a|",
        "app\\sdkjs\\slide\\themes\\a|",
        "app\\sdkjs\\word\\a|",
        "app\\sdkjs\\cell\\a|",
        "app\\pgsql\\bin\\postgres.exe|not needed",
        "app\\nginx\\nginx.exe|not needed"
      ] ++ more

    exe = Path.join(ctx.top, "editor.exe")
    File.write!(exe, Enum.join(lines, "\r\n"))
    {exe, %{size: File.stat!(exe).size, sha256: Files.sha256_file!(exe)}}
  end

  defp engines(ctx), do: ctx.home |> Path.join("engine") |> File.ls!() |> Enum.sort()

  test "the pinned package is the one of the vendor for Windows" do
    assert Vendor.name() =~ ~r/\A10\.0\.0-[0-9a-f]{12}\z/
    assert Vendor.source().size == 916_210_008
    assert Vendor.source().sha256 =~ ~r/\A5106656f[0-9a-f]{56}\z/
    for url <- Vendor.source().urls, do: assert(url =~ ~r{\Ahttps://.*ONLYOFFICE.*\.exe\z})
  end

  test "is prepared once, completely, and closed for the editor", ctx do
    {exe, source} = setup_exe(ctx)
    refute Vendor.ready?(ctx.home)
    assert Vendor.prepare!(ctx.home, ctx.package, exe, source) == :prepared
    assert Vendor.ready?(ctx.home)
    assert engines(ctx) == [Vendor.name()]
    assert File.ls!(Vendor.folder(ctx.home)) == ["app"]
    app = Path.join(Vendor.folder(ctx.home), "app")
    refute File.exists?(Path.join(app, "pgsql"))
    refute File.exists?(Path.join(app, "nginx"))

    # Relative, so that neither the name of the user nor a folder gets into the files.
    asked = File.read!(Path.join(app, "server/tools/asked"))
    assert asked =~ "--use-system=false" and asked =~ "--input=..\\..\\core-fonts"
    refute asked =~ ~r/[a-z]:/i
    assert File.read!(Path.join(app, "fonts/000")) == "font"
    assert File.read!(Path.join(app, "sdkjs/word/sdk-all.cache")) == "runtime"
    assert File.read!(Path.join(app, "sdkjs/slide/themes/themes.js")) == "drawn\ndrawn\ndrawn\n"
    api = File.read!(Path.join(app, "web-apps/apps/api/documents/api.js"))
    assert api =~ ~r/'\/1-[0-9a-f]{32}'/
    assert Path.wildcard(Path.join(ctx.home, "escaped*")) == []

    # The container of the editor has no right to write here.
    cache = Path.join(app, "sdkjs/word/sdk-all.cache")
    File.rm!(cache)
    x2t = Path.join(app, "server/FileConverter/bin/x2t.exe")
    {_, status} = Container.once(ctx.home, [app: app], [x2t], merge: true)
    assert status != 0
    refute File.exists?(cache)

    # Known already: the file is not even opened.
    assert Vendor.prepare!(ctx.home, ctx.package, "c:/nowhere", source) == :kept
  end

  test "takes ready pictures of the themes from our package", ctx do
    {exe, source} = setup_exe(ctx)

    files =
      for name <- ["sdkjs/slide/themes/themes.js", "sdkjs/common/Images/themes_thumbnail.png"],
          do: {String.to_charlist(name), "ready"}

    tar = Path.join(ctx.package, "office-themes.tar")
    :ok = :erl_tar.create(String.to_charlist(tar), files)
    Vendor.prepare!(ctx.home, ctx.package, exe, source)
    app = Path.join(Vendor.folder(ctx.home), "app")
    assert File.read!(Path.join(app, "sdkjs/slide/themes/themes.js")) == "ready"
  end

  test "another file is refused before anything is unpacked", ctx do
    {exe, source} = setup_exe(ctx)
    bad = %{source | sha256: String.duplicate("0", 64)}

    assert_raise Refused, ~r/not the package of the vendor/, fn ->
      Vendor.prepare!(ctx.home, ctx.package, exe, bad)
    end

    refute File.exists?(Path.join(ctx.home, "engine"))
  end

  test "a preparation that fails or was cut off leaves nothing half ready", ctx do
    {exe, source} = setup_exe(ctx, ["app\\server\\fail-x2t|"])

    assert_raise Refused, ~r/could not be prepared \(7\): no x2t/, fn ->
      Vendor.prepare!(ctx.home, ctx.package, exe, source)
    end

    refute Vendor.ready?(ctx.home)
    assert engines(ctx) == []
    # As after a power cut.
    File.mkdir_p!(Path.join(ctx.home, "engine/.new-00/x"))
    {exe, source} = setup_exe(ctx)
    Vendor.prepare!(ctx.home, ctx.package, exe, source)
    assert engines(ctx) == [Vendor.name()]
  end
end
