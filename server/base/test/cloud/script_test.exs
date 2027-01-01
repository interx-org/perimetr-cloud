defmodule PerimetrCloud.ScriptTest do
  # install.sh as an administrator meets it, with fake programs around it.
  use ExUnit.Case, async: true
  @moduletag :unix
  alias PerimetrCloud.Files

  @script Path.expand("../../../package/install.sh", __DIR__)
  @perimetr Path.expand("../../../package/perimetr", __DIR__)
  @engine "10.0.0-aaaaaaaaaaaa"
  @deb "the package of the vendor"

  setup do
    top = Path.join(System.tmp_dir!(), "script-" <> Files.random(6))
    Files.mkdir!(top)
    on_exit(fn -> File.rm_rf!(top) end)
    bin = Path.join(top, "bin")
    File.mkdir!(bin)

    # A package whose installer only tells what it was asked for.
    inner = Path.join(top, "perimetr-cloud")
    File.mkdir_p!(Path.join(inner, "bin"))
    File.write!(Path.join(inner, "manifest.json"), "{}")
    # `prepare` leaves what a real one would.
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
      "@URL@" => "https://packages.invalid/package.tar.gz",
      "@ENGINE@" => @engine,
      "@ENGINE_SIZE@" => to_string(byte_size(@deb)),
      "@ENGINE_SHA256@" => Files.sha256(@deb),
      "@ENGINE_URLS@" => "https://vendor.invalid/a.deb https://mirror.invalid/b.deb",
      "@ISOLATION@" => "--unshare-user --clearenv",
      "@LIMITS@" => "--property=MemoryMax=4096M",
      # This computer has its own ones.
      "/usr/bin/bwrap" => Path.join(top, "bwrap"),
      "/etc/apparmor.d/" => Path.join(top, "apparmor-"),
      "/proc/sys/kernel/" => Path.join(top, "kernel-"),
      "/proc/meminfo" => Path.join(top, "meminfo")
    }

    script = Path.join(top, "install.sh")
    text = File.read!(@script)
    File.write!(script, Enum.reduce(fields, text, fn {k, v}, t -> String.replace(t, k, v) end))

    # Only what a bare Ubuntu has.
    for name <- ~w(awk cat chmod cp cut dash dirname gzip grep head ls mkdir mktemp mv readlink rm
                   rmdir sed sh sha256sum stat tail tar touch),
        do: File.ln_s!(System.find_executable(name), Path.join(bin, name))

    memory(top, 30_000, 10_000)

    # A server where everything is in place.
    program(top, "bin/id", ~S([ "${1-}" = -un ] && echo anna || echo 1000))
    program(top, "bin/uname", "echo x86_64")
    program(top, "bin/systemctl", "exit 0")
    program(top, "bin/loginctl", "echo yes")
    program(top, "bin/df", ~S(printf 'h\nd 1 1 90000 1%% /\n'))
    program(top, "bwrap", "exit 0")
    File.write!(Path.join(top, "vendor.deb"), @deb)

    # Continues a file like the real one, up to `cut` bytes in all.
    program(top, "bin/curl", """
    for a; do [ "$prev" = -o ] && out=$a; prev=$a; done
    echo "$a" >>"$0.log"
    case $a in
      *.deb)
        [ -e "#{top}/vendor-down" ] && case $a in *vendor*) exit 22 ;; esac
        have=$(stat -c %s "$out" 2>/dev/null || echo 0)
        tail -c +$((have + 1)) "#{top}/vendor.deb" >>"$out"
        if [ -e "#{top}/cut" ]; then
          head -c "$(cat "#{top}/cut")" "$out" >"$out.x"; mv "$out.x" "$out"; exit 18
        fi ;;
      *) cp "$PACKAGE" "$out" ;;
    esac
    """)

    program(top, "bin/systemd-run", ~S(echo "$@" >>"$0.log"))
    program(top, "bin/sudo", ~S{echo "$(umask) $*" >>"$0.log"})
    %{top: top, script: script, package: package, home: Path.join(top, "home/cloud")}
  end

  defp program(top, name, text) do
    path = Path.join(top, name)
    File.write!(path, "#!/bin/sh\n" <> text <> "\n")
    File.chmod!(path, 0o700)
  end

  defp memory(top, total, available) do
    text = "MemTotal: #{total * 1024} kB\nMemFree: 1 kB\nMemAvailable: #{available * 1024} kB\n"
    File.write!(Path.join(top, "meminfo"), text)
  end

  defp options(ctx) do
    env = [
      {"PATH", Path.join(ctx.top, "bin")},
      {"HOME", ctx.top},
      {"PACKAGE", ctx.package},
      {"XDG_RUNTIME_DIR", ctx.top}
    ]

    [env: env, stderr_to_stdout: true, cd: ctx.top]
  end

  # No terminal, so there is nobody to ask.
  defp run(ctx, args \\ []) do
    result = System.cmd("/bin/dash", [ctx.script, "--home", ctx.home | args], options(ctx))
    refute File.exists?(Path.join(ctx.top, "bin/sudo.log")), "the script used sudo"
    result
  end

  # The same at a terminal, with a person who types `answer`.
  defp ask(ctx, answer) do
    command = "/bin/dash #{ctx.script} --home #{ctx.home}"
    typed = ~S(printf '%s\n' "$1" | /usr/bin/script -qec "$2" /dev/null)
    {text, code} = System.cmd("/bin/sh", ["-c", typed, "sh", answer, command], options(ctx))
    {String.replace(text, "\r", ""), code}
  end

  defp sudo(ctx) do
    case File.read(Path.join(ctx.top, "bin/sudo.log")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      _ -> []
    end
  end

  # Lingering as systemd keeps it. `free` tells whether it needs no password.
  defp lingering(ctx, free) do
    program(ctx.top, "bin/loginctl", """
    case "$*" in
      *show-user*) [ -e "#{ctx.top}/linger" ] && echo yes || echo no ;;
      *enable-linger*) #{if free, do: "touch \"#{ctx.top}/linger\"", else: "exit 1"} ;;
    esac
    """)
  end

  @bubblewrap "Установить bubblewrap? Понадобится пароль администратора. [y/N]"
  @linger "Разрешить автозапуск? Понадобится пароль администратора. [y/N]"

  defp log(ctx, name) do
    case File.read(Path.join(ctx.top, "bin/#{name}.log")) do
      {:ok, text} -> text
      _ -> ""
    end
  end

  describe "bubblewrap that is absent" do
    setup ctx, do: File.rm!(Path.join(ctx.top, "bwrap"))

    test "is installed only after an explicit yes, and the installation goes on", ctx do
      program(ctx.top, "bin/sudo", """
      echo "$(umask) $*" >>"$0.log"
      printf '#!/bin/sh\n' >"#{ctx.top}/bwrap"; chmod 755 "#{ctx.top}/bwrap"
      """)

      for yes <- ["y", "да"] do
        File.rm(Path.join(ctx.top, "bin/sudo.log"))
        File.rm(Path.join(ctx.top, "bwrap"))
        {text, 0} = ask(ctx, yes)
        # The command is shown first.
        [before, later] = String.split(text, @bubblewrap)
        assert before =~ "sudo apt-get install bubblewrap"
        # The files of the system must not get our private mode.
        assert sudo(ctx) == ["0022 apt-get install bubblewrap"]
        assert later =~ "[install]"
        refute text =~ "reboot"
        # It was tried after the installation too.
        assert log(ctx, "systemd-run") =~ "#{ctx.top}/bwrap --unshare-user --clearenv"
      end
    end

    test "is left alone after any other answer", ctx do
      for answer <- ["", "n", "yep", "нет", " "] do
        {text, 1} = ask(ctx, answer)
        assert text =~ @bubblewrap
        assert text =~ "Nothing was changed"
        assert text =~ "sudo apt-get install bubblewrap"
        assert sudo(ctx) == []
      end
    end

    test "is only reported without a terminal", ctx do
      lingering(ctx, true)
      {text, 1} = run(ctx)
      refute text =~ "[y/N]"
      assert text =~ "sudo apt-get install bubblewrap"
      refute File.exists?(Path.join(ctx.top, "linger"))
      refute File.exists?(ctx.home)
    end

    test "is not offered when something else is missing too", ctx do
      memory(ctx.top, 2000, 1900)
      {text, 1} = ask(ctx, "y")
      refute text =~ "[y/N]"
      assert text =~ "2000 MB of memory"
      assert text =~ "sudo apt-get install bubblewrap"
      assert sudo(ctx) == []
    end

    test "a failed installation stops here", ctx do
      program(ctx.top, "bin/sudo", ~S{echo "$(umask) $*" >>"$0.log"; exit 100})
      {text, 1} = ask(ctx, "y")
      assert sudo(ctx) == ["0022 apt-get install bubblewrap"]
      assert text =~ "sudo apt-get update"
      refute File.exists?(ctx.home)
    end

    test "is not offered where Ubuntu would refuse it afterwards", ctx do
      # Ubuntu 24.04: programs get no user namespaces and bubblewrap has no rule.
      File.write!(Path.join(ctx.top, "kernel-apparmor_restrict_unprivileged_userns"), "1\n")
      {text, 1} = ask(ctx, "y")
      refute text =~ "[y/N]"
      assert text =~ "Ubuntu 26.04"
      assert text =~ "Nothing was changed"
      refute text =~ ~r/sysctl|aa-|apparmor_parser/
      assert sudo(ctx) == []
      # Ubuntu 26.04 brings the rule.
      File.write!(Path.join(ctx.top, "apparmor-bwrap-userns-restrict"), "")
      assert elem(ask(ctx, "n"), 0) =~ @bubblewrap
    end
  end

  test "a sandbox that does not work stops everything, whatever the reason", ctx do
    program(
      ctx.top,
      "bin/systemd-run",
      ~S(echo "$@" >>"$0.log"; echo "bwrap: denied" >&2; exit 1)
    )

    lingering(ctx, true)
    {text, 1} = ask(ctx, "y")
    refute text =~ "[y/N]"
    assert text =~ "bwrap: denied"
    assert text =~ "Ubuntu 26.04"
    assert text =~ "Nothing was changed"
    refute text =~ ~r/sysctl|sudo aa-/
    refute File.exists?(Path.join(ctx.top, "linger"))
    refute File.exists?(ctx.home)
    # Tried as a service of the user, with the options of the editor.
    assert log(ctx, "systemd-run") =~
             ~r"--user .*--property=MemoryMax=4096M .*#{ctx.top}/bwrap --unshare-user --clearenv"
  end

  describe "the document editor" do
    defp part(ctx), do: Path.join(ctx.home, "engine/#{@engine}.deb.part")

    test "is downloaded, prepared before the installer runs, and not twice", ctx do
      {text, 0} = run(ctx)
      assert text =~ ~r/\[prepare\].*\[install\]/s
      assert File.read!(Path.join(ctx.top, "prepared")) == @deb
      refute File.exists?(part(ctx))
      assert Bitwise.band(File.stat!(Path.join(ctx.home, "engine")).mode, 0o777) == 0o700
      File.rm!(Path.join(ctx.top, "bin/curl.log"))
      {text, 0} = run(ctx)
      refute text =~ "[prepare]"
      refute log(ctx, "curl") =~ ".deb"
    end

    test "an interrupted download continues where it stopped", ctx do
      File.write!(Path.join(ctx.top, "cut"), "7")
      {text, 1} = run(ctx)
      refute text =~ "[prepare]"
      assert text =~ "continue"
      assert File.read!(part(ctx)) == binary_part(@deb, 0, 7)
      File.rm!(Path.join(ctx.top, "cut"))
      # What is there already is not asked for again.
      File.write!(
        Path.join(ctx.top, "vendor.deb"),
        "???????" <> binary_part(@deb, 7, byte_size(@deb) - 7)
      )

      assert {_, 0} = run(ctx)
      assert File.read!(Path.join(ctx.top, "prepared")) == @deb
    end

    test "comes from the second address when the first fails or sends another file", ctx do
      File.write!(Path.join(ctx.top, "vendor-down"), "")
      assert {_, 0} = run(ctx)
      assert log(ctx, "curl") =~ ~r/vendor.*mirror/s
      File.rm_rf!(ctx.home)
      File.rm!(Path.join(ctx.top, "vendor-down"))
      File.write!(Path.join(ctx.top, "vendor.deb"), String.duplicate("x", byte_size(@deb)))
      {text, 1} = run(ctx)
      refute text =~ "[prepare]"
      assert text =~ "vendor"
      # A wrong file is not kept.
      refute File.exists?(part(ctx))
    end

    test "is taken from a file that is already here", ctx do
      {text, 0} = run(ctx, ["--engine", "vendor.deb"])
      assert text =~ "[prepare][#{ctx.top}/vendor.deb]"
      refute log(ctx, "curl") =~ ".deb"
      assert File.exists?(Path.join(ctx.top, "vendor.deb"))
      File.rm_rf!(ctx.home)
      {text, 1} = run(ctx, ["--engine", "nowhere.deb"])
      assert text =~ "no file"
      refute File.exists?(ctx.home)
    end

    test "that cannot be prepared leaves the running version alone", ctx do
      File.write!(Path.join(ctx.top, "bad-engine"), "")
      {text, 1} = run(ctx)
      refute text =~ "[install]"
      # The download was right and is kept for the next try.
      assert File.exists?(part(ctx))
    end
  end

  describe "autostart" do
    test "is turned on without a question when no password is needed", ctx do
      lingering(ctx, true)
      {text, 0} = ask(ctx, "n")
      refute text =~ "[y/N]"
      assert File.exists?(Path.join(ctx.top, "linger"))
      assert sudo(ctx) == []
    end

    test "is turned on by the administrator only after an explicit yes", ctx do
      lingering(ctx, false)
      program(ctx.top, "bin/sudo", ~s(echo "$*" >>"$0.log"; touch "#{ctx.top}/linger"))
      {text, 1} = ask(ctx, "")
      assert text =~ @linger
      assert text =~ "Nothing was changed"
      assert sudo(ctx) == []
      {text, 0} = ask(ctx, "y")
      [before, later] = String.split(text, @linger)
      assert before =~ "sudo loginctl enable-linger anna"
      assert later =~ "[install]"
      assert sudo(ctx) == ["loginctl enable-linger anna"]
    end

    test "is only reported without a terminal", ctx do
      lingering(ctx, false)
      {text, 1} = run(ctx)
      refute text =~ "[y/N]"
      assert text =~ "sudo loginctl enable-linger anna"
    end
  end

  test "memory taken by other programs stops a first installation, not an update", ctx do
    memory(ctx.top, 30_000, 2799)
    {text, 1} = run(ctx)
    assert text =~ "2799 MB" and text =~ "2800 MB"
    refute File.exists?(ctx.home)
    memory(ctx.top, 30_000, 2800)
    assert {_, 0} = run(ctx)
    File.write!(Path.join(ctx.home, "config.json"), "{}")
    memory(ctx.top, 30_000, 900)
    assert {_, 0} = run(ctx, ["--update"])
    # The size of the server itself counts always.
    memory(ctx.top, 4000, 3900)
    assert {_, 1} = run(ctx, ["--update"])
  end

  test "downloads, checks and starts the installer with the given options", ctx do
    {text, 0} = run(ctx, ["--org", "ООО Два слова", "--ip", "192.168.1.5", "--copies", "copies"])

    assert text =~
             "[install][--org][ООО Два слова][--ip][192.168.1.5][--copies][#{ctx.top}/copies]"

    build = String.slice(Files.sha256("{}"), 0, 12)
    assert File.ls!(Path.join(ctx.home, "releases")) == [build]
    assert Bitwise.band(File.stat!(ctx.home).mode, 0o777) == 0o700
    # The same package again takes the folder that is already there.
    assert {_, 0} = run(ctx)
    assert File.ls!(Path.join(ctx.home, "releases")) == [build]
  end

  test "names every missing thing at once with its command and changes nothing", ctx do
    File.rm!(Path.join(ctx.top, "bwrap"))
    program(ctx.top, "bin/loginctl", "exit 1")
    program(ctx.top, "bin/df", ~S(printf 'h\nd 1 1 100 1%% /\n'))
    {text, 1} = run(ctx)
    assert text =~ "sudo loginctl enable-linger anna"
    assert text =~ "sudo apt-get install bubblewrap"
    assert text =~ "100 MB free"
    assert text =~ "Nothing was changed"
    refute File.exists?(ctx.home)
  end

  test "the editor needs its own space only until it is there", ctx do
    program(ctx.top, "bin/df", ~S(printf 'h\nd 1 1 7000 1%% /\n'))
    assert {text, 1} = run(ctx)
    assert text =~ "7000 MB free" and text =~ "at least"
    refute File.exists?(ctx.home)
    File.mkdir_p!(Path.join(ctx.home, "engine/#{@engine}"))
    File.chmod!(ctx.home, 0o700)
    assert {_, 0} = run(ctx)
  end

  test "services of the user must be reachable", ctx do
    program(ctx.top, "bin/systemctl", "exit 1")
    {text, 1} = run(ctx)
    assert text =~ "dbus-user-session"
    refute text =~ "enable-linger"
  end

  test "root, another processor and a damaged package are refused", ctx do
    program(ctx.top, "bin/id", "echo 0")
    assert {text, 1} = run(ctx)
    assert text =~ "not as root"
    program(ctx.top, "bin/id", "echo 1000")
    program(ctx.top, "bin/uname", "echo aarch64")
    assert {text, 1} = run(ctx)
    assert text =~ "x86-64"
    program(ctx.top, "bin/uname", "echo x86_64")
    File.write!(ctx.package, "something else")
    assert {text, 1} = run(ctx)
    assert text =~ "does not match"
    refute File.exists?(ctx.home)
    program(ctx.top, "bin/curl", "exit 22")
    assert {text, 1} = run(ctx)
    assert text =~ "could not be downloaded"
    refute File.exists?(ctx.home)
  end

  test "an update needs an installation, a folder open to others is refused", ctx do
    assert {text, 1} = run(ctx, ["--update"])
    assert text =~ "not installed"
    File.mkdir_p!(ctx.home)
    File.chmod!(ctx.home, 0o755)
    assert {text, 1} = run(ctx)
    assert text =~ "chmod 700"
  end

  test "one operation waits for another, a change of the address too", ctx do
    release = Path.join(ctx.home, "releases/0123456789ab/bin")
    File.mkdir_p!(release)
    wrapper = Path.join(release, "perimetr")
    File.cp!(@perimetr, wrapper)
    File.chmod!(wrapper, 0o700)
    program(release, "perimetr_base", ~S(shift 2; echo "$1" >>"$ORDER"))

    # Another operation holds the real lock for a second.
    program(ctx.top, "both", ~S"""
    flock "$2/.lock" sh -c 'touch "$ORDER"; sleep 1; echo other >>"$ORDER"' &
    until [ -e "$ORDER" ]; do sleep 0.02; done
    "$2/releases/0123456789ab/bin/perimetr" "$1"
    wait
    """)

    for command <- ~w(copy address) do
      order = Path.join(ctx.top, "order-" <> command)

      {text, 0} =
        System.cmd(Path.join(ctx.top, "both"), [command, ctx.home],
          env: [{"ORDER", order}],
          stderr_to_stdout: true
        )

      assert File.read!(order) == "other\n#{command}\n"
      assert text =~ "Waiting for another operation"
    end
  end
end
