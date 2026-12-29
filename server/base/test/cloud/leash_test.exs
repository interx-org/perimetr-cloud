defmodule PerimetrCloud.LeashTest do
  use ExUnit.Case, async: true
  alias PerimetrCloud.Leash

  test "the end of the input stops the service once, lines before it do not" do
    me = self()
    {reader, writer} = {spawn_link(fn -> device(me) end), make_ref()}
    pid = Leash.hold(reader, fn -> send(me, {:stopped, writer}) end)
    watch = Process.monitor(pid)
    send(reader, {:answer, "a line\n"})
    refute_receive {:stopped, _}, 200
    send(reader, {:answer, :eof})
    assert_receive {:stopped, ^writer}, 1000
    assert_receive {:DOWN, ^watch, _, _, :normal}, 1000
    refute_received {:stopped, _}
  end

  test "an input that cannot be read is an end, too" do
    me = self()
    reader = spawn_link(fn -> device(me) end)
    Leash.hold(reader, fn -> send(me, :stopped) end)
    send(reader, {:answer, {:error, :terminated}})
    assert_receive :stopped, 1000
  end

  # An input device that answers when the test says so.
  defp device(test) do
    receive do
      {:io_request, from, ref, _} ->
        receive do
          {:answer, answer} -> send(from, {:io_reply, ref, answer})
        end

        device(test)
    end
  end
end
