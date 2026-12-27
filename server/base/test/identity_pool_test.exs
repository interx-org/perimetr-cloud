defmodule PerimetrBase.IdentityPoolTest do
  use ExUnit.Case, async: false
  alias PerimetrBase.{DatabaseConfig, RuntimeConfig}

  @tag :capture_log
  test "unverified after_connect workers cannot check a socket back into the real pool" do
    caller = self()
    runtime = %RuntimeConfig{system_id: "0"}

    for kind <- [:wrong, :denied] do
      query = fn conn, sql, args ->
        reply = Postgrex.query(conn, sql, args)
        send(caller, {:checked, kind})
        if kind == :wrong, do: reply, else: {:error, :denied}
      end

      opts =
        DatabaseConfig.options!() ++
          RuntimeConfig.connection_options(runtime, query) ++
          [pool_size: 1, backoff_min: 100, backoff_max: 200]

      {:ok, pid} = Postgrex.start_link(opts)

      try do
        assert_receive {:checked, ^kind}, 3000
        assert_receive {:checked, ^kind}, 3000
        assert {:error, _} = Postgrex.query(pid, "SELECT 1", [], queue: false, timeout: 500)
      after
        Supervisor.stop(pid)
      end
    end
  end
end
