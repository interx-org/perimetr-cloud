defmodule PerimetrBase.DriveWeb do
  @moduledoc false
  import Plug.Conn
  import PerimetrBase.HTML, only: [ht: 1, ht: 2]

  alias PerimetrBase.{
    Drive,
    DriveDocs,
    DriveEditor,
    DriveFiles,
    DrivePreview,
    DriveRender,
    DriveStream,
    HTML,
    I18n,
    Locale,
    Password
  }

  alias PerimetrDrive, as: D

  # Values for the messages of refusals.
  @limits %{"limit" => D.max_children()}

  # Plug's multipart parser normally spools uploads to disk. Only these two
  # forms accept parts, and both the envelope and each part have hard caps.
  def multipart(conn) do
    with [length] <- get_req_header(conn, "content-length"),
         true <- Regex.match?(~r/\A[0-9]{1,10}\z/, length),
         [] <- get_req_header(conn, "transfer-encoding"),
         ["multipart/form-data;" <> _] <- get_req_header(conn, "content-type") do
      if String.to_integer(length) > 1_064_960, do: throw({:upload, 413})
      parts(conn, %{})
    else
      _ -> throw({:upload, 400})
    end
  end

  defp parts(conn, params) when map_size(params) <= 5 do
    case read_part_headers(conn, length: 4096, read_length: 4096) do
      {:done, c} when is_map_key(params, "file") ->
        %{c | body_params: params}

      {:ok, headers, c} ->
        disposition = List.keyfind(headers, "content-disposition", 0)
        {key, filename} = field(disposition)
        if Map.has_key?(params, key), do: throw({:upload, 400})
        limit = if filename, do: 1_048_576, else: 256

        case read_part_body(c, length: limit + 1, read_length: 8192) do
          {:ok, value, c} when byte_size(value) <= limit ->
            data = if filename, do: {filename, value}, else: value
            parts(c, Map.put(params, key, data))

          _ ->
            throw({:upload, 413})
        end

      _ ->
        throw({:upload, 400})
    end
  end

  defp parts(_, _), do: throw({:upload, 400})

  defp field({"content-disposition", value}) do
    case Regex.run(
           ~r/\Aform-data;\s*name="(_csrf_token|parent|id|expected|file)"(?:;\s*filename="([^"\r\n]+)")?\z/,
           value
         ) do
      [_, "file", filename] -> {"file", filename}
      [_, key] when key != "file" -> {key, nil}
      _ -> throw({:upload, 400})
    end
  end

  defp field(_), do: throw({:upload, 400})

  # Router has authenticated the signed session cookie and checked the CSRF header.
  def chunk(c) do
    with {:ok, ctx} <- Drive.context(get_session(c, "sid")),
         ["application/octet-stream"] <- get_req_header(c, "content-type"),
         [] <- get_req_header(c, "content-encoding"),
         [id] <- get_req_header(c, "upload-id"),
         true <- D.Input.node_id?(id),
         [raw] <- get_req_header(c, "upload-offset"),
         offset when is_integer(offset) <- position(raw),
         {:ok, bytes, c} <- read_body(c, length: D.block_size() + 1, read_length: 65536),
         {:ok, next} <- D.chunk(Drive.handle(), ctx.session, id, offset, bytes) do
      json(c, 200, %{offset: next})
    else
      {:more, _, c} -> upload_error(c, :too_large)
      {:error, reason} -> upload_error(c, reason)
      _ -> upload_error(c, :invalid_input)
    end
  end

  defp position(v) when is_binary(v) do
    if Regex.match?(~r/\A[0-9]{1,13}\z/, v), do: String.to_integer(v)
  end

  defp position(_), do: nil

  def json(c, status, data),
    do: c |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(data))

  # A reason for a program instead of a page.
  def refuse(c, reason) do
    case reason do
      {:editing, names} ->
        json(c, 409, %{error: "editing", names: names})

      {:others, others} ->
        json(c, 409, Map.put(others, :error, "others"))

      _ ->
        json(c, elem(problem(reason), 0), %{
          error: if(is_atom(reason), do: reason, else: :unavailable)
        })
    end
  end

  def upload_error(c, reason) do
    {status, key} = problem(reason)
    json(c, status, %{error: I18n.t(key, @limits)})
  end

  def call(%{method: "GET"} = conn, ["open"], p, nonce, csrf),
    do: DriveFiles.page(conn, p, nonce, csrf)

  def call(%{method: "GET"} = conn, ["content"], p, nonce, csrf),
    do: DriveFiles.show(conn, p, nonce, csrf)

  def call(conn, path, p, nonce, csrf) do
    with {:ok, ctx} <- Drive.context(get_session(conn, "sid")),
         true <- Enum.all?(p, fn {k, v} -> is_binary(v) or (k == "file" and is_tuple(v)) end),
         result <- dispatch(conn.method, path, p, ctx, csrf) do
      case result do
        {:html, content} ->
          conn =
            if path == ["preview"] do
              [policy] = get_resp_header(conn, "content-security-policy")
              put_resp_header(conn, "content-security-policy", policy <> "; img-src data:")
            else
              conn
            end

          body =
            HTML.render(
              :drive,
              content,
              ctx.user,
              ctx.organization,
              csrf,
              nonce,
              get_session(conn, "notice"),
              if(conn.method == "GET",
                do: Locale.destination(conn.request_path, p),
                else: Locale.destination("/drive", %{"folder" => p["root"]})
              )
            )

          conn
          |> delete_session("notice")
          |> put_resp_content_type("text/html")
          |> send_resp(200, body)

        {:file, file} ->
          name = URI.encode(file.name, &URI.char_unreserved?/1)

          conn
          |> put_resp_header("content-disposition", "attachment; filename*=UTF-8''" <> name)
          |> DriveStream.download(ctx.session, file, nil)

        {:json, data} ->
          json(conn, 200, data)

        {:docs, origin, cap} ->
          docs_page(conn, origin, cap, nonce)

        {:saved, url} ->
          conn
          |> put_session("notice", "saved")
          |> put_resp_header("location", url)
          |> send_resp(303, "")

        {:error, reason} ->
          failure(conn, reason, nonce, csrf)
      end
    else
      {:error, reason} -> failure(conn, reason, nonce, csrf)
      _ -> failure(conn, :invalid_input, nonce, csrf)
    end
  end

  # A bare page. Its policy allows this one script and a form post to the
  # document gateway, nothing else. The capability never enters a URL.
  defp docs_page(conn, origin, cap, nonce) do
    label = ht("drive.docs")

    body = """
    <!doctype html>
    <html lang="#{Locale.current()}" dir="#{Locale.direction()}"><head><meta charset="utf-8"><title>#{label}</title></head>
    <body><form method="post" action="#{h(origin)}/start">#{hidden("cap", cap)}<button>#{label}</button></form>
    <script nonce="#{h(nonce)}">document.forms[0].submit()</script></body></html>
    """

    conn
    |> put_resp_header("referrer-policy", "strict-origin")
    |> put_resp_header(
      "content-security-policy",
      "default-src 'none'; script-src 'nonce-#{nonce}'; form-action #{origin}; base-uri 'none'; frame-ancestors 'none'"
    )
    |> put_resp_content_type("text/html")
    |> send_resp(200, body)
  end

  defp problem(reason) do
    case reason do
      :not_found ->
        {404, "drive.missing"}

      r when r in [:forbidden, :unauthorized] ->
        {403, "drive.forbidden"}

      :read_only ->
        {403, "file.read_only"}

      :conflict ->
        {409, "drive.conflict"}

      :already_exists ->
        {409, "drive.duplicate"}

      :busy ->
        {429, "drive.busy"}

      :unsupported ->
        {422, "drive.unsupported"}

      :locked ->
        {423, "drive.locked"}

      :too_large ->
        {413, "drive.too_large"}

      :too_many ->
        {507, "drive.folder_full"}

      :no_space ->
        {507, "drive.no_space"}

      :unavailable ->
        {503, "drive.unavailable"}

      _ ->
        {422, "drive.invalid"}
    end
  end

  def failure(%{path_info: ["drive", "transfer"]} = c, reason, _, _), do: upload_error(c, reason)

  # The desktop client reads these. It needs the reason and names, not a page.
  def failure(%{path_info: ["drive", op]} = c, reason, _, _)
      when op in ["versions", "rollback"],
      do: refuse(c, reason)

  # The browser gets the same refusals as a page. Only the work of others can be
  # confirmed, and the form repeats the head that the question was asked about.
  def failure(%{path_info: ["drive", "restore"]} = c, {kind, details}, nonce, csrf)
      when kind in [:editing, :others] do
    p = c.body_params

    content =
      case kind do
        :editing ->
          "<p>#{ht("drive.editing", %{"names" => Enum.join(details, ", ")})}</p>"

        :others ->
          %{names: names, unknown: unknown} = details
          fields = for k <- ~w(id source expected), do: hidden(k, p[k])

          named =
            if names != [],
              do: "<p>#{ht("drive.others", %{"names" => Enum.join(names, ", ")})}</p>"

          unnamed =
            if unknown > 0, do: "<p>#{ht("drive.unknown_author", %{"count" => unknown})}</p>"

          "#{named}#{unnamed}" <>
            form("restore", csrf, "#{fields}#{hidden("confirmed", "1")}", ht("drive.restore"))
      end

    back = ~s(<p><a href="/drive/history?id=#{h(p["id"])}">#{ht("drive.back_history")}</a></p>)
    content = "<section>#{content}#{back}</section>"
    body = HTML.render(:drive, content, nil, nil, csrf, nonce, nil, "/drive")
    c |> put_resp_content_type("text/html") |> send_resp(409, body)
  end

  def failure(conn, reason, nonce, csrf) do
    {status, key} = problem(reason)
    text = ht(key, @limits)
    content = ~s(<section><p>#{text}</p><a href="/drive">#{ht("drive.back")}</a></section>)
    body = HTML.render(:drive, content, nil, nil, csrf, nonce, nil, "/drive")
    conn |> put_resp_content_type("text/html") |> send_resp(status, body)
  end

  defp dispatch("GET", [], p, ctx, csrf) do
    d = Drive.handle()
    s = ctx.session
    folder = p["folder"]
    q = p["q"]
    search = q not in [nil, ""]
    cursor = p["after"]

    with {:ok, {node, right}} <-
           if(folder, do: D.rights(d, s, folder), else: {:ok, {nil, :owner}}),
         {:ok, nodes} <-
           if(search, do: D.search(d, s, q, cursor), else: D.list(d, s, folder, cursor)),
         {:ok, controls} <- if(search, do: {:ok, ""}, else: controls(s, node, right, csrf)) do
      title =
        cond do
          search -> ht("drive.results")
          node -> h(node.name)
          true -> ht("drive.home")
        end

      up =
        if node && !search,
          do: ~s(<a href="#{h(folder_url(node.parent_id))}">↑ #{ht("drive.up")}</a>),
          else: ""

      more =
        if length(nodes) == 50 do
          params =
            if search, do: %{"q" => q}, else: if(folder, do: %{"folder" => folder}, else: %{})

          url = URI.encode_query(Map.put(params, "after", List.last(nodes).id))

          ~s(<a href="/drive?#{h(url)}">#{ht("drive.next")} #{if Locale.direction() == "rtl", do: "←", else: "→"}</a>)
        end

      {:html,
       """
       <small>#{ht("drive.office", %{"office" => ctx.office})}</small><h1><a href="/drive">#{ht("nav.drive")}</a></h1>
       <a href="/drive/bin">#{ht("drive.bin")}</a>
       <form method="get" action="/drive" class="row search"><label>#{ht("drive.search")}
       <input type="search" name="q" value="#{h(q)}" placeholder="#{ht("drive.placeholder")}"></label>
       <button>#{ht("search.submit")}</button></form>
       <section>#{up}<h2>#{title}</h2>
       #{if nodes == [], do: "<p>#{ht("drive.empty")}</p>", else: Enum.map_join(nodes, &row(&1, csrf, !search and right in [:owner, :write]))}
       #{more}</section>#{controls}
       """}
    end
  end

  defp dispatch(method, ["download"], p, ctx, _) when method in ["GET", "HEAD"] do
    v = if p["version"], do: number(p["version"]), else: :latest
    with {:ok, file} <- D.open_file(Drive.handle(), ctx.session, p["id"], v), do: {:file, file}
  end

  defp dispatch("POST", ["preview"], p, ctx, _) do
    if map_size(p) == 3 and Map.has_key?(p, "id") and Map.has_key?(p, "expected") do
      with {:ok, n, pages} <- DrivePreview.load(ctx, p["id"], number(p["expected"])) do
        {:html,
         """
         <section id="drive-preview">
         <a class="preview-back" href="#{h(folder_url(n.parent_id))}">↑ #{ht("drive.folder_link")}</a>
         <h1>#{ht("drive.preview")} · <bdi>#{h(n.name)}</bdi></h1>
         <div class="contact"><strong dir="ltr">ONLYOFFICE Docs Community</strong>
         <a href="/drive/download?id=#{h(n.id)}&amp;version=#{n.version}" download>#{ht("drive.download", %{"version" => n.version})}</a></div>
         #{pages |> Enum.with_index(1) |> Enum.map_join(&preview_page/1)}
         </section>
         """}
      end
    else
      {:error, :invalid_input}
    end
  end

  defp dispatch("POST", ["docs"], p, ctx, _) do
    case {DriveDocs.origin(), p} do
      {nil, _} ->
        {:error, :not_found}

      {origin, %{"id" => id, "expected" => version}} when map_size(p) == 3 ->
        with {:ok, cap} <- DriveDocs.issue(ctx, id, number(version)), do: {:docs, origin, cap}

      _ ->
        {:error, :invalid_input}
    end
  end

  defp dispatch("POST", ["versions"], p, ctx, _) do
    before = if p["before"], do: number(p["before"])

    with true <- Map.keys(p) -- ~w(_csrf_token id before) == [],
         true <- is_nil(p["before"]) or (is_integer(before) and before > 0),
         {:ok, page} <- DriveEditor.history(ctx, p["id"], before) do
      {:json, page}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_input}
    end
  end

  defp dispatch("POST", ["rollback"], p, ctx, _) do
    with {:ok, n} <- rollback(ctx, p), do: {:json, %{version: n.version}}
  end

  defp dispatch("POST", ["restore"], p, ctx, _) do
    with {:ok, n} <- rollback(ctx, p), do: {:saved, "/drive/history?id=" <> n.id}
  end

  defp dispatch("POST", ["edit"], %{"id" => id, "expected" => version} = p, ctx, csrf)
       when map_size(p) == 3 do
    with {:ok, n, fields, ticket} <- DriveEditor.open(ctx, id, number(version)) do
      controls =
        Enum.map_join(fields, fn [key, value] ->
          case key do
            "p" <> index ->
              """
              <label>#{ht("drive.paragraph", %{"number" => index})}
              <textarea name="#{h(key)}" rows="3" dir="auto" maxlength="1024">#{h(value)}</textarea></label>
              """

            _ ->
              """
              <label><bdi dir="ltr">#{h(key)}</bdi>
              <input name="#{h(key)}" dir="auto" maxlength="1024" required value="#{h(value)}"></label>
              """
          end
        end)

      layout = if DriveRender.format(n.name) == ?X, do: "grid", else: "stack"

      {:html,
       """
       <section id="drive-editor">
       <a href="/drive/history?id=#{h(n.id)}">↑ #{ht("drive.history", %{"version" => n.version})}</a>
       <h1>#{ht("drive.edit")} · <bdi>#{h(n.name)}</bdi></h1>
       <strong dir="ltr">ONLYOFFICE Docs Community</strong>
       <p>#{ht("drive.edit_hint")}</p>
       <form method="post" action="/drive/save" autocomplete="off" class="stack">
       #{hidden("_csrf_token", csrf)}#{hidden("id", n.id)}#{hidden("expected", n.version)}#{hidden("ticket", ticket)}
       <div class="#{layout}">#{controls}</div>
       <button>#{ht("drive.save_version")}</button>
       </form></section>
       """}
    end
  end

  defp dispatch(
         "POST",
         ["save"],
         %{"id" => id, "expected" => version, "ticket" => ticket} = p,
         ctx,
         _
       ) do
    values = Map.drop(p, ~w(id expected ticket _csrf_token))

    with {:ok, n} <- DriveEditor.save(ctx, id, number(version), ticket, values),
         do: {:saved, "/drive/history?id=" <> n.id}
  end

  defp dispatch("POST", [op], _, _, _) when op in ["edit", "save"], do: {:error, :invalid_input}

  defp dispatch("GET", ["history"], p, ctx, csrf) do
    d = Drive.handle()

    with {:ok, {n, right}} <- D.rights(d, ctx.session, p["id"]),
         {:ok, vs} <- D.versions(d, ctx.session, n.id, number(p["after"] || "0")) do
      fields = hidden("id", n.id) <> hidden("expected", n.version)

      upload =
        if right != :read,
          do: form("version", csrf, fields <> file_input(), ht("drive.upload_version"))

      authors = DriveEditor.authors(ctx, n, vs)
      folded = if p["all"] == "1", do: [], else: DriveEditor.folded(ctx.workspace, n.id, vs)
      shown = Enum.reject(vs, &(&1.version in folded))

      all =
        if length(shown) < length(vs),
          do:
            ~s(<p><a href="/drive/history?id=#{h(n.id)}&amp;all=1">#{ht("file.all_versions")}</a></p>)

      rows =
        Enum.map_join(shown, fn v ->
          author = if name = authors[v.version], do: "<bdi>#{h(name)}</bdi>"

          restore =
            if right != :read and v.version != n.version,
              do:
                form("restore", csrf, fields <> hidden("source", v.version), ht("drive.restore"))

          """
          <div class="contact"><a href="/drive/download?id=#{h(n.id)}&amp;version=#{h(v.version)}">#{ht("drive.download", %{"version" => v.version})}</a>
          <span>#{ht("drive.bytes", %{"size" => v.size})}</span>#{author}#{restore}</div>
          """
        end)

      more =
        if length(vs) == 50,
          do:
            ~s(<a href="/drive/history?id=#{h(n.id)}&amp;after=#{h(List.last(vs).version)}#{if p["all"] == "1", do: "&amp;all=1"}">#{ht("drive.next")} #{if Locale.direction() == "rtl", do: "←", else: "→"}</a>)

      {:html,
       """
       <a href="#{h(folder_url(n.parent_id))}">↑ #{ht("drive.folder_link")}</a><h1>#{h(n.name)}</h1>
       #{edit_form(n, csrf, right in [:owner, :write])}
       <section><h2>#{ht("drive.current", %{"version" => n.version})}</h2>#{rows}#{more}#{all}</section>
       #{if upload, do: "<section>" <> upload <> trash_form(n, csrf) <> "</section>"}
       """}
    end
  end

  defp dispatch("GET", ["bin"], p, ctx, csrf) do
    with {:ok, nodes} <- D.bin(Drive.handle(), ctx.session, p["after"]) do
      rows =
        Enum.map_join(nodes, fn n ->
          parent =
            if n.parent_id,
              do: ~s(<a href="#{h(folder_url(n.parent_id))}">#{ht("drive.folder_link")}</a>),
              else: ht("drive.home")

          kind =
            if n.kind == :folder,
              do: ht("drive.folder"),
              else: ht("drive.current", %{"version" => n.version})

          ~s(<div class="contact"><bdi>#{h(n.name)}</bdi><span>#{kind}</span>#{parent}#{form("undelete", csrf, hidden("id", n.id), ht("drive.restore"))}</div>)
        end)

      more =
        if length(nodes) == 50,
          do: ~s(<a href="/drive/bin?after=#{h(List.last(nodes).id)}">#{ht("drive.next")}</a>)

      {:html,
       """
       <a href="/drive">#{ht("drive.back")}</a><h1>#{ht("drive.bin")}</h1>
       <section>#{if nodes == [], do: ht("drive.empty"), else: rows}#{more}</section>
       """}
    end
  end

  defp dispatch("POST", ["transfer"], p, ctx, _) do
    target =
      case p do
        %{"id" => id, "expected" => v} -> {:version, id, number(v)}
        %{"parent" => folder, "name" => name} -> {:new, folder, name}
        _ -> nil
      end

    size = position(p["size"])
    d = Drive.handle()

    case p["op"] do
      op when op in ["start", "fresh"] ->
        mode = if op == "start", do: :resume, else: :fresh

        with {:ok, u} <- D.begin_upload(d, ctx.session, target, size, mode),
             do: {:json, Map.put(u, :block, D.block_size())}

      "finish" ->
        with {:ok, n} <- D.publish(d, ctx.session, target, size, p["upload"]) do
          url = if p["id"], do: "/drive/history?id=" <> n.id, else: folder_url(n.parent_id)
          {:json, %{location: url}}
        end

      _ ->
        {:error, :invalid_input}
    end
  end

  defp dispatch("POST", ["device"], p, ctx, _) do
    secret = Password.token()
    root = p["root"]

    with :ok <- D.device(Drive.handle(), ctx.session, root, Password.digest(secret)) do
      {:html,
       """
       <h1>#{ht("device.title")}</h1><section><p>#{ht("device.hint")}</p>
       <p>#{ht("device.address")} <code>#{PerimetrBase.RuntimeConfig.origin(PerimetrBase.Endpoint.config(:qa_runtime))}/dav/</code></p>
       <p>#{ht("device.name")} <code>#{h(root)}</code></p><p>#{ht("nav.password")} <code id="device-password">#{h(secret)}</code></p>
       <p>#{ht("device.once")}</p>
       <a href="#{h(folder_url(root))}">#{ht("drive.folder_link")}</a></section>
       """}
    end
  end

  defp dispatch("POST", [action], p, ctx, _) do
    s = ctx.session
    d = Drive.handle()
    root = p["root"]

    result =
      case {action, p["file"]} do
        {"folder", _} ->
          D.create_folder(d, s, p["parent"], p["name"])

        {"upload", {name, bytes}} ->
          D.upload(d, s, p["parent"], name, bytes)

        {"version", {_, bytes}} ->
          D.upload_version(d, s, p["id"], number(p["expected"]), bytes)

        {"trash", _} ->
          D.trash(d, s, p["id"], number(p["expected"]))

        {"undelete", _} ->
          D.undelete(d, s, p["id"])

        {"grant", _} ->
          D.grant(d, s, root, p["target"], %{"read" => :read, "write" => :write}[p["role"]])

        {"revoke", _} ->
          D.revoke(d, s, root, p["target"])

        {"disconnect", _} ->
          D.device(d, s, root, :disconnect)

        _ ->
          {:error, :not_found}
      end

    case result do
      :ok ->
        {:saved, folder_url(root)}

      {:ok, %{kind: :file} = n} when action == "version" ->
        {:saved, "/drive/history?id=" <> n.id}

      {:ok, n} ->
        {:saved, folder_url(n.parent_id)}

      err ->
        err
    end
  end

  defp dispatch(_, _, _, _, _), do: {:error, :not_found}

  # The only way back to an older version, for the desktop client and the browser.
  defp rollback(ctx, %{"id" => id, "source" => s, "expected" => e} = p) do
    with true <- Map.keys(p) -- ~w(_csrf_token id source expected confirmed) == [],
         true <- p["confirmed"] in [nil, "1"],
         source when is_integer(source) <- number(s),
         expected when is_integer(expected) <- number(e) do
      DriveDocs.rollback(ctx, id, source, expected, p["confirmed"] == "1")
    else
      _ -> {:error, :invalid_input}
    end
  end

  defp rollback(_, _), do: {:error, :invalid_input}

  defp controls(s, n, right, csrf) do
    parent = if n, do: hidden("parent", n.id), else: ""

    create =
      if right != :read do
        folder =
          form(
            "folder",
            csrf,
            parent <>
              ~s(<label>#{ht("drive.new_folder")}<input name="name" required maxlength="255"></label>),
            ht("drive.create")
          )

        upload = if n, do: form("upload", csrf, parent <> file_input(), ht("drive.upload"))
        "<section>#{folder}#{upload}</section>"
      end

    with {:ok, sharing} <-
           if(n && is_nil(n.parent_id) && right == :owner,
             do: sharing(s, n.id, csrf),
             else: {:ok, ""}
           ) do
      device =
        if n && is_nil(n.parent_id) do
          root = hidden("root", n.id)

          """
          <section><h2>#{ht("device.protocol")}</h2><p>#{ht("device.scope")}</p>
          #{form("device", csrf, root, ht("device.issue"))}
          #{form("disconnect", csrf, root, ht("device.disconnect"))}</section>
          """
        end

      trash =
        if n && (right == :owner or (n.parent_id != nil and right == :write)),
          do: trash_form(n, csrf)

      {:ok, "#{create}#{sharing}#{device}#{trash}"}
    end
  end

  defp trash_form(n, csrf) do
    fields = hidden("id", n.id) <> if(n.version, do: hidden("expected", n.version), else: "")
    warning = if is_nil(n.parent_id), do: "<p>#{ht("drive.root_warning")}</p>"

    """
    <details><summary>#{ht("drive.trash")}</summary>#{warning}
    #{form("trash", csrf, fields, ht("drive.trash") <> " · " <> h(n.name))}</details>
    """
  end

  defp sharing(s, id, csrf) do
    with {:ok, people} <- Drive.recipients(s) do
      options =
        Enum.map_join(people, fn u ->
          ~s(<option value="#{h(u["id"])}">#{ht("drive.recipient_name", %{"name" => u["name"], "id" => u["id"]})}</option>)
        end)

      target =
        hidden("root", id) <>
          ~s(<label>#{ht("role.employee")}<select name="target" required><option value="">#{ht("drive.recipient")}</option>#{options}</select></label>)

      role =
        ~s(<label>#{ht("drive.rights")}<select name="role"><option value="read">#{ht("drive.read")}</option><option value="write">#{ht("drive.write")}</option></select></label>)

      {:ok,
       """
       <section><h2>#{ht("drive.sharing")}</h2><p>#{ht("drive.inheritance")}</p>
       #{form("grant", csrf, target <> role, ht("drive.grant"))}
       #{form("revoke", csrf, target, ht("drive.revoke"))}</section>
       """}
    end
  end

  defp preview_page({png, index}) do
    page = ht("drive.page", %{"number" => index})

    """
    <figure class="preview-page"><figcaption>#{page}</figcaption>
    <label><input type="checkbox" aria-label="#{ht("drive.zoom")} · #{page}">
    <img loading="lazy" alt="#{page}" src="data:image/png;base64,#{Base.encode64(png)}"></label></figure>
    """
  end

  # DocsAPI replaces the field editor. The server picks view or edit on POST.
  defp edit_form(n, csrf, writable) do
    fields = hidden("id", n.id) <> hidden("expected", n.version)

    cond do
      DriveFiles.kind(n.name) ->
        ~s(<a class="button" href="#{h(DriveFiles.url(n.id))}">#{ht("file.open")}</a>)

      DriveDocs.origin() ->
        if DriveDocs.mode(n.name), do: form("docs", csrf, fields, ht("drive.docs"))

      writable and DriveRender.format(n.name) in [?W, ?X] ->
        form("edit", csrf, fields, ht("drive.edit"))

      true ->
        nil
    end
  end

  defp row(%{kind: :folder} = n, _, _),
    do:
      ~s(<div class="contact"><a href="#{h(folder_url(n.id))}">#{h(n.name)}</a><span>#{ht("drive.folder")}</span></div>)

  defp row(n, csrf, writable) do
    preview =
      if DriveRender.format(n.name) do
        fields = hidden("id", n.id) <> hidden("expected", n.version)
        form("preview", csrf, fields, ht("drive.preview"))
      end

    """
    <div class="contact"><a href="/drive/download?id=#{h(n.id)}" download>#{h(n.name)}</a>
    <a href="/drive/history?id=#{h(n.id)}">#{ht("drive.history", %{"version" => n.version})}</a>#{preview}#{edit_form(n, csrf, writable)}</div>
    """
  end

  defp folder_url(nil), do: "/drive"
  defp folder_url(id), do: "/drive?folder=" <> id

  defp number(value) when is_binary(value) do
    if Regex.match?(~r/\A[0-9]{1,10}\z/, value), do: String.to_integer(value)
  end

  defp number(_), do: nil
  defp h(v), do: Phoenix.HTML.html_escape(v || "") |> Phoenix.HTML.safe_to_string()
  defp hidden(k, v), do: ~s(<input type="hidden" name="#{k}" value="#{h(v)}">)

  defp file_input do
    """
    <label>#{ht("drive.file")}<input type="file" name="file" required></label>
    <small>#{ht("drive.resume")}</small>
    <output aria-live="polite" data-retry="#{ht("drive.interrupted")}" data-check="#{ht("drive.checking")}"></output>
    """
  end

  defp form(action, csrf, fields, label) do
    enctype = if action in ["upload", "version"], do: ~s(enctype="multipart/form-data")

    """
    <form method="post" action="/drive/#{action}" class="row" #{enctype}>
    #{hidden("_csrf_token", csrf)}#{fields}<button>#{label}</button></form>
    """
  end
end
