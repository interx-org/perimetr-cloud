defmodule PerimetrBase.DrivePicture do
  @moduledoc """
  What a JPEG or PNG says about itself in its first bytes. The name does not count.
  """
  import Bitwise, only: [bsr: 2]

  # A browser needs four bytes of memory for each point.
  @points 64_000_000
  @side 16_384

  @doc """
  `{:ok, %{type, width, height, animated}}`, `{:error, :too_large}` for more points
  than a browser can edit, or `:error`. The size is the stored one, before rotation.
  """
  def inspect(
        <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", w::32, h::32, _::binary-size(9)>> <> rest
      ),
      do: size("image/png", w, h, animated?(rest))

  def inspect(<<0xFF, 0xD8, rest::binary>>), do: jpeg(rest)
  def inspect(_), do: :error

  @doc "Whether a picture that is to be saved has its beginning and its end."
  def whole?(data) do
    with {:ok, %{type: type, animated: false}} <- __MODULE__.inspect(data) do
      case type do
        "image/png" -> String.ends_with?(data, <<0::32, "IEND", 0xAE426082::32>>)
        "image/jpeg" -> String.ends_with?(data, <<0xFF, 0xD9>>)
      end
    else
      _ -> false
    end
  end

  # An animation is announced before the first image data.
  defp animated?(<<_::32, "acTL", _::binary>>), do: true
  defp animated?(<<_::32, "IDAT", _::binary>>), do: false

  defp animated?(<<size::32, _::32, rest::binary>>) when byte_size(rest) >= size + 4,
    do: rest |> binary_part(size + 4, byte_size(rest) - size - 4) |> animated?()

  defp animated?(_), do: false

  # Segment by segment up to the one with the dimensions.
  defp jpeg(<<0xFF, 0xFF, rest::binary>>), do: jpeg(<<0xFF, rest::binary>>)

  defp jpeg(<<0xFF, code, _::16, _, h::16, w::16, _::binary>>)
       when bsr(code, 4) == 0xC and code not in [0xC4, 0xC8, 0xCC],
       do: size("image/jpeg", w, h, false)

  defp jpeg(<<0xFF, code, size::16, rest::binary>>)
       when code in 0xC0..0xFE and code not in 0xD0..0xDA and size >= 2 and
              byte_size(rest) >= size - 2,
       do: rest |> binary_part(size - 2, byte_size(rest) - size + 2) |> jpeg()

  defp jpeg(_), do: :error

  defp size(_, w, h, _) when w == 0 or h == 0, do: :error

  defp size(_, w, h, _) when w > @side or h > @side or w * h > @points,
    do: {:error, :too_large}

  defp size(type, w, h, animated),
    do: {:ok, %{type: type, width: w, height: h, animated: animated}}
end
