defmodule PerimetrBase.ClientsWeb do
  @moduledoc """
  The pages of the owner about clients: who they are, what is open to them, the folders of
  employees who have left, and the journal. Every change is one of `Clients.save/4`.
  """
  import PerimetrBase.HTML, only: [form: 5, h: 1, ht: 1, ht: 2, input: 4, password: 0, time: 1]

  alias PerimetrBase.{
    ClientFolders,
    ClientJournal,
    Clients,
    DB,
    DriveWaiting,
    I18n,
    Input,
    Locale
  }

  # What a refused form shows again. Never a password.
  @typed ~w(name job_title login office_id gigabytes to)
  # A page of the journal.
  @lines 100

  @doc "The data of a page, in the transaction that has checked the owner."
  def page(db, path, params \\ %{})

  def page(db, ["clients"], _) do
    clients = Clients.list(db)

    {:index,
     %{
       clients: clients,
       offices: DB.rows(db, "SELECT id,name FROM offices ORDER BY name,id"),
       passwords: Enum.count(for c <- clients, p <- c.people, not p.ready, do: p),
       waiting: Enum.count(DriveWaiting.all(), &(&1.clients != [])),
       stranded: if(clients != [], do: length(ClientFolders.stranded(db)), else: 0)
     }}
  end

  def page(db, ["clients", "folders"], _), do: {:folders, ClientFolders.stranded(db)}

  def page(db, ["clients", "journal"], params) do
    client = number(db, params["client"])
    clients = Clients.list(db)
    rows = ClientJournal.page(db, %{client: client, before: line!(db, params["before"])})
    {:journal, %{rows: rows, clients: clients, client: client, names: names(db, rows)}}
  end

  def page(db, ["clients", raw], _) do
    %{"id" => id} = Clients.client!(db, raw)
    client = Enum.find(Clients.list(db), &(&1.id == id))
    people = for p <- client.people, do: Map.put(p, :opened, ClientFolders.opened(db, p.id))
    {:client, %{client | people: people}}
  end

  def page(db, _, _), do: DB.reject(db, :missing)

  @doc "The page of a form that was refused, to show it again with what was typed."
  def retry(db, path, params) do
    page =
      case path do
        ["clients", id | _] -> ["clients", id]
        ["people", id | _] -> ["clients", to_string(Clients.person!(db, id)["client_id"])]
        ["folders" | _] -> ["clients", "folders"]
        _ -> ["clients"]
      end

    {address(page), page(db, page), {address(path), Map.take(params, @typed)}}
  end

  defp address(path), do: "/" <> Enum.join(path, "/")

  defp number(_, none) when none in [nil, ""], do: nil
  defp number(db, given), do: Input.id(db, given)

  # The line of the journal that was the last one of the page before.
  defp line!(_, none) when none in [nil, ""], do: nil

  defp line!(db, given) do
    case is_binary(given) && Regex.run(~r/\A(\d{1,12})-(\d{1,18})\z/, given) do
      [_, last, id] -> {String.to_integer(last), String.to_integer(id)}
      _ -> DB.reject(db)
    end
  end

  # A given folder notes the numbers of the two employees.
  defp names(db, rows) do
    if Enum.any?(rows, &(&1.event == "folder.transfer")),
      do: Map.new(DB.rows(db, "SELECT id,name FROM users"), &{to_string(&1["id"]), &1["name"]}),
      else: %{}
  end

  ## What is shown

  def content(page, csrf, typed \\ nil)

  def content({:index, data}, csrf, typed) do
    %{clients: clients, offices: offices} = data
    rows = Enum.map_join(clients, &row/1)

    options =
      for %{"id" => id, "name" => name} <- offices,
          do: option(id, name, to_string(id) == value(typed, "/clients", "office_id"))

    fields = """
    #{name_field(value(typed, "/clients", "name"))}
    <label>#{ht("clients.office")}<select name="office_id" required>#{options}</select></label>
    """

    """
    <h1>#{ht("clients.title")} <span>#{length(clients)}</span></h1><p>#{ht("clients.hint")}</p>
    #{note(data.passwords, "clients.restored")}#{note(data.waiting, "clients.waiting", "clients.waiting_hint")}
    <section>#{if clients == [], do: "<p>#{ht("clients.empty")}</p>", else: ~s(<ul class="records">#{rows}</ul>)}
    #{if clients != [], do: links(data.stranded)}</section>
    <section><h2>#{ht("clients.new")}</h2>#{form("/clients", csrf, fields, ht("action.add"), "row")}</section>
    """
  end

  def content({:client, client}, csrf, typed) do
    to = "/clients/#{client.id}"
    quota = value(typed, to <> "/quota", "gigabytes") || div(client.quota, 1_073_741_824)

    space =
      ~s(<label>#{ht("clients.quota")}<input name="gigabytes" value="#{h(quota)}" type="number" min="1" max="100000" required></label>)

    people = Enum.map_join(client.people, &person(&1, csrf, typed))

    """
    #{back()}<h1><bdi>#{h(client.name)}</bdi> <span>#{status(client.active)}</span></h1>
    <p>#{h(client.office)} · #{used(client)} · <a href="/clients/journal?client=#{client.id}">#{ht("clients.journal")}</a></p>
    <h2 class="list-title">#{ht("clients.people")} <span>#{length(client.people)}</span></h2>
    #{if people == "", do: "<section><p>#{ht("clients.no_people")}</p></section>", else: people}
    <section><h2>#{ht("clients.new_person")}</h2>
    #{form(to <> "/people", csrf, card(typed, to <> "/people", %{}) <> password(), ht("action.add"), "fields")}</section>
    <div class="grid">
    <section><h2>#{ht("clients.name")}</h2>
    #{form(to, csrf, name_field(value(typed, to, "name") || client.name), ht("action.save"), "row")}</section>
    <section><h2>#{used(client)}</h2><p>#{ht("clients.quota_hint")}</p>
    #{form(to <> "/quota", csrf, space, ht("action.save"), "row")}</section>
    <section><h2>#{ht(if client.active, do: "clients.block", else: "clients.enable")}</h2>
    #{if client.active, do: "<p>#{ht("clients.block_hint")}</p>"}
    #{switch(to <> "/status", csrf, client.active, "clients.block", "clients.enable", everybody(client))}</section></div>
    """
  end

  def content({:folders, folders}, csrf, typed) do
    list = Enum.map_join(folders, &folder(&1, csrf, typed))

    """
    #{back()}<h1>#{ht("clients.folders")}</h1><p>#{ht("clients.folders_hint")}</p>
    #{if folders == [], do: "<section><p>#{ht("clients.folders_empty")}</p></section>", else: list}
    """
  end

  def content({:journal, data}, _, _) do
    options = for c <- data.clients, do: option(c.id, c.name, c.id == data.client)
    rows = Enum.map_join(data.rows, &line(&1, data.names))

    older =
      if length(data.rows) == @lines do
        client = if data.client, do: "client=#{data.client}&amp;"
        before = with %{last: last, id: id} <- List.last(data.rows), do: "#{last}-#{id}"

        ~s(<a class="button" href="/clients/journal?#{client}before=#{before}">#{ht("clients.older")}</a>)
      end

    table = """
    <table><thead><tr><th>#{ht("audit.time")}</th><th>#{ht("docs.client")}</th><th>#{ht("staff.name")}</th>
    <th>#{ht("audit.event")}</th><th>#{ht("drive.file")}</th><th>#{ht("clients.whom")}</th></tr></thead>
    <tbody>#{rows}</tbody></table>
    """

    """
    #{back()}<h1>#{ht("clients.journal")}</h1>
    <form class="row search" action="/clients/journal" method="get">
    <label>#{ht("docs.client")}<select name="client"><option value="">#{ht("clients.all")}</option>#{options}</select></label>
    <button>#{ht("clients.show")}</button></form>
    <section class="journal">#{if rows == "", do: "<p>#{ht("clients.journal_empty")}</p>", else: table}</section>
    #{older}
    """
  end

  defp back,
    do: ~s(<p class="path"><a href="/clients">#{ht("clients.all")}</a></p>)

  defp row(client) do
    about =
      [
        h(client.office),
        ht("clients.count", %{"count" => length(client.people)}),
        used(client),
        if(not client.active, do: ht("clients.off"))
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" · ")

    """
    <li><a class="record" href="/clients/#{client.id}"><strong><bdi>#{h(client.name)}</bdi>
    <small>#{about}</small></strong><b aria-hidden="true">›</b></a></li>
    """
  end

  defp links(stranded) do
    """
    <p><a href="/clients/folders">#{ht("clients.folders")}</a>#{if stranded > 0, do: " · #{stranded}"}
    · <a href="/clients/journal">#{ht("clients.journal")}</a></p>
    """
  end

  defp note(count, key, hint \\ nil)
  defp note(0, _, _), do: ""

  defp note(count, key, hint) do
    more = if hint, do: "<p>#{ht(hint)}</p>"
    ~s(<section class="file-note"><p>#{ht(key, %{"count" => count})}</p>#{more}</section>)
  end

  ## A person

  defp person(p, csrf, typed) do
    to = "/people/#{p.id}"

    about =
      Enum.reject([p.job, p.login], &(&1 == "")) |> Enum.map_join(" · ", &"<bdi>#{h(&1)}</bdi>")

    state = if p.ready, do: status(p.active), else: ht("clients.needs_password")
    block = "<p>#{ht("clients.person_block_hint")}</p>"

    """
    <section class="outsider"><h2><bdi>#{h(p.name)}</bdi> <span>#{about} · #{state}</span></h2>
    #{opened(p, csrf)}
    #{more(to, typed, ht("clients.change"), form(to, csrf, card(typed, to, p), ht("action.save"), "fields"))}
    #{more(to <> "/password", typed, ht("staff.set_password"), "<p>#{ht("clients.password_hint")}</p>" <> form(to <> "/password", csrf, password(), ht("staff.set_password"), "fields"))}
    #{more(to <> "/status", typed, ht(if p.active, do: "clients.person_block", else: "staff.enable"), if(p.active, do: block, else: "") <> switch(to <> "/status", csrf, p.active, "clients.person_block", "staff.enable"))}
    </section>
    """
  end

  defp opened(%{opened: []}, _), do: "<p>#{ht("clients.opened_none")}</p>"

  defp opened(p, csrf) do
    rows =
      for right <- p.opened do
        path = Enum.join(right.path, " / ")
        whose = ht("clients.owner", %{"name" => right.owner[:name]})
        why = if right.owner[:locked], do: "clients.locked", else: "clients.gone"
        gone = unless right.owner[:active], do: " (#{ht(why)})"
        bin = if right.removed, do: " · " <> ht("clients.in_bin")

        """
        <div class="contact file-row"><strong><bdi>#{h(path)}</bdi></strong>
        <span>#{ht("access.#{right.level}")} · #{whose}#{gone}#{bin}</span>
        <div class="actions"><form method="post" action="/people/#{p.id}/revoke"><input type="hidden" name="_csrf_token" value="#{h(csrf)}">
        <input type="hidden" name="node" value="#{h(right.id)}">
        <button class="secondary" aria-label="#{ht("clients.take")}: #{h(path)}">#{ht("clients.take")}</button></form></div></div>
        """
      end

    """
    <h3>#{ht("clients.opened", %{"count" => length(p.opened)})}</h3><p>#{ht("clients.take_hint")}</p>#{rows}
    """
  end

  # One change of a person. It is open when it was just refused.
  defp more(action, typed, label, content) do
    open = if match?({^action, _}, typed), do: "open"
    ~s(<details class="catalog-details" #{open}><summary>#{label}</summary>#{content}</details>)
  end

  defp card(typed, action, p) do
    given = fn key, now -> value(typed, action, key) || now || "" end

    input(
      "name",
      ht("staff.name"),
      given.("name", p[:name]),
      ~s(required maxlength="128" autocomplete="off")
    ) <>
      input(
        "job_title",
        ht("clients.job"),
        given.("job_title", p[:job]),
        ~s(maxlength="128" autocomplete="off")
      ) <>
      input(
        "login",
        ht("account.login") <> " · " <> ht("login.format"),
        given.("login", p[:login]),
        ~S(required autocomplete="off" pattern="[a-zA-Z0-9._\-]{3,64}")
      )
  end

  # It hits all of them at once, so one press is not enough.
  defp everybody(client) do
    count = Enum.count(client.people, &(&1.active and &1.ready))

    """
    <label class="check long"><input type="checkbox" name="agree" value="1" required>#{ht("clients.block_agree", %{"count" => count})}</label>
    """
  end

  defp switch(action, csrf, active, block, enable, consent \\ "")

  defp switch(action, csrf, true, block, _, consent),
    do:
      form(
        action,
        csrf,
        ~s(<input type="hidden" name="active" value="0">) <> consent,
        ht(block),
        "stack danger"
      )

  defp switch(action, csrf, false, _, enable, _),
    do: form(action, csrf, ~s(<input type="hidden" name="active" value="1">), ht(enable), "row")

  ## A folder without its owner

  defp folder(f, csrf, typed) do
    give = "/folders/#{f.id}/transfer"
    chosen = value(typed, give, "to")
    bin = if f.removed, do: " · " <> ht("clients.in_bin")
    back = if f.owner.locked, do: "<p>#{ht("clients.locked_hint")}</p>"
    options = for heir <- f.heirs, do: option(heir.id, heir.name, to_string(heir.id) == chosen)

    fields = """
    <label>#{ht("clients.heir")}<select name="to" required><option value="">#{ht("drive.recipient")}</option>#{options}</select></label>
    <label class="check long"><input type="checkbox" name="agree" value="1" required>#{ht("clients.transfer_confirm")}</label>
    """

    give =
      if f.heirs == [],
        do: "<p>#{ht("clients.no_heirs")}</p>",
        else: form(give, csrf, fields, ht("clients.transfer"), "stack")

    """
    <section><h2><bdi>#{h(f.name)}</bdi></h2><p>#{ht("clients.was", %{"name" => f.owner.name})} · #{h(f.office)}
    · #{ht("clients.waits", %{"count" => f.clients})}#{bin}</p>#{back}#{give}</section>
    """
  end

  ## A line of the journal

  defp line(row, names) do
    who = row.actor.name || ht("clients.unknown")
    who = if row.actor.name, do: "<bdi>#{h(who)}</bdi>", else: who
    times = if row.times > 1, do: " × #{row.times}"

    """
    <tr>#{cell("audit.time", time(row.last))}#{cell("docs.client", bdi(row.client))}#{cell("staff.name", who)}
    #{cell("audit.event", "#{ht("journal." <> row.event)}#{times}#{about(row, names)}")}
    #{cell("drive.file", bdi(row.name))}#{cell("clients.whom", bdi(row.person && row.person.name))}</tr>
    """
  end

  # On a narrow screen every line stands for itself, with the names of its columns.
  defp cell(key, nil), do: ~s(<td class="none" data-label="#{ht(key)}">—</td>)
  defp cell(key, content), do: ~s(<td data-label="#{ht(key)}">#{content}</td>)

  defp bdi(nil), do: nil
  defp bdi(text), do: "<bdi>#{h(text)}</bdi>"

  defp about(%{note: nil}, _), do: ""

  defp about(%{note: level, event: "grant"}, _) when level in ~w(read write),
    do: " · " <> ht("access." <> level)

  defp about(%{note: note, event: "folder.transfer"}, names) do
    people = for id <- String.split(note, " > "), do: "<bdi>#{h(names[id] || id)}</bdi>"
    " · " <> Enum.join(people, if(Locale.direction() == "rtl", do: " ← ", else: " → "))
  end

  defp about(%{note: note}, _), do: " · <bdi>#{h(note)}</bdi>"

  ## Pieces

  defp status(true), do: ht("clients.on")
  defp status(false), do: ht("clients.off")

  defp used(client),
    do: ht("clients.used", %{"used" => size(client.stored), "all" => size(client.quota)})

  # Rounded up, so that a full space never looks as if something was left.
  defp size(bytes) when bytes < 1_073_741_824,
    do: I18n.t("clients.size_mb", %{"size" => ceil(bytes / 1_048_576)})

  defp size(bytes) do
    tenths = ceil(bytes * 10 / 1_073_741_824)
    point = if Locale.current() in ~w(en zh ar), do: ".", else: ","
    rest = if rem(tenths, 10) > 0, do: point <> to_string(rem(tenths, 10))
    I18n.t("clients.size_gb", %{"size" => "#{div(tenths, 10)}#{rest}"})
  end

  defp name_field(value),
    do:
      input(
        "name",
        ht("clients.name"),
        value || "",
        ~s(required maxlength="128" autocomplete="off")
      )

  defp option(id, name, chosen),
    do: ~s(<option value="#{h(id)}"#{if chosen, do: " selected"}>#{h(name)}</option>)

  defp value({action, fields}, action, key) do
    case fields[key] do
      text when is_binary(text) -> if String.valid?(text), do: text
      _ -> nil
    end
  end

  defp value(_, _, _), do: nil
end
