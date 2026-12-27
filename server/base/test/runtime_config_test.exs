defmodule PerimetrBase.RuntimeConfigTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.RuntimeConfig

  @managed %{
    "BASE_MANAGED_QA" => "1",
    "BASE_HTTP_PORT" => "48123",
    "BASE_PG_SYSTEM_ID" => "7654321098765432100",
    "BASE_BUILD_SHA" => String.duplicate("ab", 20)
  }

  defp load(env), do: RuntimeConfig.load!(&Map.get(env, &1))

  test "Drive needs an explicit new QA database opt-in" do
    assert %{drive: false} = load(%{})
    assert %{drive: true} = load(%{"BASE_DRIVE_QA" => "1"})

    for value <- ["", "true", "1 "] do
      assert_raise ArgumentError, fn -> load(%{"BASE_DRIVE_QA" => value}) end
    end
  end

  test "only an absent web port gets the CI default" do
    assert %{port: 47631, revision: nil, system_id: nil} = load(%{})

    for port <- [1024, 47631, 65535] do
      assert load(%{"BASE_HTTP_PORT" => to_string(port)}).port == port
    end

    for invalid <- ["", "1023", "5432", "65536", "04812", "+4812", "4812 ", "4812\n", "0x1234"] do
      assert_raise ArgumentError, fn -> load(%{"BASE_HTTP_PORT" => invalid}) end
    end
  end

  test "managed startup requires installer settings before the repo starts" do
    for key <- ~w(BASE_HTTP_PORT BASE_PG_SYSTEM_ID BASE_BUILD_SHA) do
      assert_raise ArgumentError, fn -> load(Map.delete(@managed, key)) end
    end

    assert_raise ArgumentError, fn -> load(%{@managed | "BASE_HTTP_PORT" => "47631"}) end
    assert load(@managed).revision == @managed["BASE_BUILD_SHA"]
  end

  test "malformed installer settings cannot downgrade a managed launch" do
    for {key, bad_values} <- [
          {"BASE_MANAGED_QA", ["", "yes", "01", "1 "]},
          {"BASE_PG_SYSTEM_ID", ["", "0", "-123", "1.0", "123\n", "0123", "12a"]},
          {"BASE_BUILD_SHA",
           [
             "",
             String.duplicate("A", 40),
             String.duplicate("a", 39),
             String.duplicate("f", 41),
             @managed["BASE_BUILD_SHA"] <> "\n",
             String.duplicate("g", 40)
           ]}
        ],
        bad <- bad_values do
      assert_raise ArgumentError, fn -> load(Map.put(@managed, key, bad)) end
    end

    assert %{revision: nil, system_id: nil} = load(Map.delete(@managed, "BASE_MANAGED_QA"))
  end

  test "listener, URL, exact LiveView origins and host checks agree" do
    for env <- [%{}, @managed] do
      %{port: port} = runtime = load(env)
      opts = RuntimeConfig.endpoint(runtime)
      assert opts[:http] == [ip: {127, 0, 0, 1}, port: port]
      assert opts[:url] == [scheme: "http", host: "127.0.0.1", port: port]
      assert opts[:check_origin] == ["http://127.0.0.1:#{port}", "http://localhost:#{port}"]

      for host <- ["127.0.0.1", "localhost", "LOCALHOST"] do
        assert RuntimeConfig.valid_host?(runtime, host, port, ["#{host}:#{port}"])
        assert RuntimeConfig.valid_host?(runtime, host, port, [])
        refute RuntimeConfig.valid_host?(runtime, host, port + 1, [])
        refute RuntimeConfig.valid_host?(runtime, host, port, ["#{host}:#{port + 1}"])
        refute RuntimeConfig.valid_host?(runtime, host, port, [host, host])
      end

      refute RuntimeConfig.valid_host?(runtime, "localhost.evil", port, [])
      refute RuntimeConfig.valid_host?(runtime, "localhost", port, ["127.0.0.1:#{port}"])
    end
  end

  test "each new connection must independently prove the expected cluster" do
    expected = @managed["BASE_PG_SYSTEM_ID"]

    query = fn reply, sql, [] ->
      assert sql == "SELECT system_identifier::text FROM pg_catalog.pg_control_system()"
      reply
    end

    assert RuntimeConfig.connection_options(load(%{}), query) == []
    [after_connect: check] = RuntimeConfig.connection_options(load(@managed), query)
    assert :ok = check.({:ok, %{rows: [[expected]]}})

    for bad <- [
          {:ok, %{rows: [["999"]]}},
          {:ok, %{rows: []}},
          {:ok, %{rows: [[expected], [expected]]}},
          {:error, :denied}
        ] do
      {pid, ref} = spawn_monitor(fn -> check.(bad) end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1000
    end
  end

  test "the bootstrap check rejects a failed query even after a successful pool check" do
    runtime = load(@managed)
    success = {:ok, %{rows: [[runtime.system_id]]}}
    [after_connect: check] = RuntimeConfig.connection_options(runtime, fn _, _, [] -> success end)
    assert :ok = check.(:connection)

    assert_raise RuntimeError, "QA PostgreSQL identity check failed", fn ->
      RuntimeConfig.verify_cluster!(runtime, fn _, [] -> {:error, :denied} end)
    end

    assert :ok = RuntimeConfig.verify_cluster!(load(%{}), fn _, _ -> flunk("unexpected SQL") end)
  end
end
