defmodule PerimetrBase.DriveRender do
  @moduledoc false
  alias PerimetrCloud.Office.Preview
  @failure {:error, :unavailable}
  @kinds %{?W => "docx", ?X => "xlsx", ?P => "pdf"}

  def format(name) do
    case String.downcase(Path.extname(name), :ascii) do
      ".docx" -> ?W
      ".xlsx" -> ?X
      ".pdf" -> ?P
      _ -> nil
    end
  end

  # For the address of the old paragraph editor, `DriveEditor.request/3`.
  def config(port, key) do
    with true <- is_binary(port) and Regex.match?(~r/\A[0-9]{4,5}\z/, port),
         n when n in 1024..65535 <- String.to_integer(port),
         true <- is_binary(key) and Regex.match?(~r/\A[0-9a-f]{64}\z/, key) do
      {:ok, n, key}
    else
      _ -> @failure
    end
  end

  @doc "The pages of a file as pictures."
  def render(code, bytes) do
    with {:ok, pages} <- Preview.render(Map.fetch!(@kinds, code), bytes),
         do: check(pages),
         else: (_ -> @failure)
  end

  def check(pages) when length(pages) in 1..24,
    do: if(Enum.all?(pages, &png?/1), do: {:ok, pages}, else: @failure)

  def check(_), do: @failure

  # Check the PNG container without inflating any image data in Base.
  defp png?(
         <<137, "PNG\r\n", 26, 10, 13::32, "IHDR", w::32, h::32, depth, color, 0, 0, interlace,
           crc::32, rest::binary>> = png
       )
       when w in 1..2400 and h in 1..2400 and interlace in 0..1 do
    depths = %{0 => [1, 2, 4, 8, 16], 2 => [8, 16], 3 => [1, 2, 4, 8], 4 => [8, 16], 6 => [8, 16]}

    depth in Map.get(depths, color, []) and :erlang.crc32(binary_part(png, 12, 17)) == crc and
      chunks?(rest, false)
  end

  defp png?(_), do: false

  defp chunks?(<<0::32, "IEND", 0xAE426082::32>>, true), do: true

  defp chunks?(<<n::32, type::binary-size(4), body::binary-size(n), crc::32, tail::binary>>, data)
       when type not in ["IHDR", "IEND"] do
    :erlang.crc32([type, body]) == crc and chunks?(tail, data or (type == "IDAT" and n > 0))
  end

  defp chunks?(_, _), do: false
end
