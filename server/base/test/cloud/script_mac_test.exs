defmodule PerimetrCloud.ScriptMacTest do
  # The installer for macOS and the wrapper command, with stand-ins for the tools of macOS.
  use ExUnit.Case, async: true
  @moduletag :unix
  alias PerimetrCloud.Files

  @script Path.expand("../../../package/macos/install.sh", __DIR__)
  @root_script Path.expand("../../../../install.sh", __DIR__)
  @perimetr Path.expand("../../../package/perimetr", __DIR__)
  @engine "10.0.0-bbbbbbbbbbbb"
  @deb "the package of the vendor"

  setup do
    top = Path.join(System.tmp_dir!(), "macsh-" <> Files.random(6))
    Files.mkdir!(top)
    on_exit(fn -> File.rm_rf!(top) end)
    bin = Path.join(top, "bin")
    File.mkdir!(bin)

    inner = Path.join(top, "perimetr-cloud")
    File.mkdir_p!(Path.join(inner, "bin"))
    File.write!(Path.join(inner, "manifest.json"), "{}")

    program(inner, "bin/perimetr", """
    printf '[%s]' "$@"
    [ "$1" = prepare ] || exit 0
    [ -e "#{top}/bad-engine" ] && exit 1
    home=$(dirname "$0")/../../..
    cp "$2" "#{top}/prepared"
    mkdir "$home/engine/#{@engine}"
    """)

    package = Path.join(top, "package.tar.gz")
    {_, 0} = System.cmd("tar", ["-czf", package, "-C", top, "perimetr-cloud"])
    File.rm_rf!(inner)

    fields = %{
      "@VERSION@" => "9.9.9",
      "@SHA256@" => Files.sha256_file!(package),
      "@URL@" => "https://packages.invalid/package-macos-arm64.tar.gz",
      "@ENGINE@" => @engine,
      "@ENGINE_SIZE@" => to_string(byte_size(@deb)),
      "@ENGINE_SHA256@" => Files.sha256(@deb),
      "@ENGINE_URLS@" => "https://vendor.invalid/a.deb https://mirror.invalid/b.deb",
      "/usr/bin/sandbox-exec" => Path.join(top, "sandbox-exec"),
      "/bin/launchctl" => Path.join(top, "launchctl")
    }

    script = Path.join(top, "install-mac.sh")

    if File.exists?(@script) do
      text = File.read!(@script)
      File.write!(script, Enum.reduce(fields, text, fn {k, v}, t -> String.replace(t, k, v) end))
    end

    # Only POSIX and BSD tools of macOS; no sha256sum, systemctl, loginctl, flock or GNU stat -c.
    base_tools = ~w(awk basename cat chmod cp cut dirname gzip grep head ls mkdir mktemp mv
                    rm rmdir sed sh tail tar touch tr wc)

    for name <- base_tools,
        exe = System.find_executable(name),
        exe != nil,
        do: File.ln_s!(exe, Path.join(bin, name))

    if exe = System.find_executable("dash"), do: File.ln_s!(exe, Path.join(bin, "dash"))

    if Files.mac?() do
      for name <- ~w(shasum stat realpath readlink),
          do: File.ln_s!(System.find_executable(name), Path.join(bin, name))
    else
      sha256sum = System.find_executable("sha256sum")
      gnu_stat = System.find_executable("stat")
      gnu_readlink = System.find_executable("readlink")

      # shasum -a 256 as on macOS.
      program(top, "bin/shasum", """
      [ "$1" = -a ] && [ "$2" = 256 ] || exit 2
      shift 2
      exec "#{sha256sum}" "$@"
      """)

      # BSD stat: only -f %z and -f %Lp exist; GNU -c is refused.
      program(top, "bin/stat", """
      [ "$1" = -f ] || exit 2
      case $2 in
        %z) exec "#{gnu_stat}" -c %s "$3" ;;
        %Lp) exec "#{gnu_stat}" -c %a "$3" ;;
        *) exit 2 ;;
      esac
      """)

      # BSD realpath on macOS fails on -m, -- and missing files.
      program(top, "bin/realpath", """
      case ${1-} in -* | '') exit 2 ;; esac
      [ -e "$1" ] || exit 1
      exec "#{gnu_readlink}" -f "$1"
      """)

      program(top, "bin/readlink", """
      [ "$1" = -f ] || exit 2
      exec "#{gnu_readlink}" -f "$2"
      """)
    end

    memory(top, 16_384, 8_192)
    program(top, "bin/id", ~S([ "${1-}" = -un ] && echo anna || echo 501))
    program(top, "bin/uname", ~S([ "${1-}" = -s ] && echo Darwin || echo arm64))
    program(top, "bin/sw_vers", "echo 15.2")
    program(top, "bin/df", ~S(printf 'h\nd 1 1 90000 1%% /\n'))
    program(top, "launchctl", ~S([ "$1" = print ] && [ "$2" = gui/501 ] && exit 0; exit 113))
    program(top, "sandbox-exec", ~S(shift 2; exec "$@"))
    File.write!(Path.join(top, "vendor.deb"), @deb)

    program(top, "bin/curl", """
    for a; do [ "$prev" = -o ] && out=$a; prev=$a; done
    echo "$a" >>"$0.log"
    case $a in
      *.deb)
        [ -e "#{top}/vendor-down" ] && case $a in *vendor*) exit 22 ;; esac
        have=$(wc -c <"$out" 2>/dev/null | tr -d ' ' || echo 0)
        [ -n "$have" ] || have=0
        tail -c +$((have + 1)) "#{top}/vendor.deb" >>"$out"
        if [ -e "#{top}/cut" ]; then
          head -c "$(cat "#{top}/cut")" "$out" >"$out.x"; mv "$out.x" "$out"; exit 18
        fi ;;
      *install*.sh)
        printf '#!/bin/sh\nmain() { printf "[fetched:%s][args:%%s]\\n" "$*"; }\nmain "$@"\n' "$a" >"$out" ;;
      *) cp "$PACKAGE" "$out" ;;
    esac
    """)

    %{top: top, script: script, package: package, home: Path.join(top, "h/c")}
  end

  defp program(top, name, text) do
    path = Path.join(top, name)
    File.write!(path, "#!/bin/sh\n" <> text <> "\n")
    File.chmod!(path, 0o700)
  end

  defp memory(top, total_mb, free_mb) do
    program(top, "bin/sysctl", "echo #{total_mb * 1_048_576}")
    pages = div(free_mb * 1_048_576, 16_384)
    half = div(pages, 2)

    program(top, "bin/vm_stat", """
    cat <<'EOF'
    Mach Virtual Memory Statistics: (page size of 16384 bytes)
    Pages free:                             #{half}.
    Pages active:                           10000.
    File-backed pages:                      #{pages - half}.
    EOF
    """)
  end

  defp options(ctx) do
    env = [
      {"PATH", Path.join(ctx.top, "bin")},
      {"HOME", ctx.top},
      {"PACKAGE", ctx.package}
    ]

    [env: env, stderr_to_stdout: true, cd: ctx.top]
  end

  defp shell, do: System.find_executable("dash") || "/bin/sh"

  defp run(ctx, args \\ []) do
    assert File.exists?(ctx.script), "macos/install.sh is missing"
    System.cmd(shell(), [ctx.script, "--home", ctx.home | args], options(ctx))
  end

  test "downloads, prepares the editor and runs install without sudo or GNU tools", ctx do
    {text, 0} = run(ctx, ["--org", "ООО Два слова", "--ip", "192.168.1.5", "--copies", "copies"])
    assert text =~ ~r/\[prepare\].*\[install\]/s

    assert text =~
             "[install][--org][ООО Два слова][--ip][192.168.1.5][--copies][#{ctx.top}/copies]"

    assert File.read!(Path.join(ctx.top, "prepared")) == @deb
    build = String.slice(Files.sha256("{}"), 0, 12)
    assert File.ls!(Path.join(ctx.home, "releases")) == [build]
    assert Bitwise.band(File.stat!(ctx.home).mode, 0o777) == 0o700

    # A second run does not download or prepare the editor again.
    File.rm!(Path.join(ctx.top, "bin/curl.log"))
    {text, 0} = run(ctx)
    refute text =~ "[prepare]"
    refute File.read!(Path.join(ctx.top, "bin/curl.log")) =~ ".deb"
  end

  test "refuses root, Intel, old macOS, missing login session, broken sandbox and long paths",
       ctx do
    program(ctx.top, "bin/id", "echo 0")
    assert {text, 1} = run(ctx)
    assert text =~ "not as root"
    program(ctx.top, "bin/id", ~S([ "${1-}" = -un ] && echo anna || echo 501))

    program(ctx.top, "bin/uname", ~S([ "${1-}" = -s ] && echo Darwin || echo x86_64))
    assert {text, 1} = run(ctx)
    assert text =~ "arm64"
    program(ctx.top, "bin/uname", ~S([ "${1-}" = -s ] && echo Darwin || echo arm64))

    program(ctx.top, "bin/sw_vers", "echo 13.6.1")
    assert {text, 1} = run(ctx)
    assert text =~ "macOS 14"
    program(ctx.top, "bin/sw_vers", "echo 15.2")

    program(ctx.top, "launchctl", "exit 113")
    assert {text, 1} = run(ctx)
    assert text =~ "Nothing was changed" and text =~ "login"
    program(ctx.top, "launchctl", "exit 0")

    program(ctx.top, "sandbox-exec", ~S(echo "sandbox: denied" >&2; exit 1))
    assert {text, 1} = run(ctx)
    assert text =~ "sandbox: denied"
    refute File.exists?(ctx.home)
    program(ctx.top, "sandbox-exec", ~S(shift 2; exec "$@"))

    long = Path.join(ctx.top, String.duplicate("a", 90))
    assert {text, 1} = System.cmd(shell(), [ctx.script, "--home", long], options(ctx))
    assert text =~ "shorter --home"
    refute File.exists?(long)
  end

  test "checks memory and disk space before downloading", ctx do
    memory(ctx.top, 16_384, 2799)
    assert {text, 1} = run(ctx)
    assert text =~ "2799 MB" and text =~ "2800 MB"
    refute File.exists?(ctx.home)

    memory(ctx.top, 16_384, 2800)
    assert {_, 0} = run(ctx)
    File.write!(Path.join(ctx.home, "config.json"), "{}")
    memory(ctx.top, 16_384, 900)
    assert {_, 0} = run(ctx, ["--update"])

    memory(ctx.top, 3072, 2900)
    assert {_, 1} = run(ctx, ["--update"])
  end

  test "the root install.sh fetches install-mac.sh on macOS without GNU realpath -m", ctx do
    clone = Path.join(ctx.top, "perimetr-cloud")
    File.mkdir!(clone)
    root = Path.join(clone, "install.sh")
    File.write!(root, File.read!(@root_script))

    {text, 0} = System.cmd(shell(), [root, "--ip", "192.168.1.9"], options(ctx))
    assert text =~ "perimetr-cloud-server"
    assert text =~ "install-mac.sh"
    assert text =~ "--home #{ctx.top}/perimetr-cloud-server"

    {text, 1} =
      System.cmd(shell(), [root, "--home", Path.join(clone, "inside")], options(ctx))

    assert text =~ "внутри клона"
  end

  test "perimetr wrapper serializes operations with lockf when flock is absent", ctx do
    release = Path.join(ctx.home, "releases/0123456789ab/bin")
    File.mkdir_p!(release)
    wrapper = Path.join(release, "perimetr")
    File.write!(wrapper, File.read!(@perimetr))
    File.chmod!(wrapper, 0o700)

    program(release, "perimetr_base", """
    shift 2
    printf '[locked:%s][env:%s]' "$*" "${PERIMETR_LOCKED-}"
    """)

    # Simulates BSD lockf where the lock is busy on -t 0 and then granted.
    program(ctx.top, "bin/lockf", """
    if [ "$1" = -k ] && [ "$2" = -t ] && [ "$3" = 0 ]; then
      exit 75
    fi
    [ "$1" = -k ] || exit 2
    lock=$2; shift 2
    echo "$lock" >"#{ctx.top}/locked-file"
    exec "$@"
    """)

    {text, 0} = System.cmd(shell(), [wrapper, "copy"], options(ctx))
    assert text =~ "Waiting for another operation"
    assert text =~ "[locked:copy][env:]"

    assert String.trim(File.read!(Path.join(ctx.top, "locked-file"))) ==
             Path.join(ctx.home, ".lock")

    # A new address stops the service, so it must not cut a copy or an update.
    {text, 0} = System.cmd(shell(), [wrapper, "address", "192.168.1.10"], options(ctx))
    assert text =~ "Waiting for another operation"
    assert text =~ "[locked:address 192.168.1.10][env:]"
  end
end
