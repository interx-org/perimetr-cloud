defmodule PerimetrBase.DriveStream do
  @moduledoc false
  import Plug.Conn
  alias PerimetrBase.{Drive, DriveReaders}
  alias PerimetrDrive, as: D

  def download(conn, session, n, root, type \\ "application/octet-stream") do
    tag = D.etag(n)

    c =
      conn
      |> put_resp_header("etag", tag)
      |> put_resp_header("accept-ranges", "bytes")
      |> put_resp_content_type(type, nil)

    ranges =
      if get_req_header(c, "if-range") in [[], [tag]], do: get_req_header(c, "range"), else: []

    cond do
      get_req_header(c, "if-match") not in [[], ["*"], [tag]] ->
        send_resp(c, 412, "")

      get_req_header(c, "if-none-match") in [["*"], [tag]] ->
        send_resp(c, 304, "")

      true ->
        case D.Range.select(ranges, n.size) do
          {:error, :range} ->
            c |> put_resp_header("content-range", "bytes */#{n.size}") |> send_resp(416, "")

          {:ok, status, offset, count} ->
            c =
              if status == 206,
                do:
                  put_resp_header(
                    c,
                    "content-range",
                    "bytes #{offset}-#{offset + count - 1}/#{n.size}"
                  ),
                else: c

            read = fn pos, left ->
              D.read_chunk(
                Drive.handle(),
                session,
                n.id,
                n.version,
                pos,
                min(left, D.block_size()),
                root,
                n[:pin]
              )
            end

            # Nobody removes this version as long as it is being read.
            work = fn -> serve(c, read, status, offset, count) end
            with :gone <- DriveReaders.read(n.id, n.version, work), do: send_resp(c, 503, "")
        end
    end
  end

  defp serve(c, _, status, _, count) when c.method == "HEAD" or count == 0 do
    c |> put_resp_header("content-length", to_string(count)) |> send_resp(status, "")
  end

  defp serve(c, read, status, pos, count) do
    # A short range can straddle a storage boundary. Keep its known length
    # on the wire while bounding the combined response to one block.
    first =
      with {:ok, bytes} <- read.(pos, count) do
        taken = byte_size(bytes)

        if taken < count and count <= D.block_size() do
          with {:ok, tail} <- read.(pos + taken, count - taken), do: {:ok, bytes <> tail}
        else
          {:ok, bytes}
        end
      end

    case first do
      {:ok, bytes} when byte_size(bytes) == count ->
        c |> put_resp_header("content-length", to_string(count)) |> send_resp(status, bytes)

      {:ok, bytes} ->
        send_blocks(send_chunked(c, status), read, pos, count, bytes)

      {:error, _} ->
        send_resp(c, 503, "")
    end
  end

  # Never signal successful end-of-body on a revoked or failed read, and
  # never attempt a second response once headers have been sent.
  defp send_blocks(c, read, pos, left, bytes) do
    case chunk(c, bytes) do
      {:error, _} ->
        c

      {:ok, c} when byte_size(bytes) == left ->
        c

      {:ok, c} ->
        pos = pos + byte_size(bytes)
        left = left - byte_size(bytes)

        case read.(pos, left) do
          {:ok, next} -> send_blocks(c, read, pos, left, next)
          {:error, _} -> throw(:drive_transfer_interrupted)
        end
    end
  end

  def put(c, s, root, parts, conditions) do
    target = {:dav, root, parts, conditions}

    with {:ok, total} <- length_header(c),
         {:ok, date} <- date_header(c),
         {:ok, %{id: id}} <- D.begin_upload(Drive.handle(), s, target, total) do
      with {:ok, c} <- receive_blocks(c, s, root, id, 0, ""),
           {:ok, n} <- D.publish(Drive.handle(), s, target, total, id, date) do
        {:ok, c, n}
      else
        error ->
          D.abandon(Drive.handle(), s, target, total, id)
          error
      end
    end
  end

  # The usual header of file sync programs: the date the file already had.
  defp date_header(c) do
    case get_req_header(c, "x-oc-mtime") do
      [] ->
        {:ok, nil}

      [v] ->
        if Regex.match?(~r/\A[0-9]{1,12}\z/, v),
          do: {:ok, String.to_integer(v)},
          else: {:error, :invalid_input}

      _ ->
        {:error, :invalid_input}
    end
  end

  defp length_header(c) do
    case get_req_header(c, "content-length") do
      [] ->
        {:ok, nil}

      [v] ->
        if Regex.match?(~r/\A[0-9]{1,19}\z/, v),
          do: {:ok, String.to_integer(v)},
          else: {:error, :invalid_input}

      _ ->
        {:error, :invalid_input}
    end
  end

  defp receive_blocks(c, s, root, id, offset, tail) do
    case read_body(c, length: D.block_size(), read_length: 65536) do
      {status, data, c} when status in [:more, :ok] and (status == :ok or data != "") ->
        drain(c, s, root, id, offset, tail <> data, status)

      _ ->
        {:error, :invalid_input}
    end
  end

  defp drain(c, s, root, id, offset, data, status) do
    block = D.block_size()

    cond do
      byte_size(data) >= block ->
        <<bytes::binary-size(^block), rest::binary>> = data

        with {:ok, next} <- D.chunk(Drive.handle(), s, id, offset, bytes, root),
             do: drain(c, s, root, id, next, rest, status)

      status == :more ->
        receive_blocks(c, s, root, id, offset, :binary.copy(data))

      data == "" ->
        {:ok, c}

      true ->
        with {:ok, _} <- D.chunk(Drive.handle(), s, id, offset, data, root), do: {:ok, c}
    end
  end
end
