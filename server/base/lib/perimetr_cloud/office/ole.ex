defmodule PerimetrCloud.Office.Ole do
  @moduledoc """
  Reads the container of the old Office formats, an OLE compound file, in memory.

  The file is foreign: every number in it may lie. A chain of sectors ends at the
  first impossible one, so a damaged file gives shorter streams or an error.
  """
  @magic <<0xD0CF11E0A1B11AE1::64>>
  @regular 0xFFFFFFFA
  @entries 20_000

  @doc "`{:ok, file}` or `:error`."
  def open(
        <<@magic, _::binary-size(20), _::16, shift::little-16, small::little-16, _::binary>> =
          data
      )
      when shift in [9, 12] and small == 6 and byte_size(data) > 512 do
    <<_::binary-size(48), directory::little-32, _::32, cutoff::little-32, mini::little-32, _::32,
      more::little-32, _::32, first::binary-size(436), _::binary>> = data

    file = %{data: data, size: Bitwise.bsl(1, shift), cutoff: cutoff, fat: ""}
    file = %{file | fat: fat(file, first, more)}
    entries = for <<e::binary-size(128) <- chain(file, directory, @entries * 128)>>, do: entry(e)

    case entries do
      [%{type: 5} = root | _] ->
        entries = List.to_tuple(entries)

        {:ok,
         Map.merge(file, %{
           top: top(entries, [root.child], %{}, MapSet.new()),
           all: for(%{type: t, name: name} when t in [1, 2] <- Tuple.to_list(entries), do: name),
           mini_fat: chain(file, mini, byte_size(data)),
           mini: chain(file, root.start, root.size)
         })}

      _ ->
        :error
    end
  end

  def open(_), do: :error

  @doc "The names directly in the file, of streams and storages."
  def names(file), do: Map.keys(file.top)

  @doc "All names, also those of embedded documents."
  def all(file), do: file.all

  @doc "The beginning of a stream that lies directly in the file, or nil."
  def read(file, name, limit \\ 1_073_741_824) do
    case file.top[name] do
      %{type: 2, size: size, start: start} ->
        limit = min(limit, size)

        if size < file.cutoff,
          do: walk(file.mini_fat, file.mini, 64, 0, start, limit),
          else: chain(file, start, limit)

      _ ->
        nil
    end
  end

  defp entry(
         <<raw::binary-size(64), length::little-16, type, _, left::little-32, right::little-32,
           child::little-32, _::binary-size(36), start::little-32, size::little-32, _::32>>
       ) do
    raw = binary_part(raw, 0, length |> min(64) |> max(2) |> Kernel.-(2))

    name =
      case :unicode.characters_to_binary(raw, {:utf16, :little}) do
        name when is_binary(name) -> name
        _ -> ""
      end

    %{name: name, type: type, left: left, right: right, child: child, start: start, size: size}
  end

  # The children of the root are a tree of siblings.
  defp top(_, [], found, _), do: found

  defp top(entries, [at | rest], found, seen) do
    if at >= tuple_size(entries) or at in seen do
      top(entries, rest, found, seen)
    else
      e = elem(entries, at)
      top(entries, [e.left, e.right | rest], Map.put(found, e.name, e), MapSet.put(seen, at))
    end
  end

  # The sectors of the table are listed in the header and, in a large file, in a
  # chain of further lists.
  defp fat(file, first, more) do
    lists = [first | lists(file, more, div(byte_size(file.data), file.size))]

    for list <- lists, <<n::little-32 <- list>>, n < @regular, into: "" do
      sector(file.data, file.size, file.size, n)
    end
  end

  defp lists(_, n, left) when n >= @regular or left == 0, do: []

  defp lists(file, n, left) do
    size = file.size - 4

    case sector(file.data, file.size, file.size, n) do
      <<list::binary-size(^size), next::little-32>> -> [list | lists(file, next, left - 1)]
      _ -> []
    end
  end

  defp chain(file, start, limit),
    do: walk(file.fat, file.data, file.size, file.size, start, min(limit, byte_size(file.data)))

  defp walk(table, data, size, skip, start, limit, parts \\ [])

  defp walk(table, data, size, skip, n, left, parts)
       when left > 0 and n < @regular and n * 4 + 4 <= byte_size(table) do
    case sector(data, size, skip, n) do
      "" ->
        join(parts)

      part ->
        <<next::little-32>> = binary_part(table, n * 4, 4)
        part = if byte_size(part) > left, do: binary_part(part, 0, left), else: part
        walk(table, data, size, skip, next, left - byte_size(part), [part | parts])
    end
  end

  defp walk(_, _, _, _, _, _, parts), do: join(parts)
  defp join(parts), do: parts |> Enum.reverse() |> IO.iodata_to_binary()

  # The last sector of a file may be cut.
  defp sector(data, size, skip, n) do
    at = skip + n * size
    if at < byte_size(data), do: binary_part(data, at, min(size, byte_size(data) - at)), else: ""
  end
end
