defmodule PerimetrBase.Router do
  @behaviour Plug
  import Plug.Conn

  alias PerimetrBase.{
    Accounts,
    Computers,
    DB,
    Endpoint,
    Gate,
    HTML,
    Locale,
    Office,
    Password,
    RuntimeConfig,
    Storage,
    Clients,
    ClientsWeb
  }

  @parser Plug.Parsers.init(parsers: [:urlencoded], length: 32_768)
  @structure_errors PerimetrBase.Structure.errors()

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _) do
    runtime = Endpoint.config(:qa_runtime)
    conn = fetch_cookies(conn)
    preference = conn.req_cookies[Locale.cookie(runtime.port)]
    locale = Locale.resolve(preference, get_req_header(conn, "accept-language"))
    Locale.with_locale(locale, fn -> dispatch(conn, runtime) end)
  end

  defp dispatch(conn, runtime) do
    nonce = Password.token()

    conn =
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header(
        "referrer-policy",
        if(runtime.lan, do: "same-origin", else: "no-referrer")
      )
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("x-frame-options", "DENY")
      |> put_resp_header(
        "content-security-policy",
        "default-src 'none'; style-src 'nonce-#{nonce}'; script-src 'nonce-#{nonce}'; connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
      )

    cond do
      not RuntimeConfig.valid_host?(runtime, conn.host, conn.port, get_req_header(conn, "host")) ->
        error(conn, 403)

      match?(["dav" | _], conn.path_info) or String.starts_with?(conn.request_path, "/dav/") ->
        if runtime.drive, do: PerimetrBase.DAV.call(conn), else: error(conn, 404)

      match?(["app" | _], conn.path_info) ->
        if runtime.drive, do: PerimetrBase.AppWeb.call(conn), else: error(conn, 404)

      conn.method == "GET" and conn.request_path == "/health" ->
        conn |> put_resp_content_type("text/plain") |> send_resp(200, "ok")

      conn.request_path == "/qa/revision" ->
        revision(conn, runtime.revision)

      conn.method == "HEAD" and conn.path_info == ["drive", "download"] ->
        handle(conn, nonce)

      conn.method in ["GET", "POST"] ->
        handle(conn, nonce)

      true ->
        error(conn, 405)
    end
  end

  defp revision(conn, nil), do: error(conn, 404)

  defp revision(%{method: "GET"} = conn, sha) do
    conn |> put_resp_content_type("text/plain") |> send_resp(200, sha)
  end

  defp revision(conn, _), do: error(conn, 405)

  defp handle(conn, nonce) do
    conn =
      %{conn | secret_key_base: Gate.key()}
      |> Plug.Session.call(Plug.Session.init(PerimetrBase.Endpoint.session()))
      |> fetch_session()

    csrf = get_session(conn, "csrf") || Password.token()
    conn = conn |> put_session("csrf", csrf) |> put_private(:ui, {nonce, csrf})
    request(conn, nonce, csrf)
  rescue
    problem -> error(conn, failed(problem))
  catch
    :exit, _ -> error(conn, 503)
  end

  defp request(conn, nonce, csrf) do
    case conn.method do
      method when method in ["GET", "HEAD"] ->
        conn = fetch_query_params(conn)
        process(conn, conn.query_params, nonce, csrf)

      "POST" when conn.path_info in [["drive", "chunk"], ["drive", "content"]] ->
        with true <- Gate.drive?(),
             [token] <- get_req_header(conn, "x-csrf-token"),
             true <- Plug.Crypto.secure_compare(token, csrf) do
          if conn.path_info == ["drive", "chunk"],
            do: PerimetrBase.DriveWeb.chunk(conn),
            else: PerimetrBase.DriveFiles.save(conn)
        else
          _ -> error(conn, 403)
        end

      "POST" ->
        conn =
          if Gate.drive?() and conn.path_info in [["drive", "upload"], ["drive", "version"]] do
            PerimetrBase.DriveWeb.multipart(conn)
          else
            Plug.Parsers.call(conn, @parser)
          end

        token = conn.body_params["_csrf_token"]

        cond do
          not is_binary(token) or not Plug.Crypto.secure_compare(token, csrf) ->
            error(conn, 403)

          conn.path_info in [["login"], ["setup"], ["recover"], ["password"]] and
              not Gate.allow_attempt?() ->
            conn |> put_resp_header("retry-after", "60") |> error(429)

          true ->
            process(conn, conn.body_params, nonce, csrf)
        end
    end
  rescue
    _ in [
      Plug.Parsers.RequestTooLargeError,
      Plug.Parsers.UnsupportedMediaTypeError,
      Plug.Parsers.ParseError,
      Plug.Conn.InvalidQueryError
    ] ->
      error(conn, 400)

    problem ->
      error(conn, failed(problem))
  catch
    :throw, {:upload, status} -> error(conn, status)
    :exit, _ -> error(conn, 503)
  end

  defp failed(problem), do: if(PerimetrDrive.no_space?(problem), do: 507, else: 503)

  # This POST goes through the same signed session and CSRF check as other
  # forms, but never updates an account or organization.
  defp process(%{method: "POST", path_info: ["language"]} = conn, params, _, _) do
    cookie = Locale.cookie(Endpoint.config(:qa_runtime).port)
    location = Locale.return_path(params["return_to"], params["catalog"])

    case Locale.preference(params["locale"]) do
      {:delete, options} ->
        conn |> delete_resp_cookie(cookie, options) |> redirect(location, nil)

      {:set, code, options} ->
        conn
        |> put_resp_cookie(cookie, code, options)
        |> redirect(location, nil)

      :invalid ->
        error(conn, 400)
    end
  end

  defp process(%{path_info: ["drive" | path]} = conn, params, nonce, csrf) do
    if Gate.drive?() do
      PerimetrBase.DriveWeb.call(conn, path, params, nonce, csrf)
    else
      error(conn, 404)
    end
  end

  defp process(conn, params, nonce, csrf) do
    sid = get_session(conn, "sid")
    method = conn.method
    path = conn.path_info

    result =
      DB.transaction(fn db, settings ->
        user = if settings["phase"] == "active", do: Accounts.current(db, sid)

        case method do
          "GET" ->
            {view, data} = page(db, settings["phase"], user, path, params)
            {:page, view, data, user, settings["organization"]}

          "POST" ->
            submit(db, settings["phase"], user, path, params, sid)
        end
      end)

    case result do
      {:ok, {:page, view, _, user, org}} when view in [:manage, :editor] ->
        conn =
          conn
          |> put_private(:phoenix_endpoint, PerimetrBase.Endpoint)
          |> Plug.CSRFProtection.call(Plug.CSRFProtection.init([]))

        opts = %{
          "locale" => Locale.current(),
          "path" => path,
          "query" => Map.take(params, ~w(catalog edit department_id))
        }

        live = Phoenix.Component.live_render(conn, PerimetrBase.ManagementLive, session: opts)
        content = Phoenix.HTML.safe_to_string(live)

        html =
          HTML.render(
            :live,
            content,
            user,
            org,
            csrf,
            nonce,
            get_session(conn, "notice"),
            Locale.destination(conn.request_path, params)
          )

        conn
        |> delete_session("notice")
        |> put_resp_content_type("text/html")
        |> send_resp(200, html)

      {:ok, {:page, view, data, user, org}} ->
        html =
          HTML.render(
            view,
            data,
            user,
            org,
            csrf,
            nonce,
            get_session(conn, "notice"),
            Locale.destination(conn.request_path, params)
          )

        conn
        |> delete_session("notice")
        |> put_resp_content_type("text/html")
        |> send_resp(200, html)

      {:ok, {:unlocked, file, digest}} ->
        Storage.consume(file, digest)
        conn |> clear_session() |> redirect("/", "ready")

      {:ok, {:login, token}} ->
        conn |> clear_session() |> put_session("sid", token) |> redirect("/", nil)

      {:ok, :logout} ->
        conn |> configure_session(drop: true) |> redirect("/", nil)

      # What was asked for is there already.
      {:ok, {:saved, location, id, notice}} ->
        if inline?(conn),
          do: json(conn, 200, %{saved: true, id: to_string(id)}),
          else: redirect(conn, location, notice)

      {:ok, {:saved, location, id}} ->
        if inline?(conn),
          do: json(conn, 200, %{saved: true, id: to_string(id)}),
          else: redirect(conn, location, "saved")

      {:ok, {:deleted, table, id}} ->
        if inline?(conn),
          do: json(conn, 200, %{deleted: true, id: to_string(id)}),
          else: redirect(conn, "/manage?catalog=#{table}", "deleted")

      {:error, reason}
      when method == "POST" and
             (is_map_key(params, "details") or is_map_key(params, "structure") or
                reason in @structure_errors) and
             hd(path) == "employees" and length(path) in [1, 2] and
             (reason in @structure_errors or
                reason in [
                  :invalid,
                  :personnel_invalid,
                  :personnel_duplicate,
                  :position_review,
                  :stale
                ]) ->
        status = if reason == :stale, do: 409, else: 422
        notice = Atom.to_string(reason)

        if inline?(conn) do
          json(conn, status, %{error: reason, message: HTML.message(notice)})
        else
          retry_employee(conn, path, params, csrf, nonce, status, notice)
        end

      {:error, reason}
      when method == "POST" and hd(path) in ["clients", "people", "folders"] and
             (reason in [:invalid, :login_taken, :name_taken, :consent, :reset] or
                (is_tuple(reason) and elem(reason, 0) == :owner_active)) ->
        retry_clients(conn, path, params, csrf, nonce, reason)

      {:error, {:organization, field}} ->
        if inline?(conn),
          do: json(conn, 422, %{error: :invalid, field: field}),
          else: redirect(conn, retry_path(path), "organization." <> field)

      {:error, {:catalog, field}} ->
        if inline?(conn),
          do: json(conn, 422, %{error: :invalid, field: field}),
          else: redirect(conn, retry_path(path), "catalog." <> field)

      {:error, reason}
      when reason in [
             :has_offices,
             :has_clients,
             :has_members,
             :has_staff,
             :linked,
             :position_linked,
             :structure_linked,
             :stale
           ] ->
        if inline?(conn),
          do: json(conn, 409, %{error: reason, message: HTML.message(Atom.to_string(reason))}),
          else: redirect(conn, retry_path(path), Atom.to_string(reason))

      {:error, :missing} ->
        error(conn, 404)

      {:error, :forbidden} ->
        error(conn, 403)

      {:error, :anonymous} ->
        conn |> delete_session("sid") |> redirect("/", nil)

      {:error, reason}
      when reason in [:invalid, :credentials, :reset, :position_invalid, :position_review] ->
        cond do
          method == "GET" -> error(conn, 400)
          inline?(conn) -> json(conn, 422, %{error: reason})
          true -> redirect(conn, retry_path(path), Atom.to_string(reason))
        end

      _ ->
        error(conn, 503)
    end
  end

  defp retry_employee(conn, path, params, csrf, nonce, status, notice) do
    path = if path == ["employees"], do: ["employees", "new"], else: path
    sid = get_session(conn, "sid")

    # The failed write rolled back. Reauthorize before rebuilding the form.
    result =
      DB.transaction(fn db, settings ->
        user = if settings["phase"] == "active", do: Accounts.current(db, sid)
        {:editor, data} = page(db, settings["phase"], user, path, %{})
        {data, user, settings["organization"]}
      end)

    case result do
      {:ok, {data, user, org}} ->
        content = PerimetrBase.ManagementLive.retry_editor(data, params, csrf)

        html =
          HTML.render(
            :editor,
            content,
            user,
            org,
            csrf,
            nonce,
            notice,
            Locale.destination("/" <> Enum.join(path, "/"), %{})
          )

        conn |> put_resp_content_type("text/html") |> send_resp(status, html)

      {:error, :invalid} ->
        error(conn, 400)

      _ ->
        error(conn, 403)
    end
  end

  # The same for a form about clients.
  defp retry_clients(conn, path, params, csrf, nonce, reason) do
    sid = get_session(conn, "sid")

    result =
      DB.transaction(fn db, settings ->
        user = if settings["phase"] == "active", do: Accounts.current(db, sid)
        unless user["role"] == "owner", do: DB.reject(db, :forbidden)
        {ClientsWeb.retry(db, path, params), user, settings["organization"]}
      end)

    case result do
      {:ok, {{back, page, typed}, user, org}} ->
        content = ClientsWeb.content(page, csrf, typed)

        notice =
          case reason do
            {name, who} -> {"error", PerimetrBase.I18n.t("notice.#{name}", %{"name" => who})}
            :reset -> "client_reset"
            name -> Atom.to_string(name)
          end

        html = HTML.render(:retry, content, user, org, csrf, nonce, notice, back)
        conn |> put_resp_content_type("text/html") |> send_resp(422, html)

      {:error, reason} ->
        error(conn, if(reason in [:missing, :invalid], do: 404, else: 403))
    end
  end

  defp page(_, phase, nil, [], _) when phase in ["setup", "recover", "active"],
    do: {:entry, phase}

  defp page(db, _, nil, _, _), do: DB.reject(db, :anonymous)
  defp page(db, _, user, [], p), do: {:directory, Office.directory(db, user, p)}
  defp page(_, _, _, ["password"], _), do: {:password, nil}
  defp page(db, _, user, ["computers"], _), do: {:computers, Computers.list(db, user)}

  # ManagementLive reauthorizes and loads the private editor in its own transaction.
  defp page(_, _, %{"role" => "owner"}, ["manage"], _), do: {:manage, nil}

  defp page(db, _, %{"role" => "owner"}, ["employees", "new"], params),
    do: {:editor, Office.new_editor(db, params["department_id"])}

  defp page(db, _, %{"role" => "owner"}, ["employees", id], _),
    do: {:editor, Office.editor(db, id)}

  defp page(db, _, %{"role" => "owner"}, ["audit"], _) do
    {:audit, DB.rows(db, "SELECT * FROM audit ORDER BY id DESC LIMIT 500")}
  end

  defp page(db, _, %{"role" => "owner"}, ["clients" | _] = path, params) do
    unless Gate.drive?(), do: DB.reject(db, :missing)
    {:clients, ClientsWeb.page(db, path, params)}
  end

  defp page(db, _, _, _, _), do: DB.reject(db, :forbidden)

  defp submit(db, phase, nil, [phase], p, _) when phase in ["setup", "recover"],
    do: Accounts.unlock(db, phase, p)

  defp submit(db, "active", nil, ["login"], p, _), do: Accounts.login(db, p)
  defp submit(db, _, nil, _, _, _), do: DB.reject(db, :forbidden)
  defp submit(db, "active", user, ["logout"], _, sid), do: Accounts.logout(db, user, sid)
  defp submit(db, "active", user, ["password"], p, _), do: Accounts.personal(db, user, p)
  defp submit(db, "active", user, ["computers", id], _, _), do: Computers.revoke!(db, user, id)

  defp submit(db, "active", %{"role" => "owner"} = user, [kind | _] = path, p, _)
       when kind in ["clients", "people", "folders"] do
    unless Gate.drive?(), do: DB.reject(db, :missing)
    Clients.save(db, user, path, p)
  end

  defp submit(db, "active", %{"role" => "owner"}, path, p, _), do: Office.save(db, path, p)
  defp submit(db, _, _, _, _, _), do: DB.reject(db, :forbidden)

  defp retry_path(["password"]), do: "/password"
  defp retry_path(["computers" | _]), do: "/computers"
  defp retry_path(["employees"]), do: "/employees/new"

  defp retry_path(["employees", id | _]) do
    if Regex.match?(~r/\A[1-9][0-9]{0,17}\z/, id),
      do: "/employees/#{id}",
      else: "/manage?catalog=staff"
  end

  defp retry_path(["organization"]), do: "/manage?catalog=organization"

  defp retry_path([kind, id | _]) when kind in ~w(entities offices departments positions) do
    if Regex.match?(~r/\A[1-9][0-9]{0,17}\z/, id),
      do: "/manage?catalog=#{kind}&edit=#{id}",
      else: retry_path([kind])
  end

  defp retry_path([first | _]) when first in ~w(entities offices departments positions),
    do: "/manage?catalog=#{first}"

  defp retry_path(_), do: "/"

  defp inline?(conn), do: get_req_header(conn, "accept") == ["application/json"]

  defp json(conn, status, result) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(result))
  end

  defp redirect(conn, location, notice) do
    conn = if notice, do: put_session(conn, "notice", notice), else: conn
    conn |> put_resp_header("location", location) |> send_resp(303, "")
  end

  defp error(conn, status) do
    key =
      case status do
        403 -> "error.forbidden"
        404 -> "error.not_found"
        405 -> "error.method"
        413 -> "error.too_large"
        429 -> "error.throttle"
        503 -> "error.unavailable"
        507 -> "drive.no_space"
        _ -> "error.invalid"
      end

    with {nonce, csrf} <- conn.private[:ui],
         true <- Enum.any?(get_req_header(conn, "accept"), &String.contains?(&1, "text/html")) do
      html = HTML.render(:error, {status, key}, nil, nil, csrf, nonce, nil, "/")
      conn |> put_resp_content_type("text/html") |> send_resp(status, html)
    else
      _ ->
        conn |> put_resp_content_type("text/plain") |> send_resp(status, PerimetrBase.I18n.t(key))
    end
  end
end
