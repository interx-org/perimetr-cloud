defmodule PerimetrCloud.OfficeFixtures do
  @moduledoc "Synthetic Office files."

  def docx(text, opts \\ []),
    do: package("word/document.xml", "<w>#{text}</w>", opts)

  @doc "A whole PDF. `:more` goes into its trailer, `:body` before it."
  def pdf(text, opts \\ []) do
    body = "%PDF-1.7\n1 0 obj\n<< /Type /Catalog /T (#{text}) >>\nendobj\n#{opts[:body]}"

    body <>
      "xref\n0 1\n0000000000 65535 f \ntrailer\n<< /Size 2 /Root 1 0 R #{opts[:more]} >>\n" <>
      "startxref\n#{byte_size(body)}\n%%EOF\n"
  end

  def package(main, xml, opts \\ []) do
    base = [{"[Content_Types].xml", "<Types/>"}, {"_rels/.rels", "<Relationships/>"}, {main, xml}]
    zip(base ++ Keyword.get(opts, :extra, []), opts)
  end

  # `:size`, `:crc` and `:flags` lie about the last entry.
  def zip(files, opts \\ []) do
    time = opts[:time] || 0
    last = length(files) - 1

    {local, central, _} =
      files
      |> Enum.with_index()
      |> Enum.reduce({[], [], 0}, fn {{name, content}, i}, {local, central, offset} ->
        lie = i == last
        method = opts[:method] || 8
        data = if method == 8, do: deflate(content), else: content
        utf8 = if opts[:raw], do: 0, else: 0x800
        flags = utf8 + if(lie, do: opts[:flags] || 0, else: 0)
        crc = (lie && opts[:crc]) || :erlang.crc32(content)
        size = (lie && opts[:size]) || byte_size(content)

        head =
          <<flags::little-16, method::little-16, time::little-32, crc::little-32,
            byte_size(data)::little-32, size::little-32, byte_size(name)::little-16, 0::16>>

        file = [<<"PK", 3, 4, 20::little-16>>, head, name, data]

        entry = [
          <<"PK", 1, 2, 20::little-16, 20::little-16>>,
          head,
          <<0::16, 0::16, 0::16, 0::32, offset::little-32>>,
          name
        ]

        {[local, file], [central, entry], offset + IO.iodata_length(file)}
      end)

    start = IO.iodata_length(local)
    n = length(files)

    IO.iodata_to_binary([
      local,
      central,
      <<"PK", 5, 6, 0::32, n::little-16, n::little-16, IO.iodata_length(central)::little-32,
        start::little-32, 0::16>>
    ])
  end

  defp deflate(content) do
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
    data = :zlib.deflate(z, content, :finish)
    :zlib.close(z)
    IO.iodata_to_binary(data)
  end
end
