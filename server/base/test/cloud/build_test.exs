defmodule PerimetrCloud.BuildTest do
  # The refusals of build.sh; the finished package itself is checked by every install.
  use ExUnit.Case, async: true
  @moduletag :unix
  alias PerimetrCloud.Files

  @build Path.expand("../../../package/build.sh", __DIR__)

  setup do
    top = Path.join(System.tmp_dir!(), "build-" <> Files.random(6))
    Files.mkdir!(top)
    on_exit(fn -> File.rm_rf!(top) end)
    for name <- ~w(bin cache), do: File.mkdir!(Path.join(top, name))

    for {name, text} <- [
          curl: ~S(for a; do [ "$prev" = -o ] && out=$a; prev=$a; done; echo other >"$out"),
          docker: "echo docker >>\"$0.log\"; exit 1"
        ] do
      path = Path.join(top, "bin/#{name}")
      File.write!(path, "#!/bin/sh\n" <> text <> "\n")
      File.chmod!(path, 0o700)
    end

    %{top: top, out: Path.join(top, "out"), cache: Path.join(top, "cache")}
  end

  defp build(ctx) do
    env = [
      {"PATH", Path.join(ctx.top, "bin") <> ":/usr/bin:/bin"},
      {"PERIMETR_BUILD_CACHE", ctx.cache}
    ]

    System.cmd("bash", [@build, ctx.out], env: env, stderr_to_stdout: true)
  end

  test "a download with another hash is refused, not kept, and leaves no half package", ctx do
    # A damaged cached file is fetched again rather than trusted.
    jar = Path.join(ctx.cache, "postgres.jar")
    File.write!(jar, "damaged")
    assert {text, 1} = build(ctx)
    assert text =~ "pinned hash"
    assert File.read!(jar) == "damaged"
    assert File.ls!(ctx.cache) == ["postgres.jar"]
    refute File.exists?(ctx.out)
    refute File.exists?(Path.join(ctx.top, "bin/docker.log"))
  end

  test "an existing folder is never overwritten", ctx do
    File.mkdir!(ctx.out)
    assert {text, 1} = build(ctx)
    assert text =~ "already exists"
    assert File.ls!(ctx.out) == []
  end
end
