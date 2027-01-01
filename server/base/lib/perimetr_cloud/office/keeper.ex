defmodule PerimetrCloud.Office.Keeper do
  @moduledoc """
  Has the `Line` of a page whenever no WebSocket does.

  Either the page has lost its connection, and its line is kept until it returns, for
  `Line.wait/0` at most. Or the browser gets through without WebSocket only: then it asks for
  the messages again and again, and is lost when it stops asking.

  The rights are checked here as everywhere, also while nobody is there. Who has lost them
  does not return.
  """
  use GenServer, restart: :temporary
  alias PerimetrCloud.External.Places
  alias PerimetrCloud.Office.{Line, Relay, Rooms}

  @supervisor PerimetrCloud.Office.RoomSupervisor
  # How often the right is asked for, and for somebody who sends nothing and still has a line.
  @watch 15_000
  @closely 1_000
  # A browser without WebSocket asks again at once. After this time it is counted as away, and
  # later if the last answer was so long that a slow line, with so many bytes a millisecond,
  # may still be busy with it.
  @pause 3_000
  @slow 50
  # So much may lie here for it. Then the engine has to wait.
  @most 2_097_152
  @separator "\x1e"
  # What the socket of the engine says to its owner.
  @socket [:tcp, :tcp_closed, :tcp_error]

  @doc "Keeps a line of this process until its page returns. False if that cannot be."
  def hold(%Line{} = line) do
    with {:ok, pid} <- start(line.sid) do
      case Mint.HTTP.controlling_process(line.conn, pid) do
        {:ok, conn} ->
          ask(pid, {:hold, %{line | conn: conn}}) == :ok

        # The engine has ended the connection just now.
        _ ->
          DynamicSupervisor.terminate_child(@supervisor, pid)
          false
      end
    else
      _ -> false
    end
  end

  @doc "A browser without WebSocket connects: the first packet for it, or `:error`."
  def open(%{sid: sid} = args) do
    with {:ok, pid} <- start(sid), do: ask(pid, {:open, args})
  end

  @doc "The next messages, as soon as there are any."
  def poll(sid, id), do: find(sid, {:poll, id})

  @doc "Messages of the browser."
  def post(sid, id, body) do
    packets =
      for packet <- String.split(body, @separator) do
        with "b" <> data <- packet,
             do: with({:ok, data} <- Base.decode64(data), do: {:binary, data}),
             else: (data -> {:text, data})
      end

    if :error in packets, do: :error, else: find(sid, {:post, id, packets})
  end

  @doc "Whether this browser may go on with a WebSocket. It gets no more messages here."
  def probe(sid, id), do: find(sid, {:probe, id}) == :ok

  defp start(sid), do: DynamicSupervisor.start_child(@supervisor, {__MODULE__, sid})

  defp find(sid, {_, id} = request), do: find(sid, id, request)
  defp find(sid, {_, id, _} = request), do: find(sid, id, request)

  defp find(sid, id, request) do
    case Registry.lookup(PerimetrCloud.Office.Registry, {:poll, id}) do
      [{pid, ^sid}] -> ask(pid, request)
      _ -> :error
    end
  end

  defp ask(pid, request) do
    GenServer.call(pid, request, :infinity)
  catch
    :exit, _ -> :error
  end

  def start_link(sid), do: GenServer.start_link(__MODULE__, sid)

  @impl true
  def init(sid) do
    Process.flag(:sensitive, true)
    Process.send_after(self(), :watch, @watch)

    {:ok,
     %{
       sid: sid,
       person: Rooms.outsider(sid),
       line: nil,
       # The name of the connection, if the browser asks for its messages here.
       id: nil,
       # Its waiting request, the frames for the next one, and the number of the last message
       # that the last one got.
       asks: nil,
       out: [],
       given: 0,
       # A message of the engine that must wait. It is the only one: the socket is silent until
       # this one was read. So it has to go wherever the line goes.
       more: nil,
       # It tries a WebSocket: that was `:asked`, and it was `:told` to ask for nothing more.
       probed: nil,
       # The browser is not asking: for a moment (`:pause`), or it is waited for (`:over`).
       gone: nil
     }}
  end

  # Nothing of a document in the log.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {key, _} when key in [:state, :message, :reason, :log] -> {key, :redacted}
      other -> other
    end)
  end

  @impl true
  def handle_call({:hold, line}, _, s) do
    with true <- s.person == nil or Places.take(:away, s.person) == :ok,
         _ <- Line.own(line),
         # They may have lost the right at the same moment as the connection.
         true <- Line.allowed?(line) do
      s = gone(%{s | line: Line.away(line)}, :over, Line.wait())
      {:reply, :ok, s, {:continue, :more}}
    else
      _ -> {:stop, :normal, :error, s}
    end
  end

  def handle_call({:open, args}, _, s) do
    id = PerimetrCloud.Files.random(15)

    with true <- s.person == nil or Places.connect(s.person, s.sid) == :ok,
         {:ok, line} <- line(args),
         packet when packet != nil <- Line.packet(line, id) do
      Line.own(line)
      Registry.register(PerimetrCloud.Office.Registry, {:poll, id}, s.sid)
      {:reply, {:ok, packet}, asked(%{s | line: line, id: id, given: line.read}, 0)}
    else
      _ -> {:stop, :normal, :error, s}
    end
  end

  # It has read what the last request got.
  def handle_call({:poll, id}, from, %{id: id, asks: nil} = s) do
    with true <- back(s) do
      s = %{s | line: Line.read(s.line, s.given), asks: from, gone: nil}

      # If it asks although it was told, it stays with these requests.
      if s.probed == :asked,
        do: {:noreply, noop(s)},
        else: more(answer(%{s | probed: nil}))
    else
      _ -> {:stop, :normal, :error, s}
    end
  end

  def handle_call({:post, id, packets}, _, %{id: id} = s) do
    if Line.allowed?(s.line) do
      # It may have been a long one, and nothing of it is to stay here.
      Enum.reduce_while(packets, {:reply, :ok, s, :hibernate}, fn packet, {_, _, s, _} ->
        case Line.from_browser(s.line, packet) do
          {:ok, frames, line} ->
            {:cont, {:reply, :ok, push(%{s | line: line}, frames), :hibernate}}

          {:stop, frames, line} ->
            {:halt, {:stop, :normal, :ok, push(%{s | line: line}, frames)}}

          :refused ->
            {:halt, {:stop, :normal, :error, s}}
        end
      end)
    else
      {:stop, :normal, :error, s}
    end
  end

  def handle_call({:probe, id}, _, %{id: id} = s) do
    s = %{s | probed: :asked}
    {:reply, :ok, if(s.asks, do: noop(s), else: s)}
  end

  # Two requests at the same time, or an old connection of the page.
  def handle_call(_, _, s), do: {:reply, :error, s}

  @impl true
  def handle_continue(:more, s), do: more(s)

  @impl true
  def handle_info({:give, pid, ref, why}, s) do
    give =
      case why do
        :return -> Line.returnable?(s.line)
        {:upgrade, id} -> s.probed != nil and id == s.id
      end

    # What was not fetched yet waits in the line, too, unless the page only goes on with a
    # WebSocket.
    if give and Line.give(s.line, pid, ref, if(why == :return, do: [], else: s.out)) == :given do
      if s.more, do: send(pid, s.more)
      {:stop, :normal, %{s | line: nil, more: nil}}
    else
      if not give, do: Line.keep(pid, ref)
      {:noreply, s}
    end
  end

  def handle_info(:watch, s) do
    Process.send_after(self(), :watch, if(match?({_, :over}, s.gone), do: @closely, else: @watch))
    handle_info(:check, s)
  end

  def handle_info(:check, s),
    do: if(s.line == nil or Line.allowed?(s.line), do: {:noreply, s}, else: {:stop, :normal, s})

  def handle_info(:replaced, s), do: {:stop, :normal, s}
  def handle_info(:goodbye, %{id: nil} = s), do: {:stop, :normal, s}

  # It may still be there. Then it asks again.
  def handle_info(:goodbye, s) do
    s = put_in(s.line.left, true)
    {:noreply, if(s.asks, do: noop(s), else: s)}
  end

  def handle_info({:gone, ref, :pause}, %{gone: {ref, :pause}} = s) do
    if s.line.left or not away(s),
      do: {:stop, :normal, s},
      else: {:noreply, gone(s, :over, Line.wait() - @pause)}
  end

  def handle_info({:gone, ref, :over}, %{gone: {ref, :over}} = s), do: {:stop, :normal, s}
  def handle_info({:gone, _, _}, s), do: {:noreply, s}

  def handle_info(message, %{line: %{}} = s) when elem(message, 0) in @socket do
    if s.id != nil and s.asks == nil and size(s.out) > @most,
      do: {:noreply, %{s | more: message}},
      else: engine(message, s)
  end

  # The socket comes before the line, see `hold/1`, and somebody else may write just then.
  def handle_info(message, s) when elem(message, 0) in @socket,
    do: {:noreply, %{s | more: message}}

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, %{asks: from}) when from != nil, do: GenServer.reply(from, :error)
  def terminate(_, _), do: :ok

  defp engine(message, s) do
    case Line.from_engine(s.line, message) do
      :unknown -> {:noreply, s}
      {:ok, [], line} -> {:noreply, %{s | line: line}}
      {kind, frames, line} -> engine(kind, frames, %{s | line: line})
    end
  end

  defp engine(kind, frames, s) do
    cond do
      frames != [] and not Line.allowed?(s.line) -> {:stop, :normal, s}
      kind == :ok -> {:noreply, push(s, frames)}
      true -> {:stop, :normal, push(s, frames)}
    end
  end

  # What had to wait.
  defp more(%{more: nil} = s), do: {:noreply, s}
  defp more(%{more: message} = s), do: engine(message, %{s | more: nil})

  defp push(s, []), do: s
  defp push(s, frames), do: answer(%{s | out: s.out ++ Relay.named(frames, s.sid)})

  defp answer(%{asks: nil} = s), do: s
  defp answer(%{out: []} = s), do: s

  defp answer(s) do
    text =
      Enum.map_join(s.out, @separator, fn
        {:binary, data} -> "b" <> Base.encode64(data)
        {_, data} -> data
      end)

    GenServer.reply(s.asks, {:ok, text})
    asked(%{s | asks: nil, out: [], given: s.line.sent}, byte_size(text))
  end

  # An answer with nothing in it. What the browser did not get yet stays here.
  defp noop(s) do
    GenServer.reply(s.asks, {:ok, "6"})
    asked(%{s | asks: nil, probed: s.probed && :told}, 0)
  end

  defp size(frames), do: for({_, data} <- frames, reduce: 0, do: (n -> n + byte_size(data)))

  ## Whether the browser is there

  defp asked(s, size), do: gone(s, :pause, @pause + div(size, @slow))

  defp gone(s, what, time) do
    ref = make_ref()
    Process.send_after(self(), {:gone, ref, what}, time)
    %{s | gone: {ref, what}}
  end

  # A connection takes more memory than somebody who is away.
  defp away(%{person: nil}), do: true

  defp away(s) do
    Places.leave(:socket)
    Places.take(:away, s.person) == :ok
  end

  defp back(%{person: nil}), do: true

  defp back(s) do
    Places.held?(:socket) or
      (Places.leave(:away) == :ok and Places.connect(s.person, s.sid) == :ok)
  end

  # A new line, or the one that this page had before.
  defp line(args) do
    case Line.claim(args.sid) do
      {:ok, _, line} ->
        {:ok, Line.away(line)}

      :none ->
        with {:ok, _, line} <- Line.connect(args), do: opened(line)
    end
  end

  # The first packet has the times of the pings.
  defp opened(%{open: nil} = line) do
    receive do
      message when elem(message, 0) in @socket ->
        with {:ok, _, line} <- Line.from_engine(line, message), do: opened(line)
    after
      10_000 -> :error
    end
  end

  defp opened(line), do: {:ok, line}
end
