defmodule PerimetrBase.DatabaseConfig do
  @moduledoc false

  def options!(get \\ &System.get_env/1) do
    host = get.("BASE_PG_HOST")
    port = get.("BASE_PG_PORT")
    database = get.("BASE_PG_DATABASE")
    user = get.("BASE_PG_USER")
    password = get.("BASE_PG_PASSWORD")

    unless host == "127.0.0.1" and database == "perimetr_base_qa" and
             user == "perimetr_base_qa" and is_binary(password) and
             String.trim(password) != "" and is_binary(port) and
             Regex.match?(~r/\A[1-9][0-9]{3,4}\z/, port) do
      raise ArgumentError, "explicit loopback BASE_PG_* QA settings required"
    end

    port = String.to_integer(port)

    unless port in 1024..65535 and port != 5432 do
      raise ArgumentError, "a nonstandard BASE_PG_PORT is required"
    end

    [hostname: host, port: port, database: database, username: user, password: password]
  end

  def schema!(true, nil), do: "base_pilot"

  def schema!(false, name) when is_binary(name) do
    if Regex.match?(~r/\Aqa_test_[0-9a-f]{32}\z/, name),
      do: name,
      else: raise(ArgumentError, "invalid QA test schema")
  end

  def schema!(_, _), do: raise(ArgumentError, "invalid schema for this environment")
end
