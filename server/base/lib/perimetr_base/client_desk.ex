defmodule PerimetrBase.ClientDesk do
  @moduledoc """
  All that somebody from a client can do: sign in, look into what is open to them, download,
  upload, open a document. The pages of the outside site only show what these functions
  answer, so a program can use the same ones later.

  Rights are never asked here. Every function goes through the Drive, which asks for them in
  its own transaction, and what is closed answers like what does not exist.
  """
  alias PerimetrBase.{ClientJournal, ClientRules, Clients, DB, Drive, DriveDocs, DriveEditor}
  alias PerimetrBase.{DriveWaiting, Password}
  alias PerimetrCloud.External.Attempts
  alias PerimetrDrive, as: D

  # How long a browser is known in which somebody has signed in, in seconds.
  @known 180 * 86_400

  ## Signing in

  @doc """
  `{:ok, sid, browser}`, `{:error, :credentials}` or `{:wait, seconds}`. `browser` is what an
  earlier sign-in gave to this browser, or nil. It proves only that the login was used there.
  """
  def sign_in(login, password, address, browser) when is_binary(login) and is_binary(password) do
    login = login |> String.trim() |> String.downcase()
    # A text of any length would fill the memory of the counters.
    name = if byte_size(login) <= 64, do: login, else: Password.digest(login)
    said = address |> Attempts.plain() |> :inet.ntoa() |> to_string()
    check = fn -> Clients.login(login, password, said) end

    case Attempts.run(name, address, known(login, browser), check) do
      {:ok, sid} ->
        {:ok, sid, browser(login)}

      {:wait, seconds, first} ->
        if first, do: Clients.stopped(login, said)
        {:wait, seconds}

      error ->
        error
    end
  end

  def sign_in(_, _, _, _), do: {:error, :credentials}

  @doc "How long a browser stays known, for its cookie."
  def known_for, do: @known

  defp browser(login) do
    head = "#{Password.token()}.#{System.system_time(:second) + @known}"
    head <> "." <> sealed(login, head)
  end

  defp known(login, browser) when is_binary(browser) and byte_size(browser) <= 128 do
    with [id, until, code] <- String.split(browser, "."),
         {time, ""} when time > 0 <- Integer.parse(until),
         true <- time > System.system_time(:second),
         true <- Plug.Crypto.secure_compare(sealed(login, id <> "." <> until), code),
         do: id,
         else: (_ -> nil)
  end

  defp known(_, _), do: nil

  defp sealed(login, head), do: ClientRules.seal(Enum.join(["browser", head, login], " "))

  @doc "The person of a session, for the functions below, or an error."
  def person(sid) when is_binary(sid) do
    if sid =~ ~r/\A[A-Za-z0-9_-]{43}\z/,
      do: Drive.context({:ext, sid}),
      else: {:error, :forbidden}
  end

  def person(_), do: {:error, :forbidden}

  defdelegate sign_out(sid), to: Clients, as: :logout

  ## Files

  @doc """
  What is in a folder, or with nil what is open at the top: folders first, then files, by name.
  A map with the `folder`, its `path` from the top down, the `level` of the person, which is
  `:path` where it only leads to something open, the `nodes`, each with its own `level`, and
  `more`. That is nil or where the next part of a long folder begins, give it as `from`.

  Nothing is left out or shown twice, whatever happens in the folder between the parts.
  """
  def list(ctx, folder, from \\ nil)

  def list(ctx, nil, from), do: part_of(ctx, %{folder: nil, path: [], level: :path}, from)

  def list(ctx, id, from) do
    with {:ok, {%{kind: :folder} = node, level}} <- D.rights(Drive.handle(), ctx.session, id),
         {:ok, path} <- Drive.trail(ctx.session, node.parent_id) do
      part_of(ctx, %{folder: node, path: path, level: level}, from)
    else
      {:ok, _} -> {:error, :not_found}
      error -> error
    end
  end

  defp part_of(ctx, seen, from) do
    with {:ok, from} <- place(from),
         {:ok, %{nodes: nodes, more: more}} <-
           D.browse(Drive.handle(), ctx.session, seen.folder && seen.folder.id, from),
         do: {:ok, Map.merge(seen, %{nodes: nodes, more: if(more, do: mark(List.last(nodes)))})}
  end

  # The last entry of a part, for an address.
  defp mark(node),
    do: Base.url_encode64("#{node.id}#{if node.kind == :file, do: 1, else: 0}#{node.name}")

  defp place(nil), do: {:ok, nil}

  defp place(mark) do
    case is_binary(mark) and byte_size(mark) <= 512 and Base.url_decode64(mark) do
      {:ok, <<id::binary-size(32), kind, name::binary>>} when kind in ~c"01" ->
        {:ok, %{id: id, kind: if(kind == ?1, do: :file, else: :folder), name: name}}

      _ ->
        {:error, :not_found}
    end
  end

  @doc """
  The current version of a file with its pin, or the version that a pin of this person names.
  Give what comes to `DriveStream.download/5`, which asks for the right with every part.
  """
  def file(ctx, id, which \\ :latest),
    do: D.open_file(Drive.handle(), ctx.session, id, which)

  @doc "Names of files with edits of this person that have not reached the file yet."
  def waiting(ctx), do: for(file <- DriveWaiting.mine(ctx), do: file.name)

  @doc "Notes that somebody downloads a file. The parts of one download are one line."
  def downloaded(ctx, file), do: note(ctx, "download", file)

  @doc "The grant for a document in the editor."
  def open(ctx, id) do
    with {:ok, {%{kind: :file, version: version} = file, _}} <-
           D.rights(Drive.handle(), ctx.session, id),
         {:ok, cap} <- DriveDocs.issue(ctx, id, version) do
      :ok = note(ctx, "open", file)
      {:ok, cap}
    else
      {:ok, _} -> {:error, :not_found}
      error -> error
    end
  end

  ## Uploads: `target` is `{:new, folder, name}`, `{:version, file, version}` or, for a
  ## version that came too late, `{:beside, file, version}`

  @doc """
  Goes on with what was cut, or begins. All else that this person has not finished for the
  same place ends: it is of no use to anybody and only takes the space of the client. `offset`
  and `digest` tell which bytes are here. If they are not those of the file, begin `anew`.
  """
  def begin(ctx, target, size, anew \\ false) do
    mode = if anew, do: :replace, else: :only

    with {:ok, target} <- target(ctx, target),
         {:ok, upload} <- D.begin_upload(Drive.handle(), ctx.session, target, size, mode),
         do: {:ok, Map.put(upload, :block, D.block_size())}
  end

  @doc "What has the name that somebody wants for a file, so that they can choose."
  def taken(ctx, {:new, folder, name}) do
    with {:ok, node} <- D.named(Drive.handle(), ctx.session, folder, name),
         do: {:ok, Map.take(node, [:id, :kind, :name, :version])}
  end

  def taken(ctx, {:version, id, _}) do
    with {:ok, {%{kind: :file} = node, _}} <- D.rights(Drive.handle(), ctx.session, id),
         do: {:ok, Map.take(node, [:id, :kind, :name, :version])}
  end

  def taken(_, _), do: {:error, :not_found}

  # A new version of a file that has changed since goes beside it, as in the editor.
  defp target(ctx, {:beside, id, version}) do
    with {:ok, {%{kind: :file} = file, _}} <- D.rights(Drive.handle(), ctx.session, id),
         true <- is_integer(version) and version > 0 and version < file.version do
      {:ok, {:beside, %{file | version: version}}}
    else
      {:error, _} = error -> error
      _ -> {:error, :conflict}
    end
  end

  defp target(_, target), do: {:ok, target}

  def part(ctx, id, offset, bytes), do: D.chunk(Drive.handle(), ctx.session, id, offset, bytes)

  @doc """
  Makes a file of an upload. Asked again because the first answer was lost, it says the same,
  but only to the upload that has made the version. If the place has gone to somebody else,
  what was sent is dropped: it cannot become a file any more and would only take space.
  """
  def finish(ctx, target, size, id) do
    with {:ok, to} <- target(ctx, target),
         {:error, reason} = refused when reason in [:already_exists, :conflict, :not_found] <-
           D.publish(Drive.handle(), ctx.session, to, size, id),
         do: landed(ctx, id) || missed(ctx, target, size, id, refused)
  end

  defp landed(ctx, upload) do
    with true <- PerimetrDrive.Input.node_id?(upload),
         {id, version} <- DriveEditor.brought(ctx, upload),
         {:ok, {%{kind: :file} = file, _}} <- D.rights(Drive.handle(), ctx.session, id) do
      {:ok, %{file | version: version}}
    else
      _ -> nil
    end
  end

  # An upload that is only not complete yet goes on.
  defp missed(ctx, target, size, id, {:error, reason} = refused) do
    gone =
      case target do
        {:new, _, _} ->
          reason == :already_exists

        {:version, _, version} ->
          match?({:ok, %{version: now}} when now != version, taken(ctx, target))

        _ ->
          false
      end

    if gone, do: cancel(ctx, target, size, id)
    refused
  end

  @doc "Drops what was sent, also when the file has changed since. A file that is there stays."
  def cancel(ctx, {kind, _, _}, size, id) do
    # The place does not count here, the upload knows its own.
    target = if kind == :beside, do: {:beside, nil}, else: {kind, nil, nil}
    D.abandon(Drive.handle(), ctx.session, target, size, id)
  end

  defp note(ctx, event, file) do
    {:ok, _} =
      DB.read(fn db, _ ->
        ClientJournal.add(db, event, %{
          actor: ctx.user["id"],
          client: ctx.user["client_id"],
          workspace: ctx.workspace,
          node: file.id,
          name: file.name
        })
      end)

    :ok
  end
end
