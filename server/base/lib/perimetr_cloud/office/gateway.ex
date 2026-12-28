defmodule PerimetrCloud.Office.Gateway do
  @moduledoc """
  The address of the editor for browsers: site port + 1, HTTPS.

  A page of the Drive opens a document here with a grant and gets a session. The
  session reaches only its own document in the engine, and its rights are asked
  again for every request.
  """
  @behaviour Plug
  import Plug.Conn
  alias PerimetrCloud.Office.{Assets, Engine, Http, Page, Relay, Rooms}
  require Logger

  @cookie "__Host-PerimetrDocs"
  @largest 2 * 1_048_576
  @passed ~w(range content-type accept user-agent origin accept-language)
  @unavailable "Сеанс редактора недоступен. Откройте документ заново из Диска."
  @stopped "Редактор остановлен. Перезапустите «Периметр Облако» на сервере."

  @doc "Options: `:host`, `:port`, `:home` (the origin of the site) and `:clients`."
  @impl true
  def init(opts) do
    authority = "#{opts.host}:#{opts.port}"
    Map.merge(opts, %{authority: authority, origin: "https://" <> authority})
  end

  @impl true
  def call(conn, opts) do
    conn = merge_resp_headers(conn, common())

    with true <- client?(conn.remote_ip, opts.clients),
         true <- proper?(conn, opts),
         {:ok, body, conn} <- body(conn) do
      route(conn.method, conn.request_path, conn, body, opts)
    else
      {:more, _, conn} -> refuse(conn)
      _ -> refuse(conn)
    end
  rescue
    # The browser left. Only the web server cares.
    error in Bandit.TransportError -> reraise error, __STACKTRACE__
  catch
    kind, error ->
      name = if is_exception(error), do: inspect(error.__struct__), else: "exit"
      Logger.error("Docs: request failed: #{kind} #{name}")
      if conn.state == :unset, do: refuse(conn), else: exit(:shutdown)
  end

  defp common do
    [
      {"cache-control", "private, no-store"},
      {"referrer-policy", "same-origin"},
      {"x-content-type-options", "nosniff"}
    ]
  end

  @doc "Networks as `{first, last}` numbers."
  def networks(text) do
    for part <- String.split(text, ",") do
      [address, length] = part |> String.trim() |> String.split("/")
      {:ok, ip} = :inet.parse_ipv4strict_address(to_charlist(address))
      size = Integer.pow(2, 32 - String.to_integer(length))
      first = div(number(ip), size) * size
      {first, first + size - 1}
    end
  end

  def client?({_, _, _, _} = ip, networks),
    do: Enum.any?(networks, fn {first, last} -> number(ip) in first..last end)

  def client?(_, _), do: false
  defp number({a, b, c, d}), do: :binary.decode_unsigned(<<a, b, c, d>>)

  defp proper?(conn, opts) do
    conn.method in ["GET", "POST"] and get_req_header(conn, "host") == [opts.authority] and
      get_req_header(conn, "transfer-encoding") == [] and
      length(get_req_header(conn, "origin")) <= 1 and
      String.starts_with?(conn.request_path, "/") and
      not String.starts_with?(conn.request_path, "//") and byte_size(path(conn)) < 8192
  end

  defp body(conn) do
    case get_req_header(conn, "content-length") do
      [] ->
        {:ok, "", conn}

      [size] ->
        with true <- size =~ ~r/\A[0-9]{1,8}\z/ and String.to_integer(size) <= @largest,
             do: read_body(conn, length: @largest, read_timeout: 18_000)

      _ ->
        false
    end
  end

  ## Without a session

  defp route("POST", "/start", conn, body, opts) do
    with true <- get_req_header(conn, "origin") == [opts.home],
         true <- conn.query_string == "",
         [_, cap] <- Regex.run(~r/\Acap=([a-zA-Z0-9_-]{20,128})\z/, body),
         {:ok, sid, config} <- Rooms.start(cap) do
      {page, policy} = Page.render(config, opts.home)

      conn
      |> put_resp_header("content-security-policy", policy)
      |> cookie(sid)
      |> put_resp_content_type("text/html")
      |> send_resp(200, page)
    else
      {:error, reason} -> refuse(conn, reason)
      _ -> refuse(conn)
    end
  end

  defp route("GET", "/office-assets", conn, "", opts) do
    if own?(conn, opts) and plain?(conn) do
      paths = with {:ok, engine} <- Engine.current(), do: Assets.warm_paths(engine)
      body = Jason.encode!(if is_list(paths), do: paths, else: [])
      conn |> put_resp_content_type("application/json") |> send_resp(200, body)
    else
      refuse(conn)
    end
  end

  # What the page asks about its own document. No other site can.
  defp route("GET", "/session-state", conn, _, _),
    do: session(conn, same_site?(conn), &Rooms.notice/1)

  defp route("POST", "/session-save", conn, "", opts),
    do: session(conn, same_site?(conn) and posted?(conn, opts), &Rooms.save_now/1)

  defp route("POST", "/session-close", conn, "", opts) do
    session(conn, same_site?(conn) and posted?(conn, opts), fn sid ->
      Rooms.farewell(sid)
      "ok"
    end)
  end

  # The answer takes as long as the conversion. The page goes on with the new file.
  defp route("POST", "/session-convert", conn, body, opts) when body in ["", "macros"] do
    with true <- same_site?(conn) and posted?(conn, opts),
         sid when is_binary(sid) <- sid(conn),
         answer when answer != :error <- Rooms.convert(sid, body == "macros") do
      {conn, answer} =
        case answer do
          {:ok, sid, config} -> {cookie(conn, sid), %{config: config}}
          {:error, answer} -> {conn, answer}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(answer))
    else
      _ -> refuse(conn)
    end
  end

  defp route(method, request_path, conn, body, opts) do
    engine =
      case Engine.current() do
        {:ok, engine} -> engine
        _ -> nil
      end

    cond do
      engine == nil ->
        refuse(conn)

      # The editor always tries to register this worker. It is never allowed.
      String.ends_with?(request_path, "/document_editor_service_worker.js") ->
        refuse(conn)

      Assets.spell_worker?(request_path) and
          get_req_header(conn, "sec-fetch-dest") == ["sharedworker"] ->
        refuse(conn)

      method == "GET" and body == "" and own?(conn, opts) and plain?(conn) and
          Assets.pinned?(engine, path(conn)) ->
        static(conn, engine, fn -> with_session(conn, engine, body, opts) end)

      true ->
        with_session(conn, engine, body, opts)
    end
  end

  defp cookie(conn, sid) do
    text = "#{@cookie}=#{sid}; Secure; HttpOnly; SameSite=Strict; Path=/"
    put_resp_header(conn, "set-cookie", text)
  end

  defp session(conn, true, answer) do
    case sid(conn) do
      nil -> refuse(conn)
      sid -> conn |> put_resp_content_type("text/plain") |> send_resp(200, answer.(sid))
    end
  end

  defp session(conn, _, _), do: refuse(conn)

  ## With a session

  defp with_session(conn, engine, body, opts) do
    with sid when is_binary(sid) <- sid(conn),
         {:ok, key} <- Rooms.auth(sid),
         true <- allowed?(path(conn), key) and own?(conn, opts) do
      own = String.contains?(conn.request_path, "/doc/#{key}/")

      cond do
        upgrade?(conn) and own and conn.method == "GET" and posted?(conn, opts) ->
          socket(conn, engine, sid, key, opts)

        upgrade?(conn) or (conn.method == "POST" and not own) ->
          refuse(conn)

        conn.method == "GET" and body == "" and plain?(conn) and
            Assets.fixed?(engine, path(conn)) ->
          static(conn, engine, fn -> forward(conn, engine, body, opts) end)

        own ->
          # A browser without WebSocket sends its edits this way.
          Rooms.polled(key)

          if conn.method == "POST" and String.contains?(body, ~s("type":"saveChanges")) and
               not Rooms.changed(sid),
             do: refuse(conn),
             else: forward(conn, engine, body, opts)

        true ->
          forward(conn, engine, body, opts)
      end
    else
      _ -> refuse(conn)
    end
  end

  defp static(conn, engine, otherwise) do
    gzip =
      conn
      |> get_req_header("accept-encoding")
      |> Enum.join(",")
      |> String.split(",")
      |> Enum.any?(&(String.downcase(String.trim(&1)) == "gzip"))

    case Assets.read(engine, path(conn), gzip) do
      {:ok, body, type, headers, cache} ->
        conn =
          if cache,
            do: put_resp_header(conn, "cache-control", "private, max-age=3600"),
            else: conn

        conn
        |> merge_resp_headers(headers)
        |> put_resp_content_type(type, nil)
        |> send_resp(200, body)

      :error ->
        otherwise.()
    end
  end

  defp socket(conn, engine, sid, key, opts) do
    headers = [{"origin", opts.origin} | behind(opts)]
    path = Assets.bare(engine, path(conn))
    Relay.upgrade(conn, %{engine: engine, sid: sid, key: key, path: path, headers: headers})
  end

  defp forward(conn, engine, body, opts) do
    headers = for {name, value} <- conn.req_headers, name in @passed, do: {name, value}

    with {:ok, status, headers, data} <-
           Http.request(
             engine.socket,
             conn.method,
             Assets.bare(engine, path(conn)),
             headers ++ behind(opts),
             body
           ),
         {:ok, conn} <- location(conn, Http.header(headers, "location"), opts) do
      type = List.first(Http.header(headers, "content-type")) || "application/octet-stream"

      kept =
        for {name, value} <- headers,
            name in ~w(content-range accept-ranges content-encoding),
            do: {name, value}

      conn
      |> merge_resp_headers(kept)
      |> put_resp_content_type(type, nil)
      |> send_resp(status, data)
    else
      _ -> refuse(conn)
    end
  end

  # What the engine takes for its public address.
  defp behind(opts) do
    [
      {"host", opts.authority},
      {"x-forwarded-host", opts.authority},
      {"x-forwarded-proto", "https"}
    ]
  end

  # The engine may lead only to itself.
  defp location(conn, [], _), do: {:ok, conn}

  defp location(conn, [to], opts) do
    if String.starts_with?(to, opts.origin <> "/") or
         (String.starts_with?(to, "/") and not String.starts_with?(to, ["//", "/\\"])),
       do: {:ok, put_resp_header(conn, "location", to)},
       else: :error
  end

  defp location(_, _, _), do: :error

  ## Checks

  @doc "Which paths of the engine a session of this document may reach."
  def allowed?(path, key) do
    path = path |> Assets.without_query() |> URI.decode()
    below = Regex.replace(~r"\A/[0-9]+\.[0-9]+\.[0-9]+[-.][A-Za-z0-9_]+/", path, "/")

    String.valid?(below) and
      not String.contains?(below, ["..", "%", "\\", "//", <<0>>, "\n", "\r"]) and
      (below == "/meta/formats" or
         String.starts_with?(below, [
           "/web-apps/",
           "/sdkjs/",
           "/sdkjs-plugins/",
           "/fonts/",
           "/dictionaries/",
           "/doc/#{key}/",
           "/cache/files/data/#{key}/"
         ]))
  rescue
    ArgumentError -> false
  end

  # Without the Origin header it is no request of another site's script.
  defp own?(conn, opts), do: get_req_header(conn, "origin") in [[], [opts.origin]]
  defp posted?(conn, opts), do: get_req_header(conn, "origin") == [opts.origin]
  defp same_site?(conn), do: get_req_header(conn, "sec-fetch-site") == ["same-origin"]

  defp plain?(conn),
    do: Enum.all?(~w(range upgrade authorization), &(get_req_header(conn, &1) == []))

  defp upgrade?(conn),
    do: conn |> get_req_header("upgrade") |> Enum.any?(&(String.downcase(&1) == "websocket"))

  defp sid(conn) do
    sid = fetch_cookies(conn).req_cookies[@cookie]
    if is_binary(sid) and sid =~ ~r/\A[A-Za-z0-9_-]{16,128}\z/, do: sid
  end

  defp path(%{query_string: ""} = conn), do: conn.request_path
  defp path(conn), do: conn.request_path <> "?" <> conn.query_string

  defp refuse(conn, reason \\ :unavailable) do
    text =
      case reason do
        {:occupied, text} -> text
        :stopped -> @stopped
        _ -> @unavailable
      end

    conn
    |> delete_resp_header("content-security-policy")
    |> put_resp_header("connection", "close")
    |> put_resp_content_type("text/plain")
    |> send_resp(403, text)
  end
end
