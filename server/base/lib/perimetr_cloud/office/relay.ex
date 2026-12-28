defmodule PerimetrCloud.Office.Relay do
  @moduledoc """
  A WebSocket between a browser and the engine. Every message in either
  direction needs the rights of its session at that moment.
  """
  @behaviour WebSock
  alias PerimetrCloud.Office.Rooms

  @watch 15_000
  @silence 150_000
  # The limit of the engine for one message.
  @largest 100_000_000
  @change ~s("type":"saveChanges")

  @doc "Turns the request into a WebSocket. The rights were just checked."
  def upgrade(conn, state) do
    WebSockAdapter.upgrade(conn, __MODULE__, state,
      timeout: @silence,
      compress: false,
      max_frame_size: @largest,
      max_fragmented_message_size: @largest,
      validate_utf8: false
    )
  end

  @impl true
  def init(%{key: key} = state) do
    Process.flag(:sensitive, true)

    with {:ok, engine} <- connect(state) do
      Rooms.socket(key)
      Process.send_after(self(), :watch, @watch)
      state = Map.merge(state, engine)
      from_engine(state.first, Map.delete(state, :first))
    else
      _ -> {:stop, :normal, state}
    end
  end

  # Waits for the engine's answer first, so nothing has to be held back.
  defp connect(%{engine: engine, path: path, headers: headers}) do
    options = [
      hostname: "localhost",
      mode: :passive,
      protocols: [:http1],
      transport_opts: [timeout: 10_000, send_timeout: 30_000]
    ]

    with {:ok, conn} <- Mint.HTTP.connect(:http, {:local, engine.socket}, 0, options),
         {:ok, conn, ref} <- Mint.WebSocket.upgrade(:ws, conn, path, headers),
         {:ok, conn, status, answer, first} <- answer(conn, ref, nil, []),
         {:ok, conn, ws} <- Mint.WebSocket.new(conn, ref, status, answer),
         {:ok, conn} <- Mint.HTTP.set_mode(conn, :active) do
      {:ok, %{conn: conn, ref: ref, ws: ws, first: first}}
    else
      _ -> :error
    end
  end

  defp answer(conn, ref, status, headers) do
    with {:ok, conn, parts} <- Mint.HTTP.recv(conn, 0, 10_000) do
      status =
        Enum.find_value(parts, status, &with({:status, ^ref, s} <- &1, do: s, else: (_ -> nil)))

      headers =
        Enum.find_value(parts, headers, &with({:headers, ^ref, h} <- &1, do: h, else: (_ -> nil)))

      if Enum.any?(parts, &match?({:done, ^ref}, &1)),
        do: {:ok, conn, status, headers, for({:data, ^ref, data} <- parts, do: data)},
        else: answer(conn, ref, status, headers)
    end
  end

  @impl true
  def handle_in({data, opcode: kind}, state) do
    cond do
      not allowed?(state) -> refuse(state)
      # Before the engine can answer: an editor without unsent edits then proves
      # that the change is known here.
      change?(data) and not Rooms.changed(state.sid) -> refuse(state)
      true -> to_engine({kind, data}, state, [])
    end
  end

  @doc "Whether the message carries an edit."
  def change?(data),
    do: :binary.match(data, @change, scope: {0, min(byte_size(data), 160)}) != :nomatch

  @impl true
  def handle_info(:watch, state) do
    Process.send_after(self(), :watch, @watch)
    if allowed?(state), do: {:ok, state}, else: refuse(state)
  end

  def handle_info(message, %{ref: ref} = state) do
    case Mint.WebSocket.stream(state.conn, message) do
      {:ok, conn, parts} ->
        data = for {:data, ^ref, data} <- parts, do: data
        from_engine(data, %{state | conn: conn})

      {:error, conn, _, _} ->
        {:stop, :normal, %{state | conn: conn}}

      :unknown ->
        {:ok, state}
    end
  end

  @impl true
  def terminate(_, state) do
    if state[:conn], do: Mint.HTTP.close(state.conn)
    :ok
  end

  defp from_engine([], state), do: {:ok, state}

  defp from_engine(data, state) do
    case Mint.WebSocket.decode(state.ws, IO.iodata_to_binary(data)) do
      {:ok, ws, frames} -> pass(frames, %{state | ws: ws})
      {:error, ws, _} -> {:stop, :normal, %{state | ws: ws}}
    end
  end

  defp pass(frames, state) do
    messages = for {kind, data} when kind in [:text, :binary] <- frames, do: {kind, data}

    cond do
      Enum.any?(frames, &match?({:error, _}, &1)) -> {:stop, :normal, state}
      messages != [] and not allowed?(state) -> refuse(state)
      Enum.any?(frames, &match?({:close, _, _}, &1)) -> {:stop, :normal, 1000, messages, state}
      ping = List.keyfind(frames, :ping, 0) -> to_engine({:pong, elem(ping, 1)}, state, messages)
      true -> {:push, messages, state}
    end
  end

  defp to_engine(frame, state, messages) do
    with {:ok, ws, data} <- Mint.WebSocket.encode(state.ws, frame),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(state.conn, state.ref, data) do
      {:push, messages, %{state | ws: ws, conn: conn}}
    else
      _ -> {:stop, :normal, state}
    end
  end

  defp allowed?(%{sid: sid, key: key}), do: Rooms.auth(sid) == {:ok, key}
  defp refuse(state), do: {:stop, :normal, 1008, state}
end
