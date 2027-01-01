Code.require_file("../office_fixtures.exs", __DIR__)
Code.require_file("../office_drive.exs", __DIR__)
Code.require_file("../office_programs.exs", __DIR__)
Code.require_file("../office_legacy.exs", __DIR__)

defmodule PerimetrCloud.OfficeTest do
  @moduledoc "The whole editor side with real sockets. The engine, systemd and Drive are stand-ins."
  use ExUnit.Case, async: false
  alias PerimetrCloud.External.Places
  alias PerimetrCloud.{Office, OfficePrograms}
  alias PerimetrCloud.Office.{Assets, Engine, Gateway, Jwt, Page, Pending, Relay, Rooms}
  alias PerimetrCloud.OfficeDrive, as: Drive
  alias PerimetrCloud.OfficeLegacy, as: Old
  import PerimetrCloud.OfficeFixtures
  import ExUnit.CaptureLog
  @moduletag :capture_log
  # The stand-in of the engine is a shell script behind a unix socket.
  @moduletag :unix

  @prefix "/10.0.0-" <> String.duplicate("f", 32)
  @api "/web-apps/apps/api/documents/api.js"
  @public "public, max-age=31536000, immutable"
  @host "127.0.0.1"

  defmodule Editor do
    @moduledoc "Answers like the engine. `:put` changes one answer, all requests are told."
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, table) do
      [{_, test}] = :ets.lookup(table, :test)
      {:ok, body, conn} = read_body(conn, length: 100_000_000)

      path =
        conn.request_path <> if(conn.query_string == "", do: "", else: "?" <> conn.query_string)

      send(test, {:engine, conn.method, path, Map.new(conn.req_headers), body})

      case :ets.lookup(table, conn.request_path) do
        [{_, :socket}] ->
          WebSockAdapter.upgrade(conn, __MODULE__.Echo, test, [])

        [{_, :engine}] ->
          WebSockAdapter.upgrade(conn, PerimetrCloud.OfficeTest.Talk, test, [])

        [{_, answer}] when is_function(answer) ->
          answer.(conn, body)

        [{_, {status, headers, data}}] ->
          conn =
            Enum.reduce(headers, delete_resp_header(conn, "cache-control"), fn {k, v}, c ->
              put_resp_header(c, k, v)
            end)

          send_resp(conn, status, data)

        [] ->
          send_resp(conn, 404, "")
      end
    end

    defmodule Echo do
      def init(test) do
        send(test, {:socket, self()})
        {:push, {:text, "first"}, test}
      end

      def handle_in({data, opcode: kind}, test) do
        send(test, {:frame, kind, data})
        {:push, {kind, "echo " <> data}, test}
      end

      def handle_info({:push, frame}, test), do: {:push, frame, test}
      def handle_info(:close, test), do: {:stop, :normal, test}
      def handle_info(_, test), do: {:ok, test}

      def terminate(_, test), do: send(test, {:socket_closed, self()})
    end
  end

  defmodule Talk do
    @moduledoc "The engine as `Line` knows it: a first packet, and then what the test says."
    @open ~s(0{"sid":"engine","upgrades":[],"pingInterval":25000,"pingTimeout":20000})
    def init(test) do
      send(test, {:socket, self()})
      {:push, {:text, @open}, test}
    end

    def handle_in({data, _}, test) do
      send(test, {:said, self(), data})
      {:ok, test}
    end

    def handle_info({:push, frames}, test), do: {:push, frames, test}
    def handle_info(_, test), do: {:ok, test}
    def terminate(_, test), do: send(test, {:socket_closed, self()})
  end

  setup_all do
    # A certificate for this run only.
    dir = Path.join(System.tmp_dir!(), "tls" <> PerimetrCloud.Files.random(4))
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    PerimetrCloud.TLS.create!(dir, @host)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, tls: dir}
  end

  setup %{tls: tls} do
    ctx = OfficePrograms.setup()
    state = Path.join(ctx.home, "state")
    File.mkdir!(state)
    File.chmod!(state, 0o700)

    table = :ets.new(:editor, [:public])
    :ets.insert(table, {:test, self()})
    File.mkdir!(Path.join(ctx.home, "run"))

    # Listens elsewhere: a start removes the socket of the last run.
    drive = start_supervised!(Drive)
    Drive.file(drive, "f1", "Отчёт </script>.docx", docx("start"))

    # The site port is free too, but nothing listens there.
    port = free_port()

    opts = %{
      home: ctx.home,
      state: state,
      host: @host,
      port: port,
      clients: "127.0.0.0/8",
      cert: Path.join(tls, "server.crt"),
      key: Path.join(tls, "server.key"),
      programs: ctx.programs,
      drive: &Drive.call(drive, &1, &2, &3),
      pins: pins(),
      drain: 2_000
    }

    ctx =
      Map.merge(ctx, %{
        table: table,
        drive: drive,
        opts: opts,
        port: port,
        state: state,
        origin: "https://#{@host}:#{port}",
        site: "https://#{@host}:#{port - 1}"
      })

    put(ctx, "/healthcheck", {200, [], "true"})
    put(ctx, @api, script("x;const ver = '#{@prefix}';y"))
    {:ok, ctx}
  end

  defp pins do
    hash = &(:sha256 |> :crypto.hash(&1) |> Base.encode16(case: :lower))

    %{
      @api => hash.("x;const ver = '/VERSION';y"),
      "/sdkjs/word/sdk-all.js" => hash.("sdk"),
      "/sdkjs/common/AllFonts.js" => hash.("fonts"),
      "/sdkjs/common/spell/spell/spell.js" => hash.("spell"),
      "/web-apps/apps/x/main/index.html" => hash.("<html>")
    }
  end

  defp free_port do
    {:ok, s} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(s)
    :gen_tcp.close(s)
    port
  end

  defp script(data, cache \\ @public, more \\ []),
    do:
      {200,
       [
         {"content-type", "application/javascript"},
         {"cache-control", cache},
         {"vary", "Accept-Encoding"} | more
       ], data}

  # The engine does not know the prefix that browsers see.
  defp put(ctx, path, answer),
    do: :ets.insert(ctx.table, {String.replace_prefix(path, @prefix, ""), answer})

  # The real engine makes the socket, so ours must follow it.
  defp up(ctx) do
    start_supervised!({Office, ctx.opts})
    engine_up(ctx)
    ctx
  end

  defp engine_up(ctx) do
    wait_for(fn -> File.exists?(Path.join(ctx.bin, "running")) end)
    socket = Path.join(ctx.home, "run/engine.sock")
    stop_supervised(:editor)
    File.rm(socket)

    start_supervised!(
      {Bandit,
       plug: {Editor, ctx.table},
       ip: {:local, socket},
       port: 0,
       startup_log: false,
       http_options: [compress: false]},
      id: :editor
    )

    wait_for(fn -> Office.status() == :ready end)
    Process.sleep(100)
    flush()
  end

  defp wait_for(check, left \\ 400) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("timeout")
      true -> Process.sleep(25) && wait_for(check, left - 1)
    end
  end

  defp flush, do: receive(do: ({:engine, _, _, _, _} -> flush()), after: (0 -> :ok))

  ## A browser

  defp ssl(ctx, opts \\ []) do
    :ssl.connect(
      ~c"127.0.0.1",
      ctx.port,
      [:binary, active: false, verify: :verify_none, log_level: :none] ++ opts,
      3000
    )
  end

  defp raw(ctx, text) do
    {:ok, s} = ssl(ctx)
    :ok = :ssl.send(s, text)
    answer(all(s, ""))
  end

  defp all(s, data) do
    case :ssl.recv(s, 0, 5000) do
      {:ok, more} -> all(s, data <> more)
      _ -> data
    end
  end

  defp answer(data) do
    [head, body] = String.split(data, "\r\n\r\n", parts: 2)
    ["HTTP/1.1 " <> <<status::binary-size(3), _::binary>> | lines] = String.split(head, "\r\n")

    headers =
      for line <- lines, [k, v] = String.split(line, ": ", parts: 2), do: {String.downcase(k), v}

    %{status: String.to_integer(status), headers: headers, body: body}
  end

  defp get(ctx, path, headers \\ []), do: request(ctx, "GET", path, headers, "")

  defp request(ctx, method, path, headers, body) do
    given = [{"Host", "#{@host}:#{ctx.port}"}, {"Connection", "close"}]
    length = if body == "", do: [], else: [{"Content-Length", byte_size(body)}]
    lines = for {k, v} <- given ++ headers ++ length, do: "#{k}: #{v}\r\n"
    raw(ctx, "#{method} #{path} HTTP/1.1\r\n#{lines}\r\n#{body}")
  end

  defp header(answer, name), do: for({^name, v} <- answer.headers, do: v)

  defp launch(ctx, cap, headers \\ nil),
    do: request(ctx, "POST", "/start", headers || [{"Origin", ctx.site}], "cap=" <> cap)

  defp open(ctx, user, opts \\ []) do
    {file, opts} = Keyword.pop(opts, :file, "f1")
    cap = Drive.grant(ctx.drive, file, user, opts)
    page = launch(ctx, cap)
    assert page.status == 200
    [cookie] = header(page, "set-cookie")
    [_, name, sid] = Regex.run(~r/\A__Host-PerimetrDocs-([0-9a-f]{16})=([^;]+);/, cookie)
    [_, json] = Regex.run(~r/const config=(\{.*?\}),handover=/s, page.body)
    config = json |> String.replace("\\u003c", "<") |> Jason.decode!()

    %{
      cap: cap,
      sid: sid,
      page: page,
      config: config,
      key: config["document"]["key"],
      cookie: [{"Cookie", "__Host-PerimetrDocs-#{name}=#{sid}"}, {"X-Page", name}]
    }
  end

  defp secret do
    {:ok, engine} = Engine.current()
    engine.key
  end

  ## Opening

  test "a grant opens a page with a signed configuration", ctx do
    up(ctx)
    p = open(ctx, "7")
    # Only outside a picture has a limit of ours.
    refute is_map_key(p.config, "picture")

    assert header(p.page, "set-cookie") == [
             "__Host-PerimetrDocs-#{named(p.page)}=#{p.sid}; Secure; HttpOnly; SameSite=Strict; Path=/"
           ]

    assert header(p.page, "cache-control") == ["private, no-store"]
    assert header(p.page, "referrer-policy") == ["same-origin"]
    assert header(p.page, "x-content-type-options") == ["nosniff"]
    [policy] = header(p.page, "content-security-policy")
    [_, nonce] = Regex.run(~r/script-src 'self' 'nonce-([0-9a-f]{40})'/, policy)
    assert policy =~ "default-src 'none'" and policy =~ "frame-ancestors 'none'"
    assert length(String.split(p.page.body, ~s(nonce="#{nonce}"))) == 3
    refute p.page.body =~ "@@"
    assert p.page.body =~ "handover=24000;"
    assert p.page.body =~ ~s(href="#{ctx.site}/drive")
    # The name cannot end the script.
    assert length(String.split(p.page.body, "</script>")) == 3
    assert p.config["document"]["title"] == "Отчёт </script>.docx"
    # Nothing secret in the page, and the engine reaches us only inside.
    refute p.page.body =~ p.cap
    refute p.page.body =~ p.sid
    refute p.page.body =~ secret()

    assert p.config["document"]["url"] =~
             ~r"\Ahttp://127\.0\.0\.1:8099/in/#{p.key}/[0-9a-f]{64}\.docx\z"

    [_, claims, _] = String.split(p.config["token"], ".")
    claims = claims |> Base.url_decode64!(padding: false) |> Jason.decode!()
    assert Map.delete(claims, "exp") == Map.delete(p.config, "token")
    assert_in_delta claims["exp"], System.os_time(:second) + 600, 5
  end

  test "the page of a PDF that is only read says why, the engine is not asked to", ctx do
    up(ctx)
    Drive.file(ctx.drive, "f1", "Счёт.pdf", pdf("x"))
    refute Map.has_key?(open(ctx, "7").config, "note")
    p = open(ctx, "8")
    assert p.config["note"] =~ "Только чтение"
    assert p.config["editorConfig"]["mode"] == "view"
    [_, claims, _] = String.split(p.config["token"], ".")
    claims = claims |> Base.url_decode64!(padding: false) |> Jason.decode!()
    assert Map.delete(claims, "exp") == Map.drop(p.config, ["token", "note"])
  end

  test "only a page of our own site can start", ctx do
    up(ctx)
    cap = Drive.grant(ctx.drive, "f1", "7")

    for headers <- [
          [],
          [{"Origin", ctx.origin}],
          [{"Origin", "https://other"}],
          [{"Origin", ctx.site}, {"Origin", ctx.site}]
        ] do
      assert %{status: 403} = launch(ctx, cap, headers)
    end

    own = [{"Origin", ctx.site}]

    for body <- [
          "",
          "cap=short",
          "cap=#{cap}&cap=#{cap}",
          "x=1&cap=#{cap}",
          "cap=#{cap}%0a",
          "cap=" <> String.duplicate("a", 129)
        ],
        do: assert(%{status: 403} = request(ctx, "POST", "/start", own, body))

    assert %{status: 403} = request(ctx, "GET", "/start", own, "cap=" <> cap)
    assert %{status: 403} = launch(ctx, String.duplicate("z", 43))
    assert Drive.calls(ctx.drive, :opened) == []
    assert launch(ctx, cap).status == 200
  end

  test "refusals say what to do, and only to people with rights", ctx do
    up(ctx)
    p = connected(ctx, "7")
    again = launch(ctx, Drive.grant(ctx.drive, "f1", "7"))
    assert again.status == 403
    assert again.body =~ "уже открыт у вас"
    assert header(again, "set-cookie") == []
    assert header(again, "content-security-policy") == []
    assert launch(ctx, String.duplicate("z", 43)).body =~ "Сеанс редактора недоступен"
    assert get(ctx, "/session-state", p.cookie).status == 403
  end

  test "the site does not wait for the engine", ctx do
    File.touch!(Path.join(ctx.bin, "stuck"))
    start_supervised!({Office, ctx.opts})
    wait_for(fn -> match?({:failed, _}, Office.status()) end)
    assert {:failed, "the last editor could not be stopped: busy"} = Office.status()
    cap = Drive.grant(ctx.drive, "f1", "7")
    assert %{status: 403, body: body} = launch(ctx, cap)
    assert body =~ "Редактор остановлен"
    assert launch(ctx, String.duplicate("z", 43)).body =~ "Сеанс редактора недоступен"
    assert get(ctx, @api).status == 403
    assert get(ctx, "/office-assets", []).body == "[]"
    # It is tried again and then works.
    File.rm!(Path.join(ctx.bin, "stuck"))
    engine_up(ctx)
    open(ctx, "7")
  end

  ## The frame of a request

  test "exact host, one origin, plain framing", ctx do
    up(ctx)
    host = "Host: #{@host}:#{ctx.port}\r\n"
    ok = "GET /office-assets HTTP/1.1\r\n#{host}Connection: close\r\n"
    assert raw(ctx, ok <> "\r\n").status == 200

    for text <- [
          "GET /office-assets HTTP/1.1\r\nHost: #{@host}\r\n\r\n",
          "GET /office-assets HTTP/1.1\r\nHost: localhost:#{ctx.port}\r\n\r\n",
          "GET /office-assets HTTP/1.1\r\nHost: #{@host}:#{ctx.port - 1}\r\n\r\n",
          "GET /office-assets HTTP/1.1\r\n\r\n",
          "GET /office-assets HTTP/1.1\r\n#{host}#{host}\r\n",
          ok <> "Origin: https://other\r\n\r\n",
          ok <> "Origin: #{ctx.origin}\r\nOrigin: #{ctx.origin}\r\n\r\n",
          ok <> "Authorization: Basic eA==\r\n\r\n",
          ok <> "Upgrade: websocket\r\n\r\n",
          ok <> "Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
          ok <> "Content-Length: 1\r\nContent-Length: 1\r\n\r\nx",
          ok <> "Content-Length: +1\r\n\r\nx",
          ok <> "Content-Length: 2097153\r\n\r\n",
          "HEAD /office-assets HTTP/1.1\r\n#{host}\r\n",
          "PUT /office-assets HTTP/1.1\r\n#{host}Content-Length: 0\r\n\r\n",
          "GET //office-assets HTTP/1.1\r\n#{host}\r\n",
          "GET /office-assets?#{String.duplicate("a", 8200)} HTTP/1.1\r\n#{host}\r\n"
        ] do
      assert raw(ctx, text).status in 400..499, text
    end

    assert Drive.calls(ctx.drive, :check) == []
  end

  test "TLS 1.2 and 1.3 with HTTP/1.1 only, and only the client networks", ctx do
    up(ctx)
    for v <- [:"tlsv1.2", :"tlsv1.3"], do: assert({:ok, _} = ssl(ctx, versions: [v]))
    assert {:error, _} = ssl(ctx, versions: [:"tlsv1.1"])

    case ssl(ctx, alpn_advertised_protocols: ["h2", "http/1.1"]) do
      {:ok, s} -> refute :ssl.negotiated_protocol(s) == {:ok, "h2"}
      {:error, _} -> :ok
    end

    networks = Gateway.networks("192.168.10.0/24,10.0.0.0/8")

    for ip <- [{192, 168, 10, 0}, {192, 168, 10, 255}, {10, 9, 9, 9}],
        do: assert(Gateway.client?(ip, networks))

    for ip <- [{192, 168, 11, 0}, {192, 168, 9, 255}, {127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}],
        do: refute(Gateway.client?(ip, networks))

    stop_supervised!(Office)
    File.rm(Path.join(ctx.bin, "running"))
    start_supervised!({Office, %{ctx.opts | clients: "10.0.0.0/8"}})
    assert get(ctx, "/office-assets").status == 403
  end

  ## Fixed files

  test "pinned files need no session, everything else does", ctx do
    put(ctx, "/sdkjs/word/sdk-all.js", script("sdk"))

    put(
      ctx,
      @prefix <> "/web-apps/apps/x/main/index.html",
      {200, [{"content-type", "text/html"}, {"cache-control", @public}], "<html>"}
    )

    put(ctx, @prefix <> "/web-apps/apps/x/main/other.js", script("other"))
    up(ctx)

    api = get(ctx, @api)
    assert {api.status, header(api, "cache-control")} == {200, ["private, no-store"]}
    assert api.body =~ @prefix

    sdk =
      get(ctx, "/sdkjs/word/sdk-all.js", [
        {"Accept-Encoding", "gzip"},
        {"Cookie", "a=b"},
        {"User-Agent", "x"}
      ])

    assert {sdk.status, :zlib.gunzip(sdk.body), header(sdk, "cache-control")} ==
             {200, "sdk", ["private, max-age=3600"]}

    assert header(sdk, "set-cookie") == []
    assert get(ctx, @prefix <> "/web-apps/apps/x/main/index.html").body == "<html>"

    # The engine learns nothing about who asked.
    assert_received {:engine, "GET", "/sdkjs/word/sdk-all.js", headers, ""}
    assert headers["accept-encoding"] == "gzip"
    refute headers["cookie"]
    refute headers["user-agent"] == "x"
    flush()

    for path <- [
          @prefix <> "/web-apps/apps/x/main/other.js",
          "/web-apps/apps/x/main/index.html",
          "/9.9.9-abc/web-apps/apps/x/main/index.html",
          @prefix <> "/web-apps/apps/x/main/index.html?x",
          @prefix <> "/web-apps/apps/x/main/%69ndex.html",
          "/sdkjs/word/sdk-all.js?x",
          "/sdkjs/word/../word/sdk-all.js",
          "/sdkjs/word/sdk-all.js/x",
          "/cache/files/data/a/a.js",
          "/doc/x/c",
          "/healthcheck",
          "/internal/cluster/inactive",
          "/",
          "/session-state"
        ] do
      a = get(ctx, path)
      assert {a.status, header(a, "cache-control")} == {403, ["private, no-store"]}, path
    end

    for headers <- [
          [{"Range", "bytes=0-1"}],
          [{"Origin", "https://other"}],
          [{"Upgrade", "websocket"}],
          [{"Authorization", "x"}]
        ],
        do: assert(get(ctx, "/sdkjs/word/sdk-all.js", headers).status == 403)

    assert request(ctx, "POST", "/sdkjs/word/sdk-all.js", [], "").status == 403
    refute_received {:engine, _, _, _, _}
  end

  test "a pinned file with other bytes or odd answers is not served", ctx do
    up(ctx)
    path = "/sdkjs/word/sdk-all.js"

    for answer <- [
          script("changed"),
          script("sdk", "private"),
          script("sdk", @public, [{"set-cookie", "a=b"}]),
          script("sdk", @public, [{"content-encoding", "br"}]),
          script("sdk", @public <> ", no-store"),
          script("sdk", @public, [{"pragma", "no-cache"}]),
          {200, [{"content-type", "text/html"}, {"cache-control", @public}], "sdk"},
          {206, [{"content-type", "text/javascript"}, {"cache-control", @public}], "sdk"},
          script("")
        ] do
      put(ctx, path, answer)
      assert get(ctx, path).status == 403
    end

    put(ctx, @api, script("evil;const ver = '#{@prefix}';y", "no-store"))
    assert get(ctx, @api).status == 403
    put(ctx, path, script("sdk"))
    assert get(ctx, path).status == 200
    # Kept in memory now.
    put(ctx, path, script("changed"))
    assert get(ctx, path).body == "sdk"
  end

  test "both systems pin the same files, each with the bytes of its own package", _ do
    unix = Assets.pins({:unix, :linux})
    windows = Assets.pins({:win32, :nt})
    assert Map.keys(unix) == Map.keys(windows)
    assert Enum.all?(Map.values(windows), &(&1 =~ ~r/\A[0-9a-f]{64}\z/))
    # The vendor builds the scripts twice, with other line ends.
    assert unix["/sdkjs/word/sdk-all-min.js"] != windows["/sdkjs/word/sdk-all-min.js"]
    # We only change the build prefix there, which is not a part of the pin.
    assert unix[@api] == windows[@api]
  end

  test "compressed files are checked unpacked", _ do
    pin = Base.encode16(:crypto.hash(:sha256, "text"), case: :lower)
    zip = :zlib.gzip("text")
    assert Assets.intact?("text", "", pin, "")
    assert Assets.intact?(zip, "gzip", pin, "")
    refute Assets.intact?(zip <> "x", "gzip", pin, "")
    refute Assets.intact?(binary_part(zip, 0, byte_size(zip) - 1), "gzip", pin, "")
    refute Assets.intact?("text", "gzip", pin, "")
    huge = :binary.copy(<<0>>, 17 * 1_048_576)

    refute Assets.intact?(
             :zlib.gzip(huge),
             "gzip",
             Base.encode16(:crypto.hash(:sha256, huge), case: :lower),
             ""
           )
  end

  test "files are compressed here, api.js is never kept by a browser", ctx do
    put(
      ctx,
      "/fonts/123",
      {200, [{"content-type", "application/vnd.lotus-1-2-3"}, {"cache-control", @public}], "font"}
    )

    up(ctx)
    p = open(ctx, "7")
    gzip = [{"Accept-Encoding", "gzip"} | p.cookie]
    api = get(ctx, @api, gzip)
    assert :zlib.gunzip(api.body) =~ @prefix
    assert header(api, "content-encoding") == ["gzip"]
    assert header(api, "cache-control") == ["private, no-store"]
    assert get(ctx, @api).body =~ @prefix
    font = get(ctx, @prefix <> "/fonts/123", gzip)

    assert {:zlib.gunzip(font.body), header(font, "content-type")} ==
             {"font", ["application/octet-stream"]}

    # Another build, or none, is another file.
    assert get(ctx, "/10.0.0-" <> String.duplicate("e", 32) <> "/fonts/123", gzip).status in [
             403,
             404
           ]
  end

  test "large files are loaded ahead and named to the page of the site", ctx do
    put(ctx, @prefix <> "/sdkjs/common/AllFonts.js", script("fonts"))
    up(ctx)
    paths = Jason.decode!(get(ctx, "/office-assets").body)
    assert (@prefix <> "/sdkjs/common/AllFonts.js") in paths
    assert Enum.all?(paths, &String.starts_with?(&1, @prefix <> "/"))
    put(ctx, @prefix <> "/sdkjs/common/AllFonts.js", {500, [], ""})

    assert get(ctx, hd(paths) |> String.replace("word/sdk-all-min", "common/AllFonts"), [
             {"Accept-Encoding", "gzip, deflate"}
           ]).body
           |> :zlib.gunzip() == "fonts"
  end

  test "other fixed files need the rights every time, also from memory", ctx do
    font = @prefix <> "/fonts/005"
    path = @prefix <> "/web-apps/apps/x/main/other.js"
    put(ctx, path, script("other"))

    put(
      ctx,
      font,
      {200, [{"content-type", "application/octet-stream"}, {"cache-control", @public}], "font"}
    )

    up(ctx)
    p = open(ctx, "7")

    for path <- [path, font] do
      a = get(ctx, path, p.cookie)
      assert {a.status, header(a, "cache-control")} == {200, ["private, max-age=3600"]}
      checks = length(Drive.calls(ctx.drive, :check))
      assert get(ctx, path, p.cookie).status == 200
      assert length(Drive.calls(ctx.drive, :check)) == checks + 1
      assert get(ctx, path).status == 403
    end

    Drive.revoke(ctx.drive, p.cap)
    assert get(ctx, path, p.cookie).status == 403
  end

  test "the workers that would outlive the page are refused", ctx do
    spell = @prefix <> "/sdkjs/common/spell/spell/spell.js"
    worker = "/document_editor_service_worker.js"
    put(ctx, spell, script("spell"))
    put(ctx, worker, script("w"))
    up(ctx)
    p = open(ctx, "7")

    for headers <- [[], p.cookie] do
      assert get(ctx, spell, [{"Sec-Fetch-Dest", "sharedworker"} | headers]).status == 403
      a = get(ctx, spell, [{"Sec-Fetch-Dest", "worker"} | headers])
      assert {a.status, header(a, "cache-control")} == {200, ["private, no-store"]}
      assert get(ctx, worker, headers).status == 403
      assert get(ctx, @prefix <> worker <> "?x", headers).status == 403
    end
  end

  test "the store is limited and drops what is not used", ctx do
    up(ctx)
    {:ok, engine} = Engine.current()
    big = :crypto.strong_rand_bytes(15 * 1_048_576)
    paths = for i <- 1..5, do: @prefix <> "/web-apps/apps/x/#{i}.js"
    for path <- paths, do: put(ctx, path, script(big))

    for path <- Enum.take(paths, 4) ++ [hd(paths), List.last(paths)] do
      assert {:ok, ^big, _, _, _} = Assets.read(engine, path, false)
      :sys.get_state(Assets)
    end

    kept = for path <- paths, :ets.member(Assets, {@prefix, path, false}), do: path
    assert kept == List.delete(paths, Enum.at(paths, 1))
  end

  ## Other requests of a session

  test "which paths of the engine a session reaches", _ do
    for path <- [
          "/web-apps/a",
          "/9.0.0-x1/sdkjs/a",
          "/doc/KEY/c/?a=b",
          "/cache/files/data/KEY/a?x",
          "/meta/formats",
          "/fonts/1"
        ],
        do: assert(Gateway.allowed?(path, "KEY"), path)

    for path <- [
          "/",
          "/doc/KEY",
          "/doc/OTHER/c",
          "/cache/files/data/KEY_1/a",
          "/web-apps/../internal",
          "/web-apps/%2e%2e/info",
          "/web-apps/%252e",
          "/web-apps//a",
          "/web-apps/a%5cb",
          "/web-apps/%00",
          "/web-apps/%0a",
          "/web-apps/%zz",
          "/web-apps/%ff",
          "/internal/x",
          "/info",
          "/healthcheck",
          "/converter/from-file",
          "/command",
          "/coauthoring/CommandService.ashx",
          "/downloadfile/KEY"
        ],
        do: refute(Gateway.allowed?(path, "KEY"), path)
  end

  test "requests go to the engine without the session, answers without its headers", ctx do
    up(ctx)
    p = open(ctx, "7")
    path = "/cache/files/data/#{p.key}/Editor.bin"

    put(
      ctx,
      path,
      {206,
       [
         {"content-type", "application/octet-stream"},
         {"content-range", "bytes 0-1/9"},
         {"set-cookie", "a=b"},
         {"x-powered-by", "x"},
         {"cache-control", "public"}
       ], "ab"}
    )

    a =
      get(
        ctx,
        path <> "?md5=1",
        p.cookie ++
          [
            {"Range", "bytes=0-1"},
            {"User-Agent", "Browser"},
            {"X-Forwarded-Host", "evil"},
            {"Accept-Encoding", "gzip"}
          ]
      )

    assert {a.status, a.body, header(a, "content-range")} == {206, "ab", ["bytes 0-1/9"]}
    assert header(a, "cache-control") == ["private, no-store"]
    assert {header(a, "set-cookie"), header(a, "x-powered-by")} == {[], []}
    query = path <> "?md5=1"
    assert_received {:engine, "GET", ^query, headers, ""}

    assert %{"range" => "bytes=0-1", "user-agent" => "Browser", "x-forwarded-proto" => "https"} =
             headers

    assert headers["host"] == "#{@host}:#{ctx.port}"
    assert headers["x-forwarded-host"] == headers["host"]
    refute headers["cookie"]
    refute headers["accept-encoding"]

    for {to, status} <- [
          {"/doc/x", 302},
          {ctx.origin <> "/a", 302},
          {"https://evil/", 403},
          {"//evil/", 403},
          {"/\\evil", 403},
          {ctx.origin <> ".evil/", 403}
        ] do
      put(ctx, path, {302, [{"location", to}], ""})
      a = get(ctx, path, p.cookie)
      assert a.status == status
      assert header(a, "location") == if(status == 302, do: [to], else: [])
    end
  end

  test "another document, another site and lost rights reach nothing", ctx do
    up(ctx)
    p = open(ctx, "7")
    p = entered(ctx, p, :poll)
    path = poll_path(p) <> "&sid=" <> p.id
    own = [{"Origin", ctx.origin} | p.cookie]
    assert request(ctx, "POST", path, own, "x").status == 200
    flush()
    assert request(ctx, "POST", path, [{"Origin", "https://other"} | p.cookie], "x").status == 403
    assert request(ctx, "POST", "/web-apps/a", own, "x").status == 403
    assert request(ctx, "POST", "/doc/other/c/", own, "x").status == 403

    assert request(
             ctx,
             "POST",
             path,
             [
               {"Origin", ctx.origin},
               {"Cookie", "__Host-PerimetrDocs-0=" <> String.duplicate("a", 48)}
             ],
             "x"
           ).status == 403

    Drive.revoke(ctx.drive, p.cap)
    assert request(ctx, "POST", path, own, "x").status == 403
    refute_received {:engine, _, _, _, _}
  end

  test "edits sent without a WebSocket count as edits", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"), :poll)
    send_all(p, [%{type: "cursor"}])
    assert state(ctx, p) == "live"
    send_all(p, [%{type: "cursor"}, %{type: "saveChanges"}])
    assert state(ctx, p) == "saving"
  end

  ## The state of a session

  @same [{"Sec-Fetch-Site", "same-origin"}]
  defp state(ctx, p), do: get(ctx, "/session-state", @same ++ p.cookie).body

  test "state, save and close only from the page itself", ctx do
    up(ctx)
    p = open(ctx, "7")
    own = @same ++ [{"Origin", ctx.origin} | p.cookie]
    assert state(ctx, p) == "live"
    assert get(ctx, "/session-state", [{"Sec-Fetch-Site", "cross-site"} | p.cookie]).status == 403
    assert get(ctx, "/session-state", @same).status == 403

    for {path, body} <- [{"/session-save", "live"}, {"/session-close", "ok"}] do
      assert %{status: 200, body: ^body} = request(ctx, "POST", path, own, "")
      assert get(ctx, path, own).status == 403
      assert request(ctx, "POST", path, own, "x").status == 403
      assert request(ctx, "POST", path, @same ++ p.cookie, "").status == 403

      assert request(
               ctx,
               "POST",
               path,
               [{"Sec-Fetch-Site", "same-site"}, {"Origin", ctx.origin} | p.cookie],
               ""
             ).status == 403

      assert request(ctx, "POST", path, @same ++ [{"Origin", ctx.site} | p.cookie], "").status ==
               403
    end

    Drive.revoke(ctx.drive, p.cap)
    assert state(ctx, p) == "denied"
  end

  test "a page whose editor is dead gets the document again, and only that page", ctx do
    up(ctx)
    p = open(ctx, "7")
    own = @same ++ [{"Origin", ctx.origin} | p.cookie]
    path = "/session-again"
    assert request(ctx, "POST", path, [{"Origin", ctx.origin} | p.cookie], "").status == 403
    assert request(ctx, "POST", path, @same ++ p.cookie, "").status == 403
    assert request(ctx, "POST", path, own, "x").status == 403
    assert get(ctx, path, own).status == 403
    assert request(ctx, "POST", path, @same ++ [{"Origin", ctx.origin}], "").status == 403
    assert state(ctx, p) == "live"

    answer = request(ctx, "POST", path, own, "")
    assert answer.status == 200
    assert header(answer, "cache-control") == ["private, no-store"]
    assert [cookie] = header(answer, "set-cookie")

    assert cookie =~
             ~r/\A__Host-PerimetrDocs-[0-9a-f]{16}=[^;]+; Secure; HttpOnly; SameSite=Strict; Path=\/\z/

    assert %{"config" => config} = Jason.decode!(answer.body)
    refute config["document"]["key"] == p.key
    assert config["token"]
    # The first session is over.
    assert state(ctx, p) == "denied"
    assert request(ctx, "POST", path, own, "").status == 403
    [pair | _] = String.split(cookie, ";")
    assert state(ctx, %{cookie: [{"Cookie", pair}]}) == "live"
    assert length(Drive.live(ctx.drive)) == 1
  end

  test "the page says goodbye only after a confirmed save", _ do
    page = File.read!("lib/perimetr_cloud/office/page.html")
    assert length(String.split(page, "words.saved")) == 2
    # All its words come from the translations.
    refute page =~ ~r/\p{Cyrillic}/u
    assert length(String.split(page, "/session-close")) == 2
    assert page =~ "if(ok&&turn===closing)await(bye=goodbye())"
    # Recovered edits are already in their copy: a page without edits has nothing to lose.
    assert page =~ "limit()"

    assert page =~
             "if(code==='saved'||code==='copies'||last.includes(code)||!edited&&(code==='live'||code==='copy'))return true"

    # Every notice of a room has its text, in every language.
    for code <-
          ~w(limit reopen reopen_copy copy_end copies_end stopped full copies await_peer denied pending conflict copy handoff retry),
        do: assert(code in Page.notices())

    config = &%{editorConfig: %{lang: &1}}

    for {lang, _} <- PerimetrBase.Locale.languages(), outside <- [false, true] do
      {html, _} = Page.render(config.(lang), "0a", "/back", outside)
      assert html =~ ~s(<html lang="#{lang}" dir="#{if lang == "ar", do: "rtl", else: "ltr"}">)
      refute html =~ "@@"
      if lang != "ru", do: refute(html =~ ~r/\p{Cyrillic}/u)
    end

    {html, _} = Page.render(config.("ru"), "0a", "/", true)
    assert html =~ "← Файлы" and html =~ "она у сотрудников" and html =~ "доступ забрали"
    refute html =~ "← Диск"
  end

  test "editable documents and PDF forms keep letters refused during lock or font waits", _ do
    page = File.read!("lib/perimetr_cloud/office/page.html")
    # Every editable document, not only PDF, and never a view-only page.
    assert page =~ "if(editMode&&!view)keepLetters()"
    # The engine drops keys while it fetches a PDF font, so the font comes first.
    assert page =~ "if(pdf)a.asc_loadFontsFromServer?.(['Open Sans'])"
    # A refused letter waits, and closing waits for it.
    assert page =~ "const done=enter.apply(a,x);if(done!==false)return done"
    assert page =~ "if(held.length);else if(modified||open())"
    # A click elsewhere must not carry the letters into another field.
    assert page =~
             "for(const type of ['pointerdown','mousedown'])w.addEventListener(type,press,true)"
  end

  ## Old formats

  @convert "/converter/from-file"

  defp convert(ctx, p, body \\ "") do
    own = @same ++ [{"Origin", ctx.origin} | p.cookie]
    answer = request(ctx, "POST", "/session-convert", own, body)
    assert answer.status == 200
    assert header(answer, "cache-control") == ["private, no-store"]
    Map.put(answer, :json, Jason.decode!(answer.body))
  end

  defp jobs,
    do: receive(do: ({:engine, "POST", @convert, _, body} -> [body | jobs()]), after: (0 -> []))

  defp old(ctx, name, data, result \\ docx("new")) do
    Drive.file(ctx.drive, "f1", name, data)
    put(ctx, @convert, {200, [], result})
    up(ctx)
  end

  test "an old file becomes one new file and the page goes on with it", ctx do
    old(ctx, "Отчёт.doc", Old.doc())
    p = open(ctx, "7")
    second = open(ctx, "8")
    assert p.config["convert"]["label"] == "Править в новом формате"
    [_, claims, _] = String.split(p.config["token"], ".")
    claims = claims |> Base.url_decode64!(padding: false) |> Jason.decode!()

    assert Map.delete(claims, "exp") ==
             Map.drop(p.config, ["token", "note", "convert", "unreadable"])

    # Two people at once make one file, and the second waits for the editor of the first.
    test = self()
    for x <- [p, second], do: spawn_link(fn -> send(test, {:made, x, convert(ctx, x)}) end)
    assert_receive {:made, first, a}, 5_000
    key = a.json["config"]["document"]["key"]
    put(ctx, "/doc/#{key}/c/", :socket)
    [cookie | rest] = header(a, "set-cookie") |> hd() |> String.split(";")
    [_, sid] = String.split(cookie, "=")
    new = %{first | key: key, sid: sid, cookie: [{"Cookie", cookie} | tl(first.cookie)]}
    ws = socket(ctx, new)
    assert hear(ws) == {:text, "first"}
    assert_receive {:made, _, b}, 20_000
    # The one who made it is not always the first one in it.
    notes = Enum.sort(for x <- [a, b], do: x.json["config"]["note"])
    assert ["Открыт файл «Отчёт.docx»" <> _, "Создан новый файл «Отчёт.docx»" <> _] = notes
    assert b.json["config"]["document"]["key"] == key
    assert [job] = jobs()
    assert job =~ Old.doc()
    assert Drive.get(ctx.drive, "new-1") == %{name: "Отчёт.docx", version: 1, data: docx("new")}
    assert Drive.get(ctx.drive, "f1") == %{name: "Отчёт.doc", version: 1, data: Old.doc()}

    # The answer carries a session for the new file. The old one is over.
    config = a.json["config"]
    assert config["editorConfig"]["mode"] == "edit"
    assert config["document"]["title"] == "Отчёт.docx"
    refute Map.has_key?(config, "convert")
    assert rest == [" Secure", " HttpOnly", " SameSite=Strict", " Path=/"]
    assert sid != first.sid
    assert state(ctx, new) == "live"
    refute a.body =~ sid
    refute a.body =~ "cap-"
    # A file of the new format has nothing to convert.
    assert convert(ctx, new).json["note"] =~ "изменились"
    assert length(Drive.calls(ctx.drive, :convert)) == 1
  end

  test "only the page itself converts", ctx do
    old(ctx, "a.doc", Old.doc())
    p = open(ctx, "7")
    own = [{"Origin", ctx.origin} | p.cookie]
    assert request(ctx, "POST", "/session-convert", own, "").status == 403
    assert request(ctx, "POST", "/session-convert", @same ++ p.cookie, "").status == 403
    assert request(ctx, "POST", "/session-convert", @same ++ own, "x").status == 403
    assert get(ctx, "/session-convert", @same ++ own).status == 403
    Drive.revoke(ctx.drive, p.cap)
    assert request(ctx, "POST", "/session-convert", @same ++ own, "").status == 403
    assert jobs() == []
  end

  test "macros are left out only after a warning", ctx do
    old(ctx, "a.ppt", Old.ppt(macros: 1), package("ppt/presentation.xml", "<p/>"))
    p = open(ctx, "7")

    assert %{"note" => note, "label" => "Создать без макросов", "macros" => true} =
             convert(ctx, p).json

    assert note =~ "макросы"
    assert jobs() == []
    assert Drive.calls(ctx.drive, :convert) == []
    assert convert(ctx, p, "macros").json["config"]["note"] =~ "Создан новый файл «a.pptx»"
  end

  test "a full folder and a full disk are named, not taken for a change", ctx do
    old(ctx, "a.doc", Old.doc())
    p = open(ctx, "7")

    for {reason, text} <- [
          too_many: "В папке уже #{PerimetrDrive.max_children()} файлов",
          no_space: "На сервере закончилось место"
        ] do
      Drive.next(ctx.drive, :convert, [{:error, reason}])
      json = convert(ctx, p).json
      assert json["note"] =~ text
      refute Map.has_key?(json, "config")
    end

    # With room again the same page goes on.
    assert convert(ctx, p).json["config"]["note"] =~ "Создан новый файл"
  end

  test "a failure leaves nothing and says so", ctx do
    old(ctx, "a.doc", Old.doc())
    p = open(ctx, "7")

    for answer <- [
          {500, [], ""},
          {200, [], "<html>"},
          {200, [], package("xl/workbook.xml", "<x/>")},
          {200, [], docx("x", extra: [{"word/vbaProject.bin", "x"}])}
        ] do
      put(ctx, @convert, answer)
      assert %{"note" => "Преобразовать не удалось" <> _} = json = convert(ctx, p).json
      refute Map.has_key?(json, "config")
    end

    assert Drive.calls(ctx.drive, :convert) == []
    assert state(ctx, p) == "live"
    assert length(jobs()) == 4

    # The right to write ends while the engine works.
    put(ctx, @convert, fn conn, _ ->
      Drive.change(ctx.drive, p.cap, write: false)
      Plug.Conn.send_resp(conn, 200, docx("x"))
    end)

    assert convert(ctx, p).json["note"] =~ "права изменились"
    assert convert(ctx, p).json["note"] =~ "нет права записи"
    assert Drive.get(ctx.drive, "new-1") == nil

    # The same with the file.
    Drive.change(ctx.drive, p.cap, write: true)

    put(ctx, @convert, fn conn, _ ->
      Drive.replace(ctx.drive, "f1", Old.doc())
      Plug.Conn.send_resp(conn, 200, docx("x"))
    end)

    assert convert(ctx, p).json["note"] =~ "права изменились"
    assert Drive.get(ctx.drive, "new-1") == nil
  end

  ## WebSocket

  defp socket(ctx, p, headers \\ nil, path \\ nil) do
    path = path || "/doc/#{p.key}/c/?EIO=4&transport=websocket" <> own_page(p)

    options = [
      mode: :passive,
      protocols: [:http1],
      transport_opts: [verify: :verify_none, log_level: :none, timeout: 3000]
    ]

    {:ok, conn} =
      Mint.HTTP.connect(:https, {127, 0, 0, 1}, ctx.port, options ++ [hostname: @host])

    headers = headers || [{"origin", ctx.origin} | p.cookie]
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:wss, conn, path, headers)
    {conn, parts} = until(conn, [], &Enum.any?(&1, fn part -> match?({:done, _}, part) end))

    status =
      Enum.find_value(parts, fn
        {:status, _, s} -> s
        _ -> nil
      end)

    if status == 101 do
      headers =
        Enum.find_value(parts, fn
          {:headers, _, h} -> h
          _ -> nil
        end)

      refute List.keymember?(headers, "sec-websocket-extensions", 0)
      {:ok, conn, ws} = Mint.WebSocket.new(conn, ref, status, headers)
      first = for {:data, _, d} <- parts, into: "", do: d

      {:ok, pid} =
        Agent.start_link(fn -> %{conn: conn, ref: ref, ws: ws, data: first, more: []} end)

      pid
    else
      status
    end
  end

  defp until(conn, all, done) do
    {:ok, conn, parts} = Mint.HTTP.recv(conn, 0, 5000)
    all = all ++ parts
    if done.(all), do: {conn, all}, else: until(conn, all, done)
  end

  defp say(pid, frame) do
    Agent.update(pid, fn s ->
      {:ok, ws, data} = Mint.WebSocket.encode(s.ws, frame)
      {:ok, conn} = Mint.WebSocket.stream_request_body(s.conn, s.ref, data)
      %{s | ws: ws, conn: conn}
    end)
  end

  # The next frame, or `:closed`.
  defp hear(pid), do: Agent.get_and_update(pid, &next/1)

  defp next(%{more: [frame | more]} = s), do: {frame, %{s | more: more}}

  defp next(s) do
    case Mint.WebSocket.decode(s.ws, s.data) do
      {:ok, ws, [frame | more]} ->
        {frame, %{s | ws: ws, data: "", more: more}}

      {:ok, ws, []} ->
        case Mint.WebSocket.recv(s.conn, 0, 3000) do
          {:ok, conn, parts} ->
            next(%{s | conn: conn, ws: ws, data: for({:data, _, d} <- parts, into: "", do: d)})

          {:error, conn, _, _} ->
            {:closed, %{s | conn: conn, ws: ws, data: ""}}
        end
    end
  end

  defp connected(ctx, user, opts \\ []) do
    p = open(ctx, user, opts)
    put(ctx, "/doc/#{p.key}/c/", :socket)
    ws = socket(ctx, p)
    assert hear(ws) == {:text, "first"}
    assert_receive {:socket, engine}, 3000
    Map.merge(p, %{ws: ws, engine: engine})
  end

  test "messages pass both ways and every one needs the rights", ctx do
    up(ctx)
    p = connected(ctx, "7")
    assert_received {:engine, "GET", "/doc/" <> _, headers, ""}
    assert headers["origin"] == ctx.origin
    assert headers["host"] == "#{@host}:#{ctx.port}"
    refute headers["cookie"]
    say(p.ws, {:text, "hello"})
    assert_receive {:frame, :text, "hello"}, 3000
    assert hear(p.ws) == {:text, "echo hello"}
    say(p.ws, {:binary, <<0, 255>>})
    assert hear(p.ws) == {:binary, "echo " <> <<0, 255>>}
    big = String.duplicate("я", 3_000_000)
    say(p.ws, {:text, big})
    assert_receive {:frame, :text, ^big}, 5000
    checks = length(Drive.calls(ctx.drive, :check))
    send(p.engine, {:push, {:text, "news"}})
    wait_for(fn -> length(Drive.calls(ctx.drive, :check)) > checks end)

    Drive.revoke(ctx.drive, p.cap)
    say(p.ws, {:text, "late"})
    assert_receive {:socket_closed, _}, 3000
    refute_received {:frame, :text, "late"}
  end

  test "revocation ends a silent editor, and the engine's words stop first", ctx do
    up(ctx)
    p = connected(ctx, "7")
    Drive.change(ctx.drive, p.cap, edit: false)
    send(p.engine, {:push, {:text, "secret"}})
    assert {:close, 1008, _} = hear(p.ws)
    assert_receive {:socket_closed, _}, 3000

    # Without any traffic the check every 15 s does it.
    q = connected(ctx, "7")
    Drive.revoke(ctx.drive, q.cap)

    # The page before may still be saying goodbye.
    monitors = fn -> Process.info(room_of(q), :monitors) end
    wait_for(fn -> match?({:monitors, [_]}, monitors.()) end)
    {:monitors, [process: relay]} = monitors.()
    send(relay, :watch)
    assert {:close, 1008, _} = hear(q.ws)
  end

  defp room_of(p) do
    [{pid, _}] = Registry.lookup(Office.Registry, {:room, p.key})
    pid
  end

  test "an edit is known here before the engine sees it", ctx do
    up(ctx)
    p = connected(ctx, "7")

    say(
      p.ws,
      {:text, ~s(42["message",{"type":"saveChanges","changes":"#{String.duplicate("x", 500)}"}])}
    )

    assert_receive {:frame, :text, _}, 3000
    assert state(ctx, p) == "saving"
  end

  defp packet(fields), do: "42" <> Jason.encode!(["message", fields])

  # Every message of the pages of the editor 10.0.0 that is no edit, with its real fields.
  defp service do
    auth = %{
      type: "auth",
      docid: "k",
      token: String.duplicate("t", 3000),
      user: %{id: "7-a", username: "Имя"},
      block: [],
      openCmd: %{c: "open", id: "k", format: "docx"},
      permissions: %{edit: true},
      supportAuthChangesAck: true
    }

    messages = [
      auth,
      %{type: "authChangesAck"},
      %{type: "getLock", block: ["0_12"]},
      %{type: "isSaveLock", syncChangesIndex: 4},
      %{type: "unSaveLock"},
      %{
        type: "unLockDocument",
        isSave: true,
        unlock: false,
        deleteIndex: nil,
        releaseLocks: true
      },
      %{type: "unLockDocument", isSave: false, unlock: true, deleteIndex: -1},
      %{type: "unLockDocument", isSave: true},
      %{type: "getMessages"},
      %{type: "message", message: ~s("type":"saveChanges")},
      %{type: "cursor", cursor: "12;AgAAADEA;0;1"},
      %{type: "clientLog", level: "error", msg: "x"},
      %{type: "extendSession", idletime: 1000},
      %{type: "forceSaveStart"},
      %{type: "rpc", responseKey: 1, data: %{type: "sendForm"}},
      %{type: "openDocument", message: %{c: "imgurls", id: "k", data: ["a.png"]}},
      %{type: "close"}
    ]

    ~w(1 2 3 5 6 2probe 3probe 40 41) ++
      ["40" <> Jason.encode!(%{data: auth, token: "t", session: nil})] ++
      ["40" <> Jason.encode!(%{token: "t"})] ++ Enum.map(messages, &packet/1)
  end

  test "an employee reads real names where the engine knows none" do
    labels = %{"7-aa" => "Мария Петрова", "10-bb" => "Ольга Ким (Ромашка)"}

    state =
      ~s(42["message",{"type":"connectState","participantsTimestamp":17670000000001,"participants":[) <>
        ~s({"id":"7-aa1","idOriginal":"7-aa","username":"Сотрудник","indexUser":1,"view":false},) <>
        ~s({"id":"10-bb2","idOriginal":"10-bb","username":"Клиент","indexUser":2,"view":false},) <>
        ~s({"id":"9-cc3","idOriginal":"9-cc","username":"Клиент"}],"waitAuth":false}])

    named = Relay.with_names(state, labels)

    assert named ==
             state
             |> String.replace(
               ~s("7-aa","username":"Сотрудник"),
               ~s("7-aa","username":"Мария Петрова")
             )
             |> String.replace(
               ~s("10-bb","username":"Клиент"),
               ~s|"10-bb","username":"Ольга Ким (Ромашка)"|
             )

    chat =
      ~s(42["message",{"type":"message","messages":[{"useridoriginal":"10-bb","username":"Клиент","message":"да"}]}])

    assert Relay.with_names(chat, labels) =~ "Ольга Ким (Ромашка)"

    # Nothing else is touched, not even a text about names or one that is no JSON.
    for text <- [
          ~s(42["message",{"type":"saveChanges","changes":["username"]}]),
          ~s(42["message",{"type":"message","username":"Клиент"}]),
          ~s(42["message",{"username":),
          ~s(451-["username"]),
          "3",
          ""
        ],
        do: assert(Relay.with_names(text, labels) == text)
  end

  test "only what is known to be no edit does not count as one" do
    for text <- service(), do: assert({text, Relay.change?(text)} == {text, false})
    save = ~s("type":"saveChanges","changes":"[]")
    long = String.duplicate("x", 70_000)

    for text <- [
          packet(%{type: "saveChanges", changes: "[]"}),
          ~s(42["message",{#{save}}]),
          # The same for the engine, however it is written.
          ~s(42["message",{"changes":"#{String.duplicate("x", 200)}","type":"saveChanges"}]),
          ~s(42["message",{"type" :"saveChanges","changes":"[]"}]),
          ~s(42 ["message", {"type": "saveChanges"}]),
          ~S(42["message",{"type":"save\u0043hanges","changes":"[]"}]),
          ~S(42["message",{"typ\u0065":"saveChanges","changes":"[]"}]),
          ~s(42["message",{"type":"cursor",#{save}}]),
          ~s(42["message",{"changes":"#{long}","type":"saveChanges"}]),
          ~s(42/,["message",{#{save}}]),
          ~s(421["message",{#{save}}]),
          ~s(451-["message",{"type":"cursor","changes":{"_placeholder":true,"num":0}}]),
          "40" <> Jason.encode!(%{data: %{type: "saveChanges", changes: "[]"}}),
          "40/x," <> Jason.encode!(%{}),
          # Takes back what was saved in the engine.
          packet(%{type: "unLockDocument", isSave: true, deleteIndex: 3}),
          ~s(42["message",{"type":"unLockDocument","deleteIndex":null,"deleteIndex":3}]),
          # Unknown, too long or no message at all.
          packet(%{type: "somethingNew"}),
          packet(%{text: "without a type"}),
          packet(~s({#{save}})),
          packet(%{type: "message", message: long}),
          ~s(42["message",{"type":"cursor"},{#{save}}]),
          ~s(42["other",{"type":"cursor"}]),
          ~s(42["message",{"type":"cursor"}),
          <<"42[\"message\",{\"type\":\"cursor\",\"cursor\":\"", 255, "\"}]">>,
          "bNDJb",
          "x",
          ""
        ],
        do: assert({text, Relay.change?(text)} == {text, true})
  end

  test "service messages leave the state of the page alone, on both ways", ctx do
    up(ctx)
    p = connected(ctx, "7")
    # The answers to the pings are ours.
    count = Enum.count(service(), &(&1 != "3"))

    for text <- service(), do: say(p.ws, {:text, text})
    for _ <- 1..count, do: assert_receive({:frame, :text, _}, 3000)
    assert state(ctx, p) == "live"

    q = entered(ctx, open(ctx, "8"), :poll)
    say_all(q, service())
    assert state(ctx, q) == "live"

    # One edit among them is enough.
    hidden = ~s(42["message",{"changes":"[]","type" : "saveChanges"}])
    say_all(q, service() ++ [hidden, "3"])
    assert state(ctx, q) == "saving"
  end

  test "a binary message is no service message", ctx do
    up(ctx)
    p = connected(ctx, "7")
    say(p.ws, {:binary, packet(%{type: "cursor"})})
    assert_receive {:frame, :binary, _}, 3000
    assert state(ctx, p) == "saving"
  end

  test "a WebSocket only for the own document from the own page", ctx do
    up(ctx)
    p = open(ctx, "7")
    put(ctx, "/doc/#{p.key}/c/", :socket)
    cookie = {"cookie", "__Host-PerimetrDocs-0=" <> p.sid}

    for headers <- [
          [cookie],
          [cookie, {"origin", "https://other"}],
          [{"origin", ctx.origin}],
          [cookie, {"origin", ctx.site}]
        ],
        do: assert(socket(ctx, p, headers) == 403)

    assert socket(ctx, %{p | key: "other"}) == 403
    refute_received {:socket, _}
    # The engine refuses.
    :ets.delete(ctx.table, "/doc/#{p.key}/c/")
    assert hear(socket(ctx, p)) in [:closed, {:close, 1000, ""}, {:close, 1000, nil}]
  end

  test "the end of either side ends the other", ctx do
    up(ctx)
    p = connected(ctx, "7")
    send(p.engine, :close)
    assert {:close, 1000, _} = hear(p.ws)
    q = connected(ctx, "8", edit: false)
    say(q.ws, :close)
    assert_receive {:socket_closed, _}, 3000
    assert_receive {:socket_closed, _}, 3000
  end

  ## A lost connection

  # A page whose editor is in the document, with a WebSocket or, as `:poll`, without.
  # `read` is the number of messages that it has got from the engine.
  defp entered(ctx, p, way \\ :ws) do
    put(ctx, "/doc/#{p.key}/c/", :engine)
    p = connect(ctx, p, way)
    assert_receive {:socket, engine}, 3_000
    p = Map.merge(p, %{engine: engine, read: 0})
    say_all(p, ["40" <> Jason.encode!(%{token: "t", seen: 0})])
    assert_receive {:said, ^engine, "40" <> _}, 3_000
    push(p, ~s(40{"sid":"x"}))
    assert hear_all(p, 1) == [~s(40{"sid":"x"})]
    send_all(p, [%{type: "auth", mode: "edit", permissions: %{edit: true}}])
    assert_receive {:said, ^engine, ~s(42["message",{"type":"auth") <> _}, 3_000
    message(p, auth("S" <> p.key))
    assert [%{"type" => "auth"}] = hear_all(p, 1)
    %{p | read: 1}
  end

  defp auth(session) do
    person = &%{id: &1 <> "1", idOriginal: &1, username: &1, view: false}

    %{
      type: "auth",
      result: 1,
      sessionId: session,
      indexUser: 1,
      participants: [person.("me"), person.("other")],
      messages: [%{message: "hi"}],
      locks: %{a: %{user: "me1"}},
      jwt: "secret"
    }
  end

  defp connect(ctx, p, :ws) do
    ws = socket(ctx, p)
    assert {:text, "0" <> _} = hear(ws)
    Map.merge(p, %{way: :ws, ws: ws, ctx: ctx})
  end

  defp connect(ctx, p, :poll) do
    %{status: 200, body: "0" <> json} = get(ctx, poll_path(p), p.cookie)

    assert %{"sid" => id, "upgrades" => ["websocket"], "pingInterval" => 25_000} =
             Jason.decode!(json)

    # Of two equal names a browser takes the last one, `Jason` the first.
    for name <- ~w(sid upgrades), do: assert(length(String.split(json, ~s("#{name}":))) == 2)

    Map.merge(p, %{way: :poll, id: id, ctx: ctx})
  end

  defp poll_path(p), do: "/doc/#{p.key}/c/?EIO=4&transport=polling" <> own_page(p)
  defp own_page(p), do: if(p[:name], do: "&page=" <> p.name, else: "")

  # As the editor writes them: the type comes first.
  defp text(%{type: type} = fields) do
    "{" <> rest = Jason.encode!(Map.delete(fields, :type))
    rest = if rest == "}", do: rest, else: "," <> rest
    ~s(42["message",{"type":"#{type}") <> rest <> "]"
  end

  defp push(p, text), do: send(p.engine, {:push, {:text, text}})
  defp message(p, fields), do: push(p, text(fields))
  defp send_all(p, list), do: say_all(p, Enum.map(list, &text/1))
  defp say_all(%{way: :ws} = p, list), do: for(text <- list, do: say(p.ws, {:text, text}))

  defp say_all(%{way: :poll} = p, list) do
    own = [{"Origin", p.ctx.origin} | p.cookie]
    path = poll_path(p) <> "&sid=" <> p.id
    assert %{status: 200, body: "ok"} = request(p.ctx, "POST", path, own, Enum.join(list, "\x1e"))
  end

  # The next messages, decoded.
  defp hear_all(p, count), do: p |> texts(count) |> Enum.map(&decoded/1)
  defp texts(_, 0), do: []

  defp texts(%{way: :ws} = p, count) do
    case hear(p.ws) do
      {:text, text} -> [text | texts(p, count - 1)]
      other -> [other]
    end
  end

  # One answer may have more than what was asked for.
  defp texts(%{way: :poll} = p, count) do
    case Process.get({:texts, p.id}, []) do
      [text | rest] ->
        Process.put({:texts, p.id}, rest)
        [text | texts(p, count - 1)]

      [] ->
        answer = get(p.ctx, poll_path(p) <> "&sid=" <> p.id, p.cookie)
        Process.put({:texts, p.id}, String.split(answer.body, "\x1e"))
        if answer.status == 200, do: texts(p, count), else: [answer.status]
    end
  end

  defp decoded(~s(42["message") <> _ = text) do
    "42" <> json = text
    json |> Jason.decode!() |> List.last()
  end

  defp decoded(text), do: text

  # The line goes dead, without a word from the browser.
  defp cut(%{way: :ws} = p) do
    Agent.update(p.ws, fn s ->
      :ssl.close(s.conn.socket)
      s
    end)

    wait_for(fn -> match?([_], keepers(p)) end)
  end

  defp cut(p), do: p

  defp keepers(p) do
    for {_, pid, _, [PerimetrCloud.Office.Keeper]} <-
          DynamicSupervisor.which_children(PerimetrCloud.Office.RoomSupervisor),
        pid in PerimetrCloud.Office.Line.holders(p.sid),
        do: pid
  end

  # The same page connects once more and is let in with its old session.
  defp back(ctx, p, way, seen \\ nil) do
    p = connect(ctx, p, way)
    say_all(p, ["40" <> Jason.encode!(%{token: "t", seen: seen || p.read})])
    assert [~s(40{"sid":) <> _] = hear_all(p, 1)
    ask = %{type: "auth", sessionId: "S" <> p.key, mode: "edit", permissions: %{edit: true}}
    send_all(p, [ask])
    assert [%{"type" => "auth"} = auth] = hear_all(p, 1)
    Map.merge(p, %{auth: auth, read: p.read + 1})
  end

  defp edit(n),
    do: %{type: "saveChanges", changes: [n], syncChangesIndex: n, endSaveChanges: true}

  defp receipt(n), do: %{type: "unSaveLock", index: n, time: 1, syncChangesIndex: n}

  # What a browser keeps of these answers, and sends with every request of each page.
  defp jar(answers) do
    for(answer <- answers, cookie <- header(answer, "set-cookie"), do: cookie)
    |> Enum.reduce(%{}, fn cookie, all ->
      [pair | rest] = String.split(cookie, "; ")
      [name, value] = String.split(pair, "=")
      if "Max-Age=0" in rest, do: Map.delete(all, name), else: Map.put(all, name, value)
    end)
  end

  defp sent(jar), do: [{"Cookie", Enum.map_join(jar, "; ", fn {k, v} -> k <> "=" <> v end)}]

  defp named(page) do
    case Regex.run(~r/const page='([0-9a-f]+)'/, page.body) do
      [_, name] -> name
      _ -> nil
    end
  end

  for way <- [:ws, :poll] do
    test "two documents of one browser each keep their own connection: #{way}", ctx do
      up(ctx)
      Drive.file(ctx.drive, "f2", "Второй.docx", docx("second"))
      # The third is the first document once more, to read it.
      pages =
        for {file, opts} <- [{"f1", []}, {"f2", []}, {"f1", [edit: false]}],
            do: open(ctx, "7", [file: file] ++ opts)

      jar = jar(Enum.map(pages, & &1.page))
      [p, q, r] = for p <- pages, do: Map.merge(p, %{cookie: sent(jar), name: named(p.page)})
      ask = fn p -> get(ctx, "/session-state", @same ++ [{"X-Page", p.name} | p.cookie]) end

      [p, q] = for p <- [p, q], do: entered(ctx, p, unquote(way))
      for p <- [p, q, r], do: assert(ask.(p).body == "live")
      # The files of the engine for both.
      for p <- [p, q] do
        path = "/cache/files/data/#{p.key}/Editor.bin/Editor.bin"
        put(ctx, path, {200, [], p.key})
        assert get(ctx, path, p.cookie).body == p.key
      end

      cut(p)
      message(p, edit(1))
      p = back(ctx, p, unquote(way))
      assert [%{"changes" => [1]}] = hear_all(p, 1)
      cut(q)
      q = back(ctx, q, unquote(way))

      # One of them is closed, and that is the end of this one only.
      Drive.revoke(ctx.drive, p.cap)
      wait_for(fn -> ask.(p).body == "denied" end)
      for p <- [q, r], do: assert(ask.(p).body == "live")
      message(q, edit(2))
      assert [%{"changes" => [2]}] = hear_all(q, 1)
    end
  end

  test "the next page takes the cookies of sessions away that are over, and no others", ctx do
    up(ctx)
    p = open(ctx, "7")
    over = %{"__Host-PerimetrDocs-0b" => String.duplicate("a", 48), "other" => "b"}
    jar = Map.merge(jar([p.page]), over)
    cap = Drive.grant(ctx.drive, "f1", "8", edit: false)
    page = launch(ctx, cap, [{"Origin", ctx.site} | sent(jar)])
    assert page.status == 200
    gone = "__Host-PerimetrDocs-0b=; Secure; HttpOnly; SameSite=Strict; Path=/; Max-Age=0"
    assert [_, _] = cookies = header(page, "set-cookie")
    assert gone in cookies
    later = sent(Map.merge(jar([p.page, page]), %{"other" => "b"}))
    ask = fn headers -> get(ctx, "/session-state", headers ++ later) end
    assert ask.(@same ++ [{"X-Page", named(p.page)}]).body == "live"
    assert ask.(@same ++ [{"X-Page", named(page)}]).body == "live"
    # A page whose session is gone still learns that it is over.
    assert ask.(@same ++ [{"X-Page", "0b"}]).body == "denied"
    # Without a proper name nobody knows which of the two is meant.
    for name <- ["x", "../0b", String.duplicate("a", 33)],
        do: assert(ask.(@same ++ [{"X-Page", name}]).status == 403)

    assert ask.([{"X-Page", "0b"}]).status == 403
  end

  for {first, second} <- [ws: :ws, poll: :poll, ws: :poll, poll: :ws] do
    test "who lost the connection goes on where they were: #{first}, then #{second}", ctx do
      up(ctx)
      p = entered(ctx, open(ctx, "7"), unquote(first))
      %{engine: engine} = p
      message(p, edit(1))
      assert [%{"changes" => [1]}] = hear_all(p, 1)
      # Sent, but the page has not read it, and the next ones come when it is away.
      message(p, edit(2))
      cut(p)
      message(p, %{type: "cursor", messages: []})
      message(p, edit(3))
      push(p, "2")
      assert_receive {:said, ^engine, "3"}, 3_000

      p = back(ctx, %{p | read: 2}, unquote(second))
      assert p.auth["sessionId"] == "S" <> p.key
      assert Enum.map(p.auth["participants"], & &1["id"]) == ["me1", "other1"]
      # The chat and the key are not repeated, and about the locks the engine is asked.
      for name <- ~w(messages jwt locks), do: refute(is_map_key(p.auth, name))
      assert_receive {:said, ^engine, ~s(42["message",{"type":"getLock","block":[]}])}, 3_000
      assert [%{"changes" => [2]}, %{"changes" => [3]}] = hear_all(p, 2)

      # From here on everything passes as before, on the same connection to the engine.
      send_all(p, [%{type: "isSaveLock", syncChangesIndex: 3}, edit(4)])
      assert_receive {:said, ^engine, ~s(42["message",{"type":"isSaveLock") <> _}, 3_000
      assert_receive {:said, ^engine, ~s(42["message",{"type":"saveChanges") <> _}, 3_000
      message(p, receipt(4))
      assert [%{"type" => "unSaveLock"}] = hear_all(p, 1)
      refute_received {:socket, _}
      refute_received {:socket_closed, _}
    end
  end

  defp resave(n), do: Map.merge(edit(n), %{reSave: 2})
  # Its order in the message of the editor.
  defp resaved(n),
    do: String.replace_suffix(text(Map.delete(resave(n), :reSave)), "}]", ~s(,"reSave":2}]))

  for way <- [:ws, :poll] do
    test "only the editor with the same session of the engine returns to a line: #{way}", ctx do
      up(ctx)

      for {asked, n} <- Enum.with_index([%{sessionId: "Sother"}, %{sessionId: nil}, %{}]) do
        file = "own#{n}"
        Drive.file(ctx.drive, file, "Файл #{n}.docx", docx("start"))
        p = entered(ctx, open(ctx, "7", file: file), unquote(way))
        %{engine: engine} = p
        cut(p)
        message(p, edit(2))

        p = connect(ctx, p, unquote(way))
        say_all(p, ["40" <> Jason.encode!(%{token: "t", seen: 1})])
        assert [~s(40{"sid":) <> _] = hear_all(p, 1)
        send_all(p, [Map.merge(%{type: "auth", mode: "edit", permissions: %{edit: true}}, asked)])

        # Nothing of what waited, and no word to the engine: this line is over.
        assert [end_] = hear_all(p, 1)
        assert end_ == 403 or match?({:close, _, _}, end_)
        assert_receive {:socket_closed, ^engine}, 3_000
        refute_received {:said, ^engine, ~s(42["message",{"type":"getLock") <> _}
      end
    end
  end

  # As when the browser is gone and a colleague types before that is known here.
  defp cut_while(%{way: :ws} = p, work) do
    [pid] = PerimetrCloud.Office.Line.holders(p.sid)
    :ok = :sys.suspend(pid)
    Agent.update(p.ws, &(:ssl.close(&1.conn.socket) && &1))
    Process.sleep(100)
    work.()
    Process.sleep(100)
    :ok = :sys.resume(pid)
    wait_for(fn -> match?([_], keepers(p)) end)
  end

  test "a word of a colleague at the moment of the loss arrives, and those after it", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"))
    %{engine: engine} = p
    cut_while(p, fn -> message(p, edit(2)) end)
    message(p, edit(3))
    # The engine still gets its answers.
    push(p, "2")
    assert_receive {:said, ^engine, "3"}, 3_000

    p = back(ctx, p, :ws)
    assert [%{"changes" => [2]}, %{"changes" => [3]}] = hear_all(p, 2)
    send_all(p, [%{type: "isSaveLock", syncChangesIndex: 3}])
    assert_receive {:said, ^engine, ~s(42["message",{"type":"isSaveLock") <> _}, 3_000
    message(p, %{type: "saveLock", saveLock: false})
    assert [%{"type" => "saveLock", "saveLock" => false}] = hear_all(p, 1)
    refute_received {:socket, _}
  end

  test "the end of the engine at the moment of the loss leaves nobody waiting", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"))
    [pid] = PerimetrCloud.Office.Line.holders(p.sid)
    :ok = :sys.suspend(pid)
    Agent.update(p.ws, &(:ssl.close(&1.conn.socket) && &1))
    Process.sleep(100)
    Process.exit(p.engine, :kill)
    Process.sleep(100)
    :ok = :sys.resume(pid)
    wait_for(fn -> not Process.alive?(pid) end)
    Process.sleep(100)
    # Not even a process that has got no line.
    assert DynamicSupervisor.which_children(PerimetrCloud.Office.RoomSupervisor)
           |> Enum.filter(&match?({_, _, _, [PerimetrCloud.Office.Keeper]}, &1)) == []
  end

  test "what had to wait for a browser without WebSocket goes along to its WebSocket", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"), :poll)
    %{engine: engine} = p
    long = &Map.put(edit(&1), :text, String.duplicate("x", 1_500_000))
    # Nobody asks for them, so the third one has to wait.
    for n <- 1..3, do: message(p, long.(n))
    [keeper] = keepers(p)
    wait_for(fn -> :sys.get_state(keeper).more != nil end)

    ws = socket(ctx, p, nil, "/doc/#{p.key}/c/?EIO=4&transport=websocket&sid=#{p.id}")
    say(ws, {:text, "2probe"})
    assert hear(ws) == {:text, "3probe"}
    say(ws, {:text, "5"})
    p = Map.merge(p, %{way: :ws, ws: ws})
    message(p, edit(4))
    assert [[1], [2], [3], [4]] = for(%{"changes" => c} <- hear_all(p, 4), do: c)
    send_all(p, [%{type: "cursor"}])
    assert_receive {:said, ^engine, ~s(42["message",{"type":"cursor") <> _}, 3_000
  end

  test "edits that the engine has are not written twice", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"))
    %{engine: engine} = p
    send_all(p, [edit(5)])
    assert_receive {:said, ^engine, ~s(42["message",{"type":"saveChanges") <> _}, 3_000
    cut(p)
    message(p, receipt(5))
    message(p, edit(6))
    p = back(ctx, p, :ws)
    # Not before the receipt: it would take them for a part of its own.
    send_all(p, [%{type: "isSaveLock", syncChangesIndex: 4}])
    assert [%{"type" => "saveLock", "saveLock" => false}] = hear_all(p, 1)
    say_all(p, [resaved(5)])
    assert [%{"type" => "unSaveLock", "index" => 5}, %{"changes" => [6]}] = hear_all(p, 2)
    send_all(p, [%{type: "cursor", cursor: "1"}])
    assert_receive {:said, ^engine, ~s(42["message",{"type":"cursor") <> _}, 3_000
    refute_received {:said, _, ~s(42["message",{"type":"saveChanges") <> _}
    refute_received {:said, _, ~s(42["message",{"type":"isSaveLock") <> _}
  end

  test "a receipt that comes only after the return ends the same way", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"))
    %{engine: engine} = p
    send_all(p, [edit(5)])
    assert_receive {:said, ^engine, ~s(42["message",{"type":"saveChanges") <> _}, 3_000
    cut(p)
    p = back(ctx, p, :ws)
    send_all(p, [%{type: "isSaveLock", syncChangesIndex: 4}])
    assert [%{"type" => "saveLock"}] = hear_all(p, 1)
    say_all(p, [resaved(5)])
    message(p, receipt(5))
    assert [%{"type" => "unSaveLock", "index" => 5}] = hear_all(p, 1)
    refute_received {:said, _, ~s(42["message",{"type":"saveChanges") <> _}
  end

  test "edits that never arrived are sent again and arrive", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"))
    %{engine: engine} = p
    message(p, %{type: "saveLock", saveLock: false})
    assert [%{"type" => "saveLock"}] = hear_all(p, 1)
    # The page sends them into the dead line.
    cut(p)
    p = back(ctx, %{p | read: 2}, :ws)
    send_all(p, [%{type: "isSaveLock", syncChangesIndex: 4}])
    assert_receive {:said, ^engine, ~s(42["message",{"type":"isSaveLock") <> _}, 3_000
    say_all(p, [resaved(5)])
    assert_receive {:said, ^engine, ~s(42["message",{"type":"saveChanges") <> _}, 3_000
    assert state(ctx, p) == "saving"
  end

  test "a turn to save that the page never heard of is given back", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"))
    %{engine: engine} = p
    cut(p)
    message(p, %{type: "saveLock", saveLock: false})
    message(p, edit(3))
    p = back(ctx, p, :ws)
    assert_receive {:said, ^engine, ~s(42["message",{"type":"unSaveLock"}])}, 3_000
    message(p, %{type: "unSaveLock", index: -1, time: -1, syncChangesIndex: -1})
    message(p, edit(4))
    # Neither the turn nor the answer is for the page.
    assert [%{"changes" => [3]}, %{"changes" => [4]}] = hear_all(p, 2)
  end

  test "who came and went meanwhile is told in its order", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"))

    people =
      &%{type: "connectState", participantsTimestamp: &1, participants: &2, waitAuth: &1 == 2}

    message(p, people.(1, [%{id: "me1"}]))
    assert [%{"type" => "connectState"}] = hear_all(p, 1)
    cut(p)
    message(p, people.(2, [%{id: "me1"}, %{id: "new1"}]))
    p = back(ctx, %{p | read: 2}, :ws)
    # The editor has to see somebody come: then it lets them in.
    assert p.auth["participants"] == [%{"id" => "me1"}]
    assert [%{"waitAuth" => true, "participants" => [_, %{"id" => "new1"}]}] = hear_all(p, 1)
  end

  test "a second loss before the page has read anything loses nothing", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"))
    cut(p)
    message(p, edit(2))
    q = back(ctx, p, :ws)
    # It has read the answer, but not the edit after it.
    cut(q)
    message(p, edit(3))
    r = back(ctx, q, :ws)
    assert [%{"changes" => [2]}, %{"changes" => [3]}] = hear_all(r, 2)
  end

  test "a page that is back before its old connection is known to be dead takes it over", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"))
    message(p, edit(2))
    q = back(ctx, p, :ws)
    assert [%{"changes" => [2]}] = hear_all(q, 1)
    refute_received {:socket, _}
    refute_received {:socket_closed, _}
    assert hear_all(p, 2) |> List.last() |> elem(0) == :close
  end

  test "nobody is waited for longer than 20 seconds", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"))
    cut(p)
    [keeper] = keepers(p)
    assert PerimetrCloud.Office.Line.wait() == 20_000
    {timer, :over} = :sys.get_state(keeper).gone
    refute_receive {:socket_closed, _}, 200
    send(keeper, {:gone, make_ref(), :over})
    send(keeper, {:gone, timer, :over})
    assert_receive {:socket_closed, _}, 3_000
    # The page starts a new connection and asks the engine itself, as before.
    p = connect(ctx, p, :ws)
    assert_receive {:socket, _}, 3_000
    say_all(p, [~s(40{"token":"t","seen":1})])
    assert_receive {:said, _, ~s(40{"token":"t","seen":1})}, 3_000
  end

  test "who leaves is not waited for", ctx do
    up(ctx)
    own = fn p -> @same ++ [{"Origin", ctx.origin} | p.cookie] end

    # The goodbye comes before the end of the connection, or after it.
    p = entered(ctx, open(ctx, "7", edit: false))
    assert request(ctx, "POST", "/session-close", own.(p), "").body == "ok"
    Agent.update(p.ws, &(:ssl.close(&1.conn.socket) && &1))
    assert_receive {:socket_closed, _}, 3_000
    assert keepers(p) == []

    q = entered(ctx, open(ctx, "8", edit: false))
    cut(q)
    assert request(ctx, "POST", "/session-close", own.(q), "").body == "ok"
    assert_receive {:socket_closed, _}, 3_000

    # Who stays after all is waited for again.
    r = entered(ctx, open(ctx, "7", edit: false))
    assert request(ctx, "POST", "/session-close", own.(r), "").body == "ok"
    send_all(r, [%{type: "cursor"}])
    assert_receive {:said, _, ~s(42["message",{"type":"cursor") <> _}, 3_000
    cut(r)
    refute_receive {:socket_closed, _}, 200
  end

  for way <- [:ws, :poll] do
    test "a right that is lost ends the waiting at once, and nobody returns: #{way}", ctx do
      up(ctx)
      p = entered(ctx, open(ctx, "7"), unquote(way))
      cut(p)
      message(p, edit(2))
      refute_receive {:socket_closed, _}, 200
      Drive.revoke(ctx.drive, p.cap)
      # Every change of a right asks for this.
      Rooms.recheck()
      assert_receive {:socket_closed, _}, 3_000
      assert keepers(p) == []
      assert socket(ctx, p) == 403
      assert get(ctx, poll_path(p), p.cookie).status == 403
      refute_received {:socket, _}
    end
  end

  test "a right that is lost at the same moment as the connection keeps nobody", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"))
    Drive.revoke(ctx.drive, p.cap)
    Agent.update(p.ws, &(:ssl.close(&1.conn.socket) && &1))
    assert_receive {:socket_closed, _}, 3_000
    wait_for(fn -> keepers(p) == [] end)
  end

  test "a page that is away gets only what it is owed, and no endless amount", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"))
    cut(p)
    for n <- 1..3, do: message(p, Map.put(edit(n), :text, String.duplicate("x", 1_000_000)))
    assert_receive {:socket_closed, _}, 3_000

    # A gap in what is known of a page closes with its next sign.
    q = entered(ctx, open(ctx, "8"))
    message(q, Map.put(edit(1), :text, String.duplicate("x", 3_000_000)))
    assert [_] = hear_all(q, 1)
    cut(q)
    r = connect(ctx, q, :ws)
    say_all(r, [~s(40{"seen":1})])
    assert [{:close, _, _}] = hear_all(r, 1)
    assert_receive {:socket_closed, _}, 3_000
  end

  test "a browser without WebSocket that is gone is waited for, and then not", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"), :poll)
    [keeper] = keepers(p)

    pause = fn ->
      {timer, :pause} = :sys.get_state(keeper).gone
      send(keeper, {:gone, timer, :pause})
      {timer, :over} = :sys.get_state(keeper).gone
      timer
    end

    timer = pause.()
    message(p, edit(2))
    assert [%{"changes" => [2]}] = hear_all(p, 1)
    # It was there.
    send(keeper, {:gone, timer, :over})
    refute_receive {:socket_closed, _}, 200
    send(keeper, {:gone, pause.(), :over})
    assert_receive {:socket_closed, _}, 3_000
  end

  test "a browser that began without WebSocket goes on with one", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"), :poll)
    %{engine: engine} = p
    waiting = Task.async(fn -> hear_all(p, 1) end)
    Process.sleep(200)
    path = "/doc/#{p.key}/c/?EIO=4&transport=websocket&sid=#{p.id}"
    ws = socket(ctx, p, nil, path)
    say(ws, {:text, "2probe"})
    assert hear(ws) == {:text, "3probe"}
    assert Task.await(waiting) == ["6"]
    message(p, edit(2))
    say(ws, {:text, "5"})
    q = %{p | way: :ws} |> Map.put(:ws, ws)
    assert [%{"changes" => [2]}] = hear_all(q, 1)
    send_all(q, [%{type: "cursor"}])
    assert_receive {:said, ^engine, ~s(42["message",{"type":"cursor") <> _}, 3_000
    refute_received {:socket, _}
    # Somebody else's connection is out of reach.
    assert get(ctx, poll_path(p) <> "&sid=" <> p.id, p.cookie).status == 403
  end

  test "every other way to the connection of the document is closed", ctx do
    up(ctx)
    p = entered(ctx, open(ctx, "7"), :poll)
    own = [{"Origin", ctx.origin} | p.cookie]
    flush()

    for path <- [
          "/doc/#{p.key}/c/",
          "/doc/#{p.key}/c/?EIO=4&transport=%70olling",
          "/doc/#{p.key}/c/?EIO=4&transport=polling&sid=other"
        ] do
      assert get(ctx, path, own).status == 403
      assert request(ctx, "POST", path, own, "2").status == 403
    end

    refute_received {:engine, _, _, _, _}
  end

  ## What the engine asks of us

  defp inside(ctx, method, path, headers \\ [], body \\ nil),
    do:
      PerimetrCloud.Office.Http.request(
        Path.join(ctx.home, "run/gateway.sock"),
        method,
        path,
        headers,
        body
      )

  defp tail(p),
    do:
      p.config["editorConfig"]["callbackUrl"]
      |> URI.parse()
      |> Map.fetch!(:path)
      |> String.replace_prefix("/out/", "")

  defp callback(ctx, p, message, opts \\ []) do
    claims = %{
      payload: Map.merge(%{key: p.key}, message),
      exp: System.os_time(:second) + (opts[:left] || 60)
    }

    token = Jwt.sign(claims, opts[:key] || secret())

    {:ok, 200, _, body} =
      inside(
        ctx,
        "POST",
        "/out/" <> tail(p),
        [{"authorization", "Bearer " <> token}],
        opts[:body] || "{}"
      )

    Jason.decode!(body)["error"]
  end

  defp result(ctx, p, data, name \\ "output.docx") do
    path = "/cache/files/data/#{p.key}_1/#{name}"
    put(ctx, path, {200, [], data})

    %{
      status: 6,
      users: [p.config["editorConfig"]["user"]["id"]],
      url: ctx.origin <> path <> "?md5=x&expires=1"
    }
  end

  test "the engine reads the document through the inner socket", ctx do
    data = docx("text", extra: [{"a.bin", :crypto.strong_rand_bytes(2_500_000)}])
    Drive.file(ctx.drive, "f1", "a.docx", data)
    up(ctx)
    p = open(ctx, "7")
    assert {:ok, 200, headers, ^data} = inside(ctx, "GET", "/in/#{tail(p)}.docx")
    assert {"content-length", to_string(byte_size(data))} in headers

    for path <- [
          "/in/#{p.key}/x.docx",
          "/in/other/x.docx",
          "/out/#{tail(p)}",
          "/in/#{tail(p)}/x",
          "/",
          "/start"
        ],
        do: assert({:ok, 403, _, ""} = inside(ctx, "GET", path))

    assert Bitwise.band(File.stat!(Path.join(ctx.home, "run/gateway.sock")).mode, 0o077) == 0
    assert Bitwise.band(File.stat!(Path.join(ctx.home, "run")).mode, 0o777) == 0o700
    Drive.revoke(ctx.drive, p.cap)
    assert {:ok, 403, _, ""} = inside(ctx, "GET", "/in/#{tail(p)}.docx")
  end

  test "a document that ends in the middle is an error for the engine", ctx do
    Drive.file(
      ctx.drive,
      "f1",
      "a.docx",
      docx("x", extra: [{"a.bin", :crypto.strong_rand_bytes(2_500_000)}])
    )

    up(ctx)
    p = open(ctx, "7")
    Drive.next(ctx.drive, :read, [:ok, {:error, :forbidden}])
    assert {:error, _} = inside(ctx, "GET", "/in/#{tail(p)}.docx")
  end

  @tag :capture_log
  test "a result for a person outside carries the outside name of the editor", ctx do
    up(ctx)
    p = open(ctx, "7")

    outside = fn m ->
      %{m | url: String.replace(m.url, ctx.origin, "https://docs.example.org")}
    end

    # Nobody told of such a name.
    assert callback(ctx, p, outside.(result(ctx, p, docx("one")))) == 1

    missing = Path.join(ctx.home, "missing")

    start_supervised!(
      {PerimetrCloud.External,
       %{
         server: "127.0.0.1",
         port: 9,
         site: "cloud.example.org",
         docs: "docs.example.org",
         cert: missing,
         key: missing,
         server_cert: missing,
         spare: 1,
         rate: nil,
         pages: nil
       }}
    )

    assert callback(ctx, p, outside.(result(ctx, p, docx("two")))) == 0

    other = %{
      result(ctx, p, docx("three"))
      | url: "https://cloud.example.org/cache/files/data/#{p.key}_1/output.docx?md5=x"
    }

    assert callback(ctx, p, other) == 1

    stop_supervised!(PerimetrCloud.External)
    assert callback(ctx, p, outside.(result(ctx, p, docx("four")))) == 1
  end

  test "each address opens only the documents of its own people", ctx do
    up(ctx)
    employee = Drive.grant(ctx.drive, "f1", "7")
    client = Drive.grant(ctx.drive, "f1", "1000000000001", external: true)
    refused = {:error, :unavailable}
    assert Rooms.start(client, false) == refused
    assert Rooms.start(employee, true) == refused
    assert {:ok, _, _} = Rooms.start(client, true)
  end

  test "a signed result is published", ctx do
    up(ctx)
    p = open(ctx, "7")
    assert callback(ctx, p, result(ctx, p, docx("one"))) == 0
    assert %{version: 2, data: data} = Drive.get(ctx.drive, "f1")
    assert data == docx("one")
    # The last export of the room.
    assert callback(ctx, p, %{result(ctx, p, docx("two")) | status: 2}) == 0
    assert Drive.get(ctx.drive, "f1").version == 3
    assert get(ctx, "/meta/formats", p.cookie).status == 403
  end

  test "nothing unsigned, foreign or damaged is published", ctx do
    up(ctx)
    p = open(ctx, "7")
    good = result(ctx, p, docx("one"))
    assert callback(ctx, p, good, key: "wrong") == 1
    assert callback(ctx, p, good, left: -1) == 1
    assert callback(ctx, p, good, body: String.duplicate("x", 1_048_577)) == 1
    assert callback(ctx, p, Map.put(good, :key, "other")) == 1
    assert callback(ctx, p, %{good | users: ["9-forged"]}) == 1
    assert callback(ctx, p, %{good | users: good.users ++ ["8-x"]}) == 1
    assert callback(ctx, p, Map.delete(good, :url)) == 1

    assert callback(ctx, p, %{good | url: "https://evil/cache/files/data/#{p.key}/output.docx"}) ==
             1

    assert callback(ctx, p, %{good | status: 5}) == 1
    assert callback(ctx, p, result(ctx, p, "no package")) == 1
    assert callback(ctx, p, result(ctx, p, package("xl/workbook.xml", "<w/>"))) == 1

    assert callback(ctx, p, result(ctx, p, package("xl/workbook.xml", "<w/>"), "output.xlsx")) ==
             1

    put(ctx, "/gone", {200, [], ""})

    assert callback(ctx, p, %{good | url: ctx.origin <> "/cache/files/data/#{p.key}_9/none.docx"}) ==
             1

    assert {:ok, 200, _, ~s({"error":1})} = inside(ctx, "POST", "/out/" <> tail(p), [], "{}")
    assert {:ok, 403, _, ""} = inside(ctx, "POST", "/out/#{p.key}/x", [], "{}")
    assert Drive.get(ctx.drive, "f1").version == 1
    assert callback(ctx, p, result(ctx, p, docx("one"))) == 0
  end

  test "an edit is saved by itself, and an engine error is asked again", ctx do
    test = self()
    p = with(_ <- up(ctx), do: connected(ctx, "7"))
    me = p.config["editorConfig"]["user"]["id"]

    put(ctx, "/command", fn conn, body ->
      send(test, {:command, Jason.decode!(body), Plug.Conn.get_req_header(conn, "authorization")})
      Plug.Conn.send_resp(conn, 200, ~s({"error":0}))
    end)

    say(p.ws, {:text, ~s(42["message",{"type":"saveChanges"}])})

    assert_receive {:command, %{"c" => "forcesave", "userdata" => nonce} = command,
                    ["Bearer " <> token]},
                   5000

    assert command["key"] == p.key
    assert {:ok, ^command} = Jwt.verify(token, secret())
    # Status 7: the engine could not make the file. The slot is free again.
    assert callback(ctx, p, %{status: 7, users: [me], userdata: nonce, forcesavetype: 0}) == 1
    assert state(ctx, p) == "pending"
    assert_receive {:command, %{"userdata" => nonce}, _}, 8000
    # The number counts only for our own kind of save.
    done = Map.merge(result(ctx, p, docx("one")), %{userdata: nonce, forcesavetype: 0})
    assert callback(ctx, p, done) == 0
    assert state(ctx, p) == "saved"
  end

  test "the last word of the engine ends the room", ctx do
    up(ctx)
    p = open(ctx, "7")

    assert callback(ctx, p, %{
             status: 1,
             users: [p.config["editorConfig"]["user"]["id"]],
             actions: [%{type: 1, userid: "x"}]
           }) == 0

    assert state(ctx, p) == "live"
    assert callback(ctx, p, %{status: 4}) == 0
    assert state(ctx, p) == "denied"
    refute p.cap in Drive.live(ctx.drive)
  end

  test "only one of two who left is a departure", _ do
    alias PerimetrCloud.Office.Callback
    left = %{"actions" => [%{"type" => 0, "userid" => "a"}], "users" => ["b"]}
    assert Callback.departure(left) == {"a", "b"}

    for change <- [
          %{"users" => ["a"]},
          %{"users" => []},
          %{"users" => ["b", "c"]},
          %{"actions" => []},
          %{"actions" => [%{"type" => 1, "userid" => "a"}]},
          %{"actions" => [%{"type" => 0}]},
          %{"users" => [1]}
        ],
        do: assert(Callback.departure(Map.merge(left, change)) == nil)

    assert Callback.departure(%{}) == nil
  end

  defp user(ctx, p) do
    [{pid, _}] = Registry.lookup(Office.Registry, {:session, p.sid})
    assert ctx
    [{ident, _}] = :sys.get_state(pid).rooms[p.key].users
    ident
  end

  ## Memory for people outside

  # The way in from outside, without the server in the internet before it.
  defp gate(transport \\ []) do
    start_supervised!({Places, []})

    {:ok, {_, port}} =
      {Bandit,
       plug: {PerimetrCloud.External.Router, %{site: "site.test", docs: "docs.test", pages: nil}},
       ip: {127, 0, 0, 1},
       port: 0,
       startup_log: false,
       http_options: [compress: false, log_protocol_errors: false],
       thousand_island_options: [
         num_acceptors: 4,
         num_connections: 40,
         read_timeout: 18_000,
         transport_options: transport
       ]}
      |> Supervisor.child_spec(id: :gate)
      |> start_supervised!()
      |> ThousandIsland.listener_info()

    port
  end

  defp guest(ctx, user \\ "1000000000001") do
    cap = Drive.grant(ctx.drive, "f1", user, external: true)
    {:ok, sid, config} = Rooms.start(cap, true)
    key = config.document.key
    put(ctx, "/doc/#{key}/c/", :socket)
    %{cap: cap, sid: sid, key: key}
  end

  defp knock(port, lines, body \\ "", options \\ []) do
    {:ok, s} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, {:active, false} | options])
    head = for line <- lines ++ ["Host: docs.test", "", ""], do: Enum.intersperse([line], "\r\n")
    :ok = :gen_tcp.send(s, [Enum.intersperse(head, "\r\n"), body])
    s
  end

  defp join(port, p) do
    s =
      knock(port, [
        "GET /doc/#{p.key}/c/?EIO=4&transport=websocket HTTP/1.1",
        "Origin: https://docs.test",
        "Cookie: __Host-PerimetrDocs-0=#{p.sid}",
        "Connection: Upgrade",
        "Upgrade: websocket",
        "Sec-WebSocket-Version: 13",
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=="
      ])

    {:ok, "HTTP/1.1 " <> <<status::binary-3>> <> _} = :gen_tcp.recv(s, 0, 5000)
    {status, s}
  end

  # The beginning of a message of the browser, or all of it.
  defp frame(size), do: <<0x81, 1::1, 127::7, size::64, 0::32>>

  defp open?(s) do
    case :gen_tcp.recv(s, 0, 300) do
      {:ok, _} -> open?(s)
      {:error, :timeout} -> true
      _ -> false
    end
  end

  defp held(before) do
    Process.sleep(300)
    memory() - before
  end

  defp memory do
    for pid <- Process.list(), do: :erlang.garbage_collect(pid)
    :erlang.memory(:total)
  end

  test "a page outside has two connections, and each holds one short message at most", ctx do
    up(ctx)
    port = gate()
    p = guest(ctx)
    before = memory()
    part = :binary.copy("x", Places.message() - 1_000_000)

    sockets =
      for _ <- 1..6 do
        {"101", s} = join(port, p)
        :ok = :gen_tcp.send(s, [frame(Places.message()), part])
        s
      end

    assert held(before) < 3 * Places.message()
    assert Enum.map(sockets, &open?/1) == [false, false, false, false, true, true]

    # Longer than anything an editor sends: refused before it is here.
    {"101", s} = join(port, p)
    :gen_tcp.send(s, [frame(90_000_000), part])
    refute open?(s)

    # An employee keeps the limit of the engine.
    q = connected(ctx, "7")
    long = String.duplicate("y", Places.message() + 1)
    say(q.ws, {:text, long})
    assert_receive {:frame, :text, ^long}, 5_000
  end

  # Whether both parts together are too long is known only when the second one is here.
  test "a message in two parts holds what is counted for a connection", ctx do
    up(ctx)
    port = gate()
    p = guest(ctx)
    size = Places.message()
    before = memory()

    sockets =
      for _ <- 1..2 do
        {"101", s} = join(port, p)
        :ok = :gen_tcp.send(s, [<<0x01, 1::1, 127::7, size::64, 0::32>>, :binary.copy("x", size)])
        rest = :binary.copy("x", size - 1_000)
        :ok = :gen_tcp.send(s, [<<0x80, 1::1, 127::7, size::64, 0::32>>, rest])
        s
      end

    held = div(held(before), 2)
    assert held in (2 * size)..Places.connection()
    for s <- sockets, do: :gen_tcp.close(s)
  end

  test "the longest message that is allowed outside arrives", ctx do
    up(ctx)
    {"101", s} = join(gate(), guest(ctx))
    text = String.duplicate("z", Places.message())
    :ok = :gen_tcp.send(s, [frame(byte_size(text)), text])
    assert_receive {:frame, :text, ^text}, 5_000
  end

  test "a picture beyond the limit is refused by the page outside, not by a lost connection",
       ctx do
    up(ctx)
    gate()
    cap = Drive.grant(ctx.drive, "f1", "1000000000001", external: true)
    {:ok, _, %{picture: most}} = Rooms.start(cap, true)
    # With the rest of its message.
    assert most in (Places.message() - 100_000)..(Places.message() - 1_000)
  end

  test "without WebSocket the longest message from outside arrives too", ctx do
    up(ctx)
    port = gate()
    p = guest(ctx)
    post = polled(ctx, port, p)
    size = Places.message()
    assert %{status: 200} = post.(size, size) |> tcp_all([]) |> answer()
    assert_receive {:said, _, <<_::binary-size(^size)>>}, 3_000
    # Refused by its length alone.
    assert %{status: 403} = post.(size + 1, 0) |> tcp_all([]) |> answer()
  end

  test "outside the files of the editor ask for no right, and those of a document once", ctx do
    up(ctx)
    port = gate()
    p = guest(ctx)
    Drive.file(ctx.drive, "f2", "Второй.docx", docx("second"))
    cap = Drive.grant(ctx.drive, "f2", "1000000000001", external: true)
    {:ok, other, _} = Rooms.start(cap, true)
    own = "/cache/files/data/#{p.key}/Editor.bin/Editor.bin"
    put(ctx, own, {200, [], "document"})

    load = fn path, sids ->
      cookies =
        for {sid, n} <- Enum.with_index(sids), do: "__Host-PerimetrDocs-#{n}=#{sid}"

      count = fn -> for {cap, _} <- Drive.calls(ctx.drive, :check), do: cap end
      before = count.()
      s = knock(port, ["GET #{path} HTTP/1.1", "Cookie: " <> Enum.join(cookies, "; ")])
      assert {:ok, "HTTP/1.1 " <> <<status::binary-3>> <> _} = :gen_tcp.recv(s, 0, 2_000)
      {status, count.() -- before}
    end

    # A browser with a second document open must not ask several times for each of them.
    for sids <- [[p.sid], [p.sid, other], [other, p.sid]],
        do: assert(load.(@api, sids) == {"200", []})

    assert load.(own, [p.sid]) == {"200", [p.cap]}
    assert load.(own, [p.sid, other]) == {"200", [p.cap]}
    assert load.(own, [other, p.sid]) == {"200", [cap, p.cap]}

    Drive.revoke(ctx.drive, p.cap)
    for sids <- [[p.sid], [p.sid, other]], do: assert({"403", _} = load.(own, sids))
  end

  test "outside the session of an employee counts for nothing, with that of a client or not",
       ctx do
    up(ctx)
    port = gate()
    Drive.file(ctx.drive, "f2", "Внутренний.docx", docx("second"))
    p = open(ctx, "7", file: "f2")
    client = guest(ctx)
    own = "/cache/files/data/#{p.key}/Editor.bin/Editor.bin"
    put(ctx, own, {200, [], "document"})
    put(ctx, "/doc/#{p.key}/c/", :engine)
    socket = "/doc/#{p.key}/c/?EIO=4&transport=websocket"
    polling = "/doc/#{p.key}/c/?EIO=4&transport=polling"

    upgrade = [
      "Origin: https://docs.test",
      "Connection: Upgrade",
      "Upgrade: websocket",
      "Sec-WebSocket-Version: 13",
      "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=="
    ]

    same = ["Sec-Fetch-Site: same-origin", "Origin: https://docs.test", "Connection: close"]

    ask = fn method, path, lines, sids ->
      cookies = for {sid, n} <- Enum.with_index(sids), do: "__Host-PerimetrDocs-#{n}=#{sid}"
      lines = ["#{method} #{path} HTTP/1.1", "Cookie: " <> Enum.join(cookies, "; ") | lines]
      assert {:ok, "HTTP/1.1 " <> answer} = port |> knock(lines) |> :gen_tcp.recv(0, 3_000)
      answer
    end

    for sids <- [[p.sid], [p.sid, client.sid], [client.sid, p.sid]] do
      assert "403" <> _ = ask.("GET", own, same, sids)
      assert "403" <> _ = ask.("GET", socket, upgrade, sids)
      assert "403" <> _ = ask.("GET", polling, same, sids)
      # Named by the page, too: it learns nothing of the document and cannot save or end it.
      n = Enum.find_index(sids, &(&1 == p.sid))
      named = ["X-Page: #{n}" | same]
      assert "403" <> _ = ask.("GET", own <> "?page=#{n}", named, sids)
      refute ask.("GET", "/session-state", named, sids) =~ "live"
      refute ask.("POST", "/session-save", named, sids) =~ "live"
      assert "403" <> _ = ask.("POST", "/session-again", named, sids)
      ask.("POST", "/session-close", named, sids)
    end

    refute_received {:engine, _, _, _, _}
    assert Rooms.auth(p.sid) == {:ok, p.key}
    assert get(ctx, own, p.cookie).body == "document"
    assert "200" <> _ = ask.("GET", "/session-state", same, [client.sid])
  end

  # Somebody outside whose browser has no WebSocket. Gives a function that sends so many bytes
  # of a message that is said to have so many.
  defp polled(ctx, port, p) do
    put(ctx, "/doc/#{p.key}/c/", :engine)
    path = "/doc/#{p.key}/c/?EIO=4&transport=polling"
    own = ["Origin: https://docs.test", "Cookie: __Host-PerimetrDocs-0=#{p.sid}"]
    first = knock(port, ["GET #{path} HTTP/1.1", "Connection: close" | own])
    assert %{status: 200, body: "0" <> json} = first |> tcp_all([]) |> answer()
    path = path <> "&sid=" <> Jason.decode!(json)["sid"]

    fn size, sent ->
      lines = ["POST #{path} HTTP/1.1", "Content-Length: #{size}" | own]
      knock(port, lines, :binary.copy("x", sent))
    end
  end

  test "outside nothing is read or given before the session is known", ctx do
    up(ctx)
    port = gate()
    p = guest(ctx)
    before = memory()
    body = :binary.copy("x", 1_500_000)

    strangers =
      for cookie <- [[], ["Cookie: __Host-PerimetrDocs-0=#{String.duplicate("a", 32)}"]],
          path <- ["/doc/#{p.key}/c/", "/anything", "/start"],
          _ <- 1..6 do
        head = ["POST #{path} HTTP/1.1", "Origin: https://docs.test", "Content-Length: 2097152"]
        s = knock(port, head ++ cookie)
        :gen_tcp.send(s, body)
        s
      end

    # All of them are refused, although the request has not ended.
    for s <- strangers do
      case :gen_tcp.recv(s, 0, 2_000) do
        {:ok, answer} -> assert answer =~ "HTTP/1.1 403"
        {:error, reason} -> assert reason == :closed
      end
    end

    assert held(before) < 5_000_000

    # Inside the fixed files need no session. Outside everything does.
    for {cookie, status} <- [{[], "403"}, {["Cookie: __Host-PerimetrDocs-0=#{p.sid}"], "200"}] do
      s = knock(port, ["GET #{@api} HTTP/1.1" | cookie])
      assert {:ok, "HTTP/1.1 " <> <<^status::binary-3>> <> _} = :gen_tcp.recv(s, 0, 2_000)
    end

    # The session of an employee is no session here.
    s =
      knock(port, [
        "GET #{@api} HTTP/1.1",
        "Cookie: __Host-PerimetrDocs-0=#{open(ctx, "7", edit: false).sid}"
      ])

    assert {:ok, "HTTP/1.1 403" <> _} = :gen_tcp.recv(s, 0, 2_000)
  end

  test "a page outside learns that its session has ended", ctx do
    up(ctx)
    port = gate()
    p = guest(ctx)
    gone = user(ctx, p)
    # The second one comes in when the first is connected.
    {"101", _} = join(port, p)
    [{pid, _}] = Registry.lookup(Office.Registry, {:session, p.sid})
    wait_for(fn -> :sys.get_state(pid).rooms[p.key].launch == nil end)
    assert guest(ctx, "1000000000002").key == p.key
    [{^gone, _}, {stay, _}] = :sys.get_state(pid).rooms[p.key].users

    ask = fn method, path, lines ->
      port
      |> knock([
        "#{method} #{path} HTTP/1.1",
        "Cookie: __Host-PerimetrDocs-0=#{p.sid}",
        "Connection: close" | lines
      ])
      |> tcp_all([])
      |> answer()
    end

    state = fn lines -> ask.("GET", "/session-state", ["Sec-Fetch-Site: same-origin" | lines]) end
    assert state.([]).body == "live"
    # The engine says that this person has left as soon as the connection is lost.
    assert {:ok, _} = Rooms.left(p.key, gone, stay)
    # Not a refusal: with that the page would wait for the Drive for ever.
    assert %{status: 200, body: "denied"} = state.([])
    assert ask.("GET", "/session-state", []).status == 403
    assert state.(["Content-Length: 5"]).status == 403
    assert ask.("GET", @api, []).status == 403
  end

  test "one person sends only a few long requests at the same time", ctx do
    up(ctx)
    port = gate()
    p = guest(ctx)
    post = polled(ctx, port, p)
    before = memory()
    send_one = fn size -> post.(size, min(size, 1_500_000)) end

    sockets = for _ <- 1..10, do: send_one.(2_000_000)
    assert held(before) < 3 * 2_097_152
    # Short ones go on beside them.
    assert {:ok, "HTTP/1.1 200" <> _} = :gen_tcp.recv(send_one.(100), 0, 2_000)
    # Whoever waits comes in as soon as another one has ended.
    together(sockets, fn s ->
      :ok = :gen_tcp.send(s, :binary.copy("x", 500_000))
      assert {:ok, "HTTP/1.1 200" <> _} = :gen_tcp.recv(s, 0, 5_000)
    end)
  end

  # Nobody knows which of them have a place. Whoever waits for one gets it only when these go
  # on, so one after another they could wait for each other.
  defp together(sockets, work) do
    sockets |> Enum.map(&Task.async(fn -> work.(&1) end)) |> Task.await_many(30_000)
  end

  test "a person outside learns in their language why no document opens", ctx do
    File.touch!(Path.join(ctx.bin, "stuck"))
    start_supervised!({Office, ctx.opts})
    wait_for(fn -> match?({:failed, _}, Office.status()) end)
    port = gate()
    own = fn -> Drive.grant(ctx.drive, "f1", "1000000000001", external: true) end

    for {cap, lang, text} <- [
          {own.(), "ru", "Документы сейчас не открываются"},
          {own.(), "en", "Documents do not open at the moment"},
          {String.duplicate("z", 43), "ru", "Вернитесь в папку"},
          {String.duplicate("z", 43), "de", "Gehen Sie zum Ordner zurück"}
        ] do
      body = "cap=" <> cap

      s =
        knock(
          port,
          [
            "POST /start HTTP/1.1",
            "Origin: https://site.test",
            "Accept-Language: #{lang}",
            "Content-Length: #{byte_size(body)}",
            "Connection: close"
          ],
          body
        )

      answer = rest(s)
      assert {answer, answer =~ "HTTP/1.1 403" and answer =~ text} == {answer, true}
    end
  end

  defp rest(s, got \\ "") do
    case :gen_tcp.recv(s, 0, 5_000) do
      {:ok, more} -> rest(s, got <> more)
      _ -> got
    end
  end

  test "a connection that waits outside holds nothing of its last long request", ctx do
    up(ctx)
    port = gate()
    p = guest(ctx)
    post = polled(ctx, port, p)
    size = 2_000_000
    memory()
    before = :erlang.memory(:binary)

    for _ <- 1..10 do
      assert {:ok, "HTTP/1.1 200" <> _} = post.(size, size) |> :gen_tcp.recv(0, 3_000)
      # The engine of the tests sends all that it gets.
      assert_receive {:said, _, <<_::binary-size(^size)>>}, 3_000
    end

    Process.sleep(300)
    # What the test has sent itself does not count.
    :erlang.garbage_collect()
    # It was over 40 MB when they kept it.
    assert :erlang.memory(:binary) - before < 10_000_000
  end

  test "slow readers of files that the store has dropped hold no more than is counted", ctx do
    up(ctx)
    # The system takes little of an answer that nobody reads.
    port = gate(sndbuf: 32_768)
    p = guest(ctx)
    {:ok, engine} = Engine.current()
    path = fn n -> @prefix <> "/web-apps/apps/x/#{n}.png" end

    picture = fn size ->
      type = [{"content-type", "image/png"}, {"cache-control", @public}]
      {200, type, :crypto.strong_rand_bytes(size)}
    end

    for n <- 1..30, do: put(ctx, path.(n), picture.(500_000))

    ask = fn n ->
      lines = ["GET #{path.(n)} HTTP/1.1", "Cookie: __Host-PerimetrDocs-0=#{p.sid}"]
      knock(port, lines, "", recbuf: 32_768)
    end

    before = memory()
    slow = for n <- 1..30, do: ask.(n)
    Process.sleep(1_500)
    # As if others had asked for many other files meanwhile.
    :ets.delete_all_objects(Assets)
    more = held(before)
    # Those that wait have asked again meanwhile, and the store has a limit of its own.
    stored = for {{_, _, _}, file} <- :ets.tab2list(Assets), do: byte_size(file.body)
    assert more - Enum.sum(stored) < 15 * 500_000
    # When some have gone, the others get their file whole.
    {gone, left} = Enum.split(slow, 15)
    Enum.each(gone, &:gen_tcp.close/1)

    together(left, fn s ->
      assert {:ok, first} = :gen_tcp.recv(s, 0, 5_000)
      [head, start] = :binary.split(first, "\r\n\r\n")
      assert head =~ "HTTP/1.1 200"
      assert {:ok, _} = :gen_tcp.recv(s, 500_000 - byte_size(start), 5_000)
      :gen_tcp.close(s)
    end)

    assert {:ok, _, _, _, _} = Assets.read(engine, path.(30), true)
  end

  test "a long answer of the engine passes in parts and is never cut in silence", ctx do
    up(ctx)
    port = gate()
    p = guest(ctx)
    size = 60_000_000
    path = "/cache/files/data/#{p.key}/Editor.bin"
    data = :crypto.strong_rand_bytes(1_000_000)

    long = fn parts ->
      fn conn, _ ->
        conn =
          conn
          |> Plug.Conn.put_resp_header("content-length", to_string(size))
          |> Plug.Conn.put_resp_header("content-type", "application/octet-stream")
          |> Plug.Conn.send_chunked(200)

        for _ <- 1..parts, do: {:ok, _} = Plug.Conn.chunk(conn, data)
        if parts < 60, do: exit(:shutdown), else: conn
      end
    end

    ask = fn ->
      knock(port, [
        "GET #{path} HTTP/1.1",
        "Cookie: __Host-PerimetrDocs-0=#{p.sid}",
        "Connection: close"
      ])
    end

    put(ctx, path, long.(60))
    before = memory()
    slow = for _ <- 1..4, do: ask.()
    # Four times 60 MB, and nobody reads.
    assert held(before) < 20_000_000
    for s <- slow, do: :gen_tcp.close(s)

    whole = answer(tcp_all(ask.(), []))
    assert {whole.status, header(whole, "content-length")} == {200, [to_string(size)]}
    assert whole.body == :binary.copy(data, 60)

    put(ctx, path, long.(5))
    cut = answer(tcp_all(ask.(), []))
    assert byte_size(cut.body) < size
    refute cut.body =~ "HTTP/1.1"

    # A right that is taken away ends it on the way.
    put(ctx, path, long.(60))
    s = ask.()
    {:ok, first} = :gen_tcp.recv(s, 1_000_000, 5_000)
    Drive.revoke(ctx.drive, p.cap)
    assert byte_size(tcp_all(s, [first])) < div(size, 2)
  end

  test "a browser that leaves is no error in the log, and a real error is one", ctx do
    up(ctx)
    port = gate(sndbuf: 32_768)
    p = guest(ctx)
    file = @prefix <> "/web-apps/apps/x/1.png"
    type = [{"content-type", "image/png"}, {"cache-control", @public}]
    put(ctx, file, {200, type, :crypto.strong_rand_bytes(500_000)})
    # The engine of the tests writes nothing when it is left itself.
    long = "/cache/files/data/#{p.key}/Editor.bin"
    data = :crypto.strong_rand_bytes(1_000_000)

    put(ctx, long, fn conn, _ ->
      Enum.reduce_while(1..40, Plug.Conn.send_chunked(conn, 200), fn _, conn ->
        case Plug.Conn.chunk(conn, data) do
          {:ok, conn} -> {:cont, conn}
          _ -> {:halt, conn}
        end
      end)
    end)

    ask = fn path ->
      lines = ["GET #{path} HTTP/1.1", "Cookie: __Host-PerimetrDocs-0=#{p.sid}"]
      s = knock(port, lines, "", recbuf: 32_768)
      {:ok, answer} = :gen_tcp.recv(s, 0, 5_000)
      :gen_tcp.close(s)
      answer
    end

    # Of the web server too: it writes about what we leave to it.
    errors = fn log -> for line <- String.split(log, "\n"), line =~ "[error]", do: line end

    for path <- [file, long] do
      left =
        capture_log(fn ->
          assert ask.(path) =~ "HTTP/1.1 200"
          Process.sleep(1_000)
        end)

      assert {path, errors.(left)} == {path, []}
    end

    broken =
      capture_log(fn ->
        stop_supervised!(Places)
        assert ask.(file) =~ "HTTP/1.1 403"
      end)

    assert [line] = errors.(broken)
    assert line =~ "Docs: request failed: exit"
  end

  defp tcp_all(s, data) do
    case :gen_tcp.recv(s, 0, 5_000) do
      {:ok, more} -> tcp_all(s, [data | more])
      _ -> IO.iodata_to_binary(data)
    end
  end

  ## The service

  test "a stop does not wait for idle browsers", ctx do
    up(ctx)
    for u <- ~w(1 2 3), do: connected(ctx, u, edit: false)

    idle =
      for _ <- 1..6 do
        {:ok, s} = ssl(ctx)
        :ssl.send(s, "GET #{@api} HTTP/1.1\r\nHost: #{@host}:#{ctx.port}\r\n\r\n")
        {:ok, _} = :ssl.recv(s, 0, 3000)
        s
      end

    {us, _} = :timer.tc(fn -> stop_supervised!(Office) end)

    assert us < 3_000_000
    assert length(idle) == 6
  end

  test "a stop saves open edits first and then ends the engine", ctx do
    test = self()
    p = with(_ <- up(ctx), do: connected(ctx, "7"))

    put(ctx, "/command", fn conn, body ->
      nonce = Jason.decode!(body)["userdata"]

      spawn(fn ->
        done = Map.merge(result(ctx, p, docx("last")), %{userdata: nonce, forcesavetype: 0})
        send(test, {:saved, callback(ctx, p, done)})
      end)

      Plug.Conn.send_resp(conn, 200, ~s({"error":0}))
    end)

    say(p.ws, {:text, ~s(42["message",{"type":"saveChanges"}])})
    assert_receive {:frame, _, _}, 3000
    stop_supervised!(Office)
    assert_received {:saved, 0}
    assert Drive.get(ctx.drive, "f1").data == docx("last")
    assert Pending.inventory(ctx.state) == []
    assert Office.status() == :starting
    assert Rooms.start(p.cap, false) == {:error, :unavailable}
  end

  test "an export that comes while the engine stops still counts", ctx do
    up(%{ctx | opts: Map.put(ctx.opts, :drain, 100)})
    p = connected(ctx, "7")
    # The engine does not answer in time, so the edit is open when it must stop.
    put(ctx, "/command", {200, [], ~s({"error":5})})
    say(p.ws, {:text, ~s(42["message",{"type":"saveChanges"}])})
    assert_receive {:frame, _, _}, 3000

    key = secret()
    last = Map.put(result(ctx, p, docx("last")), :status, 2)
    test = self()

    put(ctx, "/internal/cluster/inactive", fn conn, _ ->
      running = File.exists?(Path.join(ctx.bin, "running"))
      send(test, {:late, running, Office.status(), callback(ctx, p, last, key: key)})
      # The answer itself comes much later.
      Process.sleep(20_000)
      Plug.Conn.send_resp(conn, 200, "")
    end)

    {time, _} = :timer.tc(fn -> stop_supervised!(Office) end)
    assert_received {:late, true, :starting, 0}
    assert time < 6_000_000
    assert Drive.get(ctx.drive, "f1").data == docx("last")
    refute File.exists?(Path.join(ctx.bin, "running"))
  end

  test "an engine that ends is replaced, open pages are told", ctx do
    up(ctx)
    p = connected(ctx, "7")
    old = secret()
    # As if the engine died.
    File.rm!(Path.join(ctx.bin, "running"))
    wait_for(fn -> Office.status() != :ready end)
    assert state(ctx, p) == "stopped"
    stop_supervised!(:editor)
    # It is started again; its first answers come from our stand-in.
    engine_up(ctx)
    refute secret() == old
    assert state(ctx, p) == "stopped"
    q = open(ctx, "7")
    assert state(ctx, q) == "live"
  end

  test "leftovers of the last run are named in the log and stop nothing", ctx do
    Pending.prepare!(ctx.state)
    {:ok, parts} = PerimetrCloud.Office.Package.parts("docx", docx("x"))

    export = %{
      authors: ["7"],
      submitter: "7",
      file: "f1",
      version: 1,
      ext: "docx",
      upload: nil,
      name: "a.docx"
    }

    {:ok, path} = Pending.write(ctx.state, export, docx("x"), parts)
    dir = Path.dirname(path)
    File.write!(Path.join(dir, "x.prefix"), "")
    assert capture_log(fn -> up(ctx) end) =~ "cut exports: {1, 1}"
    stop_supervised!(Office)
    File.rm(Path.join(ctx.bin, "running"))
    File.write!(Path.join(ctx.state, "docs-recovery.key"), "bad")
    assert capture_log(fn -> up(ctx) end) =~ "Docs: unresolved exports"
    open(ctx, "7")
  end

  test "neither logs nor crash reports hold grants, sessions or keys", ctx do
    log =
      capture_log(fn ->
        up(ctx)
        p = open(ctx, "7")
        put(ctx, "/doc/#{p.key}/c/", fn _, _ -> raise "engine" end)
        get(ctx, "/doc/#{p.key}/c/", p.cookie)
        callback(ctx, p, result(ctx, p, "damaged"))
        Process.exit(Process.whereis(Engine), :boom)
        Process.sleep(200)
        send(self(), {:secrets, [p.cap, p.sid, tail(p)]})
      end)

    assert_received {:secrets, secrets}
    for s <- secrets, do: refute(log =~ s)
  end
end
