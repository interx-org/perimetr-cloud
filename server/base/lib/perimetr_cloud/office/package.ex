defmodule PerimetrCloud.Office.Package do
  @moduledoc """
  Checks an Office file or a PDF in memory. Nothing is ever extracted to disk.

  Two exports of the same document can differ only in ZIP timestamps, so the
  checked parts, not the bytes of the file, say whether anything changed.
  """
  import Bitwise, only: [band: 2]
  alias PerimetrCloud.Office.Pdf

  @main %{
    "docx" => "word/document.xml",
    "xlsx" => "xl/workbook.xml",
    "pptx" => "ppt/presentation.xml"
  }
  @entries 3000
  @unpacked 300 * 1_048_576
  @cp437 String.graphemes(
           "ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u00a0"
         )
         |> List.to_tuple()

  @doc "`{:ok, parts}` with the sorted names and SHA-256 of all parts, or `:error`."
  def parts("pdf", data) do
    if Pdf.whole?(data),
      do: {:ok, [{"document.pdf", :crypto.hash(:sha256, data)}]},
      else: :error
  end

  def parts(ext, _) when not is_map_key(@main, ext), do: :error

  def parts(ext, data) do
    main = Map.fetch!(@main, ext)

    with {:ok, entries} <- entries(data, @entries, @unpacked) do
      parts =
        for entry <- entries do
          keep = entry.name in ["[Content_Types].xml", "_rels/.rels", main]
          {digest, content} = content!(data, entry, keep)
          if keep, do: xml!(content)
          {entry.name, digest}
        end

      names = Enum.map(parts, &elem(&1, 0))

      if Enum.all?(["[Content_Types].xml", "_rels/.rels", main], &(&1 in names)),
        do: {:ok, Enum.sort(parts)},
        else: :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  @doc "Stable across an export that only changed ZIP timestamps."
  def request_id(parts) do
    parts
    |> Enum.reduce(:crypto.hash_init(:sha256), fn {name, digest}, hash ->
      :crypto.hash_update(hash, [name, 0, digest])
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @doc "The ZIP directory, if it is plain, unencrypted, without macros and within the limits."
  def entries(data, limit, unpacked) do
    with {:ok, count, directory} <- directory(data),
         true <- count in 1..limit,
         {:ok, entries} <- list(directory, count, []),
         true <- entries |> Enum.uniq_by(& &1.name) |> length() == count,
         true <- entries |> Enum.map(& &1.size) |> Enum.sum() <= unpacked,
         true <- Enum.all?(entries, &plain?/1) do
      {:ok, entries}
    else
      _ -> :error
    end
  end

  @doc "The unpacked content of one entry. Raises on any difference from the directory."
  def read!(data, entry) do
    {_, content} = content!(data, entry, true)
    content
  end

  defp plain?(%{name: name, flags: flags}) do
    band(flags, 1) == 0 and not String.starts_with?(name, "/") and
      not String.contains?(name, <<0>>) and ".." not in String.split(name, "/") and
      not String.ends_with?(String.downcase(name), "vbaproject.bin")
  end

  # The end record lies before a comment of at most 64 KiB.
  defp directory(data) when byte_size(data) >= 22 do
    size = byte_size(data)
    from = max(0, size - 22 - 65_535)

    data
    |> :binary.matches(<<"PK", 5, 6>>, scope: {from, size - from})
    |> Enum.reverse()
    |> Enum.find_value(:error, fn {at, _} ->
      with <<_::binary-size(^at), "PK", 5, 6, 0::16, 0::16, n::little-16, n::little-16,
             length::little-32, start::little-32, comment::little-16, rest::binary>> <- data,
           true <- byte_size(rest) == comment and start + length == at do
        {:ok, n, binary_part(data, start, length)}
      else
        _ -> nil
      end
    end)
  end

  defp directory(_), do: :error

  defp list("", 0, entries), do: {:ok, Enum.reverse(entries)}

  defp list(
         <<"PK", 1, 2, _::32, flags::little-16, method::little-16, _::32, crc::little-32,
           packed::little-32, size::little-32, n::little-16, extra::little-16, comment::little-16,
           _::16, _::16, _::32, offset::little-32, raw::binary-size(n), _::binary-size(extra),
           _::binary-size(comment), rest::binary>>,
         left,
         entries
       )
       when left > 0 and method in [0, 8] do
    case name(raw, flags) do
      {:ok, name} ->
        entry = %{
          name: name,
          raw: raw,
          flags: flags,
          method: method,
          crc: crc,
          packed: packed,
          size: size,
          offset: offset
        }

        list(rest, left - 1, [entry | entries])

      :error ->
        :error
    end
  end

  defp list(_, _, _), do: :error

  # Without the UTF-8 flag a name is in the old DOS code page.
  defp name(raw, flags) when band(flags, 0x800) != 0,
    do: if(String.valid?(raw), do: {:ok, raw}, else: :error)

  defp name(raw, _),
    do:
      {:ok, for(<<c <- raw>>, into: "", do: if(c < 128, do: <<c>>, else: elem(@cp437, c - 128)))}

  # Reads to the end of the entry, which checks its size and CRC.
  defp content!(data, %{offset: offset, raw: raw} = entry, keep) do
    <<_::binary-size(^offset), "PK", 3, 4, _::16, flags::little-16, _::binary-size(18),
      n::little-16, extra::little-16, _::binary>> = data

    0 = band(flags, 1)
    ^raw = binary_part(data, offset + 30, n)
    packed = binary_part(data, offset + 30 + n + extra, entry.packed)

    {hash, crc, size, kept} =
      unpack(packed, entry, fn block, {hash, crc, size, kept} ->
        size = size + IO.iodata_length(block)
        true = size <= entry.size

        {:crypto.hash_update(hash, block), :erlang.crc32(crc, block), size,
         if(keep, do: [kept, block], else: kept)}
      end)

    true = size == entry.size and crc == entry.crc
    {:crypto.hash_final(hash), IO.iodata_to_binary(kept)}
  end

  defp unpack(packed, %{method: method}, add) do
    start = {:crypto.hash_init(:sha256), 0, 0, []}
    if method == 0, do: add.(packed, start), else: inflate(packed, start, add)
  end

  defp inflate(packed, start, add) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, -15)
      result = blocks(z, :zlib.safeInflate(z, packed), start, add)
      :ok = :zlib.inflateEnd(z)
      result
    after
      :zlib.close(z)
    end
  end

  defp blocks(z, {:continue, block}, acc, add),
    do: blocks(z, :zlib.safeInflate(z, []), add.(block, acc), add)

  defp blocks(_, {:finished, block}, acc, add), do: add.(block, acc)

  # Well-formed, without document types and entities.
  defp xml!(content) do
    :nomatch = :binary.match(content, ["<!DOCTYPE", "<!ENTITY"])

    {:ok, _, ""} =
      :xmerl_sax_parser.stream(content, [
        :disallow_entities,
        external_entities: :none,
        event_fun: fn _, _, state -> state end,
        event_state: nil
      ])
  end
end
