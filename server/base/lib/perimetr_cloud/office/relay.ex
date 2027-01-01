defmodule PerimetrCloud.Office.Relay do
  @moduledoc """
  The WebSocket of a browser. Its `Line` leads to the engine. Every message in either
  direction needs the rights of its session at that moment.
  """
  @behaviour WebSock
  alias PerimetrCloud.External.Places
  alias PerimetrCloud.Office.{Keeper, Line, Rooms}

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
  def init(args) do
    Process.flag(:sensitive, true)
    Process.send_after(self(), :watch, @watch)
    state = Map.put(args, :line, nil)
    # A browser that began without WebSocket tries this one first, see `handle_in/2`.
    if args[:upgrade], do: {:ok, state}, else: begin(Line.claim(args.sid), state)
  end

  defp begin({:ok, _, line}, state) do
    line = Line.away(line)
    Line.own(line)
    {:push, {:text, line.open}, %{state | line: line}}
  end

  defp begin(:none, state) do
    with {:ok, frames, line} <- Line.connect(state) do
      Line.own(line)
      result({:ok, frames, line}, state)
    else
      _ -> {:stop, :normal, state}
    end
  end

  @impl true
  def handle_in({"2probe", _}, %{line: nil, upgrade: id} = state) do
    if Keeper.probe(state.sid, id),
      do: {:push, {:text, "3probe"}, state},
      else: refuse(state)
  end

  def handle_in({"5", _}, %{line: nil, upgrade: id} = state) do
    with {:ok, frames, line} <- Line.claim(state.sid, {:upgrade, id}) do
      Line.own(line)
      result({:ok, frames, line}, state)
    else
      _ -> refuse(state)
    end
  end

  def handle_in(_, %{line: nil} = state), do: refuse(state)

  def handle_in({data, opcode: kind}, state) do
    if Line.allowed?(state),
      do: state.line |> Line.from_browser({kind, data}) |> result(state),
      else: refuse(state)
  end

  @impl true
  def handle_info(:watch, state) do
    Process.send_after(self(), :watch, @watch)

    cond do
      not Line.allowed?(state) -> refuse(state)
      state.line == nil or not Line.silent?(state.line) -> {:ok, state}
      true -> {:stop, :normal, lost(state)}
    end
  end

  def handle_info(:check, state),
    do: if(Line.allowed?(state), do: {:ok, state}, else: refuse(state))

  # The same page has two newer connections.
  def handle_info(:replaced, state), do: refuse(state)
  def handle_info(:goodbye, %{line: nil} = state), do: {:ok, state}
  def handle_info(:goodbye, state), do: {:ok, put_in(state.line.left, true)}

  # The page has a new connection, and this one just does not know yet that it has ended.
  def handle_info({:give, pid, ref, why}, state) do
    with %{} = line <- state.line,
         true <- why == :return and Line.returnable?(line),
         :given <- Line.give(line, pid, ref) do
      {:stop, :normal, %{state | line: nil}}
    else
      :kept ->
        {:ok, state}

      _ ->
        Line.keep(pid, ref)
        {:ok, state}
    end
  end

  def handle_info(_, %{line: nil} = state), do: {:ok, state}

  def handle_info(message, state) do
    case Line.from_engine(state.line, message) do
      :unknown ->
        {:ok, state}

      {_, [_ | _], line} = answer ->
        if(Line.allowed?(state), do: result(answer, state), else: refuse(%{state | line: line}))

      answer ->
        result(answer, state)
    end
  end

  # Only who is cut off may return, not who is refused or whose document has ended.
  @impl true
  def terminate(reason, state) when reason in [:remote, :timeout] or is_tuple(reason) do
    lost(state)
    :ok
  end

  def terminate(_, %{line: nil}), do: :ok
  def terminate(_, %{line: line}), do: Line.close(line)
  def terminate(_, _), do: :ok

  defp lost(%{line: nil} = state), do: state

  defp lost(%{line: line} = state) do
    if line.left or not Line.returnable?(line) or not Keeper.hold(line), do: Line.close(line)
    %{state | line: nil}
  end

  defp result({:ok, [], line}, state), do: {:ok, %{state | line: line}}

  defp result({:ok, frames, line}, state),
    do: {:push, named(frames, line.sid), %{state | line: line}}

  defp result({:stop, [], line}, state), do: {:stop, :normal, %{state | line: line}}

  defp result({:stop, frames, line}, state),
    do: {:stop, :normal, 1000, named(frames, line.sid), %{state | line: line}}

  defp result(:refused, state), do: refuse(state)

  @doc """
  The frames as this page may show them. The engine knows nobody's name if somebody outside
  can see the file. An employee still reads who works with them, and everybody reads their
  own name.
  """
  def named(frames, sid) do
    if Enum.any?(frames, fn {_, data} -> named?(data) end) do
      labels = Rooms.labels(sid)

      for {kind, data} <- frames,
          do: {kind, if(labels, do: with_names(data, labels), else: data)}
    else
      frames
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

  defp refuse(state), do: {:stop, :normal, 1008, state}
end
