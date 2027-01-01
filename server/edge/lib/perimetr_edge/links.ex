defmodule PerimetrEdge.Links do
  @moduledoc """
  The connections that Perimetr keeps in reserve.

  On a reserved connection we send a zero byte from time to time and get one
  back. For a browser we send `1`, the length of its address, the address and what
  the browser said first. Perimetr answers `1`, and from then on the connection
  belongs to this browser alone.
  """
  use GenServer
  alias PerimetrEdge.Journal

  @ping 10_000
  @answer 5_000
  # Perimetr is there and connects again, only slower than browsers come.
  @busy 15_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "How many are in reserve now."
  def count, do: GenServer.call(__MODULE__, :count)

  @doc "Keeps this connection, which the calling process owns, until a browser takes it."
  def hold(socket) do
    :ok = GenServer.call(__MODULE__, :hold)
    idle(socket, true)
  end

  @doc """
  A connection for one browser: `{:ok, socket, what Perimetr said already}`.
  Without Perimetr it waits for `patience` only.
  """
  def open(address, first, patience) do
    with {:ok, socket} <- take(now(), patience) do
      text = address |> :inet.ntoa() |> to_string()

      with :ok <- :ssl.send(socket, [<<1, byte_size(text)>>, text, first]),
           {:ok, rest} <- accepted(socket) do
        {:ok, socket, rest}
      else
        _ ->
          :ssl.close(socket)
          :error
      end
    end
  end

  # Answers to the last pings may come first.
  defp accepted(socket) do
    with {:ok, data} <- :ssl.recv(socket, 0, @answer) do
      case String.trim_leading(data, <<0>>) do
        "" -> accepted(socket)
        <<1, rest::binary>> -> {:ok, rest}
        _ -> :error
      end
    end
  end

  defp take(since, patience) do
    case GenServer.call(__MODULE__, :take) do
      {:none, up} ->
        if now() < since + if(up, do: @busy, else: patience) do
          Process.sleep(50)
          take(since, patience)
        else
          :error
        end

      pid ->
        ref = Process.monitor(pid)
        send(pid, {:take, self(), ref})

        receive do
          {^ref, socket} ->
            Process.demonitor(ref, [:flush])
            {:ok, socket}

          {:DOWN, ^ref, _, _, _} ->
            take(since, patience)
        end
    end
  end

  defp idle(socket, answered) do
    :ssl.setopts(socket, active: :once)

    receive do
      {:ssl, ^socket, data} ->
        if String.trim(data, <<0>>) == "", do: idle(socket, true), else: :ssl.close(socket)

      {:ssl_closed, ^socket} ->
        :ok

      {:ssl_error, ^socket, _} ->
        :ok

      {:take, pid, ref} ->
        with :ok <- :ssl.setopts(socket, active: false),
             :ok <- :ssl.controlling_process(socket, pid),
             do: send(pid, {ref, socket})
    after
      @ping ->
        if answered and :ssl.send(socket, <<0>>) == :ok,
          do: idle(socket, false),
          else: :ssl.close(socket)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def init(_), do: {:ok, %{idle: [], up: false}}

  @impl true
  def handle_call(:count, _, s), do: {:reply, length(s.idle), s}

  def handle_call(:hold, {pid, _}, s) do
    Process.monitor(pid)
    unless s.up, do: Journal.note("Perimetr is connected")
    {:reply, :ok, %{s | idle: [pid | s.idle], up: true}}
  end

  # The newest one is the surest to work.
  def handle_call(:take, _, %{idle: [pid | idle]} = s), do: {:reply, pid, %{s | idle: idle}}
  def handle_call(:take, _, s), do: {:reply, {:none, s.up}, s}

  @impl true
  def handle_info({:DOWN, _, _, pid, _}, s) do
    lost = pid in s.idle
    idle = List.delete(s.idle, pid)
    if lost and idle == [], do: Journal.note("Perimetr is not connected")
    {:noreply, %{s | idle: idle, up: s.up and not (lost and idle == [])}}
  end
end
