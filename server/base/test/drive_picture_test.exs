defmodule PerimetrBase.DrivePictureTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.DrivePicture

  def jpeg(w, h, opts \\ []) do
    <<0xFF, 0xD8>> <>
      Keyword.get(opts, :before, <<0xFF, 0xE0, 4::16, 1, 2>>) <>
      <<0xFF, Keyword.get(opts, :frame, 0xC0), 17::16, 8, h::16, w::16, 3, 0::72>> <>
      <<0xFF, 0xDA, 2::16>> <> Keyword.get(opts, :data, "points") <> <<0xFF, 0xD9>>
  end

  def png(w, h, before \\ "") do
    chunk = fn type, data ->
      <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32([type, data])::32>>
    end

    <<0x89, "PNG\r\n", 0x1A, "\n">> <>
      chunk.("IHDR", <<w::32, h::32, 8, 6, 0, 0, 0>>) <>
      before <> chunk.("IDAT", "points") <> chunk.("IEND", "")
  end

  test "type and size come from the content" do
    assert DrivePicture.inspect(jpeg(4000, 3000)) ==
             {:ok, %{type: "image/jpeg", width: 4000, height: 3000, animated: false}}

    # Progressive, with an EXIF segment and fill bytes before the frame.
    exif = <<0xFF, 0xE1, 20_002::16>> <> :binary.copy(<<0xFF, 0xC0>>, 10_000) <> <<0xFF, 0xFF>>

    assert {:ok, %{width: 7, height: 9}} =
             DrivePicture.inspect(jpeg(7, 9, before: exif, frame: 0xC2))

    assert DrivePicture.inspect(png(10, 20)) ==
             {:ok, %{type: "image/png", width: 10, height: 20, animated: false}}

    moving = <<8::32, "acTL", 2::32, 0::32, 0::32>>
    assert {:ok, %{animated: true}} = DrivePicture.inspect(png(10, 20, moving))

    for bad <- [
          "",
          "GIF89a",
          "<svg/>",
          <<0xFF, 0xD8>>,
          <<0xFF, 0xD8, 0xFF, 0xD9>>,
          <<0xFF, 0xD8, 0xFF, 0xE1, 0::16>>,
          jpeg(0, 5),
          png(5, 0),
          jpeg(5, 5, frame: 0xC4),
          binary_part(png(5, 5), 0, 20)
        ],
        do: assert(DrivePicture.inspect(bad) == :error)
  end

  test "what a browser cannot hold is refused by its dimensions" do
    assert {:ok, _} = DrivePicture.inspect(jpeg(8160, 6144))

    for big <- [jpeg(16_385, 10), png(10, 16_385), png(8001, 8000), png(0xFFFFFFFF, 0xFFFFFFFF)],
        do: assert(DrivePicture.inspect(big) == {:error, :too_large})
  end

  test "only a whole picture without animation is saved" do
    for good <- [jpeg(5, 5), png(5, 5)] do
      assert DrivePicture.whole?(good)
      refute DrivePicture.whole?(binary_part(good, 0, byte_size(good) - 1))
      refute DrivePicture.whole?(good <> "x")
    end

    refute DrivePicture.whole?(png(5, 5, <<8::32, "acTL", 2::32, 0::32, 0::32>>))
    refute DrivePicture.whole?(png(9000, 9000))
  end
end
