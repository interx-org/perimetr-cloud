defmodule PerimetrCloud.BuildMacTest do
  # The refusals and pinned hashes of macos/build.sh.
  use ExUnit.Case, async: true
  @moduletag :unix
  alias PerimetrCloud.Files
  alias PerimetrCloud.Office.VendorMac

  @build Path.expand("../../../package/macos/build.sh", __DIR__)

  setup do
    top = Path.join(System.tmp_dir!(), "buildmac-" <> Files.random(6))
    Files.mkdir!(top)
    on_exit(fn -> File.rm_rf!(top) end)
    for name <- ~w(bin cache), do: File.mkdir!(Path.join(top, name))

    for {name, text} <- [
          uname: ~S([ "${1-}" = -s ] && echo Darwin || echo arm64),
          curl: ~S(for a; do [ "$prev" = -o ] && out=$a; prev=$a; done; echo other >"$out")
        ] do
      path = Path.join(top, "bin/#{name}")
      File.write!(path, "#!/bin/sh\n" <> text <> "\n")
      File.chmod!(path, 0o700)
    end

    if shasum = System.find_executable("shasum") do
      File.ln_s!(shasum, Path.join(top, "bin/shasum"))
    else
      path = Path.join(top, "bin/shasum")
      File.write!(path, "#!/bin/sh\nexec #{System.find_executable("sha256sum")} \"$3\"\n")
      File.chmod!(path, 0o700)
    end

    %{top: top, out: Path.join(top, "out"), cache: Path.join(top, "cache")}
  end

  defp build(ctx, extra_path \\ ":/usr/bin:/bin") do
    env = [
      {"PATH", Path.join(ctx.top, "bin") <> extra_path},
      {"PERIMETR_BUILD_CACHE", ctx.cache}
    ]

    System.cmd("bash", [@build, ctx.out], env: env, stderr_to_stdout: true)
  end

  test "pins the exact editor sources named in VendorMac and AllFonts.js in Assets" do
    assert File.exists?(@build), "macos/build.sh is missing"
    text = File.read!(@build)

    for {part, sha256} <- VendorMac.sources() do
      assert text =~ sha256, "missing pinned hash for #{part}"
    end

    assert text =~ "86456c0ed99d2466524eaa074db6580cf7d748b91042e252c83eaca9a9d216e7"
    assert text =~ PerimetrCloud.Office.Assets.pins({:unix, :darwin})["/sdkjs/common/AllFonts.js"]

    assert text =~
             "--strip-components 8 ./var/www/onlyoffice/documentserver/server/FileConverter/bin/DoctRenderer.config"

    assert text =~ "../../../sdkjs"
    assert text =~ "const buildVersion = '10.0.0';"
    assert text =~ "const buildNumber = 169;"
  end

  test "a download with another hash is refused and leaves no half package", ctx do
    assert File.exists?(@build), "macos/build.sh is missing"
    tgz = Path.join(ctx.cache, "postgres.tar.gz")
    File.write!(tgz, "damaged")
    assert {text, 1} = build(ctx)
    assert text =~ "pinned hash"
    assert File.read!(tgz) == "damaged"
    assert File.ls!(ctx.cache) == ["postgres.tar.gz"]
    refute File.exists?(ctx.out)
  end

  test "an existing folder is never overwritten and another system is refused", ctx do
    assert File.exists?(@build), "macos/build.sh is missing"
    File.mkdir!(ctx.out)
    assert {text, 1} = build(ctx)
    assert text =~ "already exists"
    assert File.ls!(ctx.out) == []

    File.rmdir!(ctx.out)
    File.write!(Path.join(ctx.top, "bin/uname"), "#!/bin/sh\necho Linux\n")
    assert {text, 1} = build(ctx)
    assert text =~ "macOS"
    refute File.exists?(ctx.out)
  end

  test "strips bundled Python, LLVM JIT and build files from the macOS PostgreSQL archive", ctx do
    pg = Path.join(ctx.top, "pgsrc/postgresql-18.7.0-aarch64-apple-darwin")

    for dir <- ~w(bin share lib/python3.13 lib/bitcode lib/pgxs lib/pkgconfig) do
      File.mkdir_p!(Path.join(pg, dir))
    end

    for bin <- ~w(postgres pg_dump pg_restore ecpg),
        do: File.write!(Path.join([pg, "bin", bin]), "bin")

    File.write!(Path.join(pg, "share/postgres.bki"), "bki")

    for lib <- ~w(
          libpq.5.dylib libcrypto.3.dylib libssl.3.dylib liblz4.1.dylib libzstd.1.dylib
          plpgsql.dylib plpython3.dylib hstore_plpython3.dylib Python
          libLLVM.dylib llvmjit.dylib llvmjit_types.bc libecpg.a
        ) do
      File.write!(Path.join([pg, "lib", lib]), "lib")
    end

    File.write!(Path.join(pg, "lib/python3.13/os.py"), "import sys")
    File.write!(Path.join(pg, "lib/bitcode/index.bc"), "bc")
    File.write!(Path.join(pg, "lib/pgxs/Makefile"), "all:")

    tgz = Path.join(ctx.cache, "postgres.tar.gz")

    {_, 0} =
      System.cmd("tar", [
        "-czf",
        tgz,
        "-C",
        Path.dirname(pg),
        Path.basename(pg)
      ])

    pg_sha = "86456c0ed99d2466524eaa074db6580cf7d748b91042e252c83eaca9a9d216e7"
    shasum_bin = Path.join(ctx.top, "bin/shasum")
    File.rm_rf!(shasum_bin)

    File.write!(
      shasum_bin,
      "#!/bin/sh\n[ \"$3\" = \"#{tgz}\" ] && echo \"#{pg_sha}  $3\" || echo \"other  $3\"\n"
    )

    File.chmod!(shasum_bin, 0o700)

    for tool <- ~w(erl hdiutil install_name_tool codesign) do
      p = Path.join([ctx.top, "bin", tool])
      File.write!(p, "#!/bin/sh\nexit 0\n")
      File.chmod!(p, 0o700)
    end

    listed = Path.join(ctx.top, "pg-listed")
    mix_bin = Path.join(ctx.top, "bin/mix")

    File.write!(
      mix_bin,
      "#!/bin/sh\nfind \"#{ctx.out}\"/.work-*/perimetr-cloud -type f | sort >\"#{listed}\"\nexit 1\n"
    )

    File.chmod!(mix_bin, 0o700)

    assert {_, _} = build(ctx)
    files = File.read!(listed)
    assert files =~ "/postgres/bin/postgres"
    assert files =~ "/postgres/lib/plpgsql.dylib"
    assert files =~ "/dump/lib/libpq.5.dylib"

    for unwanted <- ~w(python3.13 os.py /Python plpython LLVM llvmjit bitcode pgxs pkgconfig ecpg) do
      refute files =~ unwanted, "unwanted file remained in packaged postgres: #{unwanted}"
    end
  end
end
