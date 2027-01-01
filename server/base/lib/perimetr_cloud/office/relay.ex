defmodule PerimetrCloud.Office.Relay do
  @moduledoc """
  A WebSocket between a browser and the engine. Every message in either
  direction needs the rights of its session at that moment.
  """
  @behaviour WebSock
  alias PerimetrCloud.External.Places
  alias PerimetrCloud.Office.{Link, Rooms}

  @watch 15_000
  @silence 150_000
  # The limit of the engine for one message. Outside it is `Places.message/0`.
  @largest 100_000_000

  # What the pages of the editor send besides `saveChanges`. None of it changes the document.
  @service ~w(auth authChangesAck clientLog close cursor extendSession forceSaveStart getLock
              getMessages isSaveLock message openDocument rpc unLockDocument unSaveLock)
  # Engine.IO and Socket.IO themselves: close, ping, pong, upgrade, noop, connect, disconnect.
  @control ~w(1 2 3 5 6 2probe 3probe 40 41)
  # Longer messages are not read. Those above are short.
  @read 65_536
  # The one with the names may have the changes of the last minutes in it.
  @named 8_388_608

  @doc "Turns the request into a WebSocket. The rights were just checked."
  def upgrade(conn, state) do
    largest = if state[:outside], do: Places.message(), else: @largest

    WebSockAdapter.upgrade(conn, __MODULE__, state,
      timeout: @silence,
      compress: false,
      # With its header.
      max_frame_size: largest + 14,
      max_fragmented_message_size: largest,
      validate_utf8: false
    )
  end

  @impl true
  def init(%{key: key} = state) do
    Process.flag(:sensitive, true)

    with {:ok, engine} <- connect(state) do
      Rooms.socket(key)
      Registry.register(PerimetrCloud.Office.Registry, {:relay, self()}, nil)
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
      mode: :passive,
      protocols: [:http1],
      transport_opts: [timeout: 10_000, send_timeout: 30_000]
    ]

    with {:ok, conn} <- Link.connect(engine.socket, options),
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
      (kind == :binary or change?(data)) and not Rooms.changed(state.sid) -> refuse(state)
      true -> to_engine({kind, data}, state, [])
    end
  end

  @doc """
  Whether a message to the engine may carry an edit: everything but what is known to carry
  none. Whose edits are still unsaved decides whose name the document is saved under, so
  another spelling of the same message must not hide one.
  """
  def change?(packet) when packet in @control, do: false
  def change?(packet) when byte_size(packet) > @read, do: true

  def change?("4" <> <<kind, json::binary>>) when kind in ~c"02" do
    case {kind, Jason.decode(json, objects: :ordered_objects)} do
      {?2, {:ok, ["message", data]}} -> not service?(data)
      # The first message may come with the connection.
      {?0, {:ok, %Jason.OrderedObject{} = auth}} -> not Enum.all?(all(auth, "data"), &service?/1)
      _ -> true
    end
  end

  def change?(_), do: true

  @doc "The same for a request without a WebSocket, which may carry several messages."
  def changes?(body),
    do: byte_size(body) > @read or body |> String.split("\x1e") |> Enum.any?(&change?/1)

  defp service?(%Jason.OrderedObject{} = data) do
    case all(data, "type") do
      # With an index it takes back edits that the engine has already.
      ["unLockDocument"] -> Enum.all?(all(data, "deleteIndex"), &(&1 in [nil, -1]))
      [type] -> type in @service
      _ -> false
    end
  end

  defp service?(_), do: false

  # Readers of JSON differ in which of two equal names counts.
  defp all(%{values: values}, name), do: for({^name, value} <- values, do: value)

  @impl true
  def handle_info(:watch, state) do
    Process.send_after(self(), :watch, @watch)
    if allowed?(state), do: {:ok, state}, else: refuse(state)
  end

  def handle_info(:check, state), do: if(allowed?(state), do: {:ok, state}, else: refuse(state))
  # The same page has two newer connections.
  def handle_info(:replaced, state), do: refuse(state)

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
      Enum.any?(frames, &match?({:error, _}, &1)) ->
        {:stop, :normal, state}

      messages != [] and not allowed?(state) ->
        refuse(state)

      Enum.any?(frames, &match?({:close, _, _}, &1)) ->
        {:stop, :normal, 1000, named(messages, state), state}

      ping = List.keyfind(frames, :ping, 0) ->
        to_engine({:pong, elem(ping, 1)}, state, named(messages, state))

      true ->
        {:push, named(messages, state), state}
    end
  end

  # The engine knows nobody's name if somebody outside can see the file. An employee still
  # reads who works with them, and everybody reads their own name.
  defp named(messages, state) do
    if Enum.any?(messages, fn {_, data} -> named?(data) end) do
      labels = Rooms.labels(state.sid)

      for {kind, data} <- messages,
          do: {kind, if(labels, do: with_names(data, labels), else: data)}
    else
      messages
    end
  end

  defp named?("42" <> json), do: byte_size(json) <= @named and json =~ ~s("username")
  defp named?(_), do: false

  @doc "The message with the names of `labels`, which are by the user IDs of our configuration."
  def with_names(data, labels) do
    with true <- named?(data),
         "42" <> json = data,
         {:ok, decoded} <- Jason.decode(json, objects: :ordered_objects),
         do: "42" <> Jason.encode!(name(decoded, labels)),
         else: (_ -> data)
  end

  defp name(list, labels) when is_list(list), do: Enum.map(list, &name(&1, labels))

  defp name(%Jason.OrderedObject{values: values} = object, labels) do
    ids = for {key, id} when key in ~w(idOriginal useridoriginal) <- values, do: id
    label = Enum.find_value(ids, &labels[&1])

    values =
      for {key, value} <- values do
        if key == "username" and label != nil,
          do: {key, label},
          else: {key, name(value, labels)}
      end

    %{object | values: values}
  end

  defp name(value, _), do: value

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
