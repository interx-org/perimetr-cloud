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

  test "one frame contains ASCII key, extension code and unchanged binary" do
    key = String.duplicate("b", 64)

    for {name, code} <- [{"a.DOCX", ?W}, {"a.Xlsx", ?X}, {"a.pdf", ?P}] do
      assert Render.format(name) == code

      assert IO.iodata_to_binary(Render.frame(key, code, <<0, 255>>)) ==
               <<key::binary, code, 0, 255>>
    end

    for name <- ~w(a.doc a.html a.pdf.exe a xlsx), do: refute(Render.format(name))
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

  defp page(bytes), do: <<byte_size(bytes)::32, bytes::binary>>

  test "one to 24 ordered pages including boundary dimensions" do
    a = png(2400, 1)
    b = png(1, 2400)
    assert {:ok, [^a]} = Render.parse("O" <> page(a))
    assert {:ok, [^a, ^b]} = Render.parse("O" <> page(a) <> page(b))
    assert {:ok, pages} = Render.parse("O" <> :binary.copy(page(a), 24))
    assert pages == List.duplicate(a, 24)
  end

  test "reject bad status, lengths, excess pages, oversized frames and trailing data" do
    p = page(png(1, 1))

    for packet <- [
          "",
          "O",
          "E" <> p,
          <<?O, 0::32>>,
          <<?O, 0xFFFFFFFF::32, p::binary>>,
          "O" <> p <> "x",
          "O" <> p <> page(""),
          "O" <> :binary.copy(p, 25),
          "O" <> :binary.copy("x", 25_165_824)
        ] do
      assert Render.parse(packet) == {:error, :unavailable}
    end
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
      assert Render.parse("O" <> page(image) <> page(bad)) == {:error, :unavailable}
    end
  end
end
