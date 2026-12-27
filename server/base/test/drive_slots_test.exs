defmodule PerimetrBase.DriveSlotsTest do
  use ExUnit.Case
  alias PerimetrBase.DriveSlots

  setup do
    start_supervised!(DriveSlots)
    :ok
  end

  test "one per employee, two total, released after return, raise and untrappable exit" do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        DriveSlots.run(:preview, 1, fn ->
          send(parent, :busy)

          receive do
            :never -> nil
          end
        end)
      end)

    assert_receive :busy
    assert {:error, :busy} = DriveSlots.run(:preview, 1, fn -> flunk() end)

    assert :ok =
             DriveSlots.run(:preview, 2, fn ->
               assert {:error, :busy} = DriveSlots.run(:preview, 3, fn -> flunk() end)
               :ok
             end)

    assert_raise RuntimeError, fn -> DriveSlots.run(:preview, 2, fn -> raise "fail" end) end
    assert :ok = DriveSlots.run(:preview, 2, fn -> :ok end)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert :ok = DriveSlots.run(:preview, 1, fn -> :ok end)
  end
end
