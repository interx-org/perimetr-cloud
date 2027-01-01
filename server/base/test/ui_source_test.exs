defmodule PerimetrBase.UISourceTest do
  use ExUnit.Case, async: true

  test "Russian UI copy comes only from the plain text catalog" do
    ru = File.read!("priv/i18n/ru.json")
    assert ru =~ ~s("nav.contacts": "Контакты")
    assert ru =~ ~s("language.auto":)
    assert ru =~ ~s("drive.history":)
    refute ru =~ ~r/[<>]/

    for name <-
          ~w(html drive_web drive_access drive_files clients_web management_live catalog_fields catalog position organization personnel router) do
      source = File.read!("lib/perimetr_base/#{name}.ex")
      refute source =~ ~r/\p{Cyrillic}/u, name

      for [_, key] <- Regex.scan(~r/\b(?:ht|t)\("([a-z_]+\.[a-z_]+)"/, source) do
        assert ru =~ ~s("#{key}":), "#{name} refers to missing key #{key}"
      end
    end
  end

  test "the language picker is a dedicated CSRF form and persists no draft fields" do
    html = File.read!("lib/perimetr_base/html.ex")
    assert html =~ ~s(action="/language")
    assert html =~ ~s(name="locale")
    assert html =~ ~s(name="return_to")
    assert html =~ ~s(name="_csrf_token")
    js = File.read!("priv/save.js")
    refute js =~ ~r/localStorage|sessionStorage|innerHTML|\.submit\(/
    assert js =~ "window.confirm"
    assert js =~ "event.preventDefault()"
    assert js =~ "text.textContent = message"
  end

  test "LiveView only takes its language from the server session" do
    router = File.read!("lib/perimetr_base/router.ex")
    live = File.read!("lib/perimetr_base/management_live.ex")
    assert router =~ ~s|"locale" => Locale.current()|
    assert live =~ ~s|Locale.mount(session["locale"])|
    refute live =~ ~s|recovery["locale"]|
    refute File.read!("priv/save.js") =~ "values.locale"
  end
end
