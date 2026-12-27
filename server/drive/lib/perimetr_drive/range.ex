defmodule PerimetrDrive.Range do
  @moduledoc false
  @bad {:error, :range}

  def select([], size), do: {:ok, 200, 0, size}

  def select([value], size) when size > 0 and byte_size(value) <= 64 do
    case Regex.run(~r/\Abytes=([0-9]{0,19})-([0-9]{0,19})\z/i, value) do
      [_, "", ""] ->
        @bad

      [_, "", suffix] ->
        count = min(String.to_integer(suffix), size)
        if count > 0, do: {:ok, 206, size - count, count}, else: @bad

      [_, first, last] ->
        start = String.to_integer(first)
        stop = if last == "", do: size - 1, else: min(String.to_integer(last), size - 1)
        if start <= stop, do: {:ok, 206, start, stop - start + 1}, else: @bad

      _ ->
        @bad
    end
  end

  def select(_, _), do: @bad
end
