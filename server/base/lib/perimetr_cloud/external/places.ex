defmodule PerimetrCloud.External.Places do
  @moduledoc """
  How many people outside may do at the same time what needs memory here.

  There is no limit for the memory of the whole service: it would end the work of the
  employees too. Instead every kind of large thing has a number, for one person and for all,
  and one client gets half of it at most. Whoever takes a place is `{client, person}`.
  With the size of each, see `worst/0`, the most that people outside can ever hold is known.

  A place covers all of it: from before something is read or made here until the browser has
  the answer and the memory is free again. A connection stays for the next request, and what
  the last one has left in it would not be counted.
  """
  use GenServer
  import Plug.Conn

  @mb 1_048_576
  # A picture that somebody pastes is one message of the editor: 4 MB, written in base64 with
  # a short word before it. Its own edits are cut at 1.5 MB, only a single larger change is not.
  @picture div(4 * @mb + 2, 3) * 4 + 1_024
  # With the rest of such a message.
  @message @picture + 65_536
  # A browser may cut a message in two. The web server learns how long both parts are together
  # only when it has both, and joining what has arrived takes some room too.
  @connection 3 * @message
  # What `PerimetrCloud.Office.Line` keeps of the last messages to a page, in case that it loses
  # its connection.
  @kept 524_288
  # Kind: for all, for one person, bytes of each.
  @kinds %{
    # An open document, and a few more while a lost connection is replaced by a new one.
    socket: {36, 10, @connection + @kept},
    # Somebody who has lost the connection and is waited for. That is no connection any more.
    away: {32, 10, @kept},
    # The same message of a browser without WebSocket, see `PerimetrCloud.Office.Gateway`. It
    # arrives in pieces, which are joined at the end. Or a text of 2 MB on its page: as it is,
    # in base64, and that in the page before and after the frame is around it.
    body: {8, 2, 16 * @mb},
    # Such a text needs this besides its place above, so texts never take more than half of
    # those. Its page tries again when it is refused. Without WebSocket the editor cannot, and
    # the document is closed.
    text: {4, 1, 0},
    # A part of an upload or a download.
    transfer: {48, 8, 2 * @mb},
    # A large file of the editor on its way to a browser. All of them get the same copy, but
    # the store can drop one and load it again.
    file: {24, 8, 4 * @mb},
    # The same with one of the many smaller files, pictures and fonts.
    asset: {48, 12, div(@mb, 2)},
    # Such a file comes from the engine, is checked and compressed.
    load: {2, 2, 48 * @mb}
  }
  # Of one page.
  @session 2
  # A long answer goes out in parts of this size.
  @part 65_536
  @pause 50

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The longest message of the editor from outside."
  def message, do: @message

  @doc "The most that one connection holds."
  def connection, do: @connection

  @doc "How much is kept for a page that may return."
  def kept, do: @kept

  @doc """
  The pictures that one message has room for. The page refuses a larger one itself: when
  the connection ends instead, the editor waits for its answer for ever.
  """
  def picture, do: @picture

  @doc "What all of this may hold together, in bytes."
  def worst, do: for({_, {all, _, size}} <- @kinds, reduce: 0, do: (sum -> sum + all * size))

  @doc """
  A place for this process until it ends or leaves, `:full` if there is none. Waits up to
  `patience` ms for one: nothing is read meanwhile, so whoever sends has to wait too.
  """
  def take(kind, person, patience \\ 0) do
    until = now() + patience
    ask = fn -> GenServer.call(__MODULE__, {:take, kind, person, nil}) end

    with :ok <- try_to(ask, until) do
      Process.put({__MODULE__, kind}, true)
      :ok
    end
  end

  @doc """
  The same for the connection of a page. A page needs one, and a second one while the first
  is lost without a word. So a third ends the oldest, which gets `:replaced`, and so does the
  second if there is no other place.
  """
  def connect(person, session, tries \\ 5) do
    case GenServer.call(__MODULE__, {:take, :socket, person, session}) do
      {:replace, pid} when tries > 0 ->
        stop(pid)
        connect(person, session, tries - 1)

      :ok ->
        Process.put({__MODULE__, :socket}, true)
        :ok

      _ ->
        :full
    end
  end

  @doc "Whether this process has such a place."
  def held?(kind), do: Process.get({__MODULE__, kind}) == true

  @doc "Gives back what `take/3` or `connect/3` got, if there is something. Forget it before."
  def leave(kind) do
    if Process.delete({__MODULE__, kind}) do
      :erlang.garbage_collect()
      GenServer.call(__MODULE__, {:leave, kind, self()})
    else
      :ok
    end
  end

  @doc "Runs the work with a place, or answers `:full`."
  def with_place(kind, person, patience, work) do
    with :ok <- take(kind, person, patience) do
      try do
        work.()
      after
        leave(kind)
      end
    end
  end

  @doc """
  Sends a long answer in the place that it has. In parts, because the end of one large piece
  would come at once: the system takes all of it, however slowly the browser reads.
  """
  def deliver(conn, status, body) when byte_size(body) <= @part, do: send_resp(conn, status, body)

  def deliver(conn, status, body) do
    # With its length a browser knows if the answer was cut.
    conn
    |> put_resp_header("content-length", to_string(byte_size(body)))
    |> send_chunked(status)
    |> parts(body)
  end

  defp parts(conn, ""), do: conn

  defp parts(conn, body) do
    size = min(byte_size(body), @part)
    <<part::binary-size(^size), rest::binary>> = body

    case chunk(conn, part) do
      {:ok, conn} -> parts(conn, rest)
      # No error of ours. Only this one ends the request without a word in the log: the web
      # server writes about every exit.
      {:error, reason} -> raise Bandit.TransportError, message: "the browser left", error: reason
    end
  end

  defp try_to(ask, until) do
    case ask.() do
      :full ->
        if now() < until do
          Process.sleep(@pause)
          try_to(ask, until)
        else
          :full
        end

      :ok ->
        :ok
    end
  end

  # What it holds is free only when it is gone, and it may be waiting for a slow browser.
  defp stop(pid) do
    ref = Process.monitor(pid)
    send(pid, :replaced)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      1_000 ->
        Process.exit(pid, :kill)
        receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  ## The list: who holds what since when

  @impl true
  def init(_), do: {:ok, %{}}

  @impl true
  def handle_call({:take, kind, {client, person}, session}, {pid, _}, held) do
    {all, each, _} = Map.fetch!(@kinds, kind)
    # The site has the number of a person, the editor the same number as a text.
    person = {client, to_string(person)}
    same = for {ref, %{kind: ^kind} = h} <- held, do: {ref, h}
    page = for {ref, h} <- same, session != nil and h.session == session, do: {ref, h.pid}

    full =
      length(same) >= all or Enum.count(same, fn {_, h} -> h.person == person end) >= each or
        Enum.count(same, fn {_, h} -> elem(h.person, 0) == client end) >= div(all, 2)

    cond do
      length(page) >= @session or (full and page != []) ->
        {:reply, {:replace, page |> Enum.min_by(fn {ref, _} -> held[ref].at end) |> elem(1)},
         held}

      full ->
        {:reply, :full, held}

      true ->
        at = System.unique_integer([:monotonic])
        row = %{kind: kind, person: person, session: session, pid: pid, at: at}
        {:reply, :ok, Map.put(held, Process.monitor(pid), row)}
    end
  end

  def handle_call({:leave, kind, pid}, _, held) do
    case Enum.find(held, fn {_, h} -> h.pid == pid and h.kind == kind end) do
      {ref, _} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, Map.delete(held, ref)}

      nil ->
        {:reply, :ok, held}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, _, _, _}, held), do: {:noreply, Map.delete(held, ref)}
  def handle_info(_, held), do: {:noreply, held}
end
