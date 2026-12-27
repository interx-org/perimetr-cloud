defmodule PerimetrBase.DriveSlots do
  @moduledoc false
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  def run(kind, employee, work) do
    case GenServer.call(__MODULE__, {:take, kind, employee}) do
      {:ok, ref} ->
        try do
          work.()
        after
          GenServer.call(__MODULE__, {:release, ref})
        end

      :busy ->
        {:error, :busy}
    end
  end

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call({:take, kind, employee}, {pid, _}, state) do
    # A caller can observe a process exit before we receive its DOWN.
    live = Map.reject(state, fn {_, {_, _, owner}} -> not Process.alive?(owner) end)
    users = for {_, {^kind, user, _}} <- live, do: user
    limit = if kind == :preview, do: 2, else: 1

    if employee in users or length(users) >= limit do
      {:reply, :busy, live}
    else
      ref = Process.monitor(pid)
      {:reply, {:ok, ref}, Map.put(live, ref, {kind, employee, pid})}
    end
  end

  def handle_call({:release, ref}, _, state) do
    Process.demonitor(ref, [:flush])
    {:reply, :ok, Map.delete(state, ref)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state), do: {:noreply, Map.delete(state, ref)}
end
