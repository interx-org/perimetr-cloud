defmodule PerimetrCloud.SystemTest do
  use ExUnit.Case, async: true
  alias PerimetrCloud.{Refused, System}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    %{dir: Path.expand(dir)}
  end

  describe "programs" do
    # Its counterpart is windows_test.exs.
    @describetag :unix

    test "do not see our environment and cannot wait for a terminal" do
      Elixir.System.put_env("PERIMETR_SECRET_78", "x")
      on_exit(fn -> Elixir.System.delete_env("PERIMETR_SECRET_78") end)
      {out, 0} = System.run("/usr/bin/env", [], env: [{"GIVEN", "1"}])
      refute out =~ "PERIMETR_SECRET_78"
      assert out =~ "GIVEN=1"
      assert {"", 0} = System.run("/bin/cat", [])
    end

    test "are killed after the time limit" do
      started = Elixir.System.monotonic_time(:millisecond)

      assert {"a\n", :timeout} =
               System.run("/bin/sh", ["-c", "echo a; exec sleep 20"], timeout: 300)

      assert Elixir.System.monotonic_time(:millisecond) - started < 5000
    end

    test "report the end of their output when they fail" do
      assert System.run!("/bin/echo", ["ok"]) == "ok\n"

      error =
        assert_raise Refused, fn -> System.run!("/bin/sh", ["-c", "echo broken >&2; exit 3"]) end

      assert error.message =~ "broken" and error.message =~ "3"
    end

    test "a missing program is an answer, not a crash" do
      # The shell of macOS says 126.
      {_, status} = System.run("/no/such/program", [])
      assert status in [126, 127]
    end
  end

  describe "address and networks" do
    test "only private addresses are accepted" do
      for ip <- ~w(0.0.0.0 1.1.1.1 127.0.0.1 ::1 192.0.2.1 169.254.1.2 192.168.1 x 010.0.0.1),
          do: assert_raise(Refused, fn -> System.network!(ip, "192.168.1.0/24") end)

      for bad <- [
            "0.0.0.0/0",
            "192.168.1.2/24",
            "10.0.0.0/7",
            "8.8.8.8/32",
            "",
            "192.168.1.0",
            "x/24"
          ],
          do: assert_raise(Refused, fn -> System.network!("192.168.1.2", bad) end)

      assert System.network!("192.168.1.3", "192.168.1.0/24,10.8.0.0/16") ==
               {"192.168.1.3", "192.168.1.0/24,10.8.0.0/16"}

      many = Enum.map_join(1..17, ",", &"10.0.#{&1}.0/24")
      assert_raise Refused, fn -> System.network!("192.168.1.3", many) end
    end

    test "the network of an address comes from its card" do
      cards = [
        {~c"lo", [flags: [:up, :loopback], addr: {127, 0, 0, 1}, netmask: {255, 0, 0, 0}]},
        {~c"eth0",
         [
           flags: [:up],
           addr: {192, 168, 6, 7},
           netmask: {255, 255, 252, 0},
           addr: {0, 0, 0, 0, 0, 0, 0, 1},
           netmask: {65535, 0, 0, 0, 0, 0, 0, 0},
           addr: {10, 1, 2, 3},
           netmask: {255, 0, 0, 0}
         ]}
      ]

      assert System.network_of("192.168.6.7", cards) == "192.168.4.0/22"
      assert System.network_of("10.1.2.3", cards) == "10.0.0.0/8"
      assert System.network_of("192.168.9.9", cards) == nil
    end

    test "an address of another computer is refused before anything is changed" do
      # TEST-NET addresses are never configured here.
      refute System.usable?("192.0.2.1")
      assert System.usable?("127.0.0.1")
    end

    test "reserved and privileged ports are refused, also for the editor" do
      for port <- [80, 5431, 5432, 47630, 47631, 65535, 70000],
          do: assert_raise(Refused, fn -> System.check_port!(port) end)

      assert System.check_port!(8443) == 8443
    end

    test "a busy permanent port is refused, never replaced" do
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      assert_raise Refused, ~r/#{port}/, fn -> System.free_port!("127.0.0.1", port) end
      :gen_tcp.close(socket)
      assert System.free_port!("127.0.0.1", port) == :ok
    end

    test "a missing address on this server is distinguished from a busy port" do
      error = assert_raise Refused, fn -> System.free_port!("192.0.2.1", 8443) end
      assert error.message =~ "no longer has the address 192.0.2.1"
      assert error.message =~ "address"
      refute error.message =~ "ss -ltnp"
      refute error.message =~ "lsof"
    end
  end

  test "free space is told for a folder and refused for a missing one", %{dir: dir} do
    assert System.free!(dir) > 0
    assert_raise Refused, fn -> System.free!(Path.join(dir, "missing")) end
  end

  @tag :unix
  test "free memory is told in bytes" do
    assert System.memory() in (16 * 1_048_576)..(1024 * 1_073_741_824)
  end

  describe "package" do
    setup %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "bin"))
      File.write!(Path.join(dir, "bin/run"), "one")
      manifest(dir, %{"bin/run" => PerimetrCloud.Files.sha256("one")})
      :ok
    end

    test "is accepted when every file has its checksum", %{dir: dir} do
      revision = System.package!(dir)
      assert revision =~ ~r/\A[0-9a-f]{40}\z/
      raw = File.read!(Path.join(dir, "manifest.json"))
      assert revision == String.slice(PerimetrCloud.Files.sha256(raw), 0, 40)
      assert System.version(dir) == "1.2.3"
    end

    test "is refused after any change", %{dir: dir} do
      File.write!(Path.join(dir, "bin/run"), "two")
      assert_raise Refused, ~r"bin/run", fn -> System.package!(dir) end
      File.rm!(Path.join(dir, "bin/run"))
      assert_raise Refused, fn -> System.package!(dir) end
      File.write!(Path.join(dir, "real"), "one")
      File.ln_s!("../real", Path.join(dir, "bin/run"))
      assert_raise Refused, fn -> System.package!(dir) end
      manifest(dir, %{"../x" => ""})
      assert_raise Refused, fn -> System.package!(dir) end
    end

    test "for another system is refused", %{dir: dir} do
      all = ~w(ubuntu-amd64 windows-amd64 macos-arm64)
      assert System.platform() in all

      for target <- (all -- [System.platform()]) ++ ~w(windows ubuntu macos macos-amd64) do
        manifest(dir, %{}, target)
        assert_raise Refused, fn -> System.package!(dir) end
      end
    end
  end

  defp manifest(dir, files, target \\ System.platform()) do
    json = Jason.encode!(%{format: 1, version: "1.2.3", target: target, files: files})
    File.write!(Path.join(dir, "manifest.json"), json)
  end
end
