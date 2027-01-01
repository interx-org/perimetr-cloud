defmodule PerimetrBase.DriveAccess do
  @moduledoc """
  What an employee sees about clients in the Drive: who from outside can open a folder or a
  file, everything that one of them can open, and a warning before something becomes visible
  to them. Without clients in the office there is nothing of it.

  `people` is always `Clients.outsiders/1`. The Drive decides about every right.
  """
  import PerimetrBase.DriveWeb, only: [folder_url: 1, form: 4, hidden: 2]
  import PerimetrBase.HTML, only: [h: 1, ht: 1, ht: 2, time: 1]

  alias PerimetrBase.{ClientDesk, ClientJournal, Clients, DB, Drive, DriveWaiting, I18n, Locale}
  alias PerimetrDrive, as: D

  ## Pages

  @doc "A page of this module, for an employee whose office has clients."
  def page([kind], p, ctx, csrf) do
    people = Clients.outsiders(ctx.session)
    if people == %{}, do: {:error, :not_found}, else: show(kind, p, ctx, people, csrf)
  end

  # Who sees a folder or a file, and why.
  defp show("access", %{"id" => id}, ctx, people, csrf) do
    d = Drive.handle()

    with {:ok, {node, _}} <- D.rights(d, ctx.session, id),
         {:ok, viewers} <- D.viewers(d, ctx.session, id),
         {:ok, old} <- D.dated(d, ctx.session, id, nameless()) do
      {passing, seeing} = Enum.split_with(viewers, &(&1.level == :path))
      back = if node.kind == :folder, do: folder_url(id), else: "/drive/history?id=" <> id

      {:html,
       """
       <a href="#{h(back)}">↑ <bdi>#{h(node.name)}</bdi></a><h1>#{ht("access.title")} · <bdi>#{h(node.name)}</bdi></h1>
       <p>#{ht("access.hint")}</p>#{old_copies(old)}
       <section><h2>#{ht("access.sees", %{"count" => length(seeing)})}</h2>
       #{if seeing == [], do: "<p>#{ht("access.nobody")}</p>"}#{for v <- seeing, do: viewer(v, node, people, csrf)}
       #{for v <- passing, do: passer(v, people)}</section>
       <section><h2>#{ht("access.give")}</h2>#{give(node, people, csrf)}</section>
       """}
    end
  end

  defp show("clients", _, _, people, _) do
    rows =
      people
      |> Map.values()
      |> Enum.group_by(& &1.client)
      |> Enum.sort()
      |> Enum.map(fn {client, all} ->
        """
        <section><h2><bdi>#{h(client)}</bdi></h2>#{for p <- Enum.sort_by(all, & &1.name) do
          ~s(<div class="contact"><a href="/drive/person?id=#{h(p.account)}"><bdi>#{h(p.name)}</bdi></a><span>#{about(p)}</span></div>)
        end}</section>
        """
      end)

    {:html,
     """
     <a href="/drive">#{ht("drive.back")}</a><h1>#{ht("clients.title")}</h1><p>#{ht("access.people")}</p>#{rows}
     """}
  end

  # The other way round: a person, and all that is open to them in the folders of the caller.
  defp show("person", %{"id" => id}, ctx, people, csrf) when is_map_key(people, id) do
    person = people[id]

    with {:ok, openings} <- D.openings(Drive.handle(), ctx.session, id) do
      rows =
        for o <- openings do
          bin = if o.removed, do: " · " <> ht("clients.in_bin")
          name = "<bdi>#{h(Enum.join(o.path, " / "))}</bdi>"

          link =
            if o.removed,
              do: "<strong>#{name}</strong>",
              else: ~s(<a href="/drive/access?id=#{h(o.id)}">#{name}</a>)

          """
          <div class="contact file-row">#{link}<span>#{ht("access.#{o.level}")}#{bin}</span>
          <div class="actions">#{take(o.id, id, Enum.join(o.path, " / "), "person", csrf)}</div></div>
          """
        end

      {:html,
       """
       <a href="/drive/clients">#{ht("clients.title")}</a><h1><bdi>#{h(person.name)}</bdi></h1>
       <p>#{outsider(person)}#{if person.job != "", do: " · <bdi>#{h(person.job)}</bdi>"}#{asleep(person)}</p>
       <section><h2>#{ht("access.opened", %{"count" => length(openings)})}</h2>
       #{if openings == [], do: "<p>#{ht("access.none")}</p>", else: rows}</section>
       """}
    end
  end

  # Where to move something. Only folders of the same top folder can take it.
  defp show("move", %{"id" => id} = p, ctx, _, csrf) do
    with {:ok, {%{parent_id: parent} = node, _}} when parent != nil <-
           D.rights(Drive.handle(), ctx.session, id),
         {:ok, %{folder: %{} = folder} = seen} <-
           ClientDesk.list(ctx, p["to"] || parent, p["from"]),
         true <- folder.root_id == node.root_id do
      url = fn to -> "/drive/move?id=#{h(id)}&amp;to=#{h(to)}" end

      steps =
        for step <- seen.path,
            do: ~s(<a href="#{url.(step.id)}"><bdi>#{h(step.name)}</bdi></a> / )

      folders =
        for %{kind: :folder} = f <- seen.nodes,
            f.id != id,
            do:
              ~s(<div class="contact"><a href="#{url.(f.id)}"><bdi>#{h(f.name)}</bdi></a><span>#{ht("drive.folder")}</span></div>)

      more =
        if seen.more && match?(%{kind: :folder}, List.last(seen.nodes)),
          do: ~s(<a href="#{url.(folder.id)}&amp;from=#{h(seen.more)}">#{ht("drive.next")}</a>)

      here =
        if folder.id != parent and seen.level in [:owner, :write],
          do: form("move", csrf, hidden("id", id) <> hidden("to", folder.id), ht("move.here"))

      {:html,
       """
       <a href="#{h(folder_url(parent))}">↑ #{ht("drive.folder_link")}</a>
       <h1>#{ht("move.title")} · <bdi>#{h(node.name)}</bdi></h1><p>#{ht("move.where")}</p>
       <section><p class="path">#{steps}</p><h2><bdi>#{h(folder.name)}</bdi></h2>
       #{if folders == [], do: "<p>#{ht("move.no_folders")}</p>", else: folders}#{more}#{here}</section>
       """}
    else
      {:error, _} = error -> error
      _ -> {:error, :forbidden}
    end
  end

  defp show(_, _, _, _, _), do: {:error, :not_found}

  ## What a person may do there

  def act("share", %{"id" => id, "target" => account, "role" => role} = p, ctx, _) do
    level = %{"read" => :read, "write" => :write}[role]
    people = Clients.outsiders(ctx.session)

    # The same word opens a top folder to a colleague, and that is another form.
    with true <- is_map_key(people, account) || {:error, :invalid_input},
         :ok <- D.grant(Drive.handle(), ctx.session, id, account, level),
         do: {:saved, back(p)}
  end

  def act("unshare", %{"id" => id, "target" => account} = p, ctx, _) do
    with true <- Clients.outside?(account) || {:error, :invalid_input},
         :ok <- D.revoke(Drive.handle(), ctx.session, id, account),
         do: {:saved, back(p)}
  end

  def act("move", %{"id" => id, "to" => to} = p, ctx, csrf) do
    d = Drive.handle()

    with {:ok, e} <- D.move_preview(d, ctx.session, id, to),
         true <- e.replaces == nil || {:error, :already_exists} do
      raised = for %{before: :read, after: :write} = c <- e.change, do: c
      parts = [{"move.gain", e.gain}, {"move.raise", raised}] ++ named(e.names)

      case told(parts, p) do
        {:ask, warning, told} ->
          people = Clients.outsiders(ctx.session)
          lose = lines([{"move.lose", e.lose}], people)
          fields = hidden("id", id) <> hidden("to", to) <> told
          agree = form("move", csrf, fields, ht("move.gain_agree"))
          {:ok, {node, _}} = D.rights(d, ctx.session, id)

          {:html,
           ask(
             {"move.title", node.name},
             folder_url(node.parent_id),
             lines(warning, people) <> lose,
             agree
           )}

        accounts ->
          move(ctx, id, to, accounts)
      end
    end
  end

  def act("undelete", %{"id" => id} = p, ctx, csrf) do
    d = Drive.handle()

    with {:ok, viewers} <- D.undelete_preview(d, ctx.session, id) do
      {passing, seeing} = Enum.split_with(viewers, &(&1.level == :path))

      case told([{"move.back", seeing}, {"access.passing", passing}], p) do
        {:ask, warning, told} ->
          lines = lines(warning, Clients.outsiders(ctx.session))

          # The name comes from the list, for the heading alone.
          fields = hidden("id", id) <> hidden("name", p["name"]) <> told
          agree = form("undelete", csrf, fields, ht("move.back_agree"))
          {:html, ask({"drive.restore", p["name"]}, "/drive/bin", lines, agree)}

        _ ->
          case D.undelete(d, ctx.session, id, Map.new(viewers, &{&1.account_id, &1.level})) do
            {:ok, n} -> {:saved, folder_url(n.parent_id)}
            # Somebody has got a right there just now: the question comes again, with them.
            {:error, :new_viewers} -> act("undelete", p, ctx, csrf)
            error -> error
          end
      end
    end
  end

  def act("keep", %{"record" => record}, ctx, _) do
    with {:ok, file} <- DriveWaiting.keep(ctx, record), do: {:saved, folder_url(file.parent_id)}
  end

  def act(_, _, _, _), do: {:error, :invalid_input}

  defp back(%{"back" => "person", "target" => account}), do: "/drive/person?id=" <> account
  defp back(%{"id" => id}), do: "/drive/access?id=" <> id

  # The names in between may have changed since the page was made: then nothing is found.
  defp move(ctx, id, to, accounts) do
    d = Drive.handle()

    with {:ok, {node, _}} <- D.rights(d, ctx.session, id),
         {:ok, [root | from]} <- Drive.trail(ctx.session, id),
         {:ok, [_ | into]} <- Drive.trail(ctx.session, to),
         way = &Enum.map(&1, fn step -> step.name end),
         known = if(node.kind == :file, do: %{match: D.etag(node)}, else: %{}),
         {:ok, _} <-
           D.path(
             d,
             ctx.session,
             root.id,
             way.(from),
             {:move, way.(into) ++ [node.name]},
             Map.put(known, :shown, accounts)
           ) do
      {:saved, folder_url(to)}
    else
      # Somebody has opened the folder to one more person just now, or changed the file.
      {:error, reason} when reason in [:new_viewers, :precondition] -> {:error, :conflict}
      error -> error
    end
  end

  ## A warning before it happens

  defp named(names) do
    for %{folders: folders} = person <- names,
        folder <- folders,
        do: {"move.names", folder.name, [Map.put(person, :level, :path)]}
  end

  # What the person has agreed to is in the form: everybody who will see more, and how much.
  # Whoever is new since then is shown first, like the first time.
  defp told(parts, p) do
    all =
      Enum.uniq(for part <- parts, person <- elem(part, tuple_size(part) - 1), do: mark(person))

    agreed = String.split(p["told"] || "", ",")

    if all -- agreed == [],
      do: Enum.map(all, &(&1 |> String.split(":") |> hd())),
      else: {:ask, parts, hidden("told", Enum.join(all, ","))}
  end

  defp mark(person), do: "#{person.account_id}:#{person[:after] || person[:level]}"

  defp lines(parts, people) do
    for part <- parts, elem(part, tuple_size(part) - 1) != [], into: "" do
      {title, found} =
        case part do
          {"access.passing", found} -> {nil, found}
          {key, found} -> {ht(key), found}
          {key, folder, found} -> {ht(key, %{"folder" => folder}), found}
        end

      rows =
        for person <- found do
          level = person[:after] || person[:level]

          state =
            cond do
              person[:from] && level == :path -> " · " <> passing(person)
              level in [:read, :write] -> " · " <> ht("access.#{level}")
              true -> ""
            end

          off = unless person.active, do: " · " <> ht("access.asleep")
          "<li><bdi>#{who(people, person.account_id)}</bdi>#{state}#{off}</li>"
        end

      "#{if title, do: "<p>#{title}</p>"}<ul>#{rows}</ul>"
    end
  end

  defp ask({title, name}, back, lines, agree) do
    """
    <h1>#{ht(title)}#{if name not in [nil, ""], do: " · <bdi>#{h(name)}</bdi>"}</h1>
    <section class="file-note" role="alert">#{lines}</section>
    <section><div class="actions">#{agree}<a class="button secondary" href="#{h(back)}">#{ht("action.cancel")}</a></div></section>
    """
  end

  ## Pieces of these pages

  defp viewer(v, node, people, csrf) do
    own = Enum.find(v.from, &(&1.id == node.id))

    from =
      Enum.map_join(v.from, " · ", fn right ->
        level = I18n.t("access.#{right.level}")

        if right.id == node.id,
          do: ht("access.here", %{"level" => level}),
          else:
            ~s(<a href="/drive/access?id=#{h(right.id)}">#{ht("access.above", %{"name" => right.name, "level" => level})}</a>)
      end)

    change =
      if own do
        other = if own.level == :read, do: "write", else: "read"
        fields = hidden("id", node.id) <> hidden("target", v.account_id) <> hidden("role", other)

        label = ht("access.change_to", %{"level" => I18n.t("access." <> other)})
        take = take(node.id, v.account_id, name(people, v.account_id), "access", csrf)

        # Taking back is the one that must not be missed, and more rights never come by chance.
        change = """
        <form method="post" action="/drive/share">#{hidden("_csrf_token", csrf)}#{fields}
        <button class="quiet">#{label}</button></form>
        """

        ~s(<div class="actions">#{change}#{take}</div>)
      end

    # With one right its level is the level. Of several the highest one counts.
    level = if match?([_, _ | _], v.from), do: "<strong>#{ht("access.#{v.level}")}</strong> · "

    """
    <div class="contact file-row"><a href="/drive/person?id=#{h(v.account_id)}"><bdi>#{who(people, v.account_id)}</bdi></a>
    <span>#{level}#{from}#{unless v.active, do: " · " <> ht("access.asleep")}</span>#{change}</div>
    """
  end

  defp passer(v, people) do
    """
    <div class="contact file-row"><a href="/drive/person?id=#{h(v.account_id)}"><bdi>#{who(people, v.account_id)}</bdi></a>
    <span>#{passing(v)}</span></div>
    """
  end

  defp passing(v),
    do: ht("access.passing", %{"names" => Enum.map_join(v.from, ", ", & &1.name)})

  # The company stands beside every name, so nobody is taken for a colleague.
  defp give(node, people, csrf) do
    options =
      people
      |> Map.values()
      |> Enum.filter(& &1.active)
      |> Enum.sort_by(&{&1.client, &1.name})
      |> Enum.map(fn p ->
        job = if p.job != "", do: " · " <> p.job
        ~s(<option value="#{h(p.account)}">#{h("#{p.client}: #{p.name}#{job}")}</option>)
      end)

    if options == [] do
      "<p>#{ht("access.no_people")}</p>"
    else
      fields = """
      #{hidden("id", node.id)}<label>#{ht("access.person")}<select name="target" required>
      <option value="">#{ht("access.choose")}</option>#{options}</select></label>
      <label>#{ht("drive.rights")}<select name="role"><option value="read">#{ht("access.read")}</option>
      <option value="write">#{ht("access.write")}</option></select></label>
      """

      "<p>#{ht("access.give_#{node.kind}")}</p>" <> form("share", csrf, fields, ht("access.give"))
    end
  end

  defp take(id, account, what, back, csrf) do
    """
    <form method="post" action="/drive/unshare">#{hidden("_csrf_token", csrf)}#{hidden("id", id)}#{hidden("target", account)}#{hidden("back", back)}
    <button class="secondary" aria-label="#{ht("clients.take")}: #{h(what)}">#{ht("clients.take")}</button></form>
    """
  end

  defp old_copies([]), do: ""

  defp old_copies(files) do
    names = for f <- files, do: "<li><bdi>#{h(f.name)}</bdi></li>"

    ~s(<section class="file-note"><p>#{ht("access.old_copies")}</p><ul>#{names}</ul></section>)
  end

  # What stands in the names of copies since a file can be open to a client, in all languages.
  defp nameless do
    for {code, _} <- Locale.languages(), outside <- [true, false], uniq: true do
      Locale.with_locale({code, code}, fn -> Drive.role(outside) end)
    end
  end

  defp name(people, account) do
    case people[account] do
      nil -> "№ " <> account
      p -> "#{p.name} (#{p.client})"
    end
  end

  defp who(people, account), do: h(name(people, account))
  defp outsider(p), do: ht("access.outsider", %{"client" => p.client})
  defp asleep(%{active: true}), do: ""
  defp asleep(_), do: " · " <> ht("access.asleep")

  defp about(p) do
    job = if p.job != "", do: "<bdi>#{h(p.job)}</bdi>"
    Enum.join(for(x <- [job, if(not p.active, do: ht("access.asleep"))], x, do: x), " · ")
  end

  ## Pieces of the pages of the Drive

  @doc "The way to the clients, for the head of the Drive."
  def entrance(people) when people == %{}, do: ""
  def entrance(_), do: ~s( · <a href="/drive/clients">#{ht("clients.title")}</a>)

  @doc "What an employee can do about clients with a folder or a file, as links."
  def links(_, _, _, people) when people == %{}, do: ""

  def links(ctx, node, right, _) do
    access =
      if right == :owner do
        {:ok, viewers} = D.viewers(Drive.handle(), ctx.session, node.id)
        count = Enum.count(viewers, &(&1.level != :path))

        ~s(<a class="button secondary" href="/drive/access?id=#{h(node.id)}">#{ht("access.count", %{"count" => count})}</a>)
      end

    move =
      if node.parent_id != nil and right in [:owner, :write],
        do:
          ~s(<a class="button secondary" href="/drive/move?id=#{h(node.id)}">#{ht("move.title")}</a>)

    if access || move, do: ~s(<div class="actions">#{access}#{move}</div>), else: ""
  end

  @doc "The marks of the files that a client has brought or changed: a function of a node."
  def marks(_, _, people) when people == %{}, do: fn _ -> nil end

  def marks(ctx, nodes, people) do
    ids = for %{kind: :file, id: id} <- nodes, do: id
    {:ok, found} = DB.read(fn db, _ -> ClientJournal.latest(db, ctx.workspace, ids) end)

    fn node ->
      with %{} = mark <- found[node.id] do
        key = if mark.new, do: "drive.brought", else: "drive.changed"
        text = ht(key, %{"name" => name(people, mark.account), "time" => time(mark.time)})
        ~s(<span class="mark">#{text}</span>)
      end
    end
  end

  @doc "The work of clients that is in no file yet, for the owner of the folder."
  def waiting(ctx, people, csrf, file \\ nil)
  def waiting(_, people, _, _) when people == %{}, do: ""

  def waiting(ctx, _, csrf, file) do
    rows =
      for r <- DriveWaiting.theirs(ctx, file) do
        names = Enum.map_join(r.names, ", ", &"<bdi>#{h(&1)}</bdi>")
        lost = unless r.able, do: " · " <> ht("waiting.no_right")

        {name, keep} =
          if r.bin,
            do: {
              ~s(<a href="/drive/bin"><bdi>#{h(r.node.name)}</bdi></a>),
              "<span>#{ht("waiting.in_bin")}</span>"
            },
            else: {
              ~s(<a href="/drive/history?id=#{h(r.file)}"><bdi>#{h(r.node.name)}</bdi></a>),
              ~s(<div class="actions">#{form("keep", csrf, hidden("record", r.record), ht("waiting.keep"))}</div>)
            }

        """
        <div class="contact file-row">#{name}<span>#{names} · #{time(r.written)}#{lost}</span>#{keep}</div>
        """
      end

    if rows == [],
      do: "",
      else:
        ~s(<section><h2>#{ht("waiting.title")}</h2><p>#{ht("waiting.hint")}</p>#{rows}</section>)
  end
end
