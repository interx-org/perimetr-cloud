defmodule PerimetrBase.I18n do
  @moduledoc false
  alias PerimetrBase.Locale

  @directory Path.expand("../../priv/i18n", __DIR__)
  @placeholder ~r/%\{([a-z_]+)\}/

  # A build without all advertised languages must fail.
  @catalogs (for {code, _} <- Locale.languages(), into: %{} do
               path = Path.join(@directory, code <> ".json")
               @external_resource path
               messages = Jason.decode!(File.read!(path))

               {code, messages}
             end)

  @ru Map.fetch!(@catalogs, "ru")
  placeholders = fn text -> Regex.scan(@placeholder, text) |> Enum.sort() end

  for {code, messages} <- @catalogs do
    if map_size(messages) != map_size(@ru), do: raise("Wrong catalog size for #{code}")

    for {key, source} <- @ru do
      text = Map.fetch!(messages, key)

      unless is_binary(text) and String.trim(text) != "" and
               not String.contains?(text, ["<", ">"]) and
               placeholders.(source) == placeholders.(text) do
        raise "Invalid translation for #{code}: #{key}"
      end
    end
  end

  # Plain text only. Escape once at the HTML boundary (HEEx or HTML.h).
  def t(key, values \\ %{}) do
    messages = Map.fetch!(@catalogs, Locale.current())
    text = Map.fetch!(messages, key)

    if map_size(values) == 0 do
      text
    else
      Regex.replace(@placeholder, text, fn _, name -> to_string(Map.fetch!(values, name)) end)
    end
  end

  def known?(key), do: Map.has_key?(@ru, key)

  @doc """
  The key of what somebody from `outside` reads instead. They have no Drive, no history and
  no way to make room on the server, so some lines have other words for them.
  """
  def key(key, outside) do
    own = key <> "_client"
    if outside and known?(own), do: own, else: key
  end
end
