defmodule PerimetrBase.DriveRender do
  @moduledoc false
  @limit 25_165_824
  @failure {:error, :unavailable}
  @options [:binary, packet: 4, packet_size: @limit, active: false, send_timeout: 5000]

  def format(name) do
    case String.downcase(Path.extname(name), :ascii) do
      ".docx" -> ?W
      ".xlsx" -> ?X
      ".pdf" -> ?P
      _ -> nil
    end
  end

  def config(port, key) do
    with true <- is_binary(port) and Regex.match?(~r/\A[0-9]{4,5}\z/, port),
         n when n in 1024..65535 <- String.to_integer(port),
         true <- is_binary(key) and Regex.match?(~r/\A[0-9a-f]{64}\z/, key) do
      {:ok, n, key}
    else
      _ -> @failure
    end
  end

  def render(code, bytes) do
    with {:ok, port, key} <-
           config(System.get_env("CLOUD_RENDER_PORT"), System.get_env("CLOUD_RENDER_KEY")),
         {:ok, socket} <- :gen_tcp.connect({127, 0, 0, 1}, port, @options, 5000) do
      try do
        with :ok <- :gen_tcp.send(socket, frame(key, code, bytes)),
             {:ok, packet} <- :gen_tcp.recv(socket, 0, 50_000) do
          parse(packet)
        else
          _ -> @failure
        end
      after
        :gen_tcp.close(socket)
      end
    else
      _ -> @failure
    end
  end

  def frame(key, code, bytes), do: [key, code, bytes]

  def parse(<<?O, rest::binary>>) when byte_size(rest) < @limit, do: pages(rest, [])
  def parse(_), do: @failure

  defp pages("", [_ | _] = acc), do: {:ok, Enum.reverse(acc)}

  defp pages(<<size::32, png::binary-size(size), rest::binary>>, acc) when length(acc) < 24 do
    if png?(png), do: pages(rest, [png | acc]), else: @failure
  end

  defp pages(_, _), do: @failure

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
