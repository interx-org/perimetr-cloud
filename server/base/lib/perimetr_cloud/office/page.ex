defmodule PerimetrCloud.Office.Page do
  @moduledoc """
  The page around the editor. The desktop clients call `perimetrClose` and
  `perimetrStay` in it and read `data-close`; see `page.html`.
  """
  alias PerimetrBase.{I18n, Locale}

  @file_path Path.join(__DIR__, "page.html")
  @external_resource @file_path
  @page File.read!(@file_path)

  # A long edit goes to the engine a little before the autosave of 30 s.
  @handover 24_000

  # What a room can say about a document that is not simply open.
  @notices ~w(limit reopen reopen_copy copy_end copies_end stopped full copies await_peer
              denied pending conflict copy handoff retry)

  @doc """
  The page and its content security policy, in the language of the grant. `back` is where the
  document was opened, `outside` whether that was the site for people of clients, and `name`
  what the page calls itself, see `Gateway`.
  """
  def render(config, name, back, outside \\ false) do
    lang = config.editorConfig.lang
    Locale.with_locale({lang, lang}, fn -> page(config, name, back, outside) end)
  end

  @doc "The notices that have a text."
  def notices, do: @notices

  defp page(config, name, back, outside) do
    nonce = Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)

    arrow = if Locale.direction() == "rtl", do: "→", else: "←"
    home = I18n.t(if(outside, do: "guest.files", else: "nav.drive"))

    values = %{
      "nonce" => nonce,
      "page" => name,
      "back" => back,
      "handover" => to_string(@handover),
      "config" => json(config),
      "words" => json(words(outside)),
      "lang" => Locale.current(),
      "dir" => Locale.direction(),
      "title" => I18n.t("brand.title"),
      "home" => arrow <> " " <> home,
      "opening" => I18n.t("editor.opening"),
      "reload" => I18n.t("editor.reload"),
      "closing" => I18n.t("editor.closing")
    }

    # In one pass: nothing inside a value is replaced.
    page = Regex.replace(~r/@@([a-z]+)@@/, @page, fn _, name -> Map.fetch!(values, name) end)

    policy =
      "default-src 'none'; connect-src 'self'; script-src 'self' 'nonce-#{nonce}'; " <>
        "style-src 'nonce-#{nonce}'; frame-src 'self'; img-src 'self' data:; " <>
        "frame-ancestors 'none'; base-uri 'none'"

    {page, policy}
  end

  defp json(data), do: data |> Jason.encode!() |> String.replace("<", "\\u003c")

  defp words(outside) do
    said =
      for word <- ~w(again editing error failed filling leave open opening picture saved slow),
          do: {word, "editor." <> word}

    all = said ++ [{"saving", "file.saving"}, {"ended", "docs.client_full"}]

    say = fn key -> key |> I18n.key(outside) |> I18n.t() end
    warnings = for code <- @notices, into: %{}, do: {code, say.("editor." <> code)}
    all |> Map.new(fn {word, key} -> {word, say.(key)} end) |> Map.put("warnings", warnings)
  end
end
