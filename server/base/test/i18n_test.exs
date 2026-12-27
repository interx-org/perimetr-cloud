defmodule PerimetrBase.I18nTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.{HTML, I18n, Locale}

  defp render(view, data) do
    HTML.render(view, data, nil, "Сотрудники", "form-token", "nonce", "saved", "/")
  end

  test "local catalogs supply the page, notices, validation and accessible labels" do
    for {code, _} <- Locale.languages() do
      messages = File.read!("priv/i18n/#{code}.json") |> Jason.decode!()

      Locale.with_locale({code, "auto"}, fn ->
        html = render(:entry, "active")
        dir = if code == "ar", do: "rtl", else: "ltr"
        assert html =~ ~s(<html lang="#{code}" dir="#{dir}">)
        assert html =~ "<title>#{HTML.ht("brand.title")}</title>"
        assert html =~ "<h1>#{HTML.ht("login.title")}</h1>"
        assert html =~ ~s(aria-label="#{HTML.ht("notice.close")}")
        assert html =~ HTML.ht("notice.saved")
        assert render(:entry, "recover") =~ HTML.ht("recovery.hint")
        assert render(:password, nil) =~ HTML.ht("password.current")
        assert render(:error, {403, "error.forbidden"}) =~ HTML.ht("error.forbidden")
        assert HTML.message("organization.phone") == messages["validation.org_phone"]

        assert HTML.message("catalog.inn") ==
                 String.replace(messages["validation.field"], "%{field}", messages["field.inn"])

        for {key, message} <- messages do
          assert I18n.t(key) == message
        end
      end)
    end
  end

  test "the native selector posts only its CSRF, preference and safe destination" do
    html = render(:entry, "active")

    [_, form] =
      Regex.run(~r/<header>.*?(<form id="language-form".*?<\/form>).*?<\/header>/s, html)

    assert form =~ ~s(method="post" action="/language")
    assert form =~ ~s(name="_csrf_token" value="form-token")
    assert form =~ ~s(value="auto" selected)
    assert form =~ ~s(<button type="submit">)

    assert Regex.scan(~r/name="([^"]+)"/, form, capture: :all_but_first) ==
             [["_csrf_token"], ["return_to"], ["locale"]]

    for {code, native} <- Locale.languages() do
      assert form =~ ~s(value="#{code}" lang="#{code}")
      assert form =~ ">#{native}</option>"
    end

    refute form =~ ~s(value="kk")
    assert html =~ ~s(action="/login")
    assert html =~ ~s(name="password")
  end

  test "literal data and replacement syntax survive exactly one escaping pass" do
    Locale.with_locale({"ar", "ar"}, fn ->
      value = "Контакты %{name} <x>&"
      escaped = "Контакты %{name} &lt;x&gt;&amp;"

      person = %{
        name: value,
        job: "Сотрудники",
        department: "",
        offices: "",
        email: "test@example.invalid",
        work: "",
        mobile: ""
      }

      html = render(:directory, %{people: [person], query: value})

      assert html =~ "<h2>#{escaped}</h2>"
      assert html =~ ~s(value="#{escaped}")
      assert html =~ "<p>Сотрудники</p>"
      assert html =~ ~s(href="mailto:test@example.invalid")
      assert HTML.ht("delete.confirm", %{"name" => value}) =~ escaped
      refute html =~ "<x>"
      refute html =~ "&amp;lt;x"
      assert HTML.message(value) == ""

      rows = [%{"event" => "employee.update"}, %{"event" => value}]
      audit = render(:audit, rows)
      assert audit =~ HTML.ht("event.employee.update")
      assert audit =~ "<code>employee.update</code>"
      assert audit =~ "<code>#{escaped}</code>"
    end)
  end
end
