defmodule PerimetrCloud.Office.Gateway do
  @moduledoc """
  The address of the editor for browsers: site port + 1, HTTPS.

  A page of the Drive opens a document here with a grant and gets a session. The
  session reaches only its own document in the engine, and its rights are asked
  again for every request.
  """
  @behaviour Plug
  import Plug.Conn
  alias PerimetrBase.{I18n, Locale}
  alias PerimetrCloud.External.Places
  alias PerimetrCloud.Files
  alias PerimetrCloud.Office.{Assets, Engine, Http, Keeper, Line, Page, Relay, Rooms}
  require Logger

  # Every page has a cookie of its own, with its name behind this. With one for all the next
  # document would take the connection of the one before away.
  @cookie "__Host-PerimetrDocs-"
  # A request inside. Outside it is `Places.message/0`.
  @largest 2 * 1_048_576
  # A longer request from outside needs a place, and waits so many ms for one.
  @short 65_536
  @patience 15_000
  # The form with the grant.
  @form 256
  # Answers up to here go out in one piece, and a longer one asks for the right again every
  # so many bytes.
  @piece 65_536
  @again 1_048_576
  # The longest file of the editor that lies in memory for somebody outside, and up to which
  # length there are more places for them, see `Places`. Each waits so many ms for its place.
  @heavy 4 * 1_048_576
  @middle 524_288
  @queue 60_000
  @passed ~w(range content-type accept user-agent origin accept-language)
  @unavailable "Сеанс редактора недоступен. Откройте документ заново из Диска."
  @stopped "Редактор остановлен. Перезапустите «Периметр Облако» на сервере."

  @doc """
  Options: `:host`, `:port`, `:home` (the origin of the site) and `:clients`.

  For `external/2` there is `:authority` instead of the host, port and clients, and
  `:back`, the page that the document was opened from.
  """
  @impl true
  def init(opts) do
    authority = opts[:authority] || "#{opts.host}:#{opts.port}"
    back = opts[:back] || opts.home <> "/drive"
    Map.merge(opts, %{authority: authority, origin: "https://" <> authority, back: back})
  end

  @impl true
  def call(conn, opts), do: answer(conn, opts, &client?(&1.remote_ip, opts.clients))

  @doc """
  The same for a browser outside, see `PerimetrCloud.External`. The link was checked
  when it was made, and the address of the browser is only what its other end says.

  Here everything but the start needs a session, and nothing is read before it is known.
  """
  def external(conn, %{authority: _} = opts) do
    conn = put_private(conn, :perimetr_outside, true)
    answer(conn, Map.put(opts, :outside, true), &admitted?/1)
  after
    Places.leave(:body)
  end

  defp admitted?(conn) do
    size = with [size] <- get_req_header(conn, "content-length"), do: String.to_integer(size)
    person = outsider(conn)

    cond do
      conn.method == "POST" and conn.request_path == "/start" -> size != [] and size <= @form
      # A page whose session has ended may ask, and learns just that.
      person == nil -> size == [] and asks?(conn)
      size in [[], 0] -> true
      size > Places.message() or not entitled?(conn) -> false
      size > @short -> Places.take(:body, person, @patience) == :ok
      true -> true
    end
  end

  defp entitled?(conn), do: Enum.any?(sids(conn), &match?({:ok, _}, Rooms.auth(&1)))
  defp asks?(conn), do: conn.method == "GET" and conn.request_path == "/session-state"

  defp answer(conn, opts, admitted) do
    conn = merge_resp_headers(conn, common())

    with true <- proper?(conn, opts),
         true <- admitted.(conn),
         {:ok, body, conn} <- body(conn, if(opts[:outside], do: Places.message(), else: @largest)) do
      route(conn.method, conn.request_path, conn, body, opts)
    else
      {:more, _, conn} -> refuse(conn)
      _ -> refuse(conn)
    end
  rescue
    # The browser left. Only the web server cares.
    error in Bandit.TransportError -> reraise error, __STACKTRACE__
  catch
    # An answer that cannot go on. The browser learns that it is not whole.
    :throw, :cut ->
      exit(:shutdown)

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
      Enum.all?(get_req_header(conn, "content-length"), &(&1 =~ ~r/\A[0-9]{1,8}\z/)) and
      length(get_req_header(conn, "content-length")) <= 1 and
      length(get_req_header(conn, "origin")) <= 1 and
      String.starts_with?(conn.request_path, "/") and
      not String.starts_with?(conn.request_path, "//") and byte_size(path(conn)) < 8192
  end

  defp body(conn, largest) do
    case get_req_header(conn, "content-length") do
      [] ->
        {:ok, "", conn}

      [size] ->
        with true <- String.to_integer(size) <= largest,
             do: read_body(conn, length: largest, read_timeout: 18_000)
    end
  end

  ## Without a session

  defp route("POST", "/start", conn, body, opts) do
    with true <- get_req_header(conn, "origin") == [opts.home],
         true <- conn.query_string == "",
         [_, cap] <- Regex.run(~r/\Acap=([a-zA-Z0-9_-]{20,128})\z/, body),
         {:ok, sid, config} <- Rooms.start(cap, opts[:outside] == true) do
      name = Files.random(8)
      {page, policy} = Page.render(config, name, opts.back, opts[:outside] == true)

      conn
      |> put_resp_header("content-security-policy", policy)
      |> tidy()
      |> cookie(name, sid)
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
      Line.goodbye(sid)
      Rooms.farewell(sid)
      "ok"
    end)
  end

  # The answer takes as long as the conversion. The page goes on with the new file.
  defp route("POST", "/session-convert", conn, body, opts) when body in ["", "macros"] do
    with true <- same_site?(conn) and posted?(conn, opts),
         name when is_binary(name) <- page(conn),
         sid when is_binary(sid) <- sid(conn),
         answer when answer != :error <- Rooms.convert(sid, body == "macros") do
      {conn, answer} =
        case answer do
          {:ok, sid, config} -> {cookie(conn, name, sid), %{config: config}}
          {:error, answer} -> {conn, answer}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(answer))
    else
      _ -> refuse(conn)
    end
  end

  # The editor of this page is dead, as the page has found. It gets the document opened anew.
  defp route("POST", "/session-again", conn, "", opts) do
    with true <- same_site?(conn) and posted?(conn, opts),
         name when is_binary(name) <- page(conn),
         sid when is_binary(sid) <- sid(conn),
         answer when answer != :error <- Rooms.again(sid) do
      {conn, answer} =
        case answer do
          {:ok, sid, config} -> {cookie(conn, name, sid), %{config: config}}
          {:error, {:occupied, text}} -> {conn, %{note: text}}
          {:error, _} -> {conn, %{}}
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
        opts = Map.put(opts, :tried, true)
        static(conn, engine, opts, fn -> with_session(conn, engine, body, opts) end)

      true ->
        with_session(conn, engine, body, opts)
    end
  end

  defp cookie(conn, name, value, more \\ "") do
    text = "#{@cookie}#{name}=#{value}; Secure; HttpOnly; SameSite=Strict; Path=/#{more}"
    prepend_resp_headers(conn, [{"set-cookie", text}])
  end

  # The cookies of pages whose session is over, or they would become more and more.
  defp tidy(conn) do
    for {name, sid} <- sessions(conn), not Rooms.known?(sid), reduce: conn do
      conn -> cookie(conn, name, "", "; Max-Age=0")
    end
  end

  # A page whose session and cookie are gone learns that it is over.
  defp session(conn, true, answer) do
    case sid(conn) || page(conn) do
      nil -> refuse(conn)
      sid -> conn |> put_resp_content_type("text/plain") |> send_resp(200, answer.(sid))
    end
  end

  defp session(conn, _, _), do: refuse(conn)

  ## With a session

  defp with_session(conn, engine, body, opts) do
    with true <- own?(conn, opts), {sid, key} <- granted(conn) do
      own = String.contains?(conn.request_path, "/doc/#{key}/")

      cond do
        upgrade?(conn) and own and conn.method == "GET" and posted?(conn, opts) ->
          socket(conn, engine, sid, key, opts)

        upgrade?(conn) or (conn.method == "POST" and not own) ->
          refuse(conn)

        conn.method == "GET" and body == "" and plain?(conn) and opts[:tried] == nil and
            Assets.fixed?(engine, path(conn)) ->
          static(conn, engine, opts, fn -> forward(conn, engine, sid, body, opts) end)

        own ->
          polling(conn, args(conn, engine, sid, key, opts), body, opts)

        true ->
          forward(conn, engine, sid, body, opts)
      end
    else
      _ -> refuse(conn)
    end
  end

  defp static(conn, engine, opts, otherwise) do
    person = opts[:outside] && outsider(conn)

    if person do
      static(conn, engine, person, System.monotonic_time(:millisecond) + @queue, otherwise)
    else
      case file(engine, conn) do
        {:ok, _, _, _, _} = file -> give(conn, file)
        _ -> otherwise.()
      end
    end
  end

  # A slow reader keeps the file here even if the store drops it meanwhile. The longest go in
  # parts, and only so many of the others at a time. Whoever waits holds none of them.
  defp static(conn, engine, person, until, otherwise) do
    sent =
      case file(engine, path(conn), person) do
        {:ok, body, _, _, _} when byte_size(body) > @heavy ->
          :other

        {:ok, body, _, _, _} = file when byte_size(body) > @piece ->
          kind = if byte_size(body) > @middle, do: :file, else: :asset
          Places.with_place(kind, person, 0, fn -> give(conn, file, &Places.deliver/3) end)

        {:ok, _, _, _, _} = file ->
          give(conn, file)

        _ ->
          :other
      end

    cond do
      sent == :other ->
        otherwise.()

      sent != :full ->
        sent

      System.monotonic_time(:millisecond) < until ->
        :erlang.garbage_collect()
        Process.sleep(100)
        static(conn, engine, person, until, otherwise)

      true ->
        refuse(conn)
    end
  end

  # Every browser reads compressed files, so outside there is no other way to ask for them.
  defp file(engine, path, person) do
    read = fn -> Assets.read(engine, path, true) end

    if Assets.kept?(engine, path, true),
      do: read.(),
      else: Places.with_place(:load, person, @patience, read)
  end

  defp file(engine, conn) do
    gzip =
      conn
      |> get_req_header("accept-encoding")
      |> Enum.join(",")
      |> String.split(",")
      |> Enum.any?(&(String.downcase(String.trim(&1)) == "gzip"))

    Assets.read(engine, path(conn), gzip)
  end

  defp give(conn, {:ok, body, type, headers, cache}, send \\ &send_resp/3) do
    conn =
      if cache,
        do: put_resp_header(conn, "cache-control", "private, max-age=3600"),
        else: conn

    conn
    |> merge_resp_headers(headers)
    |> put_resp_content_type(type, nil)
    |> send.(200, body)
  end

  defp socket(conn, engine, sid, key, opts) do
    person = opts[:outside] && Rooms.outsider(sid)

    if person == nil or Places.connect(person, sid) == :ok do
      args = args(conn, engine, sid, key, opts)
      Relay.upgrade(conn, Map.put(args, :upgrade, connection(conn)))
    else
      Logger.warning("Docs: too many connections from outside")
      refuse(conn)
    end
  end

  # What a `Line` needs. It always has a WebSocket to the engine.
  defp args(conn, engine, sid, key, opts) do
    path = Assets.bare(engine, path(conn))

    %{
      engine: engine,
      sid: sid,
      key: key,
      path: String.replace(path, "transport=polling", "transport=websocket"),
      headers: [{"origin", opts.origin} | behind(opts)],
      outside: opts[:outside] == true
    }
  end

  # A browser without WebSocket asks for its messages with one request after the other, and
  # sends its own with others.
  defp polling(conn, args, body, opts) do
    answer =
      case conn.query_string =~ ~r/(?:\A|&)transport=polling(?:&|\z)/ and
             {conn.method, connection(conn)} do
        {"GET", nil} when body == "" ->
          Keeper.open(args)

        {"GET", id} when body == "" ->
          Keeper.poll(args.sid, id)

        {"POST", id} when id != nil ->
          with :ok <- Keeper.post(args.sid, id, body), do: {:ok, "ok"}

        _ ->
          :error
      end

    send = if opts[:outside], do: &Places.deliver/3, else: &send_resp/3

    case answer do
      {:ok, text} -> conn |> put_resp_content_type("text/plain") |> send.(200, text)
      _ -> refuse(conn)
    end
  end

  # Which one it means, after the first request.
  defp connection(conn) do
    case Regex.run(~r/(?:\A|&)sid=([A-Za-z0-9_-]{1,64})(?:&|\z)/, conn.query_string) do
      [_, id] -> id
      _ -> nil
    end
  end

  defp forward(conn, engine, sid, body, opts) do
    headers = for {name, value} <- conn.req_headers, name in @passed, do: {name, value}
    path = Assets.bare(engine, path(conn))
    answer = %{conn: conn, status: nil, held: [], size: 0, sid: sid, opts: opts}

    case Http.stream(
           engine.socket,
           conn.method,
           path,
           headers ++ behind(opts),
           body,
           answer,
           &pass/2
         ) do
      {:ok, %{status: :sent, conn: conn}} -> conn
      {:ok, %{status: status} = a} -> send_resp(a.conn, status, a.held)
      {:error, %{status: :sent}} -> throw(:cut)
      _ -> refuse(conn)
    end
  end

  defp pass({:start, status, headers}, a) do
    with {:ok, conn} <- location(a.conn, Http.header(headers, "location"), a.opts) do
      type = List.first(Http.header(headers, "content-type")) || "application/octet-stream"

      kept =
        for {name, value} <- headers,
            name in ~w(content-range accept-ranges content-encoding),
            do: {name, value}

      conn = conn |> merge_resp_headers(kept) |> put_resp_content_type(type, nil)
      length = Http.header(headers, "content-length")
      {:cont, Map.merge(a, %{conn: conn, status: status, length: length})}
    else
      _ -> {:halt, a}
    end
  end

  # Something longer never lies here as a whole.
  defp pass({:data, data}, %{status: :sent} = a) do
    size = a.size + byte_size(data)

    with true <- size < @again or match?({:ok, _}, Rooms.auth(a.sid)),
         {:ok, conn} <- chunk(a.conn, data) do
      {:cont, %{a | conn: conn, size: if(size < @again, do: size, else: 0)}}
    else
      # As in `Places.deliver/3`.
      {:error, reason} -> raise Bandit.TransportError, message: "the browser left", error: reason
      _ -> {:halt, a}
    end
  end

  defp pass({:data, data}, a) do
    a = %{a | held: [a.held, data], size: a.size + byte_size(data)}

    if a.size <= @piece do
      {:cont, a}
    else
      # With its length a browser knows if the answer was cut.
      conn = Enum.reduce(a.length, a.conn, &put_resp_header(&2, "content-length", &1))
      all = IO.iodata_to_binary(a.held)
      a = %{a | conn: send_chunked(conn, a.status), status: :sent, held: [], size: 0}
      pass({:data, all}, a)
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

  # The session of the page that asks. Its editor does not say which page it is in when it
  # loads its files: then it can be any of this browser.
  defp sids(conn) do
    name = page(conn)
    outside = is_map_key(conn.private, :perimetr_outside)

    # An employee has no session outside, whatever a browser sends there.
    for {other, sid} <- sessions(conn),
        name in [nil, other],
        not (outside and Rooms.employee?(sid)),
        do: sid
  end

  defp sid(conn), do: with([sid] <- sids(conn), do: sid, else: (_ -> nil))

  # The first of them that may have this, with its document. Every question is work for the
  # document, and an editor has hundreds of files: ask once, and not for what needs no right.
  defp granted(conn) do
    Enum.find_value(sids(conn), fn sid ->
      with {:ok, key} <- Rooms.auth(sid),
           true <- allowed?(path(conn), key),
           do: {sid, key},
           else: (_ -> nil)
    end)
  end

  defp outsider(conn), do: Enum.find_value(sids(conn), &Rooms.outsider/1)

  defp sessions(conn) do
    for {@cookie <> name, sid} <- fetch_cookies(conn).req_cookies,
        name =~ ~r/\A[0-9a-f]{1,32}\z/ and sid =~ ~r/\A[A-Za-z0-9_-]{16,128}\z/,
        do: {name, sid}
  end

  # The name of a page is no secret: it only says which of the cookies is meant.
  defp page(conn) do
    named =
      case get_req_header(conn, "x-page") do
        [] -> Regex.run(~r/(?:\A|&)page=([^&]*)/, conn.query_string, capture: :all_but_first)
        given -> given
      end

    with [name] <- named, true <- name =~ ~r/\A[0-9a-f]{1,32}\z/, do: name, else: (_ -> nil)
  end

  defp path(%{query_string: ""} = conn), do: conn.request_path
  defp path(conn), do: conn.request_path <> "?" <> conn.query_string

  defp refuse(conn, reason \\ :unavailable) do
    text =
      case reason do
        {:occupied, text} -> text
        _ when is_map_key(conn.private, :perimetr_outside) -> outside(conn, reason)
        :stopped -> @stopped
        _ -> @unavailable
      end

    conn
    |> delete_resp_header("content-security-policy")
    |> put_resp_header("connection", "close")
    |> put_resp_content_type("text/plain")
    |> send_resp(403, text)
  end

  # Here the browser has no cookie of the site. It tells its languages itself.
  defp outside(conn, reason) do
    key = if reason == :stopped, do: "guest.editor_off", else: "guest.no_editor"
    language = Locale.resolve(nil, get_req_header(conn, "accept-language"))
    Locale.with_locale(language, fn -> I18n.t(key) end)
  end
end
