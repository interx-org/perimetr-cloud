defmodule PerimetrEdge.JournalTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  require Logger

  defmodule Part do
    @moduledoc "Fails like the TLS library does: with what it holds in a report."
    use GenServer
    def init(secret), do: {:ok, secret}
    def handle_cast(_, _), do: raise("broken")
  end

  test "a failed part tells that it failed, but nothing that it held" do
    log =
      capture_log(fn ->
        {:ok, pid} = GenServer.start(Part, "password=hunter2")
        ref = Process.monitor(pid)
        GenServer.cast(pid, "cookie=secret1")
        assert_receive {:DOWN, ^ref, _, _, _}
        {:ok, task} = Task.start(fn -> raise "password=hunter2" end)
        ref = Process.monitor(task)
        assert_receive {:DOWN, ^ref, _, _, _}
        # So do libraries of Erlang.
        :logger.error(%{label: {:gen_statem, :terminate}, state: "cookie=secret1"}, %{})
        :logger.error(~c"~p", ["cookie=secret1"])
        Process.sleep(100)
      end)

    assert log =~ "An internal part failed"
    refute log =~ ~r/hunter2|secret1|password|cookie/
  end

  test "our own notices stay" do
    assert capture_log(fn -> PerimetrEdge.Journal.note("Perimetr is connected") end) =~
             "Perimetr is connected"
  end
end
