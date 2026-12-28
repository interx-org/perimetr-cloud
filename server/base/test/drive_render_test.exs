defmodule PerimetrBase.DriveRenderTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.DriveRender, as: Render

  test "only decimal high ports and exactly 64 lowercase hex characters" do
    key = String.duplicate("af01", 16)
    assert {:ok, 1024, ^key} = Render.config("1024", key)
    assert {:ok, 65535, ^key} = Render.config("65535", key)

    for port <- [nil, "", "1023", "65536", "+1024", "1024\n", "1_024", "host:1024"],
        do: assert({:error, :unavailable} == Render.config(port, key))

    for bad <- [
          nil,
          "",
          String.upcase(key),
          String.slice(key, 1..-1//1),
          key <> "\n",
          String.duplicate("g", 64)
        ],
        do: assert({:error, :unavailable} == Render.config("1024", bad))
  end

  test "only Word, Excel and PDF have a preview" do
    for {name, code} <- [{"a.DOCX", ?W}, {"a.Xlsx", ?X}, {"a.pdf", ?P}],
        do: assert(Render.format(name) == code)

    for name <- ~w(a.doc a.html a.pdf.exe a xlsx), do: refute(Render.format(name))
  end

  test "without a running engine there is no preview" do
    assert Render.render(?P, "%PDF-1.4") == {:error, :unavailable}
    assert Render.render(?W, "no document") == {:error, :unavailable}
  end

  defp chunk(type, body) do
    crc = :erlang.crc32([type, body])
    <<byte_size(body)::32, type::binary, body::binary, crc::32>>
  end

  defp png(w, h) do
    <<137, "PNG\r\n", 26, 10>> <>
      chunk("IHDR", <<w::32, h::32, 8, 0, 0, 0, 0>>) <>
      chunk("IDAT", :zlib.compress(:binary.copy(<<0>>, (w + 1) * h))) <> chunk("IEND", "")
  end

  test "one to 24 ordered pages including boundary dimensions" do
    a = png(2400, 1)
    b = png(1, 2400)

    for pages <- [[a], [a, b], List.duplicate(a, 24)],
        do: assert(Render.check(pages) == {:ok, pages})

    for pages <- [[], List.duplicate(a, 25)],
        do: assert(Render.check(pages) == {:error, :unavailable})
  end

  test "reject malformed PNGs, even after a valid page" do
    image = png(1, 1)

    for bad <- [
          "<html>",
          png(0, 1),
          png(1, 0),
          png(2401, 1),
          png(1, 2401),
          String.replace(image, "IHDR", "IDAT"),
          binary_part(image, 0, 33),
          binary_part(image, 0, byte_size(image) - 1),
          image <> "extra"
        ] do
      assert Render.check([image, bad]) == {:error, :unavailable}
    end
  end
end
