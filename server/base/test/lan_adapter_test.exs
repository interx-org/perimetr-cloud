defmodule PerimetrBase.LanAdapterTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.{LanAdapter, RuntimeConfig}

  @host "p-0123456789abcdef01234567.cloud.example"
  @origin "https://#{@host}:49163"
  @env %{
    "BASE_MANAGED_QA" => "1",
    "BASE_HTTP_PORT" => "49163",
    "BASE_DRIVE_QA" => "1",
    "BASE_BUILD_SHA" => String.duplicate("a", 40),
    "BASE_PG_SYSTEM_ID" => "123456",
    "CLOUD_LAN" => "192.168.10.4",
    "CLOUD_CLIENTS" => "192.168.10.0/24",
    "CLOUD_CERT" => "server.crt",
    "CLOUD_KEY" => "server.key",
    "CLOUD_DNS_NAME" => @host
  }

  # Stop at the adapter boundary, before any socket upgrade or DAV dispatch.
  def call(_, _), do: :accepted

  defp request(path, headers, host \\ @host) do
    runtime = RuntimeConfig.load!(&Map.get(@env, &1))
    conn = Plug.Test.conn(:get, "https://#{host}:49163" <> path)

    conn = %{
      conn
      | remote_ip: {192, 168, 10, 5},
        req_headers: [{"host", "#{host}:49163"} | headers]
    }

    LanAdapter.call(conn, {__MODULE__, [], runtime})
  end

  test "LiveView requires the single exact named origin" do
    assert request("/live/websocket", [{"origin", @origin}]) == :accepted
    assert %{status: 403} = request("/live/websocket", [])
    assert %{status: 403} = request("/live/websocket", List.duplicate({"origin", @origin}, 2))

    for origin <- ["https://192.168.10.4:49163", "https://#{@host}", @origin <> "/", "null"] do
      assert %{status: 403} = request("/live/websocket", [{"origin", origin}])
      assert %{status: 403} = request("/manage", [{"origin", origin}])
    end
  end

  test "ordinary and DAV requests have no IP alias or proxy override" do
    for path <- ["/manage", "/dav/"] do
      assert request(path, []) == :accepted
      assert %{status: 403} = request(path, [], @env["CLOUD_LAN"])

      for header <- ~w(forwarded x-forwarded-for x-forwarded-host x-forwarded-proto) do
        assert %{status: 403} = request(path, [{header, @host}])
      end
    end
  end
end
