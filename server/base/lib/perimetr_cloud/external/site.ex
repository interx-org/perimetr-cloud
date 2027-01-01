defmodule PerimetrCloud.External.Site do
  @moduledoc """
  The site for people of clients: sign in, folders, files on their pages, uploads, downloads.

  Only people of clients sign in here, never an employee. What they can do is in
  `PerimetrBase.ClientDesk`, how it looks in `Pages`. This module has the addresses and what
  may come in.
  """
  @behaviour Plug
  import Plug.Conn
  alias PerimetrBase.{ClientRules, DriveFiles, DriveStream, DriveWeb, Locale, Password}
  alias PerimetrBase.ClientDesk, as: Desk
  alias PerimetrBase.I18n
  alias PerimetrCloud.External.{Pages, Places}
  alias PerimetrDrive, as: D
  require Logger

  @cookie "__Host-PerimetrGuest"
  # Not a session: only that this login was used in this browser.
  @browser "__Host-PerimetrBrowser"
  @language "__Host-PerimetrLanguage"
  @block D.block_size()
  # What is read of a request, in bytes. No other address expects anything.
  @bodies %{
    ["login"] => 4_096,
    ["language"] => 4_096,
    ["open"] => 4_096,
    ["upload", "chunk"] => @block,
    # A text from its page, see DriveFiles.
    ["content"] => 2 * 1_048_576
  }
  # How long a part waits until others of the same person have gone.
  @patience 15_000
  # A text up to here waits for nobody. It covers what a page sends when it is left, see
  # `SMALL` in text.js: the page does not hear the answer then, and a refusal would lose it.
  @short 65_536

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    nonce = Password.token()

    conn =
      merge_resp_headers(conn, [
        {"cache-control", "private, no-store"},
        {"referrer-policy", "same-origin"},
        {"x-content-type-options", "nosniff"},
        {"x-frame-options", "DENY"},
        {"content-security-policy",
         "default-src 'none'; style-src 'nonce-#{nonce}'; script-src 'nonce-#{nonce}'; " <>
           "connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'"}
      ])

    allowed =
      conn.method == "GET" or
        (conn.method == "POST" and get_req_header(conn, "origin") == [opts.origin])

    conn = fetch_cookies(conn)

    language =
      Locale.resolve(conn.req_cookies[@language], get_req_header(conn, "accept-language"))

    Locale.with_locale(language, fn ->
      cond do
        not allowed ->
          refuse(conn, 403)

        not fits?(conn) ->
          if conn.path_info == ["content"], do: too_large(conn), else: refuse(conn, 403)

        query = form(conn.query_string) ->
          route(conn.method, conn.path_info, %{conn | query_params: query}, nonce, opts)

        true ->
          refuse(conn, 400)
      end
    end)
  rescue
    # The browser left. Only the web server cares.
    error in Bandit.TransportError -> reraise error, __STACKTRACE__
  catch
    # A download that must not go on. The browser learns that the file is not whole.
    :throw, :drive_transfer_interrupted ->
      exit(:shutdown)

    kind, error ->
      name = if is_exception(error), do: inspect(error.__struct__), else: "exit"
      Logger.error("Outside: request failed: #{kind} #{name}")
      if conn.state == :unset, do: refuse(conn, 503), else: exit(:shutdown)
  end

  # The web server would read the rest of an answered request into memory, whoever sent it.
  defp fits?(conn) do
    most = if conn.method == "POST", do: Map.get(@bodies, conn.path_info, 0), else: 0

    get_req_header(conn, "transfer-encoding") == [] and
      case get_req_header(conn, "content-length") do
        [] -> true
        [size] -> size =~ ~r/\A[0-9]{1,8}\z/ and String.to_integer(size) <= most
        _ -> false
      end
  end

  defp short?(conn) do
    case get_req_header(conn, "content-length") do
      [size] -> String.to_integer(size) <= @short
      _ -> true
    end
  end

  ## Without an account

  defp route("POST", ["login"], conn, nonce, _) do
    with {:ok, body, conn} <- read_body(conn, length: 4_096),
         %{"login" => login, "password" => password} <- form(body) do
      case Desk.sign_in(login, password, conn.remote_ip, conn.req_cookies[@browser]) do
        {:ok, sid, browser} ->
          conn
          |> cookie(@cookie, sid, "")
          |> cookie(@browser, browser, "; Max-Age=#{Desk.known_for()}")
          |> redirect("/")

        {:wait, seconds} ->
          conn
          |> put_resp_header("retry-after", to_string(seconds))
          |> html(429, Pages.entry(nonce, {"error", wait(seconds)}))

        _ ->
          html(conn, 403, Pages.entry(nonce, {"error", I18n.t("guest.wrong")}))
      end
    else
      _ -> refuse(conn, 400)
    end
  end

  # Only the language, for this browser. The address back is one of ours or the first page.
  defp route("POST", ["language"], conn, _, _) do
    with {:ok, body, conn} <- read_body(conn, length: 4_096),
         %{"locale" => code} = p <- form(body),
         choice when choice != :invalid <- Locale.preference(code) do
      {value, life} =
        case choice do
          {:set, code, _} -> {code, 31_536_000}
          {:delete, _} -> {"", 0}
        end

      conn |> cookie(@language, value, "; Max-Age=#{life}") |> redirect(back(p["return_to"]))
    else
      _ -> refuse(conn, 400)
    end
  end

  defp route(method, path, conn, nonce, opts)
       when {method, path} in [
              {"GET", []},
              {"GET", ["view"]},
              {"GET", ["content"]},
              {"POST", ["content"]},
              {"GET", ["download"]},
              {"POST", ["logout"]},
              {"POST", ["open"]},
              {"POST", ["upload"]},
              {"POST", ["upload", "chunk"]},
              {"POST", ["upload", "finish"]},
              {"POST", ["upload", "cancel"]}
            ] do
    sid = conn.req_cookies[@cookie]

    case Desk.person(sid) do
      {:ok, ctx} -> action(method, path, conn, ctx, sid, nonce, opts)
      _ when {method, path} == {"GET", []} -> html(conn, 200, Pages.entry(nonce))
      _ when method == "GET" or path in [["open"], ["logout"]] -> redirect(conn, "/")
      # What was sent stays unread.
      _ -> conn |> put_resp_header("connection", "close") |> problem(403, :signed_out)
    end
  end

  defp route(_, _, conn, _, _), do: refuse(conn, 404)

  # Only plain texts by plain names. Whatever else somebody sends is no form of ours.
  defp form(body) do
    form = URI.decode_query(body)

    if Enum.all?(form, fn {_, value} -> String.valid?(value) and value =~ ~r/\A[^\0]*\z/ end),
      do: form
  rescue
    ArgumentError -> nil
  end

  defp wait(seconds) when seconds < 60, do: I18n.t("guest.wait_seconds")

  defp wait(seconds),
    do: I18n.t("guest.wait_minutes", %{"minutes" => div(seconds + 59, 60)})

  # The addresses of our pages, built anew. Nothing else that somebody sends is an address.
  defp back(text) when is_binary(text) and byte_size(text) <= 1_024 do
    [path | query] = String.split(text, "?", parts: 2)
    p = form(List.first(query) || "") || %{}
    node = &(D.Input.node_id?(p[&1]) && {&1, p[&1]})
    after_ = p["after"] && p["after"] =~ ~r/\A[A-Za-z0-9_=-]{1,512}\z/ && {"after", p["after"]}

    case {path, Enum.filter([node.("folder"), after_], & &1), node.("id")} do
      {"/view", _, {_, id}} -> "/view?id=" <> id
      {"/", [_ | _] = kept, _} -> "/?" <> URI.encode_query(kept)
      _ -> "/"
    end
  end

  defp back(_), do: "/"

  defp here(conn), do: back(conn.request_path <> "?" <> conn.query_string)

  ## With an account

  defp action("GET", [], conn, ctx, _, nonce, _) do
    p = conn.query_params

    case Desk.list(ctx, p["folder"], p["after"]) do
      {:ok, seen} ->
        content = Pages.list(seen, Desk.waiting(ctx), nonce)
        html(conn, 200, Pages.page(content, ctx, nonce, here(conn), uploaded(p["uploaded"])))

      _ ->
        missing(conn, ctx, nonce)
    end
  end

  # A text on its page is in memory as a whole, a few times over, until the browser has it.
  defp action("GET", ["view"], conn, ctx, _, nonce, _) do
    show = fn ->
      with {:ok, content, kind} <-
             DriveFiles.view(ctx, conn.query_params["id"], Pages.addresses(), nonce, "") do
        conn = if kind == :picture, do: DriveFiles.allow_pictures(conn), else: conn
        page = Pages.page(content, ctx, nonce, here(conn))
        {:sent, conn |> put_resp_content_type("text/html") |> Places.deliver(200, page)}
      end
    end

    case long_text(ctx, show) do
      {:sent, conn} ->
        conn

      {:error, :unsupported} ->
        html(conn, 422, Pages.refusal("guest.no_open", ctx, nonce))

      :full ->
        html(conn, 503, Pages.refusal("guest.busy", ctx, nonce))

      _ ->
        missing(conn, ctx, nonce)
    end
  end

  # The bytes of a picture for its page.
  defp action("GET", ["content"], conn, ctx, _, _, _) do
    send_file = fn -> DriveFiles.shown(conn, ctx, conn.query_params) end

    case Places.with_place(:transfer, who(ctx), @patience, send_file) do
      {:ok, conn} -> conn
      :full -> refuse(conn, 503)
      _ -> refuse(conn, 404)
    end
  end

  # A text. A picture comes in parts, as a new version.
  defp action("POST", ["content"], conn, ctx, _, _, _) do
    save = fn ->
      with [id] <- get_req_header(conn, "file-id"),
           do: DriveFiles.saved(conn, ctx, id, [:markdown, :text])
    end

    saved = if short?(conn), do: save.(), else: long_text(ctx, save)

    case saved do
      {:ok, answer, conn} -> json(conn, 200, answer)
      # The page tries these again.
      :full -> busy(conn)
      {:error, :busy} -> busy(conn)
      {:error, :client_full} -> problem(conn, 422, :client_full)
      {:error, :no_space} -> problem(conn, 507, :no_space)
      {:error, reason} -> DriveWeb.upload_error(conn, reason)
      _ -> problem(conn, 422, :invalid_input)
    end
  end

  # The address of the file itself has its version and the pin. A browser that goes on with
  # a download asks there again and never gets the rest of another version.
  defp action("GET", ["download"], conn, ctx, _, nonce, _) do
    %{"id" => id} = p = Map.merge(%{"id" => nil}, conn.query_params)

    case {p["version"], Desk.file(ctx, id, which(p))} do
      {nil, {:ok, file}} ->
        query = %{"id" => id, "version" => file.version, "pin" => file.pin}
        redirect(conn, "/download?" <> URI.encode_query(query))

      {_, {:ok, file}} ->
        name = URI.encode(file.name, &URI.char_unreserved?/1)
        :ok = Desk.downloaded(ctx, file)

        send_file = fn ->
          conn
          |> put_resp_header("content-disposition", "attachment; filename*=UTF-8''" <> name)
          |> DriveStream.download(ctx.session, file, nil)
        end

        with :full <- Places.with_place(:transfer, who(ctx), @patience, send_file),
             do: html(conn, 503, Pages.refusal("guest.busy", ctx, nonce))

      # An old address, not a download that goes on.
      {version, _} when version != nil ->
        if get_req_header(conn, "range") == [] and match?({:ok, _}, Desk.file(ctx, id)),
          do: redirect(conn, "/download?" <> URI.encode_query(%{"id" => id})),
          else: missing(conn, ctx, nonce)

      _ ->
        missing(conn, ctx, nonce)
    end
  end

  defp action("POST", ["logout"], conn, _, sid, _, _) do
    :ok = Desk.sign_out(sid)
    conn |> cookie(@cookie, "", "; Max-Age=0") |> redirect("/")
  end

  # The grant goes to the address of the editor in a form and never into a URL.
  defp action("POST", ["open"], conn, ctx, _, nonce, opts) do
    with {:ok, body, conn} <- read_body(conn, length: 4_096),
         %{"id" => id} <- form(body),
         {:ok, cap} <- Desk.open(ctx, id) do
      DriveWeb.docs_page(conn, opts.docs, cap, nonce)
    else
      {:error, :busy} ->
        html(conn, 503, Pages.refusal("drive.busy", ctx, nonce))

      {:error, reason} when reason in [:unsupported, :too_large, :invalid_input] ->
        html(conn, 422, Pages.refusal("guest.no_open", ctx, nonce))

      _ ->
        missing(conn, ctx, nonce)
    end
  end

  defp action("POST", ["upload" | step], conn, ctx, _, _, _) do
    p = conn.query_params
    size = number(p["size"])

    # A new version names the file and the version it was made from.
    target =
      cond do
        p["file"] && p["beside"] == "1" -> {:beside, p["file"], number(p["version"])}
        p["file"] -> {:version, p["file"], number(p["version"])}
        true -> {:new, p["folder"], p["name"]}
      end

    result =
      case step do
        [] ->
          with {:ok, begun} <- Desk.begin(ctx, target, size, p["fresh"] == "1"),
               do: {:ok, begun, conn}

        ["chunk"] ->
          Places.with_place(:transfer, who(ctx), @patience, fn ->
            with {:ok, bytes, conn} <- read_body(conn, length: @block + 1, read_length: 65_536),
                 {:ok, next} <- Desk.part(ctx, p["id"], number(p["offset"]), bytes),
                 do: {:ok, %{offset: next}, conn}
          end)

        ["finish"] ->
          with {:ok, n} <- Desk.finish(ctx, target, size, p["id"]),
               do: {:ok, brought(target, n), conn}

        ["cancel"] ->
          with :ok <- Desk.cancel(ctx, target, size, p["id"]), do: {:ok, %{}, conn}
      end

    case result do
      {:ok, answer, conn} -> json(conn, 200, answer)
      :full -> busy(conn)
      {:error, reason} -> problem(conn, 422, reason, taken(ctx, target, reason))
    end
  end

  # A copy beside the file, where this person may see nothing.
  defp brought({:beside, _, version}, %{parent_id: nil}), do: %{version: version, kept: true}
  defp brought({:beside, _, _}, n), do: %{copy: n.id, name: n.name, version: n.version}
  defp brought(_, n), do: %{id: n.id, version: n.version}

  # What is there instead, for the choice of the person.
  defp taken(ctx, target, reason) when reason in [:already_exists, :conflict] do
    case Desk.taken(ctx, target) do
      {:ok, node} -> %{taken: node}
      _ -> %{}
    end
  end

  defp taken(_, _, _), do: %{}

  defp uploaded(count) do
    if is_binary(count) and count =~ ~r/\A[1-9][0-9]{0,3}\z/,
      do: {"success", I18n.t("guest.uploaded", %{"count" => count})}
  end

  defp missing(conn, ctx, nonce),
    do: html(conn, 404, Pages.refusal("drive.missing", ctx, nonce))

  defp who(ctx), do: {ctx.user["client_id"], ctx.user["id"]}

  defp long_text(ctx, work) do
    Places.with_place(:text, who(ctx), @patience, fn ->
      Places.with_place(:body, who(ctx), @patience, work)
    end)
  end

  # The part itself was not read.
  defp busy(conn) do
    conn
    |> put_resp_header("connection", "close")
    |> problem(503, :busy)
  end

  # Nothing of it was read.
  defp too_large(conn) do
    conn
    |> put_resp_header("connection", "close")
    |> json(413, %{error: I18n.t("drive.too_large"), reason: :too_large})
  end

  # `reason` is for the script of the page, `error` for the person.
  defp problem(conn, status, reason, more \\ %{}) do
    known = Enum.find(problems(), &(elem(&1, 0) == reason)) || {:refused, "guest.refused"}
    {code, key} = known
    size = %{"size" => div(ClientRules.file_size(), 1_073_741_824)}
    text = if key == "guest.large", do: I18n.t(key, size), else: I18n.t(key)
    json(conn, status, Map.merge(%{error: text, reason: code}, more))
  end

  defp problems do
    [
      already_exists: "guest.taken",
      no_space: "guest.no_space",
      client_full: "guest.full",
      too_many: "guest.folder_full",
      too_many_uploads: "guest.too_many",
      too_many_copies: "drive.copies_full",
      conflict: "guest.changed",
      invalid_name: "guest.wrong_name",
      file_too_large: "guest.large",
      too_large: "guest.large",
      not_found: "guest.closed",
      forbidden: "guest.closed",
      locked: "guest.locked",
      busy: "guest.busy",
      signed_out: "guest.signed_out"
    ]
  end

  defp which(%{"version" => version, "pin" => pin}), do: {number(version), pin}
  defp which(_), do: :latest

  defp number(text) do
    if is_binary(text) and text =~ ~r/\A[0-9]{1,13}\z/, do: String.to_integer(text)
  end

  defp html(conn, status, text),
    do: conn |> put_resp_content_type("text/html") |> send_resp(status, text)

  defp json(conn, status, data) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(data))
  end

  defp redirect(conn, to), do: conn |> put_resp_header("location", to) |> send_resp(303, "")

  defp refuse(conn, status) do
    conn
    |> put_resp_header("connection", "close")
    |> put_resp_content_type("text/plain")
    |> send_resp(status, I18n.t("error.not_found"))
  end

  defp cookie(conn, name, value, more) do
    text = "#{name}=#{value}; Secure; HttpOnly; SameSite=Strict; Path=/" <> more
    prepend_resp_headers(conn, [{"set-cookie", text}])
  end
end
