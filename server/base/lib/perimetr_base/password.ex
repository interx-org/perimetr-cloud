defmodule PerimetrBase.Password do
  @moduledoc false

  def token, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  def digest(value), do: Base.encode16(:crypto.hash(:sha256, value))

  def hash(password) do
    salt = :crypto.strong_rand_bytes(16)
    Base.encode16(salt <> derive(password, salt))
  end

  def matches?(password, encoded) when is_binary(password) and is_binary(encoded) do
    case Base.decode16(encoded) do
      {:ok, <<salt::binary-size(16), expected::binary-size(32)>>} ->
        Plug.Crypto.secure_compare(derive(password, salt), expected)

      _ ->
        false
    end
  end

  def matches?(_, _), do: false

  defp derive(password, salt), do: :crypto.pbkdf2_hmac(:sha256, password, salt, 600_000, 32)
end
