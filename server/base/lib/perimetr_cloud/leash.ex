defmodule PerimetrCloud.Leash do
  @moduledoc """
  Windows has no signal that asks a program without a window to stop. There the
  service host, see native/perimetr-service.cs, holds our input open and closes it
  when the service has to stop. The input also ends when the host itself is lost.
  """

  @doc "Stops the whole service in order when the input ends."
  def hold(input \\ :user, stop \\ &System.stop/0), do: spawn(fn -> wait(input, stop) end)

  defp wait(input, stop) do
    case IO.read(input, :line) do
      line when is_binary(line) -> wait(input, stop)
      _ -> stop.()
    end
  end
end
