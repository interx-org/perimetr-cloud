defmodule PerimetrBase.DriveFiles do
  @moduledoc """
  Files that open on a page of our own: Markdown, plain text and pictures.

  The page holds the bytes of one version and sends the whole new content back.
  Rights are asked on every request, and again inside the transaction that
  publishes. If the file changed in between, the content becomes a separate copy.

  A picture is turned and cut in the browser, which encodes it anew. That needs no
  library here. The result has neither EXIF data nor a color profile (its colors are
  sRGB), a PNG keeps its transparency.
  """
  import Plug.Conn
  import PerimetrBase.HTML, only: [ht: 1, ht: 2]
  alias PerimetrBase.{Drive, DriveEditor, DrivePages, DrivePicture, DriveRecovery, DriveStream}
  alias PerimetrBase.{DriveWeb, Endpoint, HTML, Locale}
  alias PerimetrDrive, as: D

  @text_limit 2 * 1_048_576
  @picture_limit 40 * 1_048_576
  # As many as a folder can hold.
  @pages 40
  @scripts for name <- ~w(markdown text picture),
               path = Path.expand("../../priv/#{name}.js", __DIR__),
               @external_resource(path),
               into: %{},
               do: {name, File.read!(path)}
  @css_path Path.expand("../../priv/files.css", __DIR__)
  @external_resource @css_path
  @css File.read!(@css_path)

  # The window of the program has its own way back, history and downloads.
  @window """
  header, footer, .file-head a { display: none }
  main.wide:has(#file) { padding: 1rem 0 }
  #file { min-height: calc(100dvh - 2rem) }
  #file-preview { max-height: calc(100dvh - 7rem) }
  #file-stage { height: max(20rem, calc(100dvh - 13rem)) }
  """

  @doc "The page of a file by its name, nil if it has none."
  def kind(name) do
    case String.downcase(Path.extname(name), :ascii) do
      e when e in [".md", ".markdown"] -> :markdown
      ".txt" -> :text
      e when e in [".jpg", ".jpeg", ".png"] -> :picture
      _ -> nil
    end
  end

  def url(id), do: "/drive/open?id=" <> id

  ## Who asks

  @doc "Whether this person may open the page of this file."
  def openable(ctx, id) do
    with {:ok, {file, _}} <- found(ctx.session, id),
         do: if(kind(file.name), do: :ok, else: {:error, :unsupported})
  end

  @doc "The key of a page in the window of the program, see DrivePages."
  def cookie, do: "_perimetr_page_#{Endpoint.config(:qa_runtime).port}"

  # A browser session, or the window of the program with a key for this file.
  defp context(conn, id) do
    case {get_session(conn, "sid"), conn.req_cookies[cookie()]} do
      {nil, key} when is_binary(key) ->
        with {:ok, token} <- DrivePages.token(key, id),
             {:ok, ctx} <- Drive.context({:app, token}),
             do: {:ok, Map.put(ctx, :key, key)}

      {sid, _} ->
        Drive.context(sid)
    end
  end

  defp offer(%{key: key}, ids), do: DrivePages.offer(key, ids)
  defp offer(_, _), do: :ok

  ## The page

  def page(conn, p, nonce, csrf) do
    with {:ok, ctx} <- context(conn, p["id"]),
         {:ok, {file, level}} <- found(ctx.session, p["id"]),
         kind when kind != nil <- kind(file.name),
         {:ok, %{size: size}} <- D.open_file(Drive.handle(), ctx.session, file.id, file.version),
         write = level in [:owner, :write],
         {:ok, content} <- content(ctx, file, kind, size, write, nonce, csrf) do
      content = if ctx[:key], do: content <> style(@window, nonce), else: content
      back = Locale.destination("/drive/open", p)
      html = HTML.render(:drive, content, ctx.user, ctx.organization, csrf, nonce, nil, back)

      conn = if kind == :picture, do: allow_pictures(conn), else: conn

      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_content_type("text/html")
      |> send_resp(200, html)
    else
      {:error, reason} -> DriveWeb.failure(conn, reason, nonce, csrf)
      nil -> DriveWeb.failure(conn, :unsupported, nonce, csrf)
    end
  end

  # Only from here, so a picture cannot be a request to somebody else.
  defp allow_pictures(conn) do
    [policy] = get_resp_header(conn, "content-security-policy")
    put_resp_header(conn, "content-security-policy", policy <> "; img-src 'self'")
  end

  defp content(ctx, file, :picture, size, write, nonce, csrf) do
    with {:ok, {previous, next} = beside} <- neighbours(ctx.session, file),
         :ok <- offer(ctx, for(n <- [previous, next], n != nil, do: n.id)),
         {:ok, info} <- picture_info(ctx, file, size),
         do: {:ok, picture(file, info, beside, write, nonce, csrf)}
  end

  defp content(ctx, file, kind, size, write, nonce, csrf) do
    with {:ok, data} <- if(size > @text_limit, do: {:ok, nil}, else: read(ctx, file, size)),
         do: {:ok, text(file, kind, data, write, nonce, csrf)}
  end

  defp found(session, id) do
    with true <- D.Input.node_id?(id),
         {:ok, {%{kind: :file}, _}} = found <- D.rights(Drive.handle(), session, id) do
      found
    else
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  # All blocks of one version, with the rights asked for each.
  defp read(_, _, 0), do: {:ok, ""}

  defp read(ctx, file, size) do
    block = D.block_size()

    Enum.reduce_while(0..(size - 1)//block, {:ok, ""}, fn at, {:ok, data} ->
      count = min(block, size - at)

      case D.read_chunk(Drive.handle(), ctx.session, file.id, file.version, at, count) do
        {:ok, bytes} when byte_size(bytes) == count -> {:cont, {:ok, data <> bytes}}
        {:ok, _} -> {:halt, {:error, :unavailable}}
        error -> {:halt, error}
      end
    end)
  end

  defp text(file, kind, data, write, nonce, csrf) do
    encoding = data && encoding(data)
    write = write and encoding == "utf-8"

    note =
      cond do
        data == nil -> ht("file.too_large", %{"size" => div(@text_limit, 1_048_576)})
        encoding != "utf-8" -> ht("file.encoding", %{"encoding" => encoding})
        not write -> ht("file.read_only")
        true -> nil
      end

    preview = kind == :markdown and data != nil

    """
    #{section(file, write, nonce, csrf)} data-encoding="#{encoding}" data-view="#{if preview and not write, do: "preview", else: "source"}">
    #{head(file, note)}
    #{if data, do: body(file, preview, write)}
    </section>
    #{if data, do: ~s(<script type="text/plain" id="file-data">#{Base.encode64(data)}</script>) <> scripts(~w(markdown text), nonce)}
    """
  end

  # The beginning of the page with everything that its script has to say or send.
  defp section(file, write, nonce, csrf) do
    """
    #{style(@css, nonce)}
    <section id="file" data-id="#{h(file.id)}" data-version="#{h(file.version)}" data-page="#{page_id()}"
      data-csrf="#{h(csrf)}" #{if write, do: "data-write"}
      data-saved="#{ht("file.saved")}" data-saving="#{ht("file.saving")}" data-unsaved="#{ht("file.unsaved")}"
      data-offline="#{ht("file.offline")}" data-lost="#{ht("file.lost")}" data-copied="#{ht("file.copied", %{"name" => "%{name}"})}"\
    """
  end

  defp style(css, nonce), do: ~s(<style nonce="#{h(nonce)}">#{css}</style>)

  defp head(file, note) do
    """
    <div class="file-head"><a href="#{h(folder(file.parent_id))}">↑ #{ht("drive.folder_link")}</a>
    <h1><bdi id="file-name">#{h(file.name)}</bdi></h1>
    <output id="file-state" role="status"></output>
    <a href="/drive/history?id=#{h(file.id)}" id="file-history">#{ht("file.history")}</a>
    <a href="/drive/download?id=#{h(file.id)}" id="file-download" download>#{ht("file.download")}</a></div>
    #{if note, do: ~s(<p class="file-note">#{note}</p>)}
    <p class="file-note" id="file-problem" role="alert" hidden></p>
    """
  end

  defp body(file, preview, write) do
    tabs =
      if preview do
        """
        <div class="file-tabs"><button type="button" data-view="source">#{ht("file.source")}</button>
        <button type="button" data-view="preview">#{ht("file.preview")}</button></div>
        """
      end

    """
    <noscript><p class="file-note">#{ht("file.script")}</p></noscript>#{tabs}
    <div class="file-panes"><textarea id="file-source" dir="auto" spellcheck="false" autocomplete="off"
      aria-label="#{h(file.name)}" #{if not write, do: "readonly"}></textarea>
    #{if preview, do: ~s(<article id="file-preview" dir="auto" tabindex="0" aria-label="#{ht("file.preview")}"></article>)}</div>
    """
  end

  defp scripts(names, nonce) do
    code = Enum.map_join(names, "\n", &@scripts[&1])
    ~s(<script nonce="#{h(nonce)}">#{code}</script>)
  end

  ## Pictures

  # The type and the dimensions of this version, or why it does not open.
  defp picture_info(_, _, 0), do: {:ok, :error}
  defp picture_info(_, _, size) when size > @picture_limit, do: {:ok, {:error, :too_large}}

  defp picture_info(ctx, file, size) do
    with {:ok, start} <- read(ctx, file, min(size, D.block_size())) do
      {:ok, with({:ok, info} <- DrivePicture.inspect(start), do: info)}
    end
  end

  # The pictures before and after this one, by name. Numbers count as numbers.
  defp neighbours(session, file) do
    with {:ok, nodes} <- list(session, file.parent_id, nil, @pages) do
      pictures =
        for(n <- nodes, n.kind == :file, kind(n.name) == :picture, do: n)
        |> Enum.sort_by(&{order(&1.name), &1.id})

      case Enum.find_index(pictures, &(&1.id == file.id)) do
        nil -> {:ok, {nil, nil}}
        0 -> {:ok, {nil, Enum.at(pictures, 1)}}
        i -> {:ok, {Enum.at(pictures, i - 1), Enum.at(pictures, i + 1)}}
      end
    end
  end

  defp list(_, _, _, 0), do: {:ok, []}

  defp list(session, folder, cursor, left) do
    with {:ok, nodes} <- D.list(Drive.handle(), session, folder, cursor) do
      if length(nodes) < 50 do
        {:ok, nodes}
      else
        with {:ok, more} <- list(session, folder, List.last(nodes).id, left - 1),
             do: {:ok, nodes ++ more}
      end
    end
  end

  defp order(name) do
    for part <- Regex.split(~r/[0-9]+/, String.downcase(name), include_captures: true) do
      case Integer.parse(part) do
        {number, ""} -> {0, number}
        _ -> {1, part}
      end
    end
  end

  defp picture(file, info, beside, write, nonce, csrf) do
    shown = is_map(info)

    note =
      case info do
        {:error, :too_large} ->
          ht("file.picture_limit", %{"size" => div(@picture_limit, 1_048_576)})

        :error ->
          ht("file.picture_bad")

        %{animated: true} when write ->
          ht("file.animated")

        _ when not write ->
          ht("file.read_only")

        _ ->
          nil
      end

    write = write and match?(%{animated: false}, info)

    """
    #{section(file, write, nonce, csrf)} data-type="#{if shown, do: info.type}" data-failed="#{ht("file.picture_failed")}" data-silent="#{ht("file.no_answer")}">
    #{head(file, note)}
    <div class="file-tools" role="toolbar" aria-label="#{h(file.name)}">#{turn(beside)}#{if shown, do: zoom()}#{if write, do: tools()}</div>
    #{if shown, do: stage(file)}
    #{if write, do: ~s(<p class="file-hint">#{ht("file.picture_hint")}</p>)}
    </section>
    #{if shown, do: scripts(~w(picture), nonce)}
    """
  end

  defp turn({previous, next}) do
    signs = if Locale.direction() == "rtl", do: ~w(→ ←), else: ~w(← →)

    [{previous, "prev", "file.previous"}, {next, "next", "file.next"}]
    |> Enum.zip(signs)
    |> Enum.map_join(fn {{node, rel, key}, sign} ->
      if node,
        do:
          ~s(<a class="button" rel="#{rel}" href="#{h(url(node.id))}" title="#{h(node.name)}" aria-label="#{ht(key)}">#{sign}</a>)
    end)
  end

  defp zoom do
    tool("out", "−", "file.zoom_out") <>
      tool("in", "+", "file.zoom_in") <> tool("fit", ht("file.fit"), nil)
  end

  defp tools do
    """
    <span class="file-edit">#{tool("left", "↺", "file.rotate_left")}#{tool("right", "↻", "file.rotate_right")}
    #{tool("crop", ht("file.crop"), nil)}</span>
    <span class="file-crop" hidden>#{tool("apply", ht("file.crop_apply"), nil)}#{tool("cancel", ht("file.cancel"), nil)}</span>
    <span class="file-pending" hidden>#{tool("save", ht("file.save"), nil)}#{tool("revert", ht("file.revert"), nil)}</span>
    """
  end

  defp tool(name, text, nil), do: ~s(<button type="button" data-tool="#{name}">#{text}</button>)

  defp tool(name, text, key),
    do:
      ~s(<button type="button" data-tool="#{name}" title="#{ht(key)}" aria-label="#{ht(key)}">#{text}</button>)

  defp stage(file) do
    """
    <noscript><p class="file-note">#{ht("file.script")}</p></noscript>
    <div id="file-stage" tabindex="0"><div id="file-sheet">
    <img id="file-picture" alt="#{h(file.name)}" src="/drive/content?id=#{h(file.id)}&amp;version=#{h(file.version)}">
    <canvas id="file-canvas" role="img" aria-label="#{h(file.name)}" hidden></canvas>
    <div id="file-frame" tabindex="0" role="group" aria-label="#{ht("file.crop")}" hidden><i data-corner="nw"></i><i data-corner="ne"></i><i data-corner="sw"></i><i data-corner="se"></i></div>
    </div></div>
    """
  end

  # The bytes for the page above. The type is what the content is, never the name.
  def show(conn, p, nonce, csrf) do
    with {:ok, ctx} <- context(conn, p["id"]),
         {:ok, {file, _}} <- found(ctx.session, p["id"]),
         :picture <- kind(file.name),
         {version, ""} when version in 1..2_147_483_647 <- Integer.parse(p["version"] || ""),
         {:ok, open} <- D.open_file(Drive.handle(), ctx.session, file.id, version),
         {:ok, %{type: type}} <- picture_info(ctx, open, open.size) do
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("content-disposition", "inline")
      |> DriveStream.download(ctx.session, open, nil, type)
    else
      {:error, reason} -> DriveWeb.failure(conn, reason, nonce, csrf)
      _ -> DriveWeb.failure(conn, :unsupported, nonce, csrf)
    end
  end

  # Without a mark, a text that is not UTF-8 is most likely an old Windows file.
  defp encoding(data) do
    cond do
      String.valid?(data) -> "utf-8"
      match?(<<0xFF, 0xFE, _::binary>>, data) -> "utf-16le"
      match?(<<0xFE, 0xFF, _::binary>>, data) -> "utf-16be"
      true -> "windows-1251"
    end
  end

  defp page_id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
  defp folder(id), do: "/drive?folder=" <> id
  defp h(v), do: Phoenix.HTML.html_escape(v || "") |> Phoenix.HTML.safe_to_string()

  ## Saving

  # Router has checked the CSRF header. The rights are
  # asked before the body is read, and the size is bounded while it is read.
  def save(conn) do
    with [id] <- get_req_header(conn, "file-id"),
         {:ok, ctx} <- context(conn, id),
         ["application/octet-stream"] <- get_req_header(conn, "content-type"),
         [] <- get_req_header(conn, "content-encoding"),
         [raw] <- get_req_header(conn, "file-version"),
         {version, ""} when version in 1..2_147_483_646 <- Integer.parse(raw),
         [page] <- get_req_header(conn, "file-page"),
         true <- D.Input.node_id?(page),
         {:ok, {file, level}} <- found(ctx.session, id),
         :ok <- if(level in [:owner, :write], do: :ok, else: {:error, :read_only}),
         kind when kind != nil <- kind(file.name),
         limit = if(kind == :picture, do: @picture_limit, else: @text_limit),
         {:ok, data, conn} <- receive_all(conn, limit, []),
         :ok <- if(valid?(kind, data), do: :ok, else: {:error, :unsupported}),
         # Each save of a picture is one that the person asked for.
         mark = if(kind != :picture, do: page),
         {:ok, saved} <- store(ctx, file, version, data, mark) do
      DriveWeb.json(conn, 200, saved)
    else
      {:error, reason} -> DriveWeb.upload_error(conn, reason)
      nil -> DriveWeb.upload_error(conn, :unsupported)
      _ -> DriveWeb.upload_error(conn, :invalid_input)
    end
  end

  defp valid?(:picture, data), do: DrivePicture.whole?(data)
  defp valid?(_, data), do: String.valid?(data)

  defp receive_all(conn, left, parts) do
    case read_body(conn, length: left + 1, read_length: 65_536) do
      {_, bytes, _} when byte_size(bytes) > left -> {:error, :too_large}
      {:ok, bytes, conn} -> {:ok, IO.iodata_to_binary([parts, bytes]), conn}
      {:more, bytes, conn} -> receive_all(conn, left - byte_size(bytes), [parts, bytes])
      {:error, _} -> {:error, :invalid_input}
    end
  end

  defp store(ctx, %{version: head} = file, version, data, page) do
    cond do
      # Nothing new, or the answer to this very content was lost on its way.
      current?(ctx, file, data) -> {:ok, %{version: head}}
      head == version -> publish(ctx, file, data, page)
      true -> beside(ctx, file, version, data)
    end
  end

  defp publish(ctx, file, data, page) do
    case DriveEditor.publish_page(ctx, file, data, page) do
      {:ok, saved} ->
        {:ok, %{version: saved.version}}

      # Someone was faster by a moment.
      {:error, :conflict} ->
        with {:ok, {now, _}} <- found(ctx.session, file.id),
             do: beside(ctx, now, file.version, data)

      error ->
        error
    end
  end

  defp beside(ctx, file, version, data) do
    with {:ok, copy} <- DriveRecovery.copy(ctx.session, file, version, data),
         :ok <- offer(ctx, [copy.id]),
         do: {:ok, %{copy: copy.id, name: copy.name, version: copy.version}}
  end

  defp current?(ctx, file, data) do
    size = byte_size(data)

    match?({:ok, %{size: ^size}}, D.open_file(Drive.handle(), ctx.session, file.id, file.version)) and
      read(ctx, file, size) == {:ok, data}
  end
end
