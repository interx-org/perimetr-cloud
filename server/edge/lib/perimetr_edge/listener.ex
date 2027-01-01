defmodule PerimetrEdge.Listener do
  @moduledoc """
  Port 443 for browsers and for Perimetr, which are told apart by the name they ask
  for, and port 80 for the certificate and the way to HTTPS.
  """
  use GenServer
  alias PerimetrEdge.{Browser, Connections, Journal, Links}

  @link "link.perimetr.internal"
  @protocol "perimetr-link/1"
  @acceptors 8
  @handshake 10_000
  # Connections of one address. A whole office may stand behind it, but fewer than five
  # addresses must not take all places, see `PerimetrEdge`.
  @address 120

  def start_link({kind, _} = arg), do: GenServer.start_link(__MODULE__, arg, name: name(kind))
  def port(kind), do: GenServer.call(name(kind), :port)
  defp name(kind), do: Module.concat(__MODULE__, kind)

  @impl true
  def init({kind, config}) do
    {:ok, listener} = listen(kind, config)
    for _ <- 1..@acceptors, do: spawn_link(fn -> accept(kind, listener, config) end)
    {:ok, {kind, listener}}
  end

  @impl true
  def handle_call(:port, _, {:https, listener} = s) do
    {:ok, {_, port}} = :ssl.sockname(listener)
    {:reply, port, s}
  end

  def handle_call(:port, _, {:plain, listener} = s) do
    {:ok, port} = :inet.port(listener)
    {:reply, port, s}
  end

  defp tcp(config) do
    [
      :binary,
      ip: config.ip,
      active: false,
      reuseaddr: true,
      nodelay: true,
      keepalive: true,
      backlog: 512,
      send_timeout: 60_000,
      send_timeout_close: true
    ]
  end

  defp listen(:plain, config), do: :gen_tcp.listen(config.plain_port, tcp(config))

  defp listen(:https, config) do
    # Without a known name there is no certificate and so no connection.
    names = %{
      to_charlist(config.site) => web(config),
      to_charlist(config.docs) => web(config),
      to_charlist(@link) => link(config)
    }

    tls = [
      versions: [:"tlsv1.3", :"tlsv1.2"],
      sni_fun: &Map.get(names, &1, :undefined),
      log_level: :none
    ]

    :ssl.listen(config.port, tcp(config) ++ tls)
  end

  # The files are read again after a while, so a renewed certificate needs no restart.
  defp web(config), do: [certfile: config.cert, keyfile: config.key]

  defp link(config) do
    [
      certfile: config.link_cert,
      keyfile: config.link_key,
      versions: [:"tlsv1.3"],
      alpn_preferred_protocols: [@protocol],
      verify: :verify_peer,
      fail_if_no_peer_cert: true,
      cacertfile: config.perimetr,
      verify_fun: {&same/3, der!(config.perimetr)}
    ]
  end

  # Exactly the certificate that was exchanged, whoever signed it.
  defp same(cert, event, der) do
    known = :public_key.pkix_encode(:OTPCertificate, cert, :otp) == der

    case event do
      {:extension, _} -> {:unknown, der}
      {:bad_cert, :cert_expired} -> {:fail, :cert_expired}
      _ -> if known, do: {:valid, der}, else: {:fail, :unknown_ca}
    end
  end

  defp der!(path) do
    [{:Certificate, der, _}] = path |> File.read!() |> :public_key.pem_decode()
    der
  end

  defp accept(kind, listener, config) do
    accepted =
      if kind == :https, do: :ssl.transport_accept(listener), else: :gen_tcp.accept(listener)

    case accepted do
      {:ok, socket} ->
        start(kind, socket, config)
        accept(kind, listener, config)

      {:error, :closed} ->
        :ok

      # Too many open files, or a browser that left at once.
      {:error, _} ->
        Process.sleep(100)
        accept(kind, listener, config)
    end
  end

  defp start(kind, socket, config) do
    module = if kind == :https, do: :ssl, else: :gen_tcp

    case Task.Supervisor.start_child(Connections, fn ->
           receive(do: (:yours -> guarded(kind, socket, config)), after: (5_000 -> :ok))
         end) do
      {:ok, pid} ->
        module.controlling_process(socket, pid)
        send(pid, :yours)

      _ ->
        module.close(socket)
    end
  end

  defp guarded(kind, socket, config) do
    serve(kind, socket, config)
  catch
    _, _ -> Journal.note("A connection failed")
  end

  defp serve(:https, raw, config) do
    with {:ok, {address, _}} <- :ssl.peername(raw),
         true <- below_limit?(address),
         {:ok, socket} <- :ssl.handshake(raw, @handshake),
         {:ok, sni_hostname: name} <- :ssl.connection_information(socket, [:sni_hostname]) do
      if to_string(name) == @link,
        do: hold(socket, config),
        else: Browser.serve(socket, address, config.patience)
    else
      _ -> :ssl.close(raw)
    end
  end

  defp serve(:plain, socket, config) do
    with {:ok, request} <- request(socket, "") do
      :gen_tcp.send(socket, plain(request, config))
    end

    :gen_tcp.close(socket)
  end

  defp hold(socket, config) do
    # The check during the handshake, once more on its result.
    if :ssl.peercert(socket) == {:ok, der!(config.perimetr)} and
         :ssl.negotiated_protocol(socket) == {:ok, @protocol},
       do: Links.hold(socket),
       else: :ssl.close(socket)
  end

  defp below_limit?(address) do
    {:ok, _} = Registry.register(PerimetrEdge.Addresses, address, nil)
    length(Registry.lookup(PerimetrEdge.Addresses, address)) <= @address
  end

  ## Port 80

  defp request(socket, text) when byte_size(text) < 8_192 do
    if String.contains?(text, "\r\n\r\n") do
      {:ok, text}
    else
      with {:ok, more} <- :gen_tcp.recv(socket, 0, 5_000), do: request(socket, text <> more)
    end
  end

  defp request(_, _), do: :error

  defp plain(request, config) do
    host = Regex.run(~r/\r\nhost: *([a-z0-9.-]+)(?::80)?\r\n/i, request, capture: :all_but_first)

    with [path] <-
           Regex.run(~r/\AGET (\/[!-~]*) HTTP\/1\.[01]\r\n/, request, capture: :all_but_first),
         [host] when host in [config.site, config.docs] <- host do
      case Regex.run(~r/\A\/\.well-known\/acme-challenge\/([A-Za-z0-9_-]{1,128})\z/, path) do
        [_, token] -> challenge(config.challenges, token)
        _ -> answer("301 Moved Permanently", "", "location: https://#{host}#{path}\r\n")
      end
    else
      _ -> answer("404 Not Found", "")
    end
  end

  defp challenge(dir, token) do
    with true <- is_binary(dir),
         {:ok, text} <- File.read(Path.join([dir, ".well-known/acme-challenge", token])) do
      answer("200 OK", text)
    else
      _ -> answer("404 Not Found", "")
    end
  end

  defp answer(status, body, more \\ "") do
    "HTTP/1.1 #{status}\r\ncontent-type: text/plain\r\ncontent-length: #{byte_size(body)}\r\n" <>
      more <> "connection: close\r\n\r\n" <> body
  end
end
