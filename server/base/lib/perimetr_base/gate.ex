defmodule PerimetrBase.Gate do
  @moduledoc false
  use GenServer
  alias PerimetrBase.Storage

  def start_link(args), do: GenServer.start_link(__MODULE__, args, name: __MODULE__)

  @impl true
  def init({storage, runtime}) do
    Storage.open!(storage, runtime)
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])

    :ets.insert(__MODULE__, [
      {:drive, runtime.drive},
      {:key, :crypto.strong_rand_bytes(64)},
      {:code, storage.code}
    ])

    {:ok, []}
  end

  def drive?, do: :ets.lookup_element(__MODULE__, :drive, 2)
  def key, do: :ets.lookup_element(__MODULE__, :key, 2)
  def code_path, do: :ets.lookup_element(__MODULE__, :code, 2)
  def allow_attempt?, do: GenServer.call(__MODULE__, :attempt)

  @impl true
  def handle_call(:attempt, _from, times) do
    now = System.monotonic_time(:second)
    recent = Enum.filter(times, &(&1 > now - 60))

    if length(recent) < 20 do
      {:reply, true, [now | recent]}
    else
      {:reply, false, recent}
    end
  end
end
