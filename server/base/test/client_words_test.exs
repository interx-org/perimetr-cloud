Code.require_file("support/words.exs", __DIR__)

defmodule PerimetrBase.ClientWordsTest do
  @moduledoc "No line that people of clients may read speaks of what only employees have."
  use ExUnit.Case, async: true
  alias PerimetrBase.{I18n, Locale, Words}
  alias PerimetrCloud.Office.Page

  # Where the lines for them come from. What is found there is checked as they would read it.
  @sources ~w(lib/perimetr_cloud/external/site.ex lib/perimetr_cloud/external/pages.ex
              lib/perimetr_base/drive_files.ex lib/perimetr_cloud/office/room.ex
              lib/perimetr_cloud/office/rooms.ex lib/perimetr_cloud/office/gateway.ex)
  # Only for somebody who has a history.
  @employees ~w(file.history)
  # Lines whose key is put together while the program runs.
  @begins ~w(guest. editor. docs.old_)

  defp all do
    ru = "priv/i18n/ru.json" |> File.read!() |> Jason.decode!() |> Map.keys()
    made = Enum.filter(ru, &String.starts_with?(&1, @begins))

    found =
      for path <- @sources,
          [_, key] <- Regex.scan(~r/"([a-z]+\.[a-z_]+)"/, File.read!(path)),
          I18n.known?(key),
          do: key

    Enum.uniq(made ++ found) -- @employees
  end

  test "every line has words that they understand, in every language" do
    assert Enum.sort(Words.languages()) ==
             Enum.sort(for {code, _} <- Locale.languages(), do: code)

    assert length(all()) > 100

    wrong =
      for lang <- Words.languages(), key <- all() do
        text = Locale.with_locale({lang, lang}, fn -> key |> I18n.key(true) |> I18n.t() end)
        if Words.inside(text, lang) != [], do: {lang, key, text}
      end

    assert Enum.reject(wrong, &is_nil/1) == []
  end

  test "the page of the editor has them only for people outside" do
    config = fn lang -> %{editorConfig: %{lang: lang}} end

    words = fn lang, outside ->
      config.(lang) |> Page.render("0a", "/", outside) |> elem(0) |> words()
    end

    for lang <- Words.languages(),
        do: assert(Words.inside(inspect(words.(lang, true), limit: :infinity), lang) == [])

    assert words.("ru", true)["saved"] == "Сохранено"
    assert words.("ru", false)["saved"] == "Сохранено на Диске"
  end

  defp words(html) do
    [_, json] = Regex.run(~r/const words=(\{.*?\}\});?\n?/s, html)
    Jason.decode!(json)
  end

  test "an employee keeps the words that lead to the Drive" do
    for key <- ~w(editor.saved editor.conflict docs.old_unknown file.picture_hint) do
      assert I18n.key(key, false) == key
      assert I18n.key(key, true) == key <> "_client"
    end

    assert I18n.key("guest.home", true) == "guest.home"
  end
end
