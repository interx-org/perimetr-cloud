defmodule PerimetrCloud.Office.Line do
  @moduledoc """
  The connection of one page to the engine.

  It outlives the connection of the browser: when that is lost, `Keeper` holds the line for
  `wait/0`, and the engine, and with it everybody else in the document, notices nothing. The
  page that returns goes on with the same session. It says how many messages it has read, and
  gets the others in their order. So nobody misses an edit of somebody else, and an edit that
  the engine already has is not written a second time.

  A line is a value. It belongs to one process at a time, `Relay` or `Keeper`, which passes it
  what arrives on either side and sends what comes back. `claim/1` moves it to another one.
  """
  alias PerimetrCloud.External.Places
  alias PerimetrCloud.Office.{Link, Relay, Rooms}

  @registry PerimetrCloud.Office.Registry
  # How long somebody whose connection was lost is waited for. Their colleague sees them in the
  # document for this time, and it cannot be opened in another tab.
  @wait 20_000
  # The engine asks a browser every 25 s whether it is there, and gives it 20 s to answer.
  @silence 45_000
  # What is kept for a page that may return, for people outside see `Places.kept/0`. Most of the
  # time it is next to nothing: what the page has read for certain is forgotten.
  @most 2_097_152
  @message ~s(42["message",)

  @enforce_keys [:sid, :key, :conn, :ref, :ws]
  defstruct [
    :sid,
    :key,
    :outside,
    :conn,
    :ref,
    :ws,
    # The first packet of the engine, with the times of its pings.
    :open,
    # The answer that let the editor in, and who was in the document after the last message that
    # the page has read for certain.
    :auth,
    :people,
    # Time of the last word of the browser.
    :heard,
    # `:live`, or what a returned page still has to do: say how much it knows (`:return`), ask
    # to be let in (`:auth`), or send the edits once more whose receipt it has missed (`:resave`).
    stage: :live,
    # How many messages the page was sent, up to which one it has read them all, and up to
    # which one it will have when it answers the last ping.
    sent: 0,
    read: 0,
    pinged: 0,
    # Messages that were sent and perhaps not read, the last one first, and those that wait.
    journal: [],
    late: [],
    size: 0,
    # The page counts its messages.
    counts: false,
    # Edits of the page are on their way to the engine or to the disk there.
    saving: false,
    # Answers of the engine that are for us.
    ours: 0,
    # The page has ended its work, or has said that it is going.
    closed: false,
    left: false
  ]

  def wait, do: @wait

  ## Who has it

  @doc "Connects to the engine. Waits for its answer, so nothing has to be held back."
  def connect(%{engine: engine, path: path, headers: headers} = args) do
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
      line = %__MODULE__{sid: args.sid, key: args.key, conn: conn, ref: ref, ws: ws}
      line = %{line | outside: args[:outside] == true, heard: now()}
      data(first, line)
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

  def close(%__MODULE__{conn: conn}), do: Mint.HTTP.close(conn)

  @doc "This process has the line now. The room counts it, and `Rooms.recheck/0` finds it."
  def own(%__MODULE__{} = line) do
    Registry.register(@registry, {:relay, self()}, line.sid)
    Rooms.socket(line.key)
  end

  @doc "The processes that have a line of this page."
  def holders(sid) do
    Registry.select(@registry, [{{{:relay, :"$1"}, :_, sid}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  @doc """
  The line of a page that connects once more: a page has only one connection, so the one
  before is gone, whether its process knows that or not. `:none` if there is nothing to go on
  with, and then the page starts anew.
  """
  def claim(sid, why \\ :return, tries \\ 3) do
    answer =
      Enum.find_value(holders(sid), :none, fn pid ->
        ref = Process.monitor(pid)
        send(pid, {:give, self(), ref, why})

        answer =
          receive do
            {^ref, answer} -> answer
            # It may just have given the line to somebody else.
            {:DOWN, ^ref, _, _, _} -> :again
          after
            2_000 -> nil
          end

        Process.demonitor(ref, [:flush])
        answer
      end)

    cond do
      answer != :again -> answer
      tries > 0 -> claim(sid, why, tries - 1)
      true -> :none
    end
  end

  @doc "The answer to `claim/2`. `more` are frames that the browser did not get yet."
  def give(%__MODULE__{} = line, pid, ref, more \\ []) do
    case Mint.HTTP.controlling_process(line.conn, pid) do
      {:ok, conn} ->
        send(pid, {ref, {:ok, more, %{line | conn: conn}}})
        :given

      _ ->
        keep(pid, ref)
    end
  end

  def keep(pid, ref) do
    send(pid, {ref, nil})
    :kept
  end

  @doc "The page said goodbye. If its connection ends now, nobody waits for it."
  def goodbye(sid), do: for(pid <- holders(sid), do: send(pid, :goodbye))

  def allowed?(%{sid: sid, key: key}), do: Rooms.auth(sid) == {:ok, key}

  @doc "Whether the page can return to this line."
  def returnable?(%{auth: auth} = line), do: auth != nil and line.counts and not line.closed

  @doc "Whether the browser has been silent for longer than it can be."
  def silent?(line), do: now() - line.heard > @silence

  @doc "The connection of the browser is gone. What comes now waits for the next one."
  def away(%__MODULE__{} = line), do: %{line | stage: :return, heard: now()}

  @doc """
  The first packet of the engine for a browser without WebSocket, which has to name its
  connection with every request.
  """
  def packet(%{open: "0" <> json}, id) do
    with {:ok, %{} = open} <- Jason.decode(json),
         do: "0" <> Jason.encode!(Map.merge(open, %{"sid" => id, "upgrades" => ["websocket"]})),
         else: (_ -> nil)
  end

  def packet(_, _), do: nil

  ## From the engine

  @doc """
  A message of the socket. `{:ok, frames, line}` has the frames for the browser, `{:stop,
  frames, line}` is the end, and `:unknown` was no message of the socket.
  """
  def from_engine(%{ref: ref} = line, message) do
    case Mint.WebSocket.stream(line.conn, message) do
      {:ok, conn, parts} ->
        data(for({:data, ^ref, data} <- parts, do: data), %{line | conn: conn})

      {:error, conn, _, _} ->
        {:stop, [], %{line | conn: conn}}

      :unknown ->
        :unknown
    end
  end

  defp data([], line), do: {:ok, [], line}

  defp data(data, line) do
    case Mint.WebSocket.decode(line.ws, IO.iodata_to_binary(data)) do
      {:ok, ws, frames} -> frames(frames, [], %{line | ws: ws})
      {:error, ws, _} -> {:stop, [], %{line | ws: ws}}
    end
  end

  defp frames([], out, line), do: {:ok, Enum.reverse(out), line}

  defp frames([{:ping, data} | rest], out, line) do
    case tell(line, {:pong, data}) do
      {:ok, line} -> frames(rest, out, line)
      :error -> {:stop, Enum.reverse(out), line}
    end
  end

  # The engine asks whether the browser is there. As long as we wait for it, it is.
  defp frames([{:text, "2"} | rest], out, line) do
    case tell(line, {:text, "3"}) do
      {:ok, %{stage: :return} = line} -> frames(rest, out, line)
      {:ok, line} -> frames(rest, [{:text, "2"} | out], %{line | pinged: line.sent})
      :error -> {:stop, Enum.reverse(out), line}
    end
  end

  defp frames([{:text, data} | rest], out, line) do
    case text(data, line) do
      {:ok, more, line} -> frames(rest, Enum.reverse(more, out), line)
      {:stop, line} -> {:stop, Enum.reverse(out), line}
    end
  end

  # No editor of ours gets one. The page does not count them like the others.
  defp frames([{:binary, _} = frame | rest], out, line),
    do: frames(rest, [frame | out], %{line | counts: false})

  defp frames([{:pong, _} | rest], out, line), do: frames(rest, out, line)
  defp frames(_, out, line), do: {:stop, Enum.reverse(out), line}

  defp text(@message <> _ = data, line) do
    message(type(data), data, line)
  end

  defp text("0" <> _ = data, %{open: nil} = line),
    do: {:ok, [{:text, data}], %{line | open: data}}

  # The end of this session in the engine, which a page that is away cannot hear.
  defp text(_, %{stage: :return} = line), do: {:stop, line}
  defp text(data, line), do: {:ok, [{:text, data}], line}

  defp message("auth", data, %{auth: nil} = line) do
    case decode(data) do
      {:ok, ["message", %{"result" => 1, "sessionId" => id} = auth]} when is_binary(id) ->
        {people, auth} = Map.pop(auth, "participants")
        # What came before belongs to the opening, and there is no way back into that.
        n = line.sent + 1
        auth = Map.drop(auth, ~w(messages locks jwt))
        {:ok, [{:text, data}], %{line | auth: auth, people: people, sent: n, read: n}}

      _ ->
        {:ok, [{:text, data}], %{line | sent: line.sent + 1}}
    end
  end

  defp message(_, data, %{auth: nil} = line),
    do: {:ok, [{:text, data}], %{line | sent: line.sent + 1}}

  # The answer to our own request, see `free/1`.
  defp message("unSaveLock", data, %{ours: ours, saving: false} = line) when ours > 0 do
    if data =~ ~s("index":-1),
      do: {:ok, [], %{line | ours: ours - 1}},
      else: pass(:other, data, line)
  end

  defp message(type, data, %{saving: true} = line) when type in ~w(unSaveLock savePartChanges),
    do: pass(:receipt, data, %{line | saving: false})

  defp message("saveLock", data, line),
    do: pass(if(data =~ ~s("saveLock":false), do: :turn, else: :other), data, line)

  defp message("connectState", data, line), do: pass(:people, data, line)
  # Where the cursor of somebody is. The next one tells it again.
  defp message("cursor", data, line), do: pass(:cursor, data, line)
  defp message(_, data, line), do: pass(:other, data, line)

  defp pass(kind, data, %{stage: :live} = line), do: pass([{kind, data}], line)
  defp pass(:cursor, _, line), do: {:ok, [], line}

  # The page is away, or not ready for it.
  defp pass(kind, data, line) do
    line = measured(%{line | late: line.late ++ [{kind, data}]})
    if line.size > most(line), do: {:stop, line}, else: {:ok, [], line}
  end

  defp pass(entries, line) do
    {frames, line} =
      Enum.map_reduce(entries, line, fn {kind, data}, line ->
        line = %{line | sent: line.sent + 1}
        {{:text, data}, if(kind == :cursor, do: line, else: remember(line, kind, data))}
      end)

    {:ok, frames, line}
  end

  # Nobody can return to a line with a gap. The next answer of the page closes it.
  defp remember(line, kind, data) do
    line = measured(%{line | journal: [{line.sent, kind, data} | line.journal]})

    if line.size > most(line),
      do: measured(%{line | journal: [], read: line.sent}),
      else: line
  end

  # The page has read everything up to this message.
  defp forget(line, upto) do
    {open, read} = Enum.split_while(line.journal, fn {n, _, _} -> n > upto end)
    people = with {_, _, data} <- List.keyfind(read, :people, 1), do: data
    line = %{line | journal: open, people: people || line.people, read: max(line.read, upto)}
    measured(line)
  end

  defp measured(line) do
    sum = fn list, at ->
      for entry <- list, reduce: 0, do: (n -> n + byte_size(elem(entry, at)))
    end

    %{line | size: sum.(line.journal, 2) + sum.(line.late, 1)}
  end

  defp most(%{outside: true}), do: Places.kept()
  defp most(_), do: @most

  @doc "The browser has asked for more, so it has read what it got up to message `upto`."
  def read(line, upto), do: forget(%{line | heard: now()}, upto)

  ## From the browser

  @doc """
  A frame of the browser. The answer is the same as in `from_engine/2`, and `:refused` if the
  session may not change anything any more.
  """
  def from_browser(line, frame), do: said(frame, %{line | heard: now(), left: false})

  # We have answered the engine already.
  defp said({:text, "3"}, %{stage: :return} = line), do: {:ok, [], line}
  defp said({:text, "3"}, line), do: {:ok, [], forget(line, line.pinged)}

  defp said({:text, "40" <> json}, %{stage: :return} = line) do
    with seen when is_integer(seen) <- seen(json), true <- seen in line.read..line.sent//1 do
      answer = "40" <> Jason.encode!(%{sid: PerimetrCloud.Files.random(15)})
      {:ok, [{:text, answer}], %{unread(line, seen) | stage: :auth}}
    else
      _ -> {:stop, [], line}
    end
  end

  defp said(_, %{stage: :return} = line), do: {:stop, [], line}

  defp said({:text, "40" <> json} = frame, line) do
    seen = seen(json)
    line = %{line | sent: seen || 0, read: seen || 0, pinged: seen || 0, counts: seen != nil}
    on(frame, line)
  end

  defp said({:text, @message <> _ = data} = frame, %{stage: :auth} = line),
    do: if(type(data) == "auth", do: admit(data, line), else: on(frame, line))

  defp said({:text, @message <> _ = data} = frame, %{stage: :resave} = line) do
    case type(data) do
      # It asks for its turn. The edits that follow are not for the engine, so this is not.
      "isSaveLock" ->
        pass([{:ours, packet(~s({"type":"saveLock","saveLock":false}))}], line)

      "saveChanges" ->
        if String.ends_with?(data, ~s("reSave":2}])) do
          # The engine has them. Here comes the receipt, or the engine will still send it.
          live(line)
        else
          # The page has given up on the receipt and sends something new.
          late = List.keydelete(line.late, :receipt, 0)

          with {:ok, [], line} <- on(frame, %{line | late: late}), do: live(line)
        end

      _ ->
        on(frame, line)
    end
  end

  defp said(frame, line), do: on(frame, line)

  defp on({kind, data} = frame, line) do
    # Before the engine can answer: an editor without unsent edits then proves
    # that the change is known here.
    if (kind == :binary or Relay.change?(data)) and not Rooms.changed(line.sid) do
      :refused
    else
      case tell(line, frame) do
        {:ok, line} -> {:ok, [], noted(frame, line)}
        :error -> {:stop, [], line}
      end
    end
  end

  defp noted({:text, @message <> _ = data}, line) do
    case type(data) do
      "saveChanges" -> %{line | saving: true}
      "close" -> %{line | closed: true}
      _ -> line
    end
  end

  defp noted({:text, data}, line) when data in ~w(1 41), do: %{line | closed: true}
  defp noted(_, line), do: line

  ## The way back

  # The page has read `seen` messages. The others wait again, before those that came later.
  defp unread(line, seen) do
    line = forget(line, seen)
    open = for {_, kind, data} when kind != :ours <- Enum.reverse(line.journal), do: {kind, data}
    line = %{line | journal: [], late: open ++ line.late, sent: seen, read: seen, pinged: seen}
    measured(line)
  end

  defp admit(data, line) do
    id = line.auth["sessionId"]

    with {:ok, ["message", %{"sessionId" => ^id} = asked]} <- decode(data),
         # Otherwise it only wants to read on, and the engine has to know that.
         false <- asked["isCloseCoAuthoring"] == true,
         {:ok, line} <- locks(line, asked),
         {:ok, line} <- free(line) do
      # Who is there is told as of the last message that the page has read, and the later
      # ones lead from there to now.
      auth = Map.put(line.auth, "participants", people(line.people))
      {:ok, first, line} = pass([{:ours, packet(Jason.encode!(auth))}], line)

      {:ok, more, line} =
        if line.saving or List.keymember?(line.late, :receipt, 0) do
          # An editor without its receipt sends the edits again. It must not get anything from
          # after them before it has the receipt.
          {now, late} = Enum.split_while(line.late, &(elem(&1, 0) != :receipt))
          pass(now, measured(%{line | late: late, stage: :resave}))
        else
          live(line)
        end

      {:ok, first ++ more, line}
    else
      _ -> {:stop, [], line}
    end
  end

  defp live(line), do: pass(line.late, measured(%{line | late: [], stage: :live}))

  # The editor has forgotten all locks. The engine answers with those that there are, after
  # everything that waits here. It must not be asked for somebody who only reads.
  defp locks(line, asked) do
    if asked["mode"] != "view" and get_in(asked, ["permissions", "edit"]) != false,
      do: tell(line, {:text, packet(~s({"type":"getLock","block":[]}))}),
      else: {:ok, line}
  end

  # It was the turn of this page to save, and it has not heard that. It asks again soon. Until
  # then nobody else could save.
  defp free(line) do
    if List.keymember?(line.late, :turn, 0) do
      late = List.keydelete(line.late, :turn, 0)

      with {:ok, line} <- tell(line, {:text, packet(~s({"type":"unSaveLock"}))}),
           do: {:ok, measured(%{line | late: late, ours: line.ours + 1})}
    else
      {:ok, line}
    end
  end

  defp people(list) when is_list(list), do: list

  defp people(data) do
    with {:ok, ["message", %{"participants" => list}]} <- decode(data),
         do: list,
         else: (_ -> [])
  end

  ## Helpers

  defp tell(line, frame) do
    with {:ok, ws, data} <- Mint.WebSocket.encode(line.ws, frame),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(line.conn, line.ref, data) do
      {:ok, %{line | ws: ws, conn: conn}}
    else
      _ -> :error
    end
  end

  defp packet(json), do: @message <> json <> "]"
  defp decode("42" <> json), do: Jason.decode(json)

  # The editor and the engine write the type first. For another order the line just
  # does not know what it was: nothing depends on that but the way back.
  defp type(@message <> ~s({"type":") <> rest) do
    [type | _] = :binary.split(binary_part(rest, 0, min(byte_size(rest), 32)), "\"")
    type
  end

  defp type(_), do: nil

  defp seen(json) do
    case Jason.decode(json) do
      {:ok, %{"seen" => n}} when is_integer(n) and n >= 0 -> n
      _ -> nil
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
