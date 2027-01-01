defmodule PerimetrDrive.Input do
  @moduledoc false

  def identifier?(id) do
    is_binary(id) and byte_size(id) in 1..128 and Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, id)
  end

  def node_id?(id) do
    is_binary(id) and byte_size(id) == 32 and Regex.match?(~r/\A[0-9a-f]+\z/, id)
  end

  def link?(%{type: type, id: id} = link) when map_size(link) == 2,
    do: identifier?(type) and identifier?(id)

  def link?(_), do: false

  def name(raw) do
    if text?(raw) do
      name = String.normalize(raw, :nfc)
      portable = String.normalize(name, :nfkc)

      if byte_size(name) <= 255 and safe?(name) and safe?(portable) do
        {:ok, name}
      else
        {:error, :invalid_name}
      end
    else
      {:error, :invalid_name}
    end
  end

  @doc "The name of a person as a part of a file name."
  def person(name) do
    name
    |> String.normalize(:nfkc)
    |> String.replace(~r/[^\p{L}\p{M}\p{N}'’.-]+/u, " ")
    |> String.trim()
    |> clip(100)
    |> String.trim()
  end

  @doc "As many whole characters as fit into `room` bytes."
  def clip("", _), do: ""
  def clip(text, room) when byte_size(text) <= room, do: text
  def clip(text, room), do: text |> String.slice(0..-2//1) |> clip(room)

  defp safe?(name) do
    name == String.trim(name) and not String.ends_with?(name, ".") and
      not Regex.match?(~r/[<>:"\/\\|?*\p{Cc}\p{Cf}\p{Co}\p{Cn}\p{Zl}\p{Zp}]/u, name) and
      not Regex.match?(
        ~r/\A(?:con|conin\$|conout\$|clock\$|prn|aux|nul|com[0-9]|lpt[0-9]) *(?:\.|\z)/iu,
        name
      )
  end

  defp text?(s),
    do:
      is_binary(s) and byte_size(s) in 1..255 and String.valid?(s) and
        not String.contains?(s, <<0>>)

  def query?(s), do: text?(s) and String.trim(s) != ""
  def key(s), do: s |> String.normalize(:nfc) |> String.downcase() |> String.normalize(:nfc)

  @doc "A key for the order in which people expect names: 2 before 10, and ё beside е."
  def order(name) do
    parts = Regex.split(~r/[0-9]+/, String.replace(key(name), "ё", "е"), include_captures: true)

    for part <- parts,
        do: if(part =~ ~r/\A[0-9]+\z/, do: {0, String.to_integer(part)}, else: {1, part})
  end

  def bytes(b) when is_binary(b) and byte_size(b) <= 1_048_576, do: :ok
  def bytes(b) when is_binary(b), do: {:error, :too_large}
  def bytes(_), do: {:error, :invalid_input}

  def content_key(b) when is_binary(b) and byte_size(b) <= 4096 do
    if String.valid?(b) and not String.contains?(b, <<0>>), do: key(b), else: ""
  end

  def content_key(_), do: ""
end
