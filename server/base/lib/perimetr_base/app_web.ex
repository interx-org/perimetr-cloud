defmodule PerimetrBase.AppWeb do
  @moduledoc false
  # The desktop program: sign-in, documents, versions and search. Its files go over DAV
  # with the same token. Router and LanAdapter have already checked TLS, the
  # client network and Host. A page of another site cannot send this content type
  # or header, and no cookie counts here. Only "open" is a form: the window of the
  # program sends its grant with it, see DrivePages.
  import Plug.Conn
  alias PerimetrBase.{Computers, DB, Drive, DriveDocs, DriveEditor, DriveFiles, DrivePages}
  alias PerimetrBase.{DriveSearch, DriveWeb, Endpoint, Gate, Locale, RuntimeConfig}

  @limit 8192
  @form "application/x-www-form-urlencoded"

  def call(%{method: "POST", path_info: ["app", op]} = conn)
      when op in ~w(login logout docs page open versions rollback search) do
    form = op == "open"

    with :ok <- origin(conn),
         :ok <- type(conn, if(form, do: @form, else: "application/json")),
         {:ok, params, conn} <- body(conn, if(form, do: &form/1, else: &Jason.decode/1)) do
      run(op, conn, params)
    else
      {:error, status} -> json(conn, status, %{error: "request"})
    end
  rescue
    _ -> json(conn, 503, %{error: "unavailable"})
  catch
    :exit, _ -> json(conn, 503, %{error: "unavailable"})
  end

  def call(%{path_info: ["app", _]} = conn) when conn.method != "POST",
    do: conn |> put_resp_header("allow", "POST") |> json(405, %{error: "request"})

  def call(conn), do: json(conn, 404, %{error: "request"})

  defp origin(conn) do
    own = RuntimeConfig.origin(Endpoint.config(:qa_runtime))
    if get_req_header(conn, "origin") == [own], do: :ok, else: {:error, 403}
  end

  defp type(conn, type) do
    if get_req_header(conn, "content-type") == [type],
      do: :ok,
      else: {:error, 415}
  end

  defp form(bytes) do
    {:ok, Plug.Conn.Query.decode(bytes)}
  rescue
    Plug.Conn.InvalidQueryError -> {:error, :invalid}
  end

  defp body(conn, decode) do
    with {:ok, bytes, conn} when byte_size(bytes) <= @limit <- read_body(conn, length: @limit),
         {:ok, %{} = params} <- decode.(bytes) do
      {:ok, params, conn}
    else
      {:error, _} -> {:error, 400}
      {:ok, _} -> {:error, 400}
      _ -> {:error, 413}
    end
  end

  defp run("login", conn, params) do
    if Gate.allow_attempt?() do
      result =
        DB.transaction(fn db, settings ->
          if settings["phase"] != "active", do: DB.reject(db, :credentials)
          Computers.login(db, params)
        end)

      case result do
        {:ok, answer} -> json(conn, 200, answer)
        {:error, :device} -> json(conn, 400, %{error: "request"})
        {:error, :no_drive} -> json(conn, 403, %{error: "no_drive"})
        # Also a login or password that no account can have.
        {:error, _} -> json(conn, 401, %{error: "credentials"})
      end
    else
      conn |> put_resp_header("retry-after", "60") |> json(429, %{error: "throttle"})
    end
  end

  # The key goes only to the pages of files, and to no address outside of /drive.
  defp run("open", conn, params) do
    runtime = Endpoint.config(:qa_runtime)

    with %{"cap" => cap} when is_binary(cap) and map_size(params) == 1 <- params,
         {:ok, key, page} <- DrivePages.redeem(cap),
         {:ok, _} <- Drive.context({:app, page.token}),
         {:set, code, options} <- Locale.preference(page.locale) do
      conn
      |> put_resp_cookie(Locale.cookie(runtime.port), code, options)
      |> put_resp_cookie(DriveFiles.cookie(), key,
        path: "/drive",
        http_only: true,
        same_site: "Strict",
        secure: runtime.lan != nil
      )
      |> put_resp_header("location", DriveFiles.url(page.id))
      |> send_resp(303, "")
    else
      _ -> json(conn, 403, %{error: "forbidden"})
    end
  end

  defp run(op, conn, params) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, ctx} <- Drive.context({:app, token}) do
      case act(op, params, ctx, token) do
        {:ok, answer} -> json(conn, 200, answer)
        {:error, reason} -> refuse(conn, reason)
      end
    else
      _ -> json(conn, 401, %{error: "unauthorized"})
    end
  end

  # The sign-in may have ended between two checks.
  defp refuse(conn, :unauthorized), do: json(conn, 401, %{error: "unauthorized"})
  defp refuse(conn, reason), do: DriveWeb.refuse(conn, reason)

  defp act("logout", _, ctx, token) do
    with {:ok, :ok} <- DB.transaction(fn db, _ -> Computers.logout(db, ctx.user, token) end),
         do: {:ok, %{}}
  end

  defp act("docs", %{"id" => id, "expected" => version} = p, ctx, _)
       when map_size(p) == 2 and is_integer(version) do
    with origin when is_binary(origin) <- DriveDocs.origin(),
         {:ok, cap} <- DriveDocs.issue(ctx, id, version) do
      {:ok, %{origin: origin, cap: cap}}
    else
      nil -> {:error, :unavailable}
      error -> error
    end
  end

  defp act("page", %{"id" => id} = p, ctx, token) when map_size(p) == 1 do
    with :ok <- DriveFiles.openable(ctx, id),
         {:ok, cap} <- DrivePages.issue(token, id, Locale.current()),
         do: {:ok, %{origin: DriveDocs.origin(), cap: cap}}
  end

  defp act("versions", %{"id" => id} = p, ctx, _) do
    before = p["before"]

    if Map.keys(p) -- ~w(id before) == [] and
         (is_nil(before) or (is_integer(before) and before > 0)),
       do: DriveEditor.history(ctx, id, before),
       else: {:error, :invalid_input}
  end

  defp act("rollback", %{"id" => id, "source" => source, "expected" => expected} = p, ctx, _)
       when is_integer(source) and is_integer(expected) do
    confirmed = Map.get(p, "confirmed", false)

    if Map.keys(p) -- ~w(id source expected confirmed) == [] and is_boolean(confirmed) do
      with {:ok, node} <- DriveDocs.rollback(ctx, id, source, expected, confirmed),
           do: {:ok, %{version: node.version}}
    else
      {:error, :invalid_input}
    end
  end

  # The first part of a path is the folder as the program shows it.
  defp act("search", %{"q" => q} = p, ctx, token) do
    with true <- Map.keys(p) -- ~w(q page) == [],
         {:ok, found} <- DriveSearch.find(ctx.session, q, Map.get(p, "page", 1)),
         {:ok, {_, roots}} <- Drive.entrance(token) do
      labels = Map.new(roots, &{&1.id, &1.label})
      # A folder may have been closed in between.
      items = for %{root_id: root} = n <- found.items, labels[root], do: item(n, labels[root])
      {:ok, %{total: found.total, waiting: found.waiting, items: items}}
    else
      false -> {:error, :invalid_input}
      error -> error
    end
  end

  defp act(_, _, _, _), do: {:error, :invalid_input}

  defp item(n, label) do
    %{
      id: n.id,
      kind: n.kind,
      name: n.name,
      version: n.version,
      path: [label | tl(n.path)],
      state: n.state,
      snippet: for({kind, text} <- n.snippet, do: [text, kind == :hit])
    }
  end

  defp json(conn, status, data),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(data))
end
