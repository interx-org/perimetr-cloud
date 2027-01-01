defmodule PerimetrCloud.NightlyTest do
  # Without systemd the service itself makes the nightly copy.
  use ExUnit.Case, async: false
  alias PerimetrCloud.{Files, Nightly, Refused}

  @moduletag capture_log: true

  defmodule Copies do
    def scheduled(cfg) do
      send(:nightly_test, {:copy, cfg, self()})

      receive do
        {:done, tag} -> File.mkdir!(Path.join(cfg["copies"], tag))
        :fail -> raise Refused, "not enough disk space for the copy"
      end

      :ok
    end
  end

  defmodule OutsideStub do
    def configure(cfg, target) do
      send(:nightly_test, {:outside, cfg, target, self()})

      receive do
        :ok -> :ok
        {:fail, reason} -> raise Refused, reason
      end
    end
  end

  setup do
    Process.flag(:trap_exit, true)
    Process.register(self(), :nightly_test)
    old = Application.get_env(:perimetr_base, :cloud)
    Application.put_env(:perimetr_base, :cloud, backup: Copies, outside: OutsideStub)
    home = System.tmp_dir!() |> Path.join("n" <> Files.random(4)) |> Path.expand()
    Files.mkdir!(home)
    File.mkdir_p!(Path.join(home, "state/data"))

    on_exit(fn ->
      Application.put_env(:perimetr_base, :cloud, old)
      File.rm_rf!(home)
    end)

    %{home: home}
  end

  defp start(c),
    do: Nightly.start_link(home: c.home, copy_first: 1, copy_check: 20, copy_retry: 20)

  defp tag(time), do: Calendar.strftime(time, "%Y%m%dT%H%M%SZ") <> "-00000001"

  test "a copy is due once after every 02:00 UTC, also when the computer was off" do
    now = ~U[2026-12-28 14:00:00Z]
    assert Nightly.due?([], now)
    assert Nightly.due?(["20261227T020000Z-00000001"], now)
    assert Nightly.due?(["20261228T015959Z-00000001"], now)
    refute Nightly.due?(["20261228T020000Z-00000001"], now)
    refute Nightly.due?(["20261227T020001Z-00000001"], ~U[2026-12-28 01:59:59Z])
    assert Nightly.due?(["20261227T015959Z-00000001"], ~U[2026-12-28 01:59:59Z])
    # A wrong clock must not stop the copies until that day comes.
    assert Nightly.due?(["20270301T020000Z-00000001"], now)
    assert Nightly.due?(["family photos"], now)
  end

  test "a missed copy is made once", c do
    {:ok, pid} = start(c)
    assert_receive {:copy, cfg, task}, 5000
    copies = Path.join(c.home, "copies")
    assert cfg == %{"home" => c.home, "copies" => copies, "keep" => 14}
    assert Files.private!(copies) == :ok
    refute_receive {:copy, _, _}, 200
    send(task, {:done, tag(DateTime.utc_now())})
    refute_receive {:copy, _, _}, 300
    GenServer.stop(pid)
  end

  test "a failed copy does not end the service and is tried again", c do
    {:ok, pid} = start(c)
    assert_receive {:copy, _, task}, 5000
    send(task, :fail)
    assert_receive {:copy, _, again}, 5000
    assert again != task and Process.alive?(pid)
    GenServer.stop(pid)
  end

  test "nothing is copied before the setup is finished", c do
    code = Path.join(c.home, "state/data/setup.code")
    File.write!(code, "")
    {:ok, pid} = start(c)
    refute_receive {:copy, _, _}, 200
    File.rm!(code)
    assert_receive {:copy, _, _}, 5000
    GenServer.stop(pid)
  end

  test "a stop does not wait for a running copy", c do
    {:ok, pid} = start(c)
    assert_receive {:copy, _, task}, 5000
    ref = Process.monitor(task)
    GenServer.stop(pid, :shutdown, 5000)
    assert_received {:DOWN, ^ref, _, _, _}
  end

  # The control program on Windows waits for it before it stops the service.
  test "a running copy is marked, whoever asked for it and however it ends", c do
    service = Path.join(c.home, "service")
    File.mkdir_p!(service)
    mark = Path.join(service, "copying.txt")

    {:ok, pid} =
      Nightly.start_link(
        home: c.home,
        copy_first: 1,
        copy_check: 60_000,
        copy_retry: 60_000,
        request_check: 20
      )

    assert_receive {:copy, _, nightly}, 5000
    # An empty file reads as none there.
    assert String.trim(File.read!(mark)) != ""
    send(nightly, :fail)
    eventually(fn -> not File.exists?(mark) end)

    File.write!(Path.join(service, "copy-request.json"), ~s({"action":"copy"}))
    assert_receive {:copy, _, asked}, 5000
    assert File.exists?(mark)
    send(asked, {:done, tag(DateTime.utc_now())})
    eventually(fn -> not File.exists?(mark) end)

    File.write!(Path.join(service, "copy-request.json"), ~s({"action":"copy"}))
    assert_receive {:copy, _, _}, 5000
    assert File.exists?(mark)
    GenServer.stop(pid, :shutdown, 5000)
    refute File.exists?(mark)
  end

  @tag :unix
  test "a server with its own timer keeps it", c do
    File.write!(Path.join(c.home, "config.json"), ~s({"name":"perimetr-cloud"}))
    assert start(c) == :ignore
  end

  test "online service requests run copy and outside without stopping the service", c do
    service = Path.join(c.home, "service")
    File.mkdir_p!(service)
    File.write!(Path.join(c.home, "config.json"), ~s({"outside":"D:/Backups"}))

    {:ok, pid} =
      Nightly.start_link(
        home: c.home,
        copy_first: 60_000,
        copy_check: 60_000,
        copy_retry: 60_000,
        request_check: 20
      )

    req = Path.join(service, "copy-request.json")
    failed = Path.join(service, "copy-failed.txt")
    File.write!(failed, "stale failure")
    File.write!(req, ~s({"action":"copy"}))

    assert_receive {:copy, cfg, task}, 5000
    assert cfg["outside"] == "D:/Backups"
    assert cfg["keep"] == 14
    # Old versions go after the copy of the night only, see `PerimetrCloud.Thinning`.
    assert cfg["asked"] == true
    send(task, {:done, tag(DateTime.utc_now())})

    eventually(fn -> not File.exists?(req) end)
    refute File.exists?(failed)

    File.write!(req, ~s({"action":"outside","target":"E:/Vault"}))
    assert_receive {:outside, _, "E:/Vault", out_task}, 5000
    send(out_task, {:fail, "this folder is on the same disk"})

    eventually(fn -> not File.exists?(req) end)
    assert File.read!(failed) == "this folder is on the same disk"
    assert Process.alive?(pid)
    GenServer.stop(pid)
  end

  defp eventually(fun, attempts \\ 100) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition did not become true in time")
      true -> Process.sleep(20) && eventually(fun, attempts - 1)
    end
  end
end
