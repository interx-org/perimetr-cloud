defmodule PerimetrBase.EndpointTest do
  use ExUnit.Case, async: false
  import Plug.Conn
  import Plug.Test
  alias PerimetrBase.{Endpoint, RuntimeConfig}

  @sha String.duplicate("ab", 20)

  defp boot(env) do
    runtime = RuntimeConfig.load!(&Map.get(env, &1))
    opts = RuntimeConfig.endpoint(runtime)
    start_supervised!({Phoenix.PubSub, name: PerimetrBase.PubSub})

    start_supervised!(
      {Endpoint,
       Keyword.merge(opts, server: false, secret_key_base: :crypto.strong_rand_bytes(64))}
    )
  end

  defp request(method, url), do: conn(method, url) |> Endpoint.call([])

  test "default listener keeps health, hides revision and uses the QA session name" do
    boot(%{"BASE_BUILD_SHA" => @sha})
    assert Endpoint.url() == "http://127.0.0.1:47631"
    assert Endpoint.session()[:key] == "_perimetr_base_qa"
    assert %{status: 200, resp_body: "ok"} = request(:get, Endpoint.url() <> "/health")
    assert request(:get, Endpoint.url() <> "/qa/revision").status == 404
  end

  test "managed revision is GET-only, host checked and independent of sessions and DB" do
    boot(%{
      "BASE_MANAGED_QA" => "1",
      "BASE_HTTP_PORT" => "48123",
      "BASE_PG_SYSTEM_ID" => "7654321098765432100",
      "BASE_BUILD_SHA" => @sha
    })

    assert Endpoint.url() == "http://127.0.0.1:48123"
    assert Endpoint.session()[:key] == "_perimetr_base_qa_48123"
    assert Endpoint.session()[:http_only]
    assert Endpoint.session()[:same_site] == "Strict"
    assert Endpoint.config(:http)[:port] == 48123
    assert Endpoint.config(:check_origin) == ["http://127.0.0.1:48123", "http://localhost:48123"]
    assert %{status: 200, resp_body: "ok"} = request(:get, Endpoint.url() <> "/health")
    revision = Endpoint.url() <> "/qa/revision"
    assert %{status: 200, resp_body: @sha} = response = request(:get, revision)
    assert ["text/plain" <> _] = get_resp_header(response, "content-type")
    assert get_resp_header(response, "cache-control") == ["no-store"]
    assert get_resp_header(response, "set-cookie") == []
    assert request(:post, revision).status == 405
    assert request(:get, "http://localhost:47631/qa/revision").status == 403
    assert request(:get, "http://outside.invalid:48123/qa/revision").status == 403
  end
end
