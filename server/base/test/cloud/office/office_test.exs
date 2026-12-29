Code.require_file("../office_fixtures.exs", __DIR__)
Code.require_file("../office_drive.exs", __DIR__)
Code.require_file("../office_programs.exs", __DIR__)
Code.require_file("../office_legacy.exs", __DIR__)

defmodule PerimetrCloud.OfficeTest do
  @moduledoc "The whole editor side with real sockets. The engine, systemd and Drive are stand-ins."
  use ExUnit.Case, async: false
  alias PerimetrCloud.{Office, OfficePrograms}
  alias PerimetrCloud.Office.{Assets, Engine, Gateway, Jwt, Pending, Relay, Rooms}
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
    cap = Drive.grant(ctx.drive, "f1", user, opts)
    page = launch(ctx, cap)
    assert page.status == 200
    [cookie] = header(page, "set-cookie")
    ["__Host-PerimetrDocs=" <> sid | _] = String.split(cookie, ";")
    [_, json] = Regex.run(~r/const config=(\{.*?\}),handover=/s, page.body)
    config = json |> String.replace("\\u003c", "<") |> Jason.decode!()

    %{
      cap: cap,
      sid: sid,
      page: page,
      config: config,
      key: config["document"]["key"],
      cookie: [{"Cookie", "__Host-PerimetrDocs=" <> sid}]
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

    assert header(p.page, "set-cookie") == [
             "__Host-PerimetrDocs=#{p.sid}; Secure; HttpOnly; SameSite=Strict; Path=/"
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
    path = "/doc/#{p.key}/c/?transport=polling"
    put(ctx, "/doc/#{p.key}/c/", {200, [], "ok"})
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
               {"Cookie", "__Host-PerimetrDocs=" <> String.duplicate("a", 48)}
             ],
             "x"
           ).status == 403

    Drive.revoke(ctx.drive, p.cap)
    assert request(ctx, "POST", path, own, "x").status == 403
    refute_received {:engine, _, _, _, _}
  end

  test "edits sent without a WebSocket count as edits", ctx do
    up(ctx)
    p = open(ctx, "7")
    path = "/doc/#{p.key}/c/"
    put(ctx, path, {200, [], "ok"})
    own = [{"Origin", ctx.origin} | p.cookie]
    request(ctx, "POST", path, own, ~s(42["message",{"type":"cursor"}]))
    assert state(ctx, p) == "live"
    request(ctx, "POST", path, own, ~s(42["message",{"type":"saveChanges"}]))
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

  test "the page says goodbye only after a confirmed save", _ do
    page = File.read!("lib/perimetr_cloud/office/page.html")
    assert length(String.split(page, "'Сохранено")) == 2
    refute page =~ "Изменения переданы"
    assert length(String.split(page, "/session-close")) == 2
    assert page =~ "if(ok&&turn===closing)await(bye=fetch('/session-close'"
    # Recovered edits are already in their copy: a page without edits has nothing to lose.
    assert page =~ "if(code==='saved'||!edited&&(code==='live'||code==='copy'))return true"
    # Every notice of a room has its text.
    for code <- ~w(stopped full await_peer denied pending conflict copy handoff retry),
        do: assert(page =~ code <> ":'")
  end

  test "a field of a PDF form keeps the letters typed while its font is loading", _ do
    page = File.read!("lib/perimetr_cloud/office/page.html")
    # Only a PDF that may be edited, and as soon as it is open.
    assert page =~ "if(pdf&&!view)keepLetters()"
    # The engine drops keys while it fetches a font, so the font comes first.
    assert page =~ "asc_loadFontsFromServer(['Open Sans'])"
    # A refused letter waits, and closing waits for it.
    assert page =~ "const done=enter.apply(a,x);if(done!==false)return done"
    assert page =~ "if(held.length);else if(modified||open())"
    # A click elsewhere must not carry the letters into another field.
    assert page =~ "addEventListener('mousedown',leave,true)"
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
    ["__Host-PerimetrDocs=" <> sid | rest] = header(a, "set-cookie") |> hd() |> String.split(";")
    new = %{first | key: key, sid: sid, cookie: [{"Cookie", "__Host-PerimetrDocs=" <> sid}]}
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

  defp socket(ctx, p, headers \\ nil) do
    path = "/doc/#{p.key}/c/?EIO=4&transport=websocket"

    options = [
      mode: :passive,
      protocols: [:http1],
      transport_opts: [verify: :verify_none, log_level: :none, timeout: 3000]
    ]

    {:ok, conn} =
      Mint.HTTP.connect(:https, {127, 0, 0, 1}, ctx.port, options ++ [hostname: @host])

    headers = headers || [{"origin", ctx.origin}, {"cookie", "__Host-PerimetrDocs=" <> p.sid}]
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
      {:ok, pid} = Agent.start_link(fn -> %{conn: conn, ref: ref, ws: ws, data: first} end)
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

  defp next(s) do
    case Mint.WebSocket.decode(s.ws, s.data) do
      {:ok, ws, [frame | rest]} ->
        [] = rest
        {frame, %{s | ws: ws, data: ""}}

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
    assert Relay.change?(~s(42["message",{"type":"saveChanges"}]))
    refute Relay.change?(~s(42["message",{"text":"\\"type\\":\\"saveChanges\\""}]))
    refute Relay.change?(String.duplicate("x", 200) <> ~s("type":"saveChanges"))
    refute Relay.change?("")
  end

  test "a WebSocket only for the own document from the own page", ctx do
    up(ctx)
    p = open(ctx, "7")
    put(ctx, "/doc/#{p.key}/c/", :socket)
    cookie = {"cookie", "__Host-PerimetrDocs=" <> p.sid}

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
    assert Rooms.start(p.cap) == {:error, :unavailable}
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
