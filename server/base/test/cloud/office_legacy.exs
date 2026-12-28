defmodule PerimetrCloud.OfficeLegacy do
  @moduledoc "Synthetic files of the old Office formats: the container and what is read of it."

  @free 0xFFFFFFFF
  @last 0xFFFFFFFE

  @doc """
  An OLE compound file with `{path, content}` streams. A path is a list of storages
  and a name. Streams below 4096 bytes lie in the small sectors, as they must.
  """
  def ole(streams) do
    streams = Enum.map(streams, fn {path, data} -> {List.wrap(path), data} end)
    nodes = nodes(streams)
    {small, large} = Enum.split_with(streams, fn {_, data} -> byte_size(data) < 4096 end)

    {mini, mini_fat, starts} =
      Enum.reduce(small, {"", [], %{}}, fn {path, data}, {mini, fat, starts} ->
        at = div(byte_size(mini), 64)
        data = pad(data, 64)
        n = div(byte_size(data), 64)
        {mini <> data, fat ++ chain(at, n), Map.put(starts, path, at)}
      end)

    # Sector 0 is the FAT. All else follows in this order.
    parts =
      [{:mini_fat, pad(words(mini_fat), 512, 0xFF)}, {:mini, pad(mini, 512)}] ++
        for {path, data} <- large, do: {path, pad(data, 512)}

    {body, fat, starts} =
      Enum.reduce(parts, {"", [0xFFFFFFFD], starts}, fn {key, data}, {body, fat, starts} ->
        n = div(byte_size(data), 512)
        at = length(fat)
        at = if n == 0, do: @last, else: at
        {body <> data, fat ++ chain(at, n), Map.put(starts, key, at)}
      end)

    directory = pad(directory(nodes, streams, starts, byte_size(mini)), 512)
    first = length(fat)
    fat = fat ++ chain(first, div(byte_size(directory), 512))
    true = length(fat) <= 128

    <<0xD0CF11E0A1B11AE1::64, 0::128, 0x3E::little-16, 3::little-16, 0xFFFE::little-16,
      9::little-16, 6::little-16, 0::48, 0::32, 1::little-32, first::little-32, 0::32,
      4096::little-32, starts.mini_fat::little-32,
      div(byte_size(pad(words(mini_fat), 512, 0xFF)), 512)::little-32, @last::little-32, 0::32,
      0::32>> <>
      :binary.copy(<<@free::32>>, 108) <> pad(words(fat), 512, 0xFF) <> body <> directory
  end

  defp nodes(streams) do
    streams
    |> Enum.flat_map(fn {path, _} -> for n <- 1..length(path), do: Enum.take(path, n) end)
    |> Enum.uniq()
  end

  # Siblings hang one behind the other on the right side.
  defp directory(nodes, streams, starts, mini) do
    index = nodes |> Enum.with_index(1) |> Map.new()
    child = fn path -> Enum.find(nodes, &(Enum.drop(&1, -1) == path)) end

    after_ = fn path ->
      nodes
      |> Enum.filter(&(Enum.drop(&1, -1) == Enum.drop(path, -1)))
      |> Enum.drop_while(&(&1 != path))
      |> Enum.at(1)
    end

    root = entry("Root Entry", 5, @free, index[child.([])] || @free, starts.mini, mini)

    for path <- nodes, into: root do
      data = Enum.find_value(streams, fn {p, data} -> if p == path, do: data end)
      right = index[after_.(path)] || @free

      if data,
        do: entry(List.last(path), 2, right, @free, starts[path], byte_size(data)),
        else: entry(List.last(path), 1, right, index[child.(path)] || @free, 0, 0)
    end
  end

  defp entry(name, type, right, child, start, size) do
    raw = :unicode.characters_to_binary(name, :utf8, {:utf16, :little})

    pad(raw, 64) <>
      <<byte_size(raw) + 2::little-16, type, 1, @free::little-32, right::little-32,
        child::little-32, 0::288, start::little-32, size::little-64>>
  end

  defp chain(_, 0), do: []
  defp chain(at, n), do: Enum.to_list((at + 1)..(at + n - 1)//1) ++ [@last]
  defp words(list), do: for(n <- list, into: "", do: <<n::little-32>>)

  defp pad(data, size, byte \\ 0) do
    left = rem(size - rem(byte_size(data), size), size)
    data <> :binary.copy(<<byte>>, left)
  end

  def doc(opts \\ []) do
    flags = if opts[:password], do: 0x0100, else: 0
    text = <<0xA5EC::little-16, 0xC1::little-16, 0::48, flags::little-16>>
    ole([{"WordDocument", text <> :binary.copy("w", 5000)}] ++ Keyword.get(opts, :extra, []))
  end

  def xls(opts \\ []) do
    record = fn type, data -> <<type::little-16, byte_size(data)::little-16, data::binary>> end

    book =
      record.(0x809, <<0x600::little-16, 5::little-16, 0::96>>) <>
        if(opts[:password], do: record.(0x2F, <<1::little-16, 0::400>>), else: "") <>
        record.(0x42, <<1200::little-16>>) <>
        record.(0x85, <<0::32, 0, opts[:sheet] || 0, 2, 0, "S1">>) <> record.(0x0A, "")

    ole([{opts[:stream] || "Workbook", book}] ++ Keyword.get(opts, :extra, []))
  end

  def ppt(opts \\ []) do
    token = if opts[:password], do: 0xF3D1C4DF, else: 0xE391C05F

    macros =
      if state = opts[:macros],
        do:
          <<0x1F::little-16, 0x3FF::little-16, 0x14::little-32, 2::little-16, 0x400::little-16,
            0xC::little-32, 7::little-32, state::little-32, 2::little-32>>,
        else: ""

    ole([
      {"Current User",
       <<0::16, 0xFF6::little-16, 20::little-32, 20::little-32, token::little-32>>},
      {"PowerPoint Document", :binary.copy("p", 700) <> macros <> :binary.copy("p", 6000)}
    ])
  end
end
