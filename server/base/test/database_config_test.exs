defmodule PerimetrBase.DatabaseConfigTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.DatabaseConfig

  defp settings do
    %{
      "BASE_PG_HOST" => "127.0.0.1",
      "BASE_PG_PORT" => "55432",
      "BASE_PG_DATABASE" => "perimetr_base_qa",
      "BASE_PG_USER" => "perimetr_base_qa",
      "BASE_PG_PASSWORD" => Base.encode16(:crypto.strong_rand_bytes(24)),
      "PGHOST" => "outside.invalid",
      "PGDATABASE" => "postgres",
      "PGUSER" => "postgres",
      "PGPORT" => "5432",
      "PGPASSWORD" => "ignored",
      "DATABASE_URL" => "postgres://outside.invalid/postgres"
    }
  end

  defp options(env), do: DatabaseConfig.options!(&Map.get(env, &1))

  test "connection options use only the explicit dedicated QA endpoint" do
    env = settings()
    opts = options(env)
    assert opts[:hostname] == "127.0.0.1"
    assert opts[:port] == 55432
    assert opts[:database] == "perimetr_base_qa"
    assert opts[:username] == "perimetr_base_qa"
    assert opts[:password] == env["BASE_PG_PASSWORD"]
    refute opts[:url] || opts[:socket] || opts[:socket_dir]
  end

  test "missing or blank QA values never fall back to inherited settings" do
    env = settings()

    for key <- Map.keys(env), String.starts_with?(key, "BASE_PG_") do
      assert_raise ArgumentError, fn -> options(Map.delete(env, key)) end
      assert_raise ArgumentError, fn -> options(Map.put(env, key, "  ")) end
    end
  end

  test "reject non-QA targets and ambiguous ports before connecting" do
    env = settings()

    for {key, values} <- [
          {"BASE_PG_HOST", ["localhost", "::1", "/tmp", "127.0.0.1.example"]},
          {"BASE_PG_PORT", ["0", "-1", "80", "5432", "05432", "5432x", "65536"]},
          {"BASE_PG_DATABASE", ["postgres", "production", "perimetr_base_qa_backup"]},
          {"BASE_PG_USER", ["postgres", "root", "someone_else"]}
        ],
        value <- values do
      error = assert_raise ArgumentError, fn -> options(Map.put(env, key, value)) end
      refute Exception.message(error) =~ env["BASE_PG_PASSWORD"]
    end
  end

  test "test schemas cannot select the app, public or arbitrary SQL" do
    for schema <- [nil, "public", "base_pilot", "qa_test_", "qa_test_abc,public"] do
      assert_raise ArgumentError, fn -> DatabaseConfig.schema!(false, schema) end
    end

    schema = "qa_test_" <> String.duplicate("a", 32)
    assert DatabaseConfig.schema!(false, schema) == schema
    assert_raise ArgumentError, fn -> DatabaseConfig.schema!(true, schema) end
  end
end
