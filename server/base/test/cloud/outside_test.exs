defmodule PerimetrCloud.OutsideTest do
  use ExUnit.Case, async: true
  import Bitwise
  import ExUnit.CaptureIO
  alias PerimetrCloud.{Files, Outside, Refused}

  @cluster "7412345678901234567"
  @tag_name "20261201T020000Z-00000001"

  # A finished local copy, a second disk and an ssh that runs the command here.
  setup do
    top = System.tmp_dir!() |> Path.join("outside-" <> Files.random(6)) |> Path.expand()
    home = Path.join(top, "cloud")
    tools = Path.join(top, "tools")
    disk = Path.join(top, "disk")
    copy = Path.join([home, "copies", @tag_name, "files"])
    for path <- [copy, Path.join(home, "state/data"), tools, disk], do: File.mkdir_p!(path)
    for path <- [top, home], do: Files.close!(path)
    on_exit(fn -> File.rm_rf!(top) end)
    File.write!(Path.join(copy, "contract.txt"), "SECRET CONTRACT")
    File.write!(Path.join(home, "state/installation.json"), Jason.encode!(%{cluster: @cluster}))

    unless Files.windows?() do
      tool(tools, "ssh", ~S(echo "$@" >> "$0.log"; for last; do :; done; exec sh -c "$last"))
    end

    cfg = %{"home" => home, "copies" => Path.join(home, "copies"), "keep" => 3}
    config = Path.join(home, "config.json")
    File.write!(config, Jason.encode!(Map.put(cfg, "name", "kept")))

    options = [
      path: tools <> ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
      same_disk: fn _, _ -> false end
    ]

    %{top: top, home: home, tools: tools, disk: disk, cfg: cfg, options: options, config: config}
  end

  defp tool(tools, name, text) do
    path = Path.join(tools, name)
    File.write!(path, "#!/bin/sh\n" <> text <> "\n")
    File.chmod!(path, 0o700)
  end

  defp send_copy(c, target, options \\ []) do
    capture_io(fn ->
      Outside.send(
        Map.put(c.cfg, "outside", target),
        @tag_name,
        Keyword.merge(c.options, options)
      )
    end)
  end

  defp name(tag \\ @tag_name), do: "cloud-#{@cluster}-#{tag}.tar.gpg"

  describe "unix pipeline" do
    @describetag :unix

    test "a copy outside is encrypted and opens with the key and common programs", c do
      key = Path.join(c.home, "copies.key")

      for target <- [c.disk, "backup@nas.local:" <> c.disk] do
        assert send_copy(c, target) =~ "Outside copy ready: " <> name()
        assert File.ls!(c.disk) == [name()]
        stored = Path.join(c.disk, name())
        refute File.read!(stored) =~ "SECRET CONTRACT"
        assert (File.stat!(stored).mode &&& 0o77) == 0
        assert (File.stat!(key).mode &&& 0o777) == 0o600
        out = Path.join(c.top, "opened-" <> Files.random(4))
        File.mkdir!(out)

        open =
          ~S(set -o pipefail; gpg --batch --pinentry-mode loopback --passphrase-file "$1" -d "$2" | tar -x -C "$3")

        assert {_, 0} =
                 System.cmd("bash", ["-c", open, "-", key, stored, out],
                   env: [{"PATH", "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"}],
                   stderr_to_stdout: true
                 )

        assert File.read!(Path.join([out, @tag_name, "files/contract.txt"])) == "SECRET CONTRACT"
        File.rm!(stored)
      end

      log = File.read!(Path.join(c.tools, "ssh.log"))
      assert log =~ "BatchMode=yes"
      assert log =~ "StrictHostKeyChecking=yes"
      refute log =~ String.trim(File.read!(key))
      record = Jason.decode!(File.read!(Path.join(c.home, "outside.json")))
      assert record == %{"target" => "backup@nas.local:" <> c.disk, "name" => name()}
      assert Enum.filter(File.ls!(c.home), &String.starts_with?(&1, ".send-")) == []
    end

    test "a copy damaged on the way is not kept", c do
      tool(c.tools, "sync", ~S(for f in .part-*; do printf x >> "$f"; done))
      assert_raise Refused, ~r/damaged/, fn -> send_copy(c, c.disk) end
      assert File.ls!(c.disk) == []
    end

    test "only the copy itself is flushed", c do
      # `sync`, and in uutils (Ubuntu 26.04) even `sync FILE`, waits for every disk of the
      # server: for hours if another program keeps one busy. `sync -d FILE` flushes that file only.
      tool(c.tools, "sync", ~S(echo "[$*]" >> "$0.log"))
      send_copy(c, c.disk)
      assert File.read!(Path.join(c.tools, "sync.log")) == "[-d .part-#{name()}]\n[-d .]\n"
    end

    test "a failing program at any step means there is no copy", c do
      for program <- ~w(tar gpg) do
        tool(c.tools, program, "echo #{program} went wrong >&2; exit 1")
        assert_raise Refused, ~r/#{program} went wrong/, fn -> send_copy(c, c.disk) end
        refute name() in File.ls!(c.disk)
        File.rm!(Path.join(c.tools, program))
      end
    end

    test "a connection lost on the way means there is no copy", c do
      tool(c.tools, "cat", "head -c 10; exit 1")
      assert_raise Refused, ~r/outside copy/, fn -> send_copy(c, "nas:" <> c.disk) end
      refute name() in File.ls!(c.disk)
    end

    test "a missing disk is reported and nothing is written in its place", c do
      File.rmdir!(c.disk)
      assert_raise Refused, ~r/outside copy/, fn -> send_copy(c, c.disk) end
      refute File.exists?(c.disk)
      assert File.exists?(Path.join([c.home, "copies", @tag_name]))
    end

    test "a missing program is named together with its package", c do
      options = [path: c.tools]
      gpg_hint = if Files.mac?(), do: ~r/brew install gnupg/, else: ~r/apt install gnupg/

      ssh_hint =
        if Files.mac?(), do: ~r/brew install openssh/, else: ~r/apt install openssh-client/

      assert_raise Refused, gpg_hint, fn -> send_copy(c, c.disk, options) end
      tool(c.tools, "gpg", "exit 1")
      File.rm!(Path.join(c.tools, "ssh"))

      assert_raise Refused, ssh_hint, fn ->
        send_copy(c, "nas:/copies", options)
      end
    end

    test "works with BSD sync (no -d) and shasum -a 256 without sha256sum", c do
      bsd = Path.join(c.top, "bsd-bin")
      File.mkdir_p!(bsd)
      search = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

      for name <- ~w(sh bash cat rm mv ls test mkfifo tee tar gpg) do
        exe = :os.find_executable(to_charlist(name), to_charlist(search))
        assert exe, "missing #{name}"
        File.ln_s!(to_string(exe), Path.join(bsd, name))
      end

      if shasum = :os.find_executable(~c"shasum", to_charlist(search)) do
        File.ln_s!(to_string(shasum), Path.join(bsd, "shasum"))
      else
        sha = to_string(:os.find_executable(~c"sha256sum", to_charlist(search)))

        tool(
          bsd,
          "shasum",
          "[ \"$1\" = -a ] && [ \"$2\" = 256 ] && shift 2 && exec #{sha} \"$@\""
        )
      end

      # BSD /bin/sync on macOS rejects `-d` with exit status > 0.
      tool(bsd, "sync", "[ $# -eq 0 ] || { echo 'usage: sync' >&2; exit 64; }")

      assert send_copy(c, c.disk, path: bsd) =~ "Outside copy ready: " <> name()
      assert File.ls!(c.disk) == [name()]
    end

    test "a folder on the same disk is not an outside copy", c do
      options = Keyword.delete(c.options, :same_disk)
      cfg = Map.put(c.cfg, "outside", c.disk)
      assert_raise Refused, ~r/same disk/, fn -> Outside.send(cfg, @tag_name, options) end
      assert File.ls!(c.disk) == []
    end

    test "only old copies of this installation are removed outside", c do
      own = for n <- 1..4, do: name("2026110#{n}T020000Z-0000000#{n}")
      other = "cloud-7000000000000000000-20261101T020000Z-00000001.tar.gpg"
      for file <- [other, "photo.jpg" | own], do: File.touch!(Path.join(c.disk, file))
      send_copy(c, c.disk)

      assert Enum.sort(File.ls!(c.disk)) ==
               Enum.sort(Enum.drop(own, 2) ++ [name(), other, "photo.jpg"])
    end

    test "a place is remembered only after the first good copy", c do
      copy = Path.join([c.home, "copies", @tag_name])
      options = [create: fn _, _ -> {:ok, copy} end] ++ c.options

      early =
        Keyword.put(options, :create, fn _, _ -> flunk("a copy was made for a wrong place") end)

      absent = Path.join(c.top, "absent")
      assert_raise Refused, fn -> Outside.configure(c.cfg, absent, early) end
      # The place is good, but the first copy does not arrive.
      tool(c.tools, "tar", "exit 1")

      capture_io(fn ->
        assert_raise Refused, fn -> Outside.configure(c.cfg, c.disk, options) end
      end)

      File.rm!(Path.join(c.tools, "tar"))

      refute Map.has_key?(Jason.decode!(File.read!(c.config)), "outside")
      said = capture_io(fn -> Outside.configure(c.cfg, c.disk, options) end)
      assert said =~ "copies.key"
      kept = Jason.decode!(File.read!(c.config))
      assert kept["outside"] == c.disk
      assert kept["name"] == "kept"

      File.write!(Path.join(c.home, "state/data/setup.code"), "")
      assert_raise Refused, ~r/setup/, fn -> Outside.configure(c.cfg, c.disk, options) end
    end

    test "a place cannot carry a command" do
      for bad <- [
            "relative/path",
            "/disk/$(id)",
            "/disk/a b",
            "nas:/x';id",
            "-oProxyCommand=id:/x",
            "nas:relative",
            "/disk\n"
          ],
          do: assert_raise(Refused, fn -> Outside.place(bad) end)
    end
  end

  test "builtin Windows mode works without external gpg or tar and handles Cyrillic paths", c do
    cyrillic_disk = Path.join(c.top, "Внешний диск копий")
    File.mkdir_p!(cyrillic_disk)
    File.rm!(c.config)
    copy = Path.join([c.home, "copies", @tag_name])

    opts = [
      engine: :builtin,
      path: "",
      same_disk: fn _, _ -> false end,
      create: fn _, _ -> {:ok, copy} end
    ]

    said = capture_io(fn -> Outside.configure(c.cfg, cyrillic_disk, opts) end)
    assert said =~ "Outside copy ready: " <> name()
    assert said =~ "copies.key"

    stored = Path.join(cyrillic_disk, name())
    assert File.regular?(stored)
    refute File.read!(stored) =~ "SECRET CONTRACT"
    assert Jason.decode!(File.read!(c.config)) == %{"outside" => cyrillic_disk}

    if :os.find_executable(~c"gpg", ~c"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin") do
      out = Path.join(c.top, "win-opened")
      File.mkdir_p!(out)
      key = Path.join(c.home, "copies.key")

      open =
        ~S(set -o pipefail; gpg --batch --pinentry-mode loopback --passphrase-file "$1" -d "$2" | tar -x -C "$3")

      assert {_, 0} =
               System.cmd("bash", ["-c", open, "-", key, stored, out],
                 env: [{"PATH", "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"}],
                 stderr_to_stdout: true
               )

      assert File.read!(Path.join([out, @tag_name, "files/contract.txt"])) == "SECRET CONTRACT"
    end
  end

  test "Windows drive comparison refuses the same volume and accepts another drive" do
    assert Outside.windows_same_disk?("C:\\Backups\\Perimetr", "c:/ProgramData/Perimetr/copies")

    refute Outside.windows_same_disk?(
             "D:\\Backups\\Perimetr",
             "C:\\ProgramData\\Perimetr\\copies"
           )
  end
end
