defmodule PerimetrEdge.Journal do
  @moduledoc """
  What this program writes: its own few notices and nothing else.

  A report of Erlang about a failed process shows what the process held, and that
  may be a password or a file. Only the fact is left of it.
  """
  require Logger

  def note(text), do: Logger.notice(text, perimetr: true)

  @doc "To be called before anything can fail."
  def start do
    with {:error, {:already_exist, _}} <-
           :logger.add_primary_filter(__MODULE__, {&__MODULE__.filter/2, nil}),
         do: :ok
  end

  @doc false
  def filter(%{meta: %{perimetr: true}} = event, _), do: event

  def filter(event, _) do
    if :logger.compare_levels(event.level, :error) == :lt,
      do: :stop,
      else: %{event | msg: {:string, "An internal part failed"}, meta: %{time: event.meta.time}}
  end
end
