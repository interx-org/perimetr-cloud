defmodule PerimetrDrive.RangeTest do
  use ExUnit.Case, async: true
  import PerimetrDrive.Range

  test "single ranges use inclusive 64-bit offsets" do
    assert select([], 0) == {:ok, 200, 0, 0}
    assert select(["bytes=4294967296-"], 5_000_000_000) == {:ok, 206, 4_294_967_296, 705_032_704}
    assert select(["bytes=1-1"], 3) == {:ok, 206, 1, 1}
    assert select(["bytes=1-5"], 3) == {:ok, 206, 1, 2}
    assert select(["bytes=-2"], 3) == {:ok, 206, 1, 2}
    assert select(["bytes=-9"], 3) == {:ok, 206, 0, 3}
    assert select(["bytes=0-"], 0) == {:error, :range}

    for bad <- [
          ["bytes=-0"],
          ["bytes=3-"],
          ["bytes=2-1"],
          ["bytes=-"],
          ["bytes=0-1,2-3"],
          ["bytes=1-", "bytes=2-"]
        ] do
      assert select(bad, 3) == {:error, :range}
    end
  end
end
