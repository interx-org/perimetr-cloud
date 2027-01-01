defmodule PerimetrCloud.Office.Callback do
  @moduledoc """
  What the engine asks of us, through `gateway.sock` only.

  `/in/<room>/<secret>` gives it the document, `/out/<room>/<secret>` takes its
  signed messages. The engine gets `{"error":0}` only for what is really done.
  """
  @behaviour Plug
  import Plug.Conn
  alias PerimetrCloud.{External, Office}
  alias PerimetrCloud.Office.{Engine, Jwt, Package, Result, Rooms, Serial}
  require Logger

  @block 1_048_576
  @exports PerimetrCloud.Office.Exports

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{method: method, path_info: [way, key, secret]} = conn, _) do
    [tag | _] = String.split(secret, ".")

    cond do
      not Rooms.tagged?(key, tag) -> send_resp(conn, 403, "")
      method == "GET" and way == "in" -> source(conn, key)
      method == "POST" and way == "out" -> message(conn, key)
      true -> send_resp(conn, 403, "")
    end
  end

  def call(conn, _), do: send_resp(conn, 403, "")

  # The length is promised first. A cut answer is an error for the engine.
  defp source(conn, key) do
    case Rooms.source(key) do
      {:ok, %{total: total, version: version}} ->
        conn =
          conn
          |> put_resp_content_type("application/octet-stream", nil)
          |> put_resp_header("content-length", to_string(total))
          |> send_chunked(200)

        blocks(conn, key, version, 0, total)

      _ ->
        send_resp(conn, 403, "")
    end
  end

  defp blocks(conn, _, _, total, total), do: conn

  defp blocks(conn, key, version, offset, total) do
    count = min(total - offset, @block)

    case Rooms.read(key, version, offset) do
      {:ok, data} when byte_size(data) == count ->
        {:ok, conn} = chunk(conn, data)
        blocks(conn, key, version, offset + count, total)

      _ ->
        exit(:shutdown)
    end
  end

  defp message(conn, key) do
    {result, conn} =
      with {:ok, body, conn} when body != "" <- read_body(conn, length: @block),
           ["Bearer " <> token] <- get_req_header(conn, "authorization"),
           {:ok, secret, socket} <- Engine.key(),
           {:ok, %{"key" => ^key, "status" => status} = message} <- Jwt.verify(token, secret) do
        Logger.info("Docs: callback #{status}")
        {handle(status, key, message, socket), conn}
      else
        {_, _, %Plug.Conn{} = conn} -> {:error, conn}
        _ -> {:error, conn}
      end

    if result != :ok, do: Logger.warning("Docs: callback refused")
    code = if result == :ok, do: 0, else: 1
    conn |> put_resp_content_type("application/json") |> send_resp(200, ~s({"error":#{code}}))
  end

  # 2: everybody left and there are changes. 6: a force save.
  defp handle(status, key, message, socket) when status in [2, 6] do
    position = System.monotonic_time(:nanosecond)
    nonce = if message["forcesavetype"] == 0, do: message["userdata"]

    with [user] when is_binary(user) <- message["users"],
         {:ok, path} <- Result.path(to_string(message["url"]), origins(), key) do
      # One export at a time, also in memory.
      Serial.run(@exports, fn ->
        with {:ok, data} <- Result.read(socket, path),
             {:ok, ext} <- Rooms.ext(key),
             {:ok, parts} <- Package.parts(ext, data) do
          Rooms.export(key, %{
            status: status,
            user: user,
            userdata: nonce,
            # The engine's own word: no change came after the last force save.
            unchanged: status == 2 and message["notmodified"] == true,
            position: position,
            data: data,
            digest: :crypto.hash(:sha256, data),
            parts: parts
          })
        else
          _ -> failed(key, nonce)
        end
      end)
    else
      _ -> failed(key, nonce)
    end
  end

  # 3 and 7: the engine could not make the file.
  defp handle(status, key, message, _) when status in [3, 7],
    do: failed(key, if(message["forcesavetype"] == 0, do: message["userdata"]))

  # 1: somebody came or left. 4: everybody left and there are no changes.
  defp handle(1, key, message, _) do
    with {gone, stay} <- departure(message), do: Rooms.left(key, gone, stay)
    :ok
  end

  defp handle(4, key, _, _), do: if(Rooms.done(key) == :error, do: :error, else: :ok)
  defp handle(_, _, _, _), do: :error

  # The engine calls itself by the name that a browser used, and outside it has another.
  defp origins, do: [Office.origin() | List.wrap(External.editor())]

  defp failed(key, nonce) do
    Rooms.unsaved(key, nonce)
    :error
  end

  @doc "Who left and who stayed, if exactly one of two did."
  def departure(%{"actions" => [%{"type" => 0, "userid" => gone}], "users" => [stay]})
      when is_binary(gone) and is_binary(stay) and gone != stay,
      do: {gone, stay}

  def departure(_), do: nil
end
