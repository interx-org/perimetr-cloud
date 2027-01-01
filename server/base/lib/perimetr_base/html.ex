defmodule PerimetrBase.HTML do
  @moduledoc false
  @stylesheet Path.expand("../../priv/base.css", __DIR__)
  @external_resource @stylesheet
  @css File.read!(@stylesheet)
  @script Path.expand("../../priv/save.js", __DIR__)
  @external_resource @script
  @js File.read!(@script)
  @upload_path Path.expand("../../priv/upload.js", __DIR__)
  @external_resource @upload_path
  @upload File.read!(@upload_path)
  @client (for app <- [:phoenix, :phoenix_live_view], into: "" do
             File.read!(Application.app_dir(app, "priv/static/#{app}.min.js")) <> "\n;\n"
           end)
  # AGPL-3.0, section 13: everybody who uses the server is offered its source code.
  @source "https://github.com/interx-org/perimetr-cloud"
  alias PerimetrBase.{I18n, Locale}
  import PerimetrBase.I18n, only: [t: 1, t: 2]

  def message("catalog.vat_rate"), do: t("validation.vat_rate")
  def message("catalog.parent_id"), do: t("validation.parent")

  def message("catalog." <> field) do
    t("validation.field", %{"field" => t(PerimetrBase.Catalog.label(field))})
  end

  def message("organization." <> field) do
    case field do
      "version" -> t("validation.org_version")
      "name" -> t("validation.org_name")
      "site" -> t("validation.org_site")
      "domain" -> t("validation.org_domain")
      "phone" -> t("validation.org_phone")
      "email" -> t("validation.org_email")
      key when key in ["work_start", "work_end"] -> t("validation.org_hours")
      _ -> t("validation.org_fields")
    end
  end

  @success ~w(saved ready deleted folder_given right_gone)

  def message(key) when is_binary(key) do
    if I18n.known?("notice." <> key), do: t("notice." <> key), else: ""
  end

  def message(_), do: ""

  defp event(code) do
    key = "event." <> code
    label = if I18n.known?(key), do: ht(key) <> " ", else: ""
    label <> "<code>#{h(code)}</code>"
  end

  def ht(key, values \\ %{}), do: h(t(key, values))

  def render(view, data, user, org, csrf, nonce, notice, return_to) do
    token = if view == :live, do: Plug.CSRFProtection.get_csrf_token(), else: ""

    # A notice with a value in it comes as the kind and the text.
    {kind, message} =
      case notice do
        {_, _} -> notice
        name when name in @success -> {"success", message(name)}
        name -> {"error", message(name)}
      end

    """
    <!doctype html>
    <html lang="#{Locale.current()}" dir="#{Locale.direction()}"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <meta name="csrf-token" content="#{h(token)}"><title>#{ht("brand.title")}</title><style nonce="#{h(nonce)}">#{@css}</style></head>
    <body><header><div class="bar"><a class="brand" href="/"><b aria-hidden="true">#{ht("brand.icon")}</b>#{ht("brand.name")} <span>#{ht("brand.cloud")}</span></a>
    #{nav(user, csrf)}#{language(csrf, return_to, view)}</div></header><main class="#{if user, do: "wide", else: "entry"}">
    #{content(view, data, org, csrf)}</main>
    <footer><a href="#{@source}" target="_blank" rel="noopener noreferrer">#{ht("footer.source")}</a> · AGPL-3.0</footer>
    <aside class="notice" data-kind="#{kind}" #{attr("hidden", message == "")}>
    <span role="status" aria-atomic="true">#{h(message)}</span>
    <button type="button" aria-label="#{ht("notice.close")}" hidden>×</button></aside>
    <script nonce="#{h(nonce)}">#{if view == :live, do: @client}#{@js}#{if user["role"] == "employee", do: @upload}</script></body></html>
    """
  end

  defp language(csrf, return_to, view) do
    options =
      Enum.map_join(Locale.languages(), fn {code, name} ->
        ~s(<option value="#{code}" lang="#{code}" dir="auto" #{attr("selected", Locale.choice() == code)}>#{h(name)}</option>)
      end)

    """
    <form id="language-form" method="post" action="/language" autocomplete="off"
      data-confirm="#{ht("language.warning")}" data-device="#{ht("language.device_warning")}" data-retry="#{view == :editor}">
      <input type="hidden" name="_csrf_token" value="#{h(csrf)}">
      <input type="hidden" name="return_to" value="#{h(return_to)}">
      <label for="viewer-locale">#{ht("language.label")}</label>
      <select id="viewer-locale" name="locale">
        <option value="auto" #{attr("selected", Locale.choice() == "auto")}>#{ht("language.auto")}#{if Locale.choice() == "auto", do: " · " <> h(native_name())}</option>
        #{options}
      </select>
      <button type="submit">#{ht("language.apply")}</button>
      <noscript>#{ht("language.no_script")}</noscript>
    </form>
    """
  end

  defp native_name, do: elem(List.keyfind(Locale.languages(), Locale.current(), 0), 1)

  defp nav(nil, _), do: ""

  # People of clients have only their files.
  defp nav(%{"role" => "client", "name" => name}, csrf) do
    """
    <nav><a href="/">#{ht("guest.files")}</a><span class="who"><bdi>#{h(name)}</bdi></span>
    #{form("/logout", csrf, "", ht("nav.logout"), "plain")}</nav>
    """
  end

  defp nav(user, csrf) do
    # Without a way in from outside nobody of a client could sign in.
    clients =
      if PerimetrBase.Gate.drive?() and PerimetrCloud.External.editor(),
        do: ~s(<a href="/clients">#{ht("clients.title")}</a>)

    admin =
      if user["role"] == "owner",
        do:
          ~s(<a href="/manage">#{ht("nav.manage")}</a>#{clients}<a href="/audit">#{ht("nav.audit")}</a>),
        else: ""

    computers =
      if PerimetrBase.Gate.drive?() and user["role"] in ["owner", "employee"],
        do: ~s(<a href="/computers">#{ht("nav.computers")}</a>)

    """
    <nav><a href="/">#{ht("nav.contacts")}</a>#{if PerimetrBase.Gate.drive?() and user["role"] == "employee", do: ~s(<a href="/drive">#{ht("nav.drive")}</a>)}#{admin}#{computers}<a href="/password">#{ht("nav.password")}</a>
    <span>#{ht("role." <> user["role"])}</span>#{form("/logout", csrf, "", ht("nav.logout"), "plain")}</nav>
    """
  end

  defp content(:error, {status, key}, _, _) do
    ~s(<section><h1>#{status}</h1><p>#{ht(key)}</p><a href="/">#{ht("error.home")}</a></section>)
  end

  defp content(:drive, content, _, _), do: content

  defp content(:entry, phase, _, csrf) do
    code =
      input(
        "code",
        ht("setup.code"),
        "",
        ~s(type="password" autocomplete="off" required minlength="64" maxlength="64")
      )

    login =
      input(
        "login",
        ht("account.login"),
        "",
        ~S(autocomplete="username" required pattern="[a-zA-Z0-9._\-]{3,64}")
      )

    {title, info, fields, action, caption} =
      case phase do
        "setup" ->
          {ht("setup.title"),
           if(PerimetrBase.Gate.drive?(),
             do: ht("setup.drive"),
             else: ht("setup.directory")
           ),
           code <>
             required("organization", ht("tab.organization")) <>
             required("name", ht("setup.owner")) <>
             login <> login_hint() <> password(), "/setup", ht("setup.create")}

        "recover" ->
          {ht("recovery.title"), ht("recovery.hint"), code <> password(), "/recover",
           ht("recovery.restore")}

        "active" ->
          {ht("login.title"), ht("login.hint"),
           login <> password("password", t("nav.password"), "current-password"), "/login",
           ht("login.submit")}
      end

    """
    <section><small>#{ht("brand.entry")}</small><h1>#{title}</h1><p>#{info}</p>
    #{form(action, csrf, fields, caption, "stack")}</section>
    """
  end

  defp content(:directory, data, org, _) do
    cards = Enum.map_join(data.people, &card/1)

    """
    <small>#{h(org)}</small><h1>#{ht("nav.contacts")} <span>#{length(data.people)}</span></h1>
    <form class="row search" action="/" method="get">
    <input aria-label="#{ht("search.label")}" name="q" type="search" maxlength="256"
      placeholder="#{ht("search.placeholder")}" value="#{h(data.query)}">
    <button>#{ht("search.submit")}</button><a href="/">#{ht("search.reset")}</a></form>
    <div class="grid">#{if cards == "", do: "<p>#{ht("search.empty")}</p>", else: cards}</div>
    """
  end

  defp content(:clients, page, _, csrf), do: PerimetrBase.ClientsWeb.content(page, csrf)

  defp content(:password, _, _, csrf) do
    fields = password("current_password", t("password.current"), "current-password") <> password()

    """
    <section class="narrow"><h1>#{ht("password.title")}</h1><p>#{ht("password.hint")}</p>
    #{form("/password", csrf, fields, ht("password.submit"), "stack")}</section>
    """
  end

  defp content(:computers, rows, _, csrf) do
    list =
      Enum.map_join(rows, fn row ->
        """
        <div class="contact"><strong>#{h(row["name"])}</strong><span>#{h(row["person"])}</span>
        <span>#{ht("computers.used", %{"time" => time(row["used"])})}</span>
        <span>#{ht("computers.created", %{"time" => time(row["created"])})}</span>
        #{form("/computers/#{row["id"]}", csrf, "", ht("computers.revoke"), "row")}</div>
        """
      end)

    """
    <h1>#{ht("computers.title")}</h1>
    <section><p>#{ht("computers.hint")}</p>
    #{if rows == [], do: "<p>#{ht("computers.empty")}</p>", else: list}</section>
    """
  end

  defp content(view, content, _, _) when view in [:live, :editor, :retry], do: content

  defp content(:audit, rows, _, _) do
    events =
      Enum.map_join(rows, fn row ->
        """
        <tr><td>#{h(row["utc"])}</td><td>#{h(row["actor"] || t("audit.system"))}</td>
        <td>#{event(row["event"])}</td><td>#{h(row["target"] || "—")}</td></tr>
        """
      end)

    """
    <h1>#{ht("nav.audit")}</h1><p>#{ht("audit.latest")}</p>
    <section class="scroll"><table><thead><tr><th>#{ht("audit.time")}</th><th>#{ht("audit.actor")}</th>
    <th>#{ht("audit.event")}</th><th>#{ht("audit.target")}</th></tr></thead><tbody>#{events}</tbody></table></section>
    """
  end

  def time(seconds),
    do: seconds |> DateTime.from_unix!() |> Calendar.strftime("%Y-%m-%d %H:%M UTC")

  defp card(person) do
    detail =
      [person.job, person.department, person.offices]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" · ")

    """
    <article><div class="row"><b class="avatar">#{h(String.first(person.name))}</b>
    <h2>#{h(person.name)}</h2></div><p>#{h(detail)}</p>
    #{contact(ht("contact.email"), "mailto", person.email)}
    #{contact(ht("contact.work"), "tel", person.work)}
    #{contact(ht("contact.mobile"), "tel", person.mobile)}</article>
    """
  end

  defp contact(_, _, value) when value in ["", nil], do: ""

  defp contact(label, protocol, value) do
    target =
      if protocol == "tel",
        do: String.replace(value, ~r/[^0-9+]/, ""),
        else: URI.encode(value, &(&1 == ?@ or URI.char_unreserved?(&1)))

    ~s(<div class="contact"><span>#{label}</span><a href="#{protocol}:#{h(target)}">#{h(value)}</a></div>)
  end

  def h(value), do: value |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
  defp attr(text, true), do: text
  defp attr(_, _), do: ""
  defp login_hint, do: "<span>#{ht("login.format")}</span>"

  def form(path, csrf, fields, label, class) do
    """
    <form method="post" action="#{path}" class="#{class}">
    <input type="hidden" name="_csrf_token" value="#{h(csrf)}">
    #{fields}<button>#{label}</button></form>
    """
  end

  defp required(key, label, value \\ ""), do: input(key, label, value, "required")

  def input(key, label, value, opts) do
    ~s(<label>#{label}<input name="#{key}" value="#{h(value)}" #{opts}></label>)
  end

  # How long a password must be matters only to whoever makes one.
  def password(key \\ "password", label \\ t("password.new"), autocomplete \\ "new-password") do
    input(
      key,
      if(autocomplete == "new-password",
        do: ht("password.minimum", %{"label" => label}),
        else: h(label)
      ),
      "",
      ~s(type="password" required minlength="12" autocomplete="#{autocomplete}")
    )
  end
end
