defmodule PerimetrCloud.External.Link do
  @moduledoc """
  Connections from the internet that we open ourselves, as a transport of the web server.

  To accept one means to connect to the server in the internet and wait until it has a
  browser for us. So the office needs no open port, and every stream is a connection of
  its own: a large upload holds up no other, and a slow reader stops its sender.

  Both sides know the certificate of the other one. See `PerimetrEdge.Links` for the
  few bytes that are said before the request.
  """
  @behaviour ThousandIsland.Transport
  alias ThousandIsland.Transports.SSL

  @name ~c"link.perimetr.internal"
  @protocol "perimetr-link/1"
  # The other side asks every 10 s whether we are there.
  @silence 30_000
  @longest 15_000
  # The TLS library takes up to 100 reads of this size in advance, although nobody has asked
  # for them. The window in the system is left to the system: it grows only for a stream that
  # is read. So one that is not holds less than half a megabyte here.
  @ahead 4_096
  # A long answer is cut into pieces of this size.
  @piece 65_536

  @impl true
  def listen(_, options), do: {:ok, {:listener, Keyword.fetch!(options, :link)}}

  @impl true
  def accept({:listener, config}), do: accept(config, 500)

  # Only a browser ends this. An error would end the acceptor instead.
  defp accept(config, pause) do
    with {:ok, socket} <- connect(config) do
      case reserve(socket) do
        {:ok, address} ->
          {:ok, {:link, socket, address, config.rate}}

        # It worked for a while, so the next one follows soon.
        :lost ->
          :ssl.close(socket)
          accept(config, 500)

        :error ->
          :ssl.close(socket)
          wait(config, pause)
      end
    else
      _ -> wait(config, pause)
    end
  end

  # Not all at once after the server was away.
  defp wait(config, pause) do
    Process.sleep(div(pause, 2) + :rand.uniform(pause))
    accept(config, min(pause * 2, @longest))
  end

  defp connect(config) do
    known = der!(config.server_cert)

    options = [
      :binary,
      active: false,
      nodelay: true,
      keepalive: true,
      buffer: @ahead,
      send_timeout: 30_000,
      send_timeout_close: true,
      versions: [:"tlsv1.3"],
      alpn_advertised_protocols: [@protocol],
      server_name_indication: @name,
      certfile: config.cert,
      keyfile: config.key,
      verify: :verify_peer,
      cacerts: [known],
      verify_fun: {&same/3, known},
      log_level: :none
    ]

    with {:ok, socket} <- :ssl.connect(to_charlist(config.server), config.port, options, 10_000) do
      # The check during the handshake, once more on its result.
      if :ssl.peercert(socket) == {:ok, known} and
           :ssl.negotiated_protocol(socket) == {:ok, @protocol} do
        {:ok, socket}
      else
        :ssl.close(socket)
        :error
      end
    end
  end

  # Exactly the certificate that was exchanged, whoever signed it.
  defp same(cert, event, known) do
    case event do
      {:extension, _} ->
        {:unknown, known}

      {:bad_cert, :cert_expired} ->
        {:fail, :cert_expired}

      _ ->
        if :public_key.pkix_encode(:OTPCertificate, cert, :otp) == known,
          do: {:valid, known},
          else: {:fail, :unknown_ca}
    end
  end

  defp der!(path) do
    [{:Certificate, der, _}] = path |> File.read!() |> :public_key.pem_decode()
    der
  end

  defp reserve(socket, asked \\ false) do
    case :ssl.recv(socket, 1, @silence) do
      {:ok, <<0>>} ->
        with :ok <- :ssl.send(socket, <<0>>), do: reserve(socket, true), else: (_ -> :lost)

      {:ok, <<1>>} ->
        with {:ok, <<size>>} <- :ssl.recv(socket, 1, 5_000),
             {:ok, text} <- :ssl.recv(socket, size, 5_000),
             {:ok, address} <- :inet.parse_strict_address(to_charlist(text)),
             :ok <- :ssl.send(socket, <<1>>) do
          {:ok, address}
        else
          _ -> :error
        end

      _ ->
        if asked, do: :lost, else: :error
    end
  end

  ## A connection that belongs to a browser

  # From here on it is the plain socket, whose messages the web server recognizes.
  # The process that serves it calls this and remembers the speed.
  @impl true
  def handshake({:link, socket, _, rate}) do
    Process.put({__MODULE__, :rate}, rate)
    {:ok, socket}
  end

  @impl true
  def handshake(link, _), do: handshake(link)
  @impl true
  def upgrade(_, _), do: {:error, :unsupported_upgrade}
  @impl true
  def controlling_process({:link, socket, _, _}, pid), do: SSL.controlling_process(socket, pid)
  def controlling_process(socket, pid), do: SSL.controlling_process(socket, pid)

  # Edits come as messages and are not counted here.
  @impl true
  def recv(socket, length, timeout) do
    with {:ok, data} <- SSL.recv(socket, length, timeout) do
      pace(:in, byte_size(data))
      {:ok, data}
    end
  end

  # A long answer goes in pieces. Otherwise all of it would lie here encrypted once more for
  # every slow reader, although the answer itself is the same for all.
  @impl true
  def send(socket, data) do
    if IO.iodata_length(data) <= @piece,
      do: piece(socket, data),
      else: data |> :erlang.iolist_to_iovec() |> pieces(socket)
  end

  defp pieces([], _), do: :ok

  defp pieces([<<one::binary-size(@piece), rest::binary>> | more], socket) when rest != "",
    do: with(:ok <- piece(socket, one), do: pieces([rest | more], socket))

  defp pieces([one | more], socket),
    do: with(:ok <- piece(socket, one), do: pieces(more, socket))

  defp piece(socket, data) do
    pace(:out, IO.iodata_length(data))
    SSL.send(socket, data)
  end

  @impl true
  def sendfile(socket, name, offset, length) do
    with {:ok, file} <- :file.open(name, [:read, :raw, :binary]) do
      try do
        blocks(socket, file, offset, length, 0)
      after
        :file.close(file)
      end
    end
  end

  defp blocks(_, _, _, length, length), do: {:ok, length}

  defp blocks(socket, file, offset, length, sent) do
    with {:ok, data} <- :file.pread(file, offset + sent, min(length - sent, @piece)),
         :ok <- __MODULE__.send(socket, data) do
      blocks(socket, file, offset, length, sent + byte_size(data))
    else
      :eof -> {:error, :eof}
      error -> error
    end
  end

  # Keeps one direction of one stream to `rate` bytes a second. A second's worth may
  # pass at once, so pages and edits never wait. The process of a stream is its own.
  defp pace(way, size) do
    if rate = Process.get({__MODULE__, :rate}) do
      now = System.monotonic_time(:millisecond)
      {last, left} = Process.get({__MODULE__, way}, {now, rate})
      left = min(rate, left + div((now - last) * rate, 1000)) - size
      Process.put({__MODULE__, way}, {now, left})
      if left < 0, do: Process.sleep(div(-left * 1000, rate))
    end

    :ok
  end

  # What the server in the internet says about the browser. Good for the journal only.
  # The web server asks once, before the handshake.
  @impl true
  def peername({:link, _, address, _}), do: {:ok, {address, 0}}
  def peername(socket), do: SSL.peername(socket)

  @impl true
  def close({:listener, _}), do: :ok
  def close({:link, socket, _, _}), do: SSL.close(socket)
  def close(socket), do: SSL.close(socket)
  @impl true
  def sockname({:listener, _}), do: {:ok, {{127, 0, 0, 1}, 0}}
  def sockname(socket), do: SSL.sockname(socket)

  @impl true
  defdelegate getopts(socket, options), to: SSL
  @impl true
  defdelegate setopts(socket, options), to: SSL
  @impl true
  defdelegate shutdown(socket, way), to: SSL
  @impl true
  defdelegate peercert(socket), to: SSL
  @impl true
  defdelegate secure?, to: SSL
  @impl true
  defdelegate getstat(socket), to: SSL
  @impl true
  def negotiated_protocol(_), do: {:error, :protocol_not_negotiated}
  @impl true
  defdelegate connection_information(socket), to: SSL
end
