defmodule PerimetrBase.DriveWire do
  @moduledoc false
  @bad {:error, :invalid_input}

  def path("/dav/" <> raw) when byte_size(raw) <= 8192 do
    cond do
      raw == "" ->
        {:ok, []}

      String.contains?(raw, ["?", "#", "//"]) or Regex.match?(~r/%(?![a-fA-F0-9]{2})/, raw) ->
        @bad

      true ->
        parts = String.split(String.trim_trailing(raw, "/"), "/")

        if length(parts) <= 64 do
          Enum.reduce_while(parts, {:ok, []}, fn part, {:ok, acc} ->
            case PerimetrDrive.Input.name(URI.decode(part)) do
              {:ok, name} -> {:cont, {:ok, acc ++ [name]}}
              _ -> {:halt, @bad}
            end
          end)
        else
          @bad
        end
    end
  end

  def path(_), do: @bad

  def href(parts, folder) do
    body = Enum.map_join(parts, "/", fn p -> URI.encode(p, &URI.char_unreserved?/1) end)
    "/dav/" <> body <> if(folder and parts != [], do: "/", else: "")
  end

  def if_token(value) do
    case Regex.run(~r/\A\(\s*<(opaquelocktoken:[0-9a-f]{48})>\s*\)\z/, value) do
      [_, token] -> {:ok, token}
      _ -> @bad
    end
  end

  # Accept a single positive list per resource. Reject alternatives or unknown
  # conditions as a unit so an ignored clause cannot weaken a write guard.
  def conditions(value, source, destination, local) do
    tagged = ~r/\A<([^<>]+)>\s*(\([^()]*\))(?:\s*<([^<>]+)>\s*(\([^()]*\)))?\z/

    case Regex.run(tagged, String.trim(value)) do
      [_, url, list] ->
        resource(local.(url), source, destination, list)

      [_, first, l1, second, l2] ->
        a = local.(first)
        b = local.(second)

        with true <- a != b,
             {:ok, x} <- resource(a, source, destination, l1),
             {:ok, y} <- resource(b, source, destination, l2) do
          {:ok, Map.merge(x, y)}
        else
          _ -> @bad
        end

      nil ->
        resource(source, source, destination, String.trim(value))
    end
  end

  defp resource(path, source, dest, list) when path in [source, dest] do
    token = if path == source, do: :token, else: :destination_token
    tag = if path == source, do: :match, else: :destination_match

    case Regex.run(
           ~r/\A\(\s*(?:<(opaquelocktoken:[0-9a-f]{48})>\s*)?\[("[0-9a-f]{32}-[0-9]{1,10}")\]\s*\)\z/,
           list
         ) do
      [_, "", etag] -> {:ok, %{tag => etag}}
      [_, t, etag] -> {:ok, %{token => t, tag => etag}}
      _ -> with {:ok, t} <- if_token(list), do: {:ok, %{token => t}}
    end
  end

  defp resource(_, _, _, _), do: @bad

  # Restricted DAV envelope recognizer. No DTD, entity resolution, namespace
  # atom creation, or external references. Owner text is never echoed.
  def xml("", :propfind), do: :ok

  def xml(body, kind) when byte_size(body) <= 16384 do
    with true <- String.valid?(body),
         false <- String.contains?(body, ["<!", "&", <<0>>]),
         data = Regex.replace(~r/\A\s*<\?xml\s+[^?]*\?>/, body, "") |> String.trim(),
         {:ok, paths} <- tags(data, [], []),
         true <- supported?(paths, kind) do
      :ok
    else
      _ -> @bad
    end
  end

  def xml(_, _), do: @bad

  defp supported?([["propfind"] | _], :propfind), do: true

  defp supported?([["lockinfo"] | _] = paths, :lock) do
    ["exclusive", "lockscope", "lockinfo"] in paths and
      ["write", "locktype", "lockinfo"] in paths and
      not Enum.any?(paths, &("shared" in &1))
  end

  defp supported?(_, _), do: false

  defp tags("", [], paths), do: {:ok, Enum.reverse(paths)}
  defp tags(_, [], [_ | _]), do: @bad

  defp tags(data, stack, paths) when length(stack) < 12 do
    case Regex.run(~r/\A<(\/?)([A-Za-z_][A-Za-z0-9_.:-]*)([^<>]*?)\s*(\/?)>/, data) do
      [tag, slash, key, attrs, close] ->
        tail = binary_part(data, byte_size(tag), byte_size(data) - byte_size(tag))
        tail = Regex.replace(~r/\A[^<]*/, tail, "")

        cond do
          slash == "/" and close == "" and attrs == "" and stack != [] and hd(stack) == key ->
            tags(tail, tl(stack), paths)

          slash == "" and (attrs == "" or Regex.match?(~r/\A\s/, attrs)) ->
            path = Enum.map([key | stack], fn k -> List.last(String.split(k, ":")) end)
            tags(tail, if(close == "/", do: stack, else: [key | stack]), [path | paths])

          true ->
            @bad
        end

      _ ->
        @bad
    end
  end

  defp tags(_, _, _), do: @bad

  def escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end
end
