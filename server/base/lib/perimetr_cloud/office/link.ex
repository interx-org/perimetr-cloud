defmodule PerimetrCloud.Office.Link do
  @moduledoc """
  Connections between us and the engine, in both directions.

  An address is the path of a unix socket in a folder of this user, or, on
  Windows, `{port, secret}`. Every user of the computer can reach a loopback
  port, so there each connection starts with the secret and is closed without it.

  As a transport of the server it takes the option `:secret`, a function, so that
  no report about a process shows the secret itself.
  """
  @behaviour ThousandIsland.Transport
  alias ThousandIsland.Transports.TCP

  @doc "A connection of Mint to this address, with the options of `Mint.HTTP.connect/4`."
  def connect({port, secret}, options) do
    more = options[:transport_opts] || []
    timeout = more[:timeout] || 30_000

    tcp = [
      :binary,
      packet: :raw,
      active: false,
      nodelay: true,
      send_timeout: more[:send_timeout] || 30_000,
      send_timeout_close: true
    ]

    with {:ok, socket} <- :gen_tcp.connect({127, 0, 0, 1}, port, tcp, timeout) do
      case :gen_tcp.send(socket, secret) do
        :ok ->
          Mint.HTTP1.initiate(:http, socket, "localhost", 80, Keyword.take(options, [:mode]))

        error ->
          :gen_tcp.close(socket)
          error
      end
    end
  end

  def connect(path, options),
    do: Mint.HTTP.connect(:http, {:local, path}, 0, [hostname: "localhost"] ++ options)

  ## The server. A connection is `{:new, socket, secret}` until its secret was read.

  @impl true
  def listen(port, options) do
    {secret, options} = Keyword.pop!(options, :secret)
    # On Windows another program could otherwise listen on the same port.
    own = if match?({:win32, _}, :os.type()), do: [exclusiveaddruse: true], else: []

    with {:ok, listener} <- TCP.listen(port, options ++ [reuseaddr: false] ++ own),
         do: {:ok, {:listener, listener, secret}}
  end

  @impl true
  def accept({:listener, listener, secret}) do
    with {:ok, socket} <- TCP.accept(listener), do: {:ok, {:new, socket, secret}}
  end

  @impl true
  def handshake(new), do: handshake(new, 5_000)

  @impl true
  def handshake({:new, socket, secret}, timeout) do
    secret = secret.()

    with {:ok, said} <- :gen_tcp.recv(socket, byte_size(secret), timeout) do
      if :crypto.hash_equals(said, secret), do: {:ok, socket}, else: {:error, :closed}
    end
  end

  @impl true
  def upgrade(_, _), do: {:error, :unsupported_upgrade}
  @impl true
  def controlling_process(socket, pid), do: TCP.controlling_process(raw(socket), pid)
  @impl true
  def recv(socket, length, timeout), do: TCP.recv(raw(socket), length, timeout)
  @impl true
  def send(socket, data), do: TCP.send(raw(socket), data)
  @impl true
  def sendfile(socket, name, offset, length), do: TCP.sendfile(raw(socket), name, offset, length)
  @impl true
  def getopts(socket, options), do: TCP.getopts(raw(socket), options)
  @impl true
  def setopts(socket, options), do: TCP.setopts(raw(socket), options)
  @impl true
  def shutdown(socket, way), do: TCP.shutdown(raw(socket), way)
  @impl true
  def close(socket), do: TCP.close(raw(socket))
  @impl true
  def sockname(socket), do: TCP.sockname(raw(socket))
  @impl true
  def peername(socket), do: TCP.peername(raw(socket))
  @impl true
  def peercert(_), do: {:error, :not_secure}
  @impl true
  def secure?, do: false
  @impl true
  def getstat(socket), do: TCP.getstat(raw(socket))
  @impl true
  def negotiated_protocol(_), do: {:error, :protocol_not_negotiated}
  @impl true
  def connection_information(_), do: {:error, :not_secure}

  defp raw({kind, socket, _}) when kind in [:new, :listener], do: socket
  defp raw(socket), do: socket
end
