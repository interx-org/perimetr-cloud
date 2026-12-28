defmodule PerimetrCloud.Office.Http do
  @moduledoc "HTTP requests to the engine through its unix socket."

  @limit 100 * 1_048_576
  @timeout 35_000

  @doc """
  One request on its own connection: `{:ok, status, headers, body}` or an error.

  An `{:error, :interrupted}` is a failed read or write. Any other reason is an
  answer that must not be used. Options: `:limit` in bytes, `:timeout` in ms
  without any byte, and `:until`, a monotonic time in ms that ends the request.
  """
  def request(socket, method, path, headers \\ [], body \\ nil, opts \\ []) do
    timeout = left(opts, opts[:timeout] || @timeout)
    options = [hostname: "localhost", mode: :passive, transport_opts: [timeout: timeout]]

    with true <- timeout > 0 || {:error, :interrupted},
         {:ok, conn} <- connect(socket, options) do
      try do
        with {:ok, conn, ref} <- Mint.HTTP.request(conn, method, path, headers, body) do
          answer = %{status: nil, headers: [], size: 0, body: [], limit: opts[:limit] || @limit}
          receive_all(conn, ref, answer, opts)
        else
          {:error, _, _} -> {:error, :interrupted}
        end
      after
        Mint.HTTP.close(conn)
      end
    end
  end

  def header(headers, name), do: for({^name, value} <- headers, do: value)

  defp connect(socket, options) do
    with {:error, _} <- Mint.HTTP.connect(:http, {:local, socket}, 0, options),
         do: {:error, :interrupted}
  end

  defp receive_all(conn, ref, answer, opts) do
    case left(opts, opts[:timeout] || @timeout) do
      time when time <= 0 ->
        {:error, :interrupted}

      time ->
        case Mint.HTTP.recv(conn, 0, time) do
          {:ok, conn, responses} ->
            with {:more, answer} <- collect(responses, ref, answer),
                 do: receive_all(conn, ref, answer, opts)

          {:error, _, %Mint.HTTPError{}, _} ->
            {:error, :invalid}

          {:error, _, _, responses} ->
            with {:more, _} <- collect(responses, ref, answer), do: {:error, :interrupted}
        end
    end
  end

  defp collect(responses, ref, answer) do
    Enum.reduce_while(responses, {:more, answer}, fn
      {:status, ^ref, status}, {_, a} ->
        {:cont, {:more, %{a | status: status}}}

      {:headers, ^ref, headers}, {_, a} ->
        {:cont, {:more, %{a | headers: a.headers ++ headers}}}

      {:data, ^ref, data}, {_, a} when a.size + byte_size(data) <= a.limit ->
        {:cont, {:more, %{a | size: a.size + byte_size(data), body: [a.body, data]}}}

      {:data, ^ref, _}, _ ->
        {:halt, {:error, :too_large}}

      {:done, ^ref}, {_, a} ->
        {:halt, {:ok, a.status, a.headers, IO.iodata_to_binary(a.body)}}

      _, _ ->
        {:halt, {:error, :invalid}}
    end)
  end

  defp left(opts, timeout) do
    case opts[:until] do
      nil -> timeout
      until -> min(timeout, until - System.monotonic_time(:millisecond))
    end
  end
end
