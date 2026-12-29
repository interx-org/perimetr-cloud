defmodule PerimetrCloud.Office.AssetsTest do
  use ExUnit.Case, async: false
  alias PerimetrCloud.Office.Assets

  test "loading ahead ends together with the store of the files" do
    # An engine that takes the connection and never answers.
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(listener)
    engine = %{prefix: "/1.0.0-test", socket: {port, String.duplicate("a", 64)}}

    start_supervised!({Assets, %{}})
    Assets.reset(engine)
    warm = :sys.get_state(Assets).warm
    watch = Process.monitor(warm)
    refute_receive {:DOWN, ^watch, _, _, _}, 200

    stop_supervised!(Assets)
    assert_receive {:DOWN, ^watch, _, _, _}, 1000
  end

  test "a failure while loading ahead leaves the store alone" do
    start_supervised!({Assets, %{}})
    pid = Process.whereis(Assets)
    Assets.reset(%{prefix: "/1.0.0-test", socket: :nowhere})
    :sys.get_state(Assets)
    Process.sleep(200)
    assert Process.whereis(Assets) == pid
    assert :sys.get_state(Assets).sizes == %{}
  end
end
