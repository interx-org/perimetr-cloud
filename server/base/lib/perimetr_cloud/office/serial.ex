defmodule PerimetrCloud.Office.Serial do
  @moduledoc """
  Runs heavy work one at a time, so that several large files never lie in memory
  together. Its own process ends with each piece of work and gives all back.
  """
  use GenServer

  def child_spec(name), do: %{id: name, start: {__MODULE__, :start_link, [name]}}
  def start_link(name), do: GenServer.start_link(__MODULE__, nil, name: name)

  @doc "The result of the work, or `:error` if it failed or did not start in time."
  def run(name, work, timeout \\ :infinity) do
    GenServer.call(name, {:run, work, deadline(timeout)}, timeout)
  catch
    :exit, _ -> :error
  end

  defp deadline(:infinity), do: nil
  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  @impl true
  def init(_), do: {:ok, nil}

  # Whoever waited too long is gone, and so is the need for the work.
  @impl true
  def handle_call({:run, work, deadline}, _, state) do
    if deadline && System.monotonic_time(:millisecond) >= deadline,
      do: {:noreply, state},
      else: {:reply, alone(work), state}
  end

  @impl true
  def format_status(status),
    do:
      Map.new(status, fn {k, v} ->
        {k, if(k in [:message, :reason, :log], do: :redacted, else: v)}
      end)

  defp alone(work) do
    {pid, ref} =
      spawn_monitor(fn ->
        result =
          try do
            {:ok, work.()}
          catch
            _, _ -> :error
          end

        exit({:result, result})
      end)

    receive do
      {:DOWN, ^ref, _, ^pid, {:result, {:ok, result}}} -> result
      {:DOWN, ^ref, _, ^pid, _} -> :error
    end
  end
end
