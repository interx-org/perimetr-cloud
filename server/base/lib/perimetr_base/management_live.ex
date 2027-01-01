defmodule PerimetrBase.ManagementLive do
  use Phoenix.LiveView, layout: false

  import PerimetrBase.I18n, only: [t: 1, t: 2]

  alias PerimetrBase.{
    DB,
    Accounts,
    Catalog,
    CatalogFields,
    CatalogStore,
    Endpoint,
    Gate,
    HTTPSStatus,
    Office,
    HTML,
    Organization,
    Personnel,
    Position,
    PositionStore,
    Structure
  }

  @catalogs ~w(entities offices departments positions)
  @tabs [
    {"entities", "tab.entities"},
    {"offices", "tab.offices"},
    {"departments", "tab.departments"},
    {"positions", "tab.positions"},
    {"staff", "tab.staff"},
    {"organization", "tab.organization"}
  ]
  @titles %{
    "entities" => "new.entities",
    "offices" => "new.offices",
    "departments" => "new.departments",
    "positions" => "new.positions"
  }

  @impl true
  def mount(_, session, socket) do
    if connected?(socket), do: PerimetrBase.Locale.mount(session["locale"])
    recovery = get_connect_params(socket) || %{}

    path =
      case {session["path"], recovery["employee"]} do
        {["employees", "new"], id} when is_binary(id) and id != "" -> ["employees", id]
        {original, _} -> original
      end

    query = session["query"]
    query = Map.put(query, "catalog", recovery["tab"] || query["catalog"])
    tab = if List.keymember?(@tabs, query["catalog"], 0), do: query["catalog"], else: "entities"

    socket =
      assign(socket,
        sid: session["sid"],
        csrf: session["csrf"],
        path: path,
        tab: tab,
        filter: query["department_id"] || "",
        selected: %{},
        drafts: %{},
        pending: nil,
        generation: 0,
        profile_draft: nil,
        retry: false,
        tabs: Enum.map(@tabs, fn {key, title} -> {key, t(title)} end),
        catalogs: @catalogs,
        titles: Map.new(@titles, fn {key, title} -> {key, t(title)} end)
      )

    case authorized(socket, fn db -> load(db, path, query) end) do
      {:ok, data} ->
        socket = assign(socket, data)

        socket =
          if path == ["manage"] do
            Enum.reduce(@catalogs, refresh_https(socket), fn k, acc ->
              id = Map.get(recovery, k, if(k == tab, do: query["edit"]))
              if is_binary(id) && id != "", do: select_row(acc, k, id), else: acc
            end)
          else
            socket
          end

        {:ok, socket}

      _ ->
        {:ok, redirect(socket, to: "/")}
    end
  end

  @impl true
  def handle_info(:refresh_https, %{assigns: %{path: ["manage"]}} = socket) do
    case authorized(socket, fn _ -> :ok end) do
      {:ok, :ok} -> {:noreply, refresh_https(socket)}
      _ -> {:noreply, redirect(socket, to: "/")}
    end
  end

  defp refresh_https(socket) do
    warning =
      if match?(%{lan: %{named: true}}, Endpoint.config(:qa_runtime)) do
        if connected?(socket), do: Process.send_after(self(), :refresh_https, :timer.minutes(1))

        case HTTPSStatus.read(Path.dirname(Gate.code_path())) do
          nil -> nil
          :unavailable -> t("https.unavailable")
          {status, expires} -> t("https." <> status, %{"expires" => expires})
        end
      end

    assign(socket, :https_warning, warning)
  end

  defp authorized(socket, fun) do
    DB.transaction(fn db, settings ->
      unless settings["phase"] == "active" &&
               match?(%{"role" => "owner"}, Accounts.current(db, socket.assigns.sid)),
             do: DB.reject(db, :forbidden)

      fun.(db)
    end)
  rescue
    _ -> {:error, :storage}
  catch
    :exit, _ -> {:error, :storage}
  end

  defp load(db, ["manage"], _) do
    Map.merge(Office.management(db), Office.organization(db))
  end

  defp load(db, ["employees", "new"], q), do: Office.new_editor(db, q["department_id"])
  defp load(db, ["employees", id], _), do: Office.editor(db, id)

  @impl true
  def handle_event(event, params, socket) do
    result =
      authorized(socket, fn db ->
        staff_event = event in ~w(profile profile-draft password status)
        if staff_event == (socket.assigns.path == ["manage"]), do: DB.reject(db, :invalid)
        event(db, event, params, socket)
      end)

    case result do
      {:ok, next} ->
        {:noreply, next}

      {:error, :forbidden} ->
        {:noreply, redirect(socket, to: "/")}

      {:error, reason} ->
        msg =
          case reason do
            {:catalog, field} -> HTML.message("catalog." <> field)
            {:organization, field} -> HTML.message("organization." <> field)
            _ -> HTML.message(to_string(reason))
          end

        msg = if msg == "", do: t("notice.unconfirmed"), else: msg

        {:noreply,
         socket
         |> assign(:pending, nil)
         |> push_event("notice", %{
           message: msg,
           kind: "error",
           structure: reason in Structure.errors()
         })}
    end
  end

  defp select_row(socket, k, id) do
    row = Enum.find(socket.assigns.lists[k], &(to_string(&1["id"]) == id))
    # Reopening a draft after another panel refreshed the lists must retain
    # the revision on which the draft was based.
    row =
      if k == "positions" && row && socket.assigns.drafts[{k, id}] do
        draft = socket.assigns.drafts[{k, id}]
        Map.put(row, "catalog_version", draft["catalog_version"])
      else
        row
      end

    assign(socket, selected: Map.put(socket.assigns.selected, k, row), pending: nil)
  end

  defp event(_, "edit", %{"kind" => k, "id" => id}, s) when k in @catalogs and is_binary(id),
    do: select_row(s, k, id)

  defp event(_, "cancel", %{"kind" => k}, s) when k in @catalogs, do: clear(s, k)
  defp event(_, "dismiss", _, s), do: assign(s, :pending, nil)

  defp event(_, "filter", %{"department_id" => id}, s) when is_binary(id),
    do: assign(s, :filter, id)

  defp event(_, "org-draft", params, s) do
    # Keep the submitted version with the draft, including on LiveView recovery.
    case Organization.draft(params) do
      nil -> s
      draft -> assign(s, :org, Map.merge(s.assigns.org, draft))
    end
  end

  defp event(db, "recover-catalog", %{"kind" => k, "record" => id} = p, s) when k in @catalogs do
    unless current?(s, k, id), do: DB.reject(db, :stale)

    s =
      if id != "" do
        unless is_binary(p["original"]) and byte_size(p["original"]) <= 256 and
                 is_binary(p["catalog_version"]) and byte_size(p["catalog_version"]) <= 19,
               do: DB.reject(db, :stale)

        old = s.assigns.selected[k]

        original =
          Map.merge(old, %{"name" => p["original"], "catalog_version" => p["catalog_version"]})

        original =
          if k == "offices" && to_string(old["entity_id"]) != p["old_entity"],
            do: Map.put(original, "entity_id", :changed),
            else: original

        backup =
          with raw when is_binary(raw) and byte_size(raw) <= 65_536 <- p["create_draft"],
               {:ok, values} when is_map(values) <- Jason.decode(raw) do
            catalog_draft(k, values) || %{}
          else
            _ -> %{}
          end

        assign(s,
          selected: Map.put(s.assigns.selected, k, original),
          drafts: Map.put(s.assigns.drafts, {k, ""}, backup)
        )
      else
        s
      end

    event(db, "draft", p, s)
  end

  defp event(_, "draft", %{"kind" => k, "record" => id} = p, s) when k in @catalogs do
    with true <- current?(s, k, id), draft when is_map(draft) <- catalog_draft(k, p) do
      assign(s, :drafts, Map.put(s.assigns.drafts, {k, id}, draft))
    else
      _ -> s
    end
  end

  defp event(db, "save-catalog", %{"kind" => k, "record" => id} = p, s) when k in @catalogs do
    unless current?(s, k, id), do: DB.reject(db, :stale)
    if id != "", do: check_current(db, k, s.assigns.selected[k])
    path = if id == "", do: [k], else: [k, id]
    {:saved, _, _} = Office.save(db, path, Catalog.form_params(p))
    s |> clear(k) |> refresh(db) |> notify("saved")
  end

  defp event(db, "ask-delete", %{"kind" => k, "id" => id}, s) when k in @catalogs do
    unless current?(s, k, id) && id != "", do: DB.reject(db, :stale)
    assign(s, :pending, {k, id, s.assigns.selected[k]["name"]})
  end

  defp event(db, "delete", %{"confirm" => "yes"}, %{assigns: %{pending: {k, id, name}}} = s) do
    unless current?(s, k, id), do: DB.reject(db, :stale)
    check_current(db, k, s.assigns.selected[k])

    {:deleted, _, _} =
      Office.save(db, [k, id, "delete"], %{
        "original" => name,
        "confirm" => "yes",
        "catalog_version" => s.assigns.selected[k]["catalog_version"]
      })

    s = if k == "departments" && s.assigns.filter == id, do: assign(s, :filter, ""), else: s
    s |> clear(k) |> refresh(db) |> notify("deleted")
  end

  defp event(db, "organization", p, s) do
    {:saved, _, _} = Office.save(db, ["organization"], p)
    s |> assign(Office.organization(db)) |> notify("saved")
  end

  defp event(db, "profile-draft", p, s) do
    if p["staff_id"] != to_string(s.assigns.staff["id"]), do: DB.reject(db, :stale)

    case profile_draft(staff_params(p)) do
      nil -> s
      draft -> assign(s, :profile_draft, draft)
    end
  end

  defp event(db, "profile", p, %{assigns: %{path: ["employees", raw]}} = s) do
    if raw != "new", do: check_staff(db, s, p)
    path = if raw == "new", do: ["employees"], else: ["employees", raw]
    {:saved, _, id} = Office.save(db, path, staff_params(p))
    path = ["employees", to_string(id)]

    s =
      s
      |> assign(load(db, path, %{}))
      |> assign(path: path, profile_draft: nil)
      |> notify("saved")

    if raw == "new", do: push_event(s, "employee-created", %{id: to_string(id)}), else: s
  end

  defp event(db, op, p, %{assigns: %{path: ["employees", raw]}} = s)
       when op in ["status", "password"] and raw != "new" do
    check_staff(db, s, p)
    {:saved, _, _} = Office.save(db, ["employees", raw, op], p)
    staff = Office.editor(db, raw).staff
    draft = s.assigns.profile_draft
    draft = if draft, do: Map.put(draft, "staff_version", staff["staff_version"])

    s
    |> assign(staff: staff, profile_draft: draft)
    |> assign(:generation, s.assigns.generation + 1)
    |> notify("saved")
  end

  defp event(db, _, _, _), do: DB.reject(db)

  # Only LiveView emits unused-input markers. Native POSTs are validated as sent.
  defp staff_params(p) do
    p = p |> Map.delete("_target") |> without_markers()

    Enum.reduce(~w(details structure), p, fn key, acc ->
      if is_map(acc[key]), do: Map.update!(acc, key, &without_markers/1), else: acc
    end)
  end

  defp without_markers(p) do
    Map.reject(p, fn
      {"_unused_" <> key, value} ->
        Map.has_key?(p, key) and
          (value == "" or (is_list(value) and Enum.all?(value, &(&1 == ""))))

      _ ->
        false
    end)
  end

  defp profile_draft(p) do
    fields =
      Map.take(
        p,
        ~w(name login job_title email work_phone mobile role department_id work_visible mobile_visible office_ids position_id staff_version)
      )

    fields =
      if p["visibility_present"] == "1",
        do: Map.merge(%{"work_visible" => "0", "mobile_visible" => "0"}, fields),
        else: fields

    # An omitted office group on a legacy replacement means all unchecked.
    legacy = not Enum.any?(~w(position_id staff_version structure details), &Map.has_key?(p, &1))

    fields =
      if legacy or p["offices_present"] == "1",
        do: Map.put_new(fields, "office_ids", []),
        else: fields

    details = Personnel.draft(p["details"]) || %{}
    acknowledgements = Map.get(p, "position_ack", [])

    offices = Map.get(fields, "office_ids", [])

    if is_list(acknowledgements) and length(acknowledgements) <= 1 and
         Enum.all?(acknowledgements, &(is_binary(&1) and byte_size(&1) <= 40)) and
         Enum.all?(Map.delete(fields, "office_ids"), fn {_, v} ->
           is_binary(v) && byte_size(v) <= 1024
         end) and is_list(offices) and
         Enum.all?(offices, &(is_binary(&1) and byte_size(&1) <= 18)) do
      Map.merge(fields, %{
        "position_ack" => acknowledgements,
        "details" => details,
        "structure" => Structure.draft(p["structure"])
      })
    end
  end

  defp check_staff(db, s, p) do
    version = s.assigns.staff["staff_version"]

    if p["staff_version"] != version or
         (s.assigns.profile_draft && s.assigns.profile_draft["staff_version"] != version),
       do: DB.reject(db, :stale)
  end

  defp catalog_draft("positions", p) do
    with draft when is_map(draft) <- Position.draft(Catalog.form_params(p)),
         version when is_binary(version) and byte_size(version) <= 19 <-
           Map.get(p, "catalog_version", "") do
      Map.put(draft, "catalog_version", version)
    else
      _ -> nil
    end
  end

  defp catalog_draft(k, p), do: Catalog.draft(k, p)

  defp check_current(db, "positions", row) do
    if PositionStore.current!(db, row["id"]) != row, do: DB.reject(db, :stale)
  end

  defp check_current(db, k, row) when k in @catalogs do
    if CatalogStore.current!(db, k, row["id"]) != row,
      do: DB.reject(db, :stale)
  end

  defp current?(s, k, id), do: to_string(s.assigns.selected[k]["id"]) == id

  defp clear(s, k) do
    key = {k, to_string(s.assigns.selected[k]["id"])}

    assign(s,
      selected: Map.delete(s.assigns.selected, k),
      drafts: Map.delete(s.assigns.drafts, key),
      pending: nil
    )
  end

  defp refresh(s, db), do: assign(s, Office.management(db))
  defp notify(s, msg), do: push_event(s, "notice", %{kind: "success", message: HTML.message(msg)})

  defp label(rows, id),
    do: Enum.find(rows, &(to_string(&1["id"]) == to_string(id)))["name"] || "—"

  defp shown(people, id),
    do: Enum.filter(people, &(id == "" or to_string(&1["department_id"]) == id))

  @impl true
  def render(%{path: ["manage"]} = assigns) do
    ~H"""
    <div id="management">
      <h1>{t("nav.manage")}</h1>
      <p :if={@https_warning} id="https-warning" role="alert">{@https_warning}</p>
      <section class="catalogs" aria-label={t("admin.catalogs")}>
        <input :for={{k,_} <- @tabs} class="catalog-switch" phx-update="ignore" type="radio" name="catalog" value={k} form="language-form" id={"select-#{k}"} checked={k == @tab} />
        <div role="tablist" id="tabs" phx-update="ignore" aria-label={t("admin.structure")}>
          <label :for={{k,title} <- @tabs} id={"tab-#{k}"} for={"select-#{k}"} role="tab" aria-controls={k}>{title}</label>
        </div>
        <.panel people={[%{"id" => 1, "name" => @owner} | @staff]} :for={k <- @catalogs} k={k} row={@selected[k]} lists={@lists} drafts={@drafts} title={@titles[k]} csrf={@csrf} />
        <div role="tabpanel" id="staff" aria-labelledby="tab-staff">
          <.form for={to_form(%{"department_id" => @filter})} class="fields" id="staff-filter" method="get" action="/employees/new" phx-change="filter">
            <label>{t("staff.department")}<select id="staff-department" name="department_id">
              <option value="">{t("staff.all_departments")}</option>
              <option :for={d <- @lists["departments"]} value={d["id"]} selected={to_string(d["id"]) == @filter}>{d["name"]}</option>
            </select></label>
            <button id="new-staff">{t("staff.add")}</button>
          </.form>
          <div class="list-title">{t("tab.staff")} <span>{length(shown(@staff,@filter))}</span></div>
          <ul class="records">
            <li :for={p <- shown(@staff,@filter)} data-department={p["department_id"]}>
              <a class="record" href={"/employees/#{p["id"]}"}>
                <strong>{p["name"]}<small>{p["job_title"]}</small></strong>
                <span>{if p["department_id"], do: label(@lists["departments"],p["department_id"]), else: t("staff.unassigned")}</span>
                <span :if={p["active"] == 0}>{t("staff.blocked")}</span><b aria-hidden="true">›</b>
              </a>
            </li>
          </ul>
          <p :if={shown(@staff,@filter) == []} class="empty">{t("staff.empty")}</p>
        </div>
        <.organization org={@org} owner={@owner} login={@owner_login} csrf={@csrf} />
      </section>
      <.confirmation :if={@pending} pending={@pending} selected={@selected} csrf={@csrf} />
    </div>
    """
  end

  def render(assigns), do: employee(assigns)

  defp organization(assigns) do
    ~H"""
    <div role="tabpanel" id="organization" aria-labelledby="tab-organization">
      <h2>{t("org.title")}</h2>
      <p class="org-hint">{t("org.privacy")}</p>
      <.form for={to_form(@org)} id="organization-form" action="/organization" csrf_token={@csrf} phx-change="org-draft" phx-submit="organization" autocomplete="off">
        <input type="hidden" name="version" value={@org["version"]} />
        <div class="fields">
          <label>{t("org.name")}<input name="name" value={@org["name"]} required maxlength="256" /></label>
          <label>{t("org.activity")}<input name="activity" value={@org["activity"]} maxlength="256" placeholder={t("org.example")} /></label>
        </div>
        <fieldset>
          <legend>{t("org.contacts")}</legend>
          <div class="fields">
            <label>{t("field.site")}<input type="url" name="site" value={@org["site"]} maxlength="256" placeholder="https://company.ru" /></label>
            <label>{t("org.domain")}<input name="domain" value={@org["domain"]} maxlength="253" placeholder="company.ru" /></label>
            <label>{t("org.phone")}<input type="tel" name="phone" value={@org["phone"]} maxlength="32" /></label>
            <label>{t("field.email")}<input type="email" name="email" value={@org["email"]} maxlength="256" /></label>
          </div>
        </fieldset>
        <fieldset>
          <legend>{t("org.region")}</legend>
          <div class="fields">
            <label>{t("field.country")}<input name="country" value={@org["country"]} maxlength="256" /></label>
            <label>{t("field.timezone")}<select name="timezone">
              <option value="">{t("org.no_timezone")}</option>
              <option :for={zone <- Organization.zones()} value={zone} selected={@org["timezone"] == zone}>{zone}</option>
            </select></label>
            <label>{t("org.language")}<select name="language">
              <option :for={{code, title} <- Organization.languages()} value={code} selected={@org["language"] == code}>{t(title)}</option>
            </select></label>
            <label>{t("org.currency")}<select name="currency">
              <option value="">{t("org.no_currency")}</option>
              <option :for={code <- Organization.currencies()} value={code} selected={@org["currency"] == code}>{code}</option>
            </select></label>
          </div>
          <p>{t("org.language_hint")}</p>
        </fieldset>
        <fieldset>
          <legend>{t("org.hours")}</legend>
          <div class="org-days">
            <label :for={{code, title} <- Organization.days()} class="check">
              <input type="checkbox" name="working_days[]" value={code} checked={code in @org["working_days"]} />{t(title)}
            </label>
          </div>
          <div class="fields">
            <label>{t("org.start")}<input type="time" name="work_start" value={@org["work_start"]} /></label>
            <label>{t("org.end")}<input type="time" name="work_end" value={@org["work_end"]} /></label>
          </div>
        </fieldset>
        <dl id="organization-access" class="fields">
          <div><dt>{t("role.owner")}</dt><dd>{@owner} <span>· <bdi dir="ltr">{@login}</bdi></span></dd></div>
          <div><dt>{t("org.admins")}</dt><dd>{t("org.owner_only")}</dd></div>
        </dl>
        <button type="submit">{t("action.save")}</button>
      </.form>
    </div>
    """
  end

  defp confirmation(%{pending: {k, id, name}} = assigns) do
    assigns = assign(assigns, k: k, id: id, name: name)

    ~H"""
    <dialog id="remove-dialog" phx-hook="Confirm" aria-labelledby="remove-title" phx-window-keydown="dismiss" phx-key="Escape">
      <h2 id="remove-title">{t("delete.title")}</h2><p>{t("delete.warning", %{"name" => @name})}</p>
      <.form for={to_form(%{})} action={"/#{@k}/#{@id}/delete"} csrf_token={@csrf} phx-submit="delete" class="row">
        <input type="hidden" name="confirm" value="yes" />
        <input type="hidden" name="original" value={@name} />
        <input type="hidden" name="catalog_version" value={@selected[@k]["catalog_version"]} />
        <button type="button" class="secondary" phx-click="dismiss" autofocus>{t("action.cancel")}</button><button class="danger">{t("action.delete")}</button>
      </.form>
    </dialog>
    """
  end

  defp panel(assigns) do
    id = to_string(assigns.row["id"])
    fields = Map.get(assigns.drafts, {assigns.k, id}, assigns.row || %{})

    assigns =
      assign(assigns,
        create: Map.get(assigns.drafts, {assigns.k, ""}, %{}),
        id: id,
        form: to_form(fields),
        details: fields["details"] || %{},
        list_title: t(elem(List.keyfind(@tabs, assigns.k, 0), 1)),
        rows: assigns.lists[assigns.k]
      )

    ~H"""
    <div role="tabpanel" id={@k} aria-labelledby={"tab-#{@k}"}>
      <h2>{if @row, do: t("catalog.edit"), else: @title}</h2>
      <.form for={@form} id={"form-#{@k}-#{@id}"} class="catalog-form" autocomplete="off" action={"/#{@k}" <> if(@row,do: "/#{@id}",else: "")} csrf_token={@csrf} phx-change="draft" phx-auto-recover="recover-catalog" phx-submit="save-catalog">
        <input type="hidden" name="kind" value={@k} /><input type="hidden" name="record" value={@id} />
        <input type="hidden" name="original" value={@row["name"]} />
        <input type="hidden" name="old_entity" value={@row["entity_id"]} />
        <input :if={@row} type="hidden" name="catalog_version" value={@row["catalog_version"]} />
        <input :if={@row} type="hidden" name="create_draft" value={Jason.encode!(@create)} />
        <div class="fields">
          <label>{if @k == "entities", do: t("catalog.short_name"), else: t("catalog.name")}<input name="name" value={@form[:name].value} required maxlength="256" /></label>
          <label :if={@k == "offices"}>{t("field.legal")}<select name="entity_id">
            <option value="">{t("catalog.unlinked")}</option>
            <option :for={r <- @lists["entities"]} value={r["id"]} selected={to_string(r["id"]) == to_string(@form[:entity_id].value)}>{r["name"]}</option>
          </select></label>
        </div>
        <.position_fields :if={@k == "positions"} data={@details} />
        <CatalogFields.details :if={@k != "positions"} kind={@k} id={@id} data={@details} lists={@lists} people={@people} />
        <div class="actions">
          <button type="submit">{if @row, do: t("action.save"), else: t("action.add")}</button>
          <a :if={@row} class="button secondary" href={"/manage?catalog=#{@k}"} phx-click="cancel" phx-value-kind={@k}>{t("action.cancel")}</a>
          <button :if={@row} type="button" class="remove" phx-click="ask-delete" phx-value-kind={@k} phx-value-id={@id}>{t("action.delete")}</button>
        </div>
        <noscript :if={@row}><details><summary>{t("delete.more")}</summary><p>{t("delete.confirm", %{"name" => @row["name"]})}</p><button name="confirm" value="yes" formnovalidate formaction={"/#{@k}/#{@id}/delete"}>{t("action.delete")}</button></details></noscript>
      </.form>
      <div class="list-title">{@list_title} <span>{length(@rows)}</span></div>
      <ul class="records" id={"list-#{@k}"}>
        <li :for={r <- @rows} id={"#{@k}-#{r["id"]}"}>
          <a href={"/manage?catalog=#{@k}&edit=#{r["id"]}"} class="record" aria-current={@row != nil && @row["id"] == r["id"] && "true"} phx-click="edit" phx-value-kind={@k} phx-value-id={r["id"]}>
            <strong>{r["name"]}</strong>
            <span :if={@k == "positions"}>{r["details"]["category"]}</span>
            <span :if={r["details"]["status"] == "archived"}>{t("field.archived")}</span>
            <span :if={@k == "offices"}>{if r["entity_id"], do: label(@lists["entities"],r["entity_id"]), else: t("catalog.unlinked")}</span>
            <b aria-hidden="true">›</b>
          </a>
        </li>
      </ul>
      <p :if={@rows == []} class="empty">{t("catalog.empty")}</p>
    </div>
    """
  end

  defp position_fields(assigns) do
    ~H"""
    <div class="fields position-fields">
      <label>{t("position.category")}<input name="details[category]" value={@data["category"]} maxlength="256" /></label>
      <label>{t("field.status")}<select name="details[status]">
        <option value="active" selected={@data["status"] != "archived"}>{t("field.active")}</option>
        <option value="archived" selected={@data["status"] == "archived"}>{t("field.archived")}</option>
      </select></label>
      <label>{t("position.duties")}<textarea name="details[responsibilities]" rows="5" maxlength="2048">{@data["responsibilities"]}</textarea></label>
      <label>{t("position.instructions")}<textarea name="details[instruction]" rows="5" maxlength="4096">{@data["instruction"]}</textarea></label>
    </div>
    <p>{t("position.limits")}</p>
    <fieldset>
      <legend>{t("position.proposals")}</legend>
      <p>{t("position.proposal_hint")}</p>
      <input type="hidden" name="details[proposals][]" value="" />
      <label :for={{key,label} <- Position.proposals()} class="check">
        <input type="checkbox" name="details[proposals][]" value={key} checked={key in (@data["proposals"] || [])} />{t(label)}
      </label>
    </fieldset>
    """
  end

  defp proposal_labels(row) do
    for {key, label} <- Position.proposals(), key in row["details"]["proposals"], do: t(label)
  end

  defp position_choice(assigns) do
    choice = assigns.fields["position_id"]
    # Keep an unavailable selection explicit on reconnect so a stale draft
    # cannot silently fall through to manual entry.
    unavailable =
      choice not in [nil, "", "keep"] and
        not Enum.any?(assigns.positions, &(to_string(&1["id"]) == choice))

    assigns = assign(assigns, :unavailable, unavailable)

    ~H"""
    <fieldset id="position-choice" phx-hook="Position">
      <legend>{t("assignment.title")}</legend>
      <label>{t("assignment.source")}
        <select name="position_id">
          <option :if={@staff["position_id"] == "keep"} value="keep" selected={@fields["position_id"] == "keep"}>{t("assignment.keep", %{"title" => @staff["job_title"]})}</option>
          <option value="" selected={@fields["position_id"] in [nil, ""]}>{t("assignment.manual")}</option>
          <option :if={@unavailable} value={@fields["position_id"]} selected>{t("assignment.unavailable")}</option>
          <option :for={row <- @positions} value={row["id"]} selected={@fields["position_id"] == to_string(row["id"])}>{row["name"]}</option>
        </select>
      </label>
      <p>{t("assignment.copy_hint")}</p>
      <p>{t("assignment.role_hint")}</p>
      <noscript :if={@positions != []}><p>{t("assignment.review_hint")}</p></noscript>
      <div aria-live="polite">
        <div :for={row <- @positions} class="position-review" data-id={row["id"]} id={"review-#{row["id"]}-#{row["catalog_version"]}"}>
          <strong>{t("assignment.proposals", %{"name" => row["name"]})}</strong>
          <p :if={row["details"]["proposals"] == []}>{t("assignment.none")}</p>
          <p :for={label <- proposal_labels(row)}>{label}</p>
          <label class="check">
            <input type="checkbox" name="position_ack[]" value={Position.review_token(row)} checked={Position.review_token(row) in (@fields["position_ack"] || [])} />
            {t("assignment.confirm", %{"name" => row["name"]})}
          </label>
        </div>
      </div>
    </fieldset>
    """
  end

  # A rejected native POST reuses the editor without serializing the draft
  # into a session, redirect, or LiveView join token.
  def retry_editor(data, params, csrf) do
    data
    |> Map.merge(%{
      __changed__: nil,
      csrf: csrf,
      generation: 0,
      profile_draft: profile_draft(params),
      retry: true
    })
    |> employee()
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  defp personnel_fields(assigns) do
    ~H"""
    <details class="catalog-details" id="personnel-details" open={@retry}>
      <summary>{t("personnel.title")} <span>{t("staff.private")}</span></summary>
      <p>{t("personnel.hint")}</p>
      <fieldset :for={{title,fields} <- Personnel.groups()}>
        <legend>{t(title)}</legend>
        <div class="fields">
          <label :for={{key,label} <- fields}>{t(label)}
            <input type="text" name={"details[#{key}]"} value={@data[key]} maxlength="256"
              autocomplete="off" placeholder={if Personnel.date_field?(key), do: t("hint.date")} />
          </label>
        </div>
      </fieldset>
    </details>
    """
  end

  defp structure_fields(assigns) do
    extras = assigns.data["extra_department_ids"]
    missing = extras -- Enum.map(assigns.lists["departments"], &to_string(&1["id"]))
    assigns = assign(assigns, extras: extras, missing: missing)

    ~H"""
    <details class="catalog-details" id="structure-details" phx-hook="Structure" open={@retry}>
      <summary>{t("group.structure")} <span>{t("staff.private")}</span></summary>
      <p>{t("structure.hint")}</p>
      <div class="fields">
        <.structure_select title={t("field.legal")} field="entity_id" rows={@lists["entities"]} data={@data} saved={@saved} />
        <.structure_select title={t("structure.primary")} field="primary_office_id" rows={@lists["offices"]} data={@data} saved={@saved} />
        <.structure_select title={t("structure.supervisor")} field="supervisor_id" rows={@supervisors} data={@data} saved={@saved} />
      </div>
      <fieldset>
        <legend>{t("structure.extra")}</legend>
        <p>{t("structure.limit")}</p>
        <input type="hidden" name="structure[extra_department_ids][]" value="" />
        <label :for={row <- @lists["departments"]} class="check">
          <input type="checkbox" name="structure[extra_department_ids][]" value={row["id"]} checked={to_string(row["id"]) in @extras} />{row["name"]}
        </label>
        <label :for={id <- @missing} class="check">
          <input type="checkbox" name="structure[extra_department_ids][]" value={id} checked />{t("structure.missing_department")}
        </label>
      </fieldset>
    </details>
    """
  end

  defp structure_select(assigns) do
    field = assigns.field
    value = assigns.data[field]

    options =
      for row <- assigns.rows,
          id = to_string(row["id"]),
          row["status"] != "archived" or id == assigns.saved[field] do
        suffix =
          cond do
            row["active"] == 0 -> " · " <> t("staff.blocked")
            row["status"] == "archived" -> " · " <> t("field.archived")
            field == "supervisor_id" and id == "1" -> " · " <> t("role.owner")
            true -> ""
          end

        {id, row["name"] <> suffix}
      end

    missing = value != "" and not List.keymember?(options, value, 0)
    assigns = assign(assigns, options: options, value: value, missing: missing)

    ~H"""
    <label>{@title}
      <select name={"structure[#{@field}]"}>
        <option value="" selected={@value == ""}>{t("catalog.unlinked")}</option>
        <option :if={@missing} value={@value} selected>{t("structure.missing")}</option>
        <option :for={{id, name} <- @options} value={id} selected={id == @value}>{name}</option>
      </select>
    </label>
    """
  end

  defp employee(assigns) do
    draft = assigns.profile_draft

    fields = Map.merge(assigns.staff, draft || %{})
    ids = draft["office_ids"] || Enum.map(assigns.memberships, &to_string/1)
    details = Map.merge(assigns.staff["details"] || %{}, draft["details"] || %{})
    structure = Map.merge(assigns.staff["structure"], draft["structure"] || %{})
    assigns = assign(assigns, fields: fields, ids: ids, details: details, structure: structure)

    assigns =
      assign(assigns,
        base:
          if(assigns.staff["id"], do: "/employees/#{assigns.staff["id"]}", else: "/employees"),
        form: to_form(assigns.staff)
      )

    ~H"""
    <div id="profile" data-employee={@staff["id"]}>
      <a href="/manage?catalog=staff">‹ {t("tab.staff")}</a><h1>{@staff["name"] || t("staff.new")}</h1>
      <section>
        <.form for={@form} class="stack" action={@base} id="staff-profile" csrf_token={@csrf} phx-change={if @staff["id"], do: "profile-draft"} phx-submit="profile">
          <input :if={@staff["id"]} type="hidden" name="staff_id" value={@staff["id"]} />
          <input :if={@staff["id"]} type="hidden" name="staff_version" value={@fields["staff_version"]} />
          <.position_choice staff={@staff} positions={@positions} fields={@fields} />
          <div class="fields">
            <label :for={{field,title} <- [{"name",t("staff.name")},{"login",t("account.login")},{"job_title",t("staff.manual")},{"email",t("staff.email")},{"work_phone",t("staff.work")},{"mobile",t("staff.mobile")}]}>{title}
              <input name={field} type={if field == "email", do: "email", else: "text"} value={@fields[field]} required={field in ["name","login"]} maxlength="256" />
            </label>
            <label>{t("staff.department")}<select name="department_id"><option value="">{t("staff.unassigned")}</option>
              <option :for={d <- @lists["departments"]} value={d["id"]} selected={to_string(@fields["department_id"]) == to_string(d["id"])}>{d["name"]}</option>
            </select></label>
            <label>{t("staff.role")}<select name="role"><option value="employee">{t("role.employee")}</option><option value="manager" selected={@fields["role"] == "manager"}>{t("role.manager")}</option></select></label>
            <label :if={!@staff["id"]}>{t("staff.password")}<input type="password" name="password" autocomplete="new-password" minlength="12" required /></label>
          </div>
          <.personnel_fields data={@details} retry={@retry} />
          <fieldset><legend>{t("staff.visibility")}</legend>
            <input type="hidden" name="visibility_present" value="1" />
            <label :for={{key,title} <- [{"work_visible",t("staff.work")},{"mobile_visible",t("staff.mobile")}]} class="check"><input type="checkbox" name={key} value="1" checked={@fields[key] in [1,"1"]} />{title}</label>
          </fieldset>
          <fieldset><legend>{t("tab.offices")}</legend><p :if={@lists["offices"] == []}>{t("staff.add_offices")}</p>
            <input type="hidden" name="offices_present" value="1" />
            <label :for={o <- @lists["offices"]} class="check"><input type="checkbox" name="office_ids[]" value={o["id"]} checked={to_string(o["id"]) in @ids} />{o["name"]}</label>
          </fieldset>
          <.structure_fields data={@structure} saved={@staff["structure"]} lists={@lists} supervisors={@supervisors} retry={@retry} />
          <button>{t("action.save")}</button>
        </.form>
      </section>
      <section :if={@staff["id"]}><h2>{t("staff.access", %{"status" => if(@staff["active"] == 1, do: t("staff.active"), else: t("staff.blocked"))})}</h2>
        <p>{if @staff["active"] == 1, do: t("staff.block_hint"), else: t("staff.enable_hint")}</p>
        <.form for={to_form(%{})} action={@base <> "/status"} csrf_token={@csrf} phx-submit="status">
          <input type="hidden" name="staff_version" value={@fields["staff_version"]} />
          <input type="hidden" name="active" value={if @staff["active"] == 1, do: 0, else: 1}/><button data-confirm={if @staff["active"] == 1, do: t("staff.block_hint")}>{if @staff["active"] == 1, do: t("staff.block"), else: t("staff.enable")}</button>
        </.form>
        <.form for={to_form(%{})} id={"reset-#{@generation}"} class="fields" action={@base <> "/password"} csrf_token={@csrf} phx-submit="password">
          <input type="hidden" name="staff_version" value={@fields["staff_version"]} />
          <label>{t("password.new")}<input type="password" name="password" autocomplete="new-password" minlength="12" required /></label><button>{t("staff.set_password")}</button>
        </.form>
      </section>
    </div>
    """
  end
end
