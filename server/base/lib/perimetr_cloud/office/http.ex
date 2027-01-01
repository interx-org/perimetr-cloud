defmodule PerimetrCloud.Office.Http do
  @moduledoc "HTTP requests to the engine at its address, see `Link`."
  alias PerimetrCloud.Office.Link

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
    options = [mode: :passive, transport_opts: [timeout: timeout]]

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

  @doc """
  One request whose answer is passed on in parts, however long it is. `fun` gets
  `{:start, status, headers}` and then each `{:data, data}`, with what it returned
  before. It returns `{:cont, acc}`, or `{:halt, acc}` for an answer that nobody wants
  any more. The result is `{:ok, acc}` only for a whole answer, else `{:error, acc}`.
  """
  def stream(socket, method, path, headers, body, acc, fun) do
    options = [mode: :passive, transport_opts: [timeout: @timeout]]

    case connect(socket, options) do
      {:ok, conn} ->
        try do
          case Mint.HTTP.request(conn, method, path, headers, body) do
            {:ok, conn, ref} -> parts(conn, ref, nil, acc, fun)
            {:error, _, _} -> {:error, acc}
          end
        after
          Mint.HTTP.close(conn)
        end

      _ ->
        {:error, acc}
    end
  end

  # The next part is read when the last one has gone out, so a slow reader holds the
  # engine up and not our memory.
  defp parts(conn, ref, status, acc, fun) do
    {next, responses} =
      case Mint.HTTP.recv(conn, 0, @timeout) do
        {:ok, conn, responses} -> {conn, responses}
        {:error, _, _, responses} -> {nil, responses}
      end

    case Enum.reduce_while(responses, {:more, status, acc}, &part(&1, &2, ref, fun)) do
      {:more, status, acc} when next != nil -> parts(next, ref, status, acc, fun)
      {:done, acc} -> {:ok, acc}
      answer -> {:error, elem(answer, tuple_size(answer) - 1)}
    end
  end

  defp part({:status, ref, status}, {:more, nil, acc}, ref, _), do: {:cont, {:more, status, acc}}

  defp part({:headers, ref, headers}, {:more, status, acc}, ref, fun) when is_integer(status),
    do: go(fun.({:start, status, headers}, acc), :started)

  defp part({:data, ref, data}, {:more, :started, acc}, ref, fun),
    do: go(fun.({:data, data}, acc), :started)

  defp part({:done, ref}, {:more, :started, acc}, ref, _), do: {:halt, {:done, acc}}
  # Headers after the body say nothing that a browser gets.
  defp part({:headers, ref, _}, {:more, :started, _} = so_far, ref, _), do: {:cont, so_far}
  defp part(_, {:more, _, acc}, _, _), do: {:halt, {:error, acc}}

  defp go({:cont, acc}, status), do: {:cont, {:more, status, acc}}
  defp go({:halt, acc}, _), do: {:halt, {:error, acc}}

  def header(headers, name), do: for({^name, value} <- headers, do: value)

  defp connect(socket, options) do
    with {:error, _} <- Link.connect(socket, options),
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
