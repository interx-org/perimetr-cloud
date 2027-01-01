defmodule PerimetrBase.DAV do
  @moduledoc false
  import Plug.Conn
  alias PerimetrBase.{Drive, DriveWire, DriveStream}
  alias PerimetrDrive, as: D

  @methods ~w(OPTIONS PROPFIND GET HEAD PUT MKCOL MOVE DELETE LOCK UNLOCK)
  @allow Enum.join(@methods, ", ")
  @supported """
  <D:supportedlock><D:lockentry><D:lockscope><D:exclusive/></D:lockscope>
  <D:locktype><D:write/></D:locktype></D:lockentry></D:supportedlock>
  """

  def call(conn) do
    with :ok <- local(conn),
         {:ok, entrance, session} <- credentials(conn),
         {:ok, parts} <- DriveWire.path(conn.request_path),
         {:ok, conditions} <- conditions(conn) do
      enter(conn, session, entrance, parts, conditions)
    else
      {:error, reason} -> failure(conn, reason)
    end
  rescue
    error -> failure(conn, if(D.no_space?(error), do: :no_space, else: :unavailable))
  catch
    :throw, {:http, code} -> send_resp(conn, code, "")
    :exit, _ -> send_resp(conn, 503, "")
  end

  # A network drive password opens the inside of one folder.
  defp enter(conn, s, root, parts, conditions) when is_binary(root),
    do: execute(conn, s, root, [], parts, conditions)

  # A computer of the desktop program finds all folders of the person. Their labels
  # are the first part of the path. Files live only inside of a folder.
  defp enter(conn, _, roots, [], _) when is_list(roots) do
    with true <- conn.method in ["OPTIONS", "PROPFIND"] or {:error, :forbidden},
         true <- length(roots) <= D.max_children() or {:error, :too_many},
         {:ok, action, c} <- action(conn) do
      top = %{id: String.duplicate("0", 32), label: "", modified: 0}
      nodes = if action == :children, do: [top | roots], else: [top]
      respond(c, [], {:ok, Enum.map(nodes, &entry/1)})
    else
      {:error, reason} -> failure(conn, reason)
    end
  end

  defp enter(conn, s, roots, [name | rest], conditions) do
    case {Enum.find(roots, &(D.Input.key(&1.label) == D.Input.key(name))), conn.method, rest} do
      {%{id: root, label: label}, _, _} -> execute(conn, s, root, [label], rest, conditions)
      {nil, "MKCOL", []} -> create(conn, s, name)
      {nil, "PUT", []} -> failure(conn, :forbidden)
      _ -> failure(conn, :not_found)
    end
  end

  defp entry(root) do
    %{
      id: root.id,
      name: root.label,
      kind: :folder,
      version: nil,
      size: 0,
      modified: root.modified,
      locked: false
    }
  end

  defp create(conn, s, name) do
    with {:ok, :mkdir, c} <- action(conn),
         {:ok, _} = result <- D.create_folder(Drive.handle(), s, nil, name) do
      respond(c, [name], result)
    else
      {:error, reason} -> failure(conn, reason)
    end
  end

  # `top` is the path of the root for this caller. Drive itself starts below it.
  defp execute(%{method: "PUT"} = conn, s, root, top, parts, conditions) do
    case DriveStream.put(conn, s, root, parts, conditions) do
      {:ok, c, n} -> respond(c, top ++ parts, {:ok, n})
      {:error, reason} -> failure(conn, reason)
    end
  end

  defp execute(conn, s, root, top, parts, conditions) do
    with {:ok, action, c} <- action(conn),
         {:ok, action} <- below(action, top) do
      case D.path(Drive.handle(), s, root, parts, action, conditions) do
        {:error, reason} ->
          failure(c, reason)

        {:ok, [%{kind: :file} = n]} when c.method in ["GET", "HEAD"] ->
          c
          |> put_resp_header("last-modified", http_date(n.modified))
          |> put_resp_header("content-disposition", "attachment")
          |> DriveStream.download(s, n, root)

        _ when c.method == "GET" ->
          failure(c, :forbidden)

        {:ok, n} when c.method == "MOVE" ->
          status =
            if conditions[:destination_token] || conditions[:destination_match],
              do: 204,
              else: 201

          c |> put_resp_header("etag", D.etag(n)) |> send_resp(status, "")

        result ->
          respond(c, top ++ parts, result)
      end
    else
      {:error, reason} -> failure(conn, reason)
    end
  end

  # Nothing moves from one root to another, here as everywhere else.
  defp below({:move, [name | parts]}, [label]) do
    if D.Input.key(name) == D.Input.key(label),
      do: {:ok, {:move, parts}},
      else: {:error, :forbidden}
  end

  defp below({:move, []}, [_]), do: {:error, :forbidden}
  defp below(action, _), do: {:ok, action}

  defp local(c) do
    if PerimetrBase.RuntimeConfig.client?(
         PerimetrBase.Endpoint.config(:qa_runtime),
         c.remote_ip,
         c.scheme
       ) and
         Enum.all?(
           ~w(forwarded x-forwarded-for x-forwarded-host x-forwarded-proto origin referer),
           &(get_req_header(c, &1) == [])
         ) and
         get_req_header(c, "sec-fetch-site") in [[], ["none"]] do
      :ok
    else
      {:error, :forbidden}
    end
  end

  defp credentials(c) do
    case get_req_header(c, "authorization") do
      ["Basic " <> encoded] when byte_size(encoded) <= 128 -> pair(encoded)
      ["Bearer " <> token] -> computer(token)
      _ -> {:error, :unauthorized}
    end
  end

  defp computer(token) do
    case Drive.entrance(token) do
      {:ok, {ctx, roots}} -> {:ok, roots, ctx.session}
      {:error, _} -> {:error, :unauthorized}
    end
  end

  defp pair(encoded) do
    with {:ok, <<root::binary-size(32), ":", secret::binary-size(43)>> = pair} <-
           Base.decode64(encoded),
         true <- D.Input.node_id?(root),
         true <- Regex.match?(~r/\A[A-Za-z0-9_-]{43}\z/, secret) do
      {:ok, root, "dav:" <> pair}
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp header(c, k) do
    case get_req_header(c, k) do
      [] -> nil
      [v] -> v
      _ -> throw({:http, 400})
    end
  end

  defp conditions(c) do
    if c.query_string != "" or header(c, "content-range") != nil or
         header(c, "content-encoding") != nil,
       do: throw({:http, 400})

    # A Mac asks with a time when it opens a file again that it has read. Without one the answer
    # is the whole file, which is never wrong. Nothing is changed on the word of a time.
    if header(c, "if-unmodified-since") ||
         (header(c, "if-modified-since") && c.method not in ["GET", "HEAD"]),
       do: throw({:http, 412})

    match = tag(header(c, "if-match"))
    none = tag(header(c, "if-none-match"))
    if match && none, do: throw({:http, 400})

    extra =
      case {c.method, header(c, "if"), header(c, "lock-token")} do
        {"UNLOCK", nil, "<" <> rest} ->
          case Regex.run(~r/\A(opaquelocktoken:[0-9a-f]{48})>\z/, rest) do
            [_, token] -> %{token: token}
            _ -> throw({:http, 400})
          end

        {"UNLOCK", _, _} ->
          throw({:http, 400})

        {_, nil, nil} ->
          %{}

        {_, value, nil} ->
          if_conditions(c, value)

        _ ->
          throw({:http, 400})
      end

    if extra[:match] && (none || (match && match != extra.match)), do: throw({:http, 412})
    depth = if c.method == "LOCK", do: header(c, "depth")

    {:ok,
     Map.merge(
       %{
         overwrite: c.method == "MOVE" and header(c, "overwrite") != "F",
         match: match,
         none: none,
         depth: depth,
         collection: String.ends_with?(c.request_path, "/")
       },
       extra
     )}
  end

  defp if_conditions(c, value) do
    destination = if c.method == "MOVE", do: local_path(c, header(c, "destination"))

    case DriveWire.conditions(value, c.request_path, destination, fn url -> local_path(c, url) end) do
      {:ok, map} -> map
      _ -> throw({:http, 412})
    end
  end

  defp tag(nil), do: nil
  defp tag("*"), do: "*"

  defp tag(value) do
    if Regex.match?(~r/\A"[0-9a-f]{32}-[0-9]{1,10}"\z/, value),
      do: value,
      else: throw({:http, 412})
  end

  defp action(%{method: "OPTIONS"} = c), do: {:ok, :stat, c}

  defp action(%{method: "PROPFIND"} = c) do
    op =
      case header(c, "depth") do
        "0" -> :properties
        "1" -> :children
        _ -> throw({:http, 403})
      end

    {data, c} = body(c, 16384)
    with :ok <- DriveWire.xml(data, :propfind), do: {:ok, op, c}
  end

  defp action(%{method: method} = c) when method in ["GET", "HEAD"], do: {:ok, :properties, c}

  defp action(%{method: "MKCOL"} = c) do
    case body(c, 16384) do
      {"", c} -> {:ok, :mkdir, c}
      _ -> throw({:http, 415})
    end
  end

  defp action(%{method: "MOVE"} = c) do
    if header(c, "overwrite") not in [nil, "F", "T"] or
         header(c, "depth") not in [nil, "infinity"],
       do: throw({:http, 400})

    target = local_path(c, header(c, "destination"))
    with {:ok, parts} <- DriveWire.path(target), do: {:ok, {:move, parts}, c}
  end

  defp action(%{method: "DELETE"} = c), do: {:ok, :delete, c}

  defp action(%{method: "LOCK"} = c) do
    if header(c, "depth") not in [nil, "0", "infinity"], do: throw({:http, 400})
    {data, c} = body(c, 16384)

    case {data, header(c, "if")} do
      {"", nil} ->
        {:error, :invalid_input}

      {"", _} ->
        {:ok, :refresh, c}

      {_, nil} ->
        with :ok <- DriveWire.xml(data, :lock), do: {:ok, :lock, c}

      _ ->
        {:error, :invalid_input}
    end
  end

  defp action(%{method: "UNLOCK"} = c), do: {:ok, :unlock, c}
  defp action(_), do: {:error, :method}

  defp local_path(_, "/dav/" <> _ = path), do: path

  defp local_path(c, url) when is_binary(url) do
    origin = "#{c.scheme}://#{c.host}:#{c.port}"

    if String.starts_with?(url, origin <> "/dav/"),
      do: String.replace_prefix(url, origin, ""),
      else: throw({:http, 403})
  end

  defp local_path(_, _), do: throw({:http, 400})

  defp body(c, limit) do
    case read_body(c, length: limit + 1, read_length: 8192) do
      {:ok, bytes, c} when byte_size(bytes) <= limit -> {bytes, c}
      {:error, _} -> throw({:http, 400})
      _ -> throw({:http, 413})
    end
  end

  defp respond(%{method: "OPTIONS"} = c, _, _) do
    c
    |> put_resp_header("allow", @allow)
    |> put_resp_header("ms-author-via", "DAV")
    |> put_resp_header("dav", "1, 2")
    |> send_resp(200, "")
  end

  defp respond(%{method: "PROPFIND"} = c, parts, {:ok, [node | children]}) do
    rows =
      property(node, parts) <>
        Enum.map_join(children, fn child -> property(child, parts ++ [child.name]) end)

    xml(c, 207, ~s(<D:multistatus xmlns:D="DAV:">#{rows}</D:multistatus>))
  end

  defp respond(%{method: "HEAD"} = c, _, {:ok, [n]}) do
    type = if n.kind == :folder, do: "httpd/unix-directory", else: "application/octet-stream"

    c
    |> put_resp_header("etag", D.etag(n))
    |> put_resp_header("content-length", to_string(n.size))
    |> put_resp_header("last-modified", http_date(n.modified))
    |> put_resp_content_type(type, nil)
    |> send_resp(200, "")
  end

  defp respond(%{method: "LOCK"} = c, parts, {:ok, lock}) do
    token = lock.token
    href = DriveWire.href(parts, lock.node.kind == :folder)

    body = """
    <D:prop xmlns:D="DAV:"><D:lockdiscovery><D:activelock>
    <D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope>
    <D:depth>#{if lock.node.kind == :folder, do: "infinity", else: "0"}</D:depth>
    <D:timeout>Second-300</D:timeout><D:locktoken><D:href>#{token}</D:href></D:locktoken>
    <D:lockroot><D:href>#{href}</D:href></D:lockroot>
    </D:activelock></D:lockdiscovery></D:prop>
    """

    c
    |> put_resp_header("lock-token", "<" <> token <> ">")
    |> xml(if(lock.created, do: 201, else: 200), body)
  end

  defp respond(%{method: "PUT"} = c, _, {:ok, n}) do
    c =
      if get_req_header(c, "x-oc-mtime") == [],
        do: c,
        else: put_resp_header(c, "x-oc-mtime", "accepted")

    c
    |> put_resp_header("etag", D.etag(n))
    |> send_resp(if(n.version == 1, do: 201, else: 204), "")
  end

  defp respond(c, _, :ok), do: send_resp(c, 204, "")
  defp respond(c, _, {:ok, _}), do: send_resp(c, 201, "")

  defp http_date(seconds),
    do: DateTime.from_unix!(seconds) |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

  defp property(n, parts) do
    folder = n.kind == :folder
    modified = http_date(n.modified)

    """
    <D:response><D:href>#{DriveWire.href(parts, folder)}</D:href><D:propstat><D:prop>
    <D:displayname>#{DriveWire.escape(n.name)}</D:displayname>
    <D:resourcetype>#{if folder, do: "<D:collection/>"}</D:resourcetype>
    <D:getcontentlength>#{n.size}</D:getcontentlength>
    <D:getcontenttype>#{if folder, do: "httpd/unix-directory", else: "application/octet-stream"}</D:getcontenttype>
    <D:getetag>#{D.etag(n)}</D:getetag><D:getlastmodified>#{modified}</D:getlastmodified>
    #{@supported}<D:lockdiscovery>#{if n.locked, do: "<D:activelock><D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope></D:activelock>"}</D:lockdiscovery></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
    """
  end

  defp xml(c, status, data) do
    c
    |> put_resp_content_type("application/xml")
    |> send_resp(status, ~s(<?xml version="1.0" encoding="utf-8"?>) <> data)
  end

  defp failure(c, :unauthorized),
    do: c |> put_resp_header("www-authenticate", ~s(Basic realm="Drive QA")) |> send_resp(401, "")

  # Two reasons share 507. The first condition is that of RFC 4331.
  defp failure(c, reason) when reason in [:no_space, :too_many] do
    condition =
      if reason == :no_space,
        do: "<D:sufficient-disk-space/>",
        else:
          ~s(<P:folder-limit xmlns:P="urn:perimetr:drive">#{D.max_children()}</P:folder-limit>)

    xml(c, 507, ~s(<D:error xmlns:D="DAV:">#{condition}</D:error>))
  end

  # The move would open something to a client who does not see it now, or let them change what
  # they only read. Windows and macOS only say that it is forbidden. Programs that show the
  # answer have the reason here.
  defp failure(c, :new_viewers) do
    reason =
      "Эта папка открыта клиенту. Перенос сюда показал бы ему то, чего он сейчас не видит, " <>
        "или дал бы править то, что он сейчас только читает."

    condition = ~s(<P:new-viewers xmlns:P="urn:perimetr:drive">#{reason}</P:new-viewers>)
    xml(c, 403, ~s(<D:error xmlns:D="DAV:">#{condition}</D:error>))
  end

  defp failure(c, :method), do: c |> put_resp_header("allow", @allow) |> send_resp(405, "")

  defp failure(c, reason) do
    status =
      case {c.method, reason} do
        {_, :forbidden} ->
          403

        {_, :not_found} ->
          404

        {"MKCOL", :already_exists} ->
          405

        {"MOVE", :already_exists} ->
          412

        {m, :missing_parent} when m in ["GET", "HEAD", "PROPFIND"] ->
          404

        {_, e} when e in [:missing_parent, :conflict, :already_exists] ->
          409

        {m, :precondition} when m in ["GET", "HEAD"] ->
          if header(c, "if-none-match") && !header(c, "if"), do: 304, else: 412

        {_, :precondition} ->
          412

        {_, :too_large} ->
          413

        {_, :locked} ->
          423

        {_, :unavailable} ->
          503

        _ ->
          400
      end

    send_resp(c, status, "")
  end
end
