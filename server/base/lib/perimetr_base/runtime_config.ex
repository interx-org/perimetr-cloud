defmodule PerimetrBase.RuntimeConfig do
  @moduledoc false
  @default_port 47631
  @hosts ["127.0.0.1", "localhost"]
  @dns_name ~r/\Ap-[0-9a-f]{24}(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\.[a-z]{2,63}\z/
  @identity_sql "SELECT system_identifier::text FROM pg_catalog.pg_control_system()"

  defstruct [:port, :system_id, :revision, :lan, drive: false]

  def load!(get \\ &System.get_env/1) do
    port = http_port!(get.("BASE_HTTP_PORT"))

    drive =
      case get.("BASE_DRIVE_QA") do
        "1" -> true
        value when value in [nil, "0"] -> false
        _ -> raise ArgumentError, "invalid BASE_DRIVE_QA"
      end

    runtime =
      case get.("BASE_MANAGED_QA") do
        flag when flag in [nil, "0"] ->
          %__MODULE__{port: port, drive: drive}

        "1" ->
          if port == @default_port, do: raise(ArgumentError, "dedicated BASE_HTTP_PORT required")

          %__MODULE__{
            port: port,
            drive: drive,
            system_id: required!(get, "BASE_PG_SYSTEM_ID", ~r/\A[1-9][0-9]{0,19}\z/),
            revision: required!(get, "BASE_BUILD_SHA", ~r/\A[0-9a-f]{40}\z/)
          }

        _ ->
          raise ArgumentError, "invalid BASE_MANAGED_QA"
      end

    network!(runtime, get)
  end

  defp required!(get, key, format) do
    value = get.(key)

    unless is_binary(value) and Regex.match?(format, value),
      do: raise(ArgumentError, "invalid #{key}")

    value
  end

  defp http_port!(nil), do: @default_port

  defp http_port!(value) do
    with true <- is_binary(value) and Regex.match?(~r/\A[1-9][0-9]{3,4}\z/, value),
         port when port in 1024..65535 and port != 5432 <- String.to_integer(value) do
      port
    else
      _ -> raise ArgumentError, "invalid BASE_HTTP_PORT"
    end
  end

  defp network!(config, get) do
    case Enum.map(~w(CLOUD_LAN CLOUD_CLIENTS CLOUD_CERT CLOUD_KEY CLOUD_DNS_NAME), get) do
      [nil, nil, nil, nil, nil] ->
        config

      [address, clients, cert, key, dns]
      when is_binary(address) and is_binary(clients) and is_binary(cert) and cert != "" and
             is_binary(key) and key != "" and config.drive and not is_nil(config.system_id) ->
        ip = private!(address)
        clients = clients |> String.split(",") |> Enum.map(&range!/1)

        unless is_nil(dns) or
                 (is_binary(dns) and byte_size(dns) <= 200 and Regex.match?(@dns_name, dns)),
               do: raise(ArgumentError, "invalid CLOUD_DNS_NAME")

        lan = %{
          ip: ip,
          host: dns || address,
          named: not is_nil(dns),
          clients: clients,
          cert: cert,
          key: key
        }

        %{config | lan: lan}

      _ ->
        raise ArgumentError, "incomplete private network configuration"
    end
  end

  def private!(host) do
    with {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(host)),
         true <- to_string(:inet.ntoa(ip)) == host,
         true <- private_ip?(ip) do
      ip
    else
      _ -> raise ArgumentError, "expected a private IPv4 address"
    end
  end

  defp private_ip?({10, _, _, _}), do: true
  defp private_ip?({172, b, _, _}) when b in 16..31, do: true
  defp private_ip?({192, 168, _, _}), do: true
  defp private_ip?(_), do: false
  defp number({a, b, c, d}), do: :binary.decode_unsigned(<<a, b, c, d>>)

  defp range!(entry) do
    with [host, len] <- String.split(entry, "/"),
         {bits, ""} when bits in 8..32 <- Integer.parse(len),
         lo = number(private!(host)),
         size = Bitwise.bsl(1, 32 - bits),
         true <- rem(lo, size) == 0,
         hi = lo + size - 1,
         <<a, b, c, d>> = <<hi::32>>,
         true <- private_ip?({a, b, c, d}) do
      lo..hi
    else
      _ -> raise ArgumentError, "invalid private client network"
    end
  end

  def client?(%{lan: nil}, {127, 0, 0, 1}, :http), do: true

  def client?(%{lan: %{clients: clients, ip: server, named: named}}, ip, :https) do
    private_ip?(ip) and ((not named and server == ip) or Enum.any?(clients, &(number(ip) in &1)))
  end

  def client?(_, _, _), do: false
  def origin(%{lan: nil, port: p}), do: "http://127.0.0.1:#{p}"
  def origin(%{lan: %{host: host}, port: p}), do: "https://#{host}:#{p}"

  def endpoint(%__MODULE__{lan: %{ip: ip, host: host, cert: cert, key: key}, port: p} = config) do
    [
      adapter: PerimetrBase.LanAdapter,
      http: false,
      https: [
        ip: ip,
        port: p,
        certfile: cert,
        keyfile: key,
        # TLS 1.2 with forward secrecy too, which `:strong` leaves without a cipher.
        cipher_suite: :compatible,
        # Require a single explicit Host header, not HTTP/2 :authority.
        http_2_options: [enabled: false],
        http_options: [log_protocol_errors: false],
        thousand_island_options: [transport_options: [versions: [:"tlsv1.3", :"tlsv1.2"]]]
      ],
      url: [scheme: "https", host: host, port: p],
      check_origin: [origin(config)],
      qa_runtime: config
    ]
  end

  def endpoint(%__MODULE__{port: port} = runtime) do
    [
      http: [ip: {127, 0, 0, 1}, port: port],
      url: [scheme: "http", host: "127.0.0.1", port: port],
      check_origin: Enum.map(@hosts, &"http://#{&1}:#{port}"),
      qa_runtime: runtime
    ]
  end

  def valid_host?(%__MODULE__{lan: %{host: host}, port: p}, host, p, headers),
    do: headers == ["#{host}:#{p}"]

  def valid_host?(%__MODULE__{lan: lan}, _, _, _) when not is_nil(lan), do: false

  def valid_host?(%__MODULE__{port: port}, host, port, headers) when is_binary(host) do
    host = String.downcase(host, :ascii)

    host in @hosts and
      case headers do
        [] -> true
        [value] -> String.downcase(value, :ascii) in [host, "#{host}:#{port}"]
        _ -> false
      end
  end

  def valid_host?(_, _, _, _), do: false

  # DBConnection runs this on the physical connection before admitting it
  # to the pool, including after reconnects. A normal return admits it.
  def connection_options(%__MODULE__{system_id: nil}, _query), do: []

  def connection_options(runtime, query) do
    # DBConnection.run checks the socket back in on ordinary exceptions.
    # End only the monitored after_connect worker without a checkin on failure.
    [
      after_connect: fn conn ->
        try do
          verify_cluster!(runtime, &query.(conn, &1, &2))
        catch
          _, _ -> Process.exit(self(), :kill)
        end
      end
    ]
  end

  def verify_cluster!(%__MODULE__{system_id: nil}, _query), do: :ok

  def verify_cluster!(%__MODULE__{system_id: expected}, query) do
    case query.(@identity_sql, []) do
      {:ok, %{rows: [[^expected]]}} -> :ok
      _ -> raise "QA PostgreSQL identity check failed"
    end
  end
end
