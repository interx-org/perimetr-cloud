defmodule PerimetrDrive.Words do
  @moduledoc """
  The words of a text and of a question, in the form in which they are compared.

  PostgreSQL takes a designation like INV-2026/0042 for one word, sometimes for a
  path or a negative number. So it never sees signs, only words between spaces, and
  no capital letters: a database with the locale C knows only the Latin ones.

  A word is stored as it is and as its stems. A question asks for words that begin
  with it or have the same stem.
  """

  @word ~r/[\p{L}\p{M}\p{N}]+/u
  @other ~r/[^\p{L}\p{M}\p{N}]+/u
  @long ~r/[^ ]{101,}/u
  # Soft hyphens and marks without a width stand inside of words.
  @invisible ["\u00AD", "\u200B", "\u200C", "\u200D", "\u2060", "\uFEFF"]
  @latin ~r/(?<![^ ])[a-zşğıöüçâîû]{3,}(?![^ ])/u
  @mixed ~r/(?<![^ ])(?:\p{L}+\p{N}|\p{N}+\p{L})[\p{L}\p{N}]*/u
  @pieces ~r/\p{L}+|\p{N}+/u
  # The Turkish letters as they are typed on a keyboard without them.
  @from "şğıöüçâîû"
  @to "sgiouc" <> "aiu"
  @fold Map.new(Enum.zip(String.graphemes(@from), String.graphemes(@to)))
  @letters String.graphemes(@from)
  @alike @fold
         |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
         |> Map.put("е", ["ё"])
         |> Map.update!("i", &["İ" | &1])

  @groups 12
  # In characters: around the first match, and of the whole extract.
  @before 60
  @length 260

  @doc "The letters that `plain` folds, and what they become. For names in SQL."
  def folding, do: {"ё" <> @from <> "\u0307", "е" <> @to}

  @doc """
  What is stored of a part of a text: `plain`, all words in their order with a space
  between them; `latin`, those for the Turkish dictionary; and `pieces`, the letters
  and the numbers of words like АБ123.
  """
  def index(text) do
    words = @long |> Regex.replace(text |> lower() |> separate(), "") |> String.trim()
    plain = fold(words)

    %{
      plain: plain,
      latin: @latin |> Regex.scan(words) |> List.flatten() |> Enum.uniq(),
      pieces:
        @mixed
        |> Regex.scan(plain)
        |> Enum.flat_map(fn [word] -> List.flatten(Regex.scan(@pieces, word)) end)
        |> Enum.uniq()
    }
  end

  defp separate(text), do: Regex.replace(@other, text, " ")

  defp lower(text) do
    text
    |> String.replace(@invisible, "")
    # Its decomposition would be the word No.
    |> String.replace("№", " ")
    |> String.normalize(:nfkc)
    |> String.downcase()
    |> String.replace(["i\u0307", "ё"], fn
      "ё" -> "е"
      _ -> "i"
    end)
  end

  @doc "A word or a stem in the form of the stored ones."
  def fold(text), do: String.replace(text, @letters, &Map.fetch!(@fold, &1))

  @doc """
  The forms of a folded Turkish stem. The dictionary leaves the s of an ending behind
  a vowel: sözleşme, but sözleşmes from sözleşmesi. `unstem/0` is the same for SQL.
  """
  def turkish(stem) do
    case Regex.run(~r/\A(.{2,}[aeiou])s\z/u, stem) do
      [_, short] -> [stem, short]
      nil -> [stem]
    end
  end

  def unstem, do: "^(.{2,}[aeiou])s$"

  @doc """
  The question as groups of words. Every group must be found. Only the words of a
  designation with a number stay together. `typed` is for the dictionaries.
  """
  def ask(text) do
    text
    |> lower()
    |> String.split()
    |> Enum.flat_map(fn chunk ->
      words = @word |> Regex.scan(chunk) |> List.flatten() |> Enum.map(&String.slice(&1, 0, 100))

      if length(words) > 1 and chunk =~ ~r/\p{N}/u,
        do: [words],
        else: Enum.map(words, &[&1])
    end)
    |> Enum.map(&%{typed: &1, words: Enum.map(&1, fn word -> fold(word) end)})
    |> Enum.uniq_by(& &1.words)
    |> Enum.take(@groups)
  end

  @doc """
  How to look for the question. `stems` has the answers of the dictionaries for the
  folded words: a list of stems, or `:stop` for words like «и».

  Every group gets `query`, a tsquery, `name`, a regular expression for folded names,
  and `mark`, one for the extract. They are made of letters and digits only.
  """
  def plan(text, stems) do
    case ask(text) do
      [] ->
        raw = text |> String.trim() |> String.downcase()
        [%{query: nil, name: Regex.replace(~r/[^\s]/u, raw, "\\\\\\0"), mark: nil}]

      groups ->
        kept =
          Enum.reject(groups, &match?(%{words: [w]} when :erlang.map_get(w, stems) == :stop, &1))

        Enum.map(if(kept == [], do: groups, else: kept), &group(&1.words, stems))
    end
  end

  defp group([word], stems) do
    stems =
      case stems[word] do
        [_ | _] = stems -> Enum.uniq(stems) -- [word]
        _ -> []
      end

    typed = if String.length(word) > 1, do: "'#{word}':*", else: "'#{word}'"

    %{
      query: Enum.join([typed | Enum.map(stems, &"'#{&1}'")], " | "),
      name: Enum.join([word | Enum.filter(stems, &(String.length(&1) > 3))], "|"),
      mark: Enum.join([alike(word) <> "[\\p{L}\\p{N}]*" | Enum.map(stems, &ending/1)], "|")
    }
  end

  defp group(words, _) do
    {last, first} = List.pop_at(words, -1)

    %{
      query: Enum.map_join(first, " <-> ", &"'#{&1}'") <> " <-> '#{last}':*",
      name: Enum.join(words, ".{0,3}"),
      mark: Enum.map_join(words, "[^\\p{L}\\p{N}]{1,3}", &alike/1) <> "[\\p{L}\\p{N}]*"
    }
  end

  # A form of the word is its stem with a short ending. Turkish also softens the last
  # letter: kitap, kitabı.
  defp ending(stem) do
    {start, last} = String.split_at(stem, -1)
    soft = %{"p" => "[pb]", "c" => "[cçj]", "t" => "[td]", "k" => "[kgğ]"}
    alike(start) <> Map.get(soft, last, alike(last)) <> "\\p{L}{0,5}"
  end

  defp alike(word) do
    word
    |> String.graphemes()
    |> Enum.map_join(fn letter ->
      case @alike[letter] do
        nil -> letter
        others -> "[" <> letter <> Enum.join(others) <> "]"
      end
    end)
  end

  @doc """
  A short extract of `body` around the first words of the question, as a list of
  `{:text, text}` and `{:hit, text}`. It is the text of a document: escape it.
  """
  def extract(body, plan) do
    marks = for %{mark: mark} when is_binary(mark) <- plan, do: "(?:#{mark})"

    hits =
      if marks == [],
        do: [],
        else:
          "(?<![\\p{L}\\p{N}])(?:#{Enum.join(marks, "|")})(?![\\p{L}\\p{N}])"
          |> Regex.compile!("iu")
          |> Regex.scan(body, return: :index)
          |> Enum.map(&hd/1)

    from = start(body, hits)
    rest = binary_part(body, from, byte_size(body) - from)
    shown = String.slice(rest, 0, @length)
    cut = byte_size(shown) < byte_size(rest)
    shown = if cut, do: whole_words(shown), else: shown
    size = byte_size(shown)

    parts =
      pieces(shown, for({at, n} <- hits, at >= from, at - from + n <= size, do: {at - from, n}))

    parts = if from > 0, do: [{:text, "…"} | parts], else: parts
    parts = if cut, do: parts ++ [{:text, "…"}], else: parts
    parts |> join() |> trim()
  end

  # The place where most different matches stand close together would need all of
  # them compared. The first one that has another close behind it is good enough.
  defp start(_, []), do: 0

  defp start(body, [{first, _} | _] = hits) do
    at =
      hits
      |> Enum.zip(Enum.drop(hits, 1))
      |> Enum.find_value(first, fn {{a, n}, {b, m}} ->
        if b - a < @length and not same?(body, a, n, b, m), do: a
      end)

    before = binary_part(body, 0, at)
    # At most four bytes for each character.
    tail = binary_part(before, max(0, at - 4 * @before), min(at, 4 * @before))
    tail = tail |> whole() |> String.slice(-@before..-1//1)

    tail =
      if byte_size(tail) < at,
        do: Regex.replace(~r/\A\S*\s+/u, tail, "", global: false),
        else: tail

    at - byte_size(tail)
  end

  defp same?(body, a, n, b, m) do
    [one, other] = for {at, n} <- [{a, n}, {b, m}], do: String.downcase(binary_part(body, at, n))
    String.slice(one, 0, 4) == String.slice(other, 0, 4)
  end

  # The bytes may begin in the middle of a character.
  defp whole(<<2::2, _::6, rest::binary>>), do: whole(rest)
  defp whole(text), do: text

  defp whole_words(text) do
    case Regex.run(~r/\A(.*)\s\S*\z/su, text) do
      [_, start] when byte_size(start) * 2 > byte_size(text) -> start
      _ -> text
    end
  end

  defp pieces(text, hits) do
    {parts, at} =
      Enum.reduce(hits, {[], 0}, fn {from, n}, {parts, at} ->
        {[{:hit, binary_part(text, from, n)}, {:text, binary_part(text, at, from - at)} | parts],
         from + n}
      end)

    Enum.reverse([{:text, binary_part(text, at, byte_size(text) - at)} | parts])
  end

  defp join(parts) do
    parts
    |> Enum.map(fn {kind, text} -> {kind, Regex.replace(~r/[\s\p{C}]+/u, text, " ")} end)
    |> Enum.reduce([], fn
      {_, ""}, done -> done
      {:text, text}, [{:text, before} | done] -> [{:text, before <> text} | done]
      part, done -> [part | done]
    end)
  end

  # In reverse order here.
  defp trim(parts) do
    parts = with [{:text, last} | rest] <- parts, do: [{:text, String.trim_trailing(last)} | rest]
    parts = Enum.reverse(parts)
    parts = with [{:text, text} | rest] <- parts, do: [{:text, String.trim_leading(text)} | rest]
    Enum.reject(parts, &(elem(&1, 1) == ""))
  end

  @doc "The text in parts of at most `limit` bytes that end between words, if they can."
  def parts(text, limit) do
    case String.trim(text) do
      "" -> []
      text when byte_size(text) <= limit -> [text]
      text -> cut(text, limit)
    end
  end

  defp cut(text, limit) do
    start = text |> binary_part(0, limit) |> valid()

    size =
      case last(start, "\n") || last(start, " ") do
        at when is_integer(at) and at > div(limit, 2) -> at
        _ -> byte_size(start)
      end

    [String.trim_trailing(binary_part(text, 0, size))] ++
      parts(binary_part(text, size, byte_size(text) - size), limit)
  end

  defp last(text, sign) do
    case :binary.matches(text, sign) do
      [] -> nil
      found -> found |> List.last() |> elem(0)
    end
  end

  # Without the cut character at the end.
  defp valid(bytes) do
    if String.valid?(binary_part(bytes, max(0, byte_size(bytes) - 4), min(4, byte_size(bytes)))) or
         String.valid?(bytes),
       do: bytes,
       else: valid(binary_part(bytes, 0, byte_size(bytes) - 1))
  end
end
