defmodule PerimetrCloud.Office.Jwt do
  @moduledoc "HS256 tokens between us and the engine. The key exists only for one start of the engine."

  @header Base.url_encode64(~s({"alg":"HS256","typ":"JWT"}), padding: false)

  def sign(claims, key) do
    body = @header <> "." <> encode(Jason.encode!(claims))
    body <> "." <> encode(mac(key, body))
  end

  @doc "The `payload` claim of a token that is ours and has not expired."
  def verify(token, key) do
    with [header, claims, signature] <- String.split(token, "."),
         true <- Plug.Crypto.secure_compare(encode(mac(key, header <> "." <> claims)), signature),
         {:ok, %{"alg" => "HS256"}} <- decode(header),
         {:ok, %{"exp" => expires, "payload" => %{} = payload}} when is_number(expires) <-
           decode(claims),
         true <- System.os_time(:second) < expires do
      {:ok, payload}
    else
      _ -> :error
    end
  end

  defp mac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)
  defp encode(data), do: Base.url_encode64(data, padding: false)

  defp decode(part) do
    with {:ok, json} <- Base.url_decode64(part, padding: false), do: Jason.decode(json)
  end
end
