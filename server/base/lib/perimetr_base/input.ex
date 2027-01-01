defmodule PerimetrBase.Input do
  @moduledoc false
  alias PerimetrBase.DB

  def field(conn, params, key, required \\ true) do
    raw = Map.get(params, key, "")
    unless is_binary(raw) and byte_size(raw) <= 256 and String.valid?(raw), do: DB.reject(conn)
    value = String.trim(raw)
    if (required and value == "") or String.contains?(value, <<0>>), do: DB.reject(conn)
    value
  end

  def login(conn, params) do
    value = field(conn, params, "login") |> String.downcase()
    unless login?(value), do: DB.reject(conn)
    value
  end

  def login?(value), do: Regex.match?(~r/\A[a-z0-9._-]{3,64}\z/, value)

  def password(conn, params, key \\ "password") do
    value = params[key]
    unless password?(value), do: DB.reject(conn)
    value
  end

  def password?(value) do
    is_binary(value) and byte_size(value) <= 256 and String.valid?(value) and
      String.length(String.trim(value)) >= 12
  end

  def id(conn, value) when is_binary(value) and byte_size(value) <= 18 do
    case Integer.parse(value) do
      {id, ""} when id > 0 -> id
      _ -> DB.reject(conn)
    end
  end

  def id(conn, _), do: DB.reject(conn)

  def reference(_conn, _, value) when value in [nil, ""], do: nil

  def reference(conn, table, value) when table in ["offices", "entities", "departments"] do
    key = id(conn, value)
    unless DB.one(conn, "SELECT id FROM #{table} WHERE id = $1", [key]), do: DB.reject(conn)
    key
  end
end
