defmodule PerimetrCloud.Office.Text do
  @moduledoc """
  The text of a document, for the search.

  The new formats of Word, Excel and PowerPoint are read here: that is faster than
  the engine, works while it is gone, and finds what its own text leaves out, the
  other sheets and the headers of pages. The engine turns the old formats into the
  new ones and takes the text out of a PDF.

  Nothing is recognised in pictures. A scan has the text "".
  """
  alias PerimetrCloud.Office.{Converter, Engine, Legacy, Package, Pdf}

  # A larger file is not read at all.
  @input 50 * 1_048_576
  # Of the parts with text, unpacked, in one file.
  @unpacked 100 * 1_048_576
  # The text of one file. A thousand pages have about 4 MB.
  @longest 8 * 1_048_576
  @output 100 * 1_048_576
  @time 45_000
  @new %{"doc" => "docx", "rtf" => "docx", "html" => "docx", "xls" => "xlsx", "ppt" => "pptx"}
  @plain ~w(txt md csv)
  @read ~w(docx xlsx pptx) ++ @plain
  @engine ~w(doc xls ppt pdf)

  @main [
    {~r{\Aword/document\d*\.xml\z}, "docx"},
    {~r{\Axl/workbook\d*\.xml\z}, "xlsx"},
    {~r{\Appt/presentation\d*\.xml\z}, "pptx"}
  ]
  # Which parts of a file hold its text, in this order.
  @parts %{
    "docx" => [
      ~r{\Aword/document\d*\.xml\z},
      ~r{\Aword/header\d*\.xml\z},
      ~r{\Aword/footer\d*\.xml\z},
      ~r{\Aword/(?:footnotes|endnotes)\d*\.xml\z},
      ~r{\Aword/comments\d*\.xml\z},
      ~r{\Aword/diagrams/data\d*\.xml\z}
    ],
    "xlsx" => [
      ~r{\Axl/(?:comments/)?comments?\d*\.xml\z},
      ~r{\Axl/threadedComments/[^/]+\.xml\z},
      ~r{\Axl/drawings/drawing\d*\.xml\z},
      ~r{\Axl/diagrams/data\d*\.xml\z}
    ],
    "pptx" => [
      ~r{\Appt/slides/slide\d*\.xml\z},
      ~r{\Appt/notesSlides/notesSlide\d*\.xml\z},
      ~r{\Appt/comments/[^/]+\.xml\z},
      ~r{\Appt/diagrams/data\d*\.xml\z}
    ]
  }
  @sheet ~r{\Axl/worksheets/[^/]+\.xml\z}

  def limit, do: @input
  def longest, do: @longest

  @doc "The extensions of files that can be read, now or once the engine is ready."
  def kinds, do: if(Engine.current() == :error, do: @read, else: @read ++ @engine)
  def all_kinds, do: @read ++ @engine

  @doc """
  `{:ok, text}`, or `{:error, reason}`: `:protected` with a password, `:large`,
  `:damaged`, or `:failed`, when another attempt may help.
  """
  def read(ext, data, convert \\ &convert/3)
  def read(_, data, _) when byte_size(data) > @input, do: {:error, :large}

  def read(ext, data, _) when ext in @plain, do: {:ok, data |> decode() |> clean()}

  # The engine reads some files that are not quite whole, and gives an empty text for
  # those that it cannot read. So the reason is looked for only then.
  def read("pdf", "%PDF-" <> _ = data, convert) do
    result = with {:ok, text} <- convert.("pdf", "txt", data), do: clean(decode(text))

    cond do
      is_binary(result) and result != "" -> {:ok, result}
      data =~ ~r/\/Encrypt\s*(?:<<|\d)/ -> {:error, :protected}
      not Pdf.whole?(data) -> {:error, :damaged}
      result == "" -> {:ok, ""}
      true -> {:error, :failed}
    end
  end

  def read("pdf", _, _), do: {:error, :damaged}

  def read(_, "PK\x03\x04" <> _ = data, _), do: office(data)

  # With a password the new formats are in the container of the old ones.
  def read(ext, <<head::binary-size(4), _::binary>>, _)
      when ext in @read and head != <<0xD0CF11E0::32>>,
      do: {:error, :damaged}

  def read(_, data, _) when byte_size(data) < 5, do: {:error, :damaged}

  def read(ext, data, convert) do
    with {:ok, %{protected: false, type: type}} <- Legacy.inspect(ext, data),
         new when is_binary(new) <- @new[type] do
      case convert.(type, new, data) do
        {:ok, result} -> office(result)
        _ -> {:error, :failed}
      end
    else
      {:ok, %{protected: true}} -> {:error, :protected}
      _ -> {:error, :damaged}
    end
  end

  defp convert(type, new, data) do
    with {:ok, engine} <- Engine.current(),
         do: Converter.run(engine, type, data, %{outputtype: new}, limit: @output, time: @time)
  end

  ## Files of the new formats

  defp office(data) do
    with {:ok, entries} <- Package.entries(data, 20_000, 4 * 1_073_741_824),
         names = Enum.map(entries, & &1.name),
         kind when is_binary(kind) <- kind(names) do
      wanted = Enum.filter(entries, &wanted?(kind, &1.name))

      if Enum.sum_by(wanted, & &1.size) > @unpacked,
        do: {:error, :large},
        else: {:ok, kind |> text(wanted, &Package.read!(data, &1)) |> clean()}
    else
      _ -> {:error, :damaged}
    end
  rescue
    _ -> {:error, :damaged}
  end

  defp kind(names) do
    Enum.find_value(@main, fn {main, kind} -> if Enum.any?(names, &(&1 =~ main)), do: kind end)
  end

  defp wanted?("xlsx", name) do
    name =~ @sheet or name in ~w(xl/sharedStrings.xml xl/_rels/workbook.xml.rels) or
      name =~ ~r{\Axl/workbook\d*\.xml\z} or order("xlsx", name) != nil
  end

  defp wanted?(kind, name), do: order(kind, name) != nil

  defp order(kind, name), do: Enum.find_index(@parts[kind], &(name =~ &1))

  # The names have numbers: slide2 stands before slide10.
  defp sorted(kind, entries) do
    entries
    |> Enum.filter(&order(kind, &1.name))
    |> Enum.sort_by(&{order(kind, &1.name), number(&1.name), &1.name})
  end

  defp number(name) do
    case Regex.run(~r/(\d+)\.xml\z/, name) do
      [_, n] -> String.to_integer(n)
      _ -> 0
    end
  end

  defp text("xlsx", entries, read) do
    book(entries, read)
    |> until_full()
    |> Kernel.++(until_full(parts("xlsx", entries, read)))
    |> Enum.intersperse("\n\n")
  end

  defp text(kind, entries, read),
    do: parts(kind, entries, read) |> until_full() |> Enum.intersperse("\n\n")

  defp parts(kind, entries, read),
    do: kind |> sorted(entries) |> Stream.map(&(&1 |> read.() |> flow()))

  # Whatever comes after the longest text is not unpacked.
  defp until_full(parts) do
    parts
    |> Enum.reduce_while({[], 0}, fn part, {done, size} ->
      size = size + byte_size(part)
      {if(size > @longest, do: :halt, else: :cont), {[part | done], size}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.reject(&(String.trim(&1) == ""))
  end

  # Text stands in elements `t`, in all three formats. The runs of one word follow
  # each other without a space.
  defp flow(xml) do
    xml
    |> each_tag({[], false, 0}, fn
      # The same once more for old programs.
      "Fallback", :open, _, _, {text, _, depth} -> {text, false, depth + 1}
      "Fallback", :close, _, _, {text, _, depth} -> {text, false, depth - 1}
      _, _, _, _, {_, _, depth} = state when depth > 0 -> state
      "t", :open, _, content, {text, _, 0} -> {[text, content], true, 0}
      name, :close, _, _, {text, _, 0} when name in ["p", "text"] -> {[text, "\n"], false, 0}
      name, _, _, _, {text, _, 0} when name in ["br", "cr"] -> {[text, "\n"], false, 0}
      name, _, _, _, {text, _, 0} when name in ["tab", "ptab"] -> {[text, " "], false, 0}
      "noBreakHyphen", _, _, _, {text, _, 0} -> {[text, "-"], false, 0}
      _, _, _, _, state -> state
    end)
    |> elem(0)
    |> IO.iodata_to_binary()
  end

  ## Excel

  defp book(entries, read) do
    find = fn name -> Enum.find(entries, &(&1.name == name)) end
    get = fn name -> if entry = find.(name), do: read.(entry), else: "" end
    main = Enum.find(entries, &(&1.name =~ ~r{\Axl/workbook\d*\.xml\z}))
    links = links(get.("xl/_rels/workbook.xml.rels"))
    strings = strings(get.("xl/sharedStrings.xml"))

    named =
      each_tag(read.(main), [], fn
        "sheet", kind, tag, _, found when kind != :close ->
          name = "xl/" <> String.replace_prefix(links[attribute(tag, "id")] || "", "/xl/", "")
          [{attribute(tag, "name") || "", find.(name)} | found]

        _, _, _, _, found ->
          found
      end)
      |> Enum.reverse()
      |> Enum.filter(&elem(&1, 1))

    known = for {_, entry} <- named, do: entry.name

    others =
      for entry <- entries, entry.name =~ @sheet, entry.name not in known, do: {"", entry}

    Stream.map(named ++ Enum.sort_by(others, &number(elem(&1, 1).name)), fn {name, entry} ->
      IO.iodata_to_binary([name, "\n" | sheet(read.(entry), strings)])
    end)
  end

  defp links(xml) do
    each_tag(xml, %{}, fn
      "Relationship", kind, tag, _, found when kind != :close ->
        Map.put(found, attribute(tag, "Id"), attribute(tag, "Target"))

      _, _, _, _, found ->
        found
    end)
  end

  defp strings(xml) do
    {_, _, found} =
      each_tag(xml, {[], false, []}, fn
        "si", :empty, _, _, {_, _, found} -> {[], false, ["" | found]}
        "si", :open, _, _, {_, _, found} -> {[], false, found}
        "si", :close, _, _, {text, _, found} -> {[], false, [IO.iodata_to_binary(text) | found]}
        # How a Japanese word is read.
        "rPh", kind, _, _, {text, _, found} -> {text, kind == :open, found}
        "t", :open, _, content, {text, false, found} -> {[text, content], false, found}
        _, _, _, _, state -> state
      end)

    found |> Enum.reverse() |> List.to_tuple()
  end

  # The state is the text and its size, the row and the type of the cell.
  defp sheet(xml, strings) do
    {text, _, _, _} =
      each_tag(xml, {[], 0, [], nil}, fn
        "c", :open, tag, _, {text, size, row, _} ->
          {text, size, row, attribute(tag, "t") || "n"}

        name, :open, _, content, {text, size, row, type} when name in ["v", "t"] ->
          {text, size, cell(type, content, strings, row), type}

        "row", :close, _, _, {text, size, [], _} ->
          {text, size, [], nil}

        "row", :close, _, _, {text, size, row, _} ->
          line = [row |> Enum.reverse() |> Enum.intersperse(" "), "\n"]
          size = size + IO.iodata_length(line)
          state = {[text, line], size, [], nil}
          if size > @longest, do: {:stop, state}, else: state

        _, _, _, _, state ->
          state
      end)

    text
  end

  defp cell("s", index, strings, row) do
    case Integer.parse(index) do
      {n, ""} when n >= 0 and n < tuple_size(strings) -> [elem(strings, n) | row]
      _ -> row
    end
  end

  # Yes, no and errors are not what somebody looks for.
  defp cell(type, _, _, row) when type in ["b", "e"], do: row
  defp cell(_, "", _, row), do: row
  defp cell(_, content, _, row), do: [content | row]

  ## XML

  # Calls `each` with the name of every element without its prefix, `:open`, `:close`
  # or `:empty`, the whole tag, and the text behind it. It does not check that the
  # document is well-formed: whatever it takes for text is only searched.
  defp each_tag(xml, state, each) do
    unless String.valid?(xml), do: raise(ArgumentError, "not UTF-8")
    next(xml, 0, state, each)
  end

  defp next(xml, at, state, each) do
    case :binary.match(xml, "<", scope: {at, byte_size(xml) - at}) do
      :nomatch -> state
      {from, 1} -> tag(xml, from + 1, state, each)
    end
  end

  defp tag(xml, from, state, each) do
    case xml do
      <<_::binary-size(^from), "!--", _::binary>> ->
        skip(xml, from, "-->", state, each)

      <<_::binary-size(^from), "![CDATA[", _::binary>> ->
        skip(xml, from, "]]>", state, each)

      _ ->
        case :binary.match(xml, ">", scope: {from, byte_size(xml) - from}) do
          :nomatch ->
            state

          {to, 1} ->
            {kind, tag} = kind_of(binary_part(xml, from, to - from))
            name = name(tag)

            # Only these have a text that anybody asks for.
            content =
              if kind == :open and name in ["t", "v"], do: content(xml, to + 1), else: ""

            case each.(name, kind, tag, content, state) do
              {:stop, state} -> state
              state -> next(xml, to + 1, state, each)
            end
        end
    end
  end

  defp skip(xml, from, mark, state, each) do
    case :binary.match(xml, mark, scope: {from, byte_size(xml) - from}) do
      :nomatch -> state
      {to, n} -> next(xml, to + n, state, each)
    end
  end

  defp kind_of("/" <> name), do: {:close, name}

  defp kind_of(tag) do
    if tag != "" and :binary.last(tag) == ?/,
      do: {:empty, binary_part(tag, 0, byte_size(tag) - 1)},
      else: {:open, tag}
  end

  # Letter by letter: a list of separators would be compiled for every tag.
  defp name(tag), do: name(tag, tag, 0)
  defp name(<<c, _::binary>>, tag, n) when c in ~c" \n\t\r", do: binary_part(tag, 0, n)
  defp name(<<?:, rest::binary>>, _, _), do: name(rest, rest, 0)
  defp name(<<_, rest::binary>>, tag, n), do: name(rest, tag, n + 1)
  defp name("", tag, _), do: tag

  defp content(xml, at) do
    size =
      case :binary.match(xml, "<", scope: {at, byte_size(xml) - at}) do
        {to, 1} -> to - at
        :nomatch -> byte_size(xml) - at
      end

    xml |> binary_part(at, size) |> decoded()
  end

  # With or without a prefix. A regular expression would take longer than all the rest.
  defp attribute(tag, name) do
    mark = name <> "="

    tag
    |> :binary.matches(mark)
    |> Enum.find_value(fn {at, n} ->
      with true <- at > 0 and :binary.at(tag, at - 1) in ~c" :\n\t\r",
           <<_::binary-size(^at), _::binary-size(^n), quote, rest::binary>> when quote in ~c"'\"" <-
             tag,
           [value, _] <- :binary.split(rest, <<quote>>),
           do: decoded(value),
           else: (_ -> nil)
    end)
  end

  @entities %{"amp" => "&", "lt" => "<", "gt" => ">", "quot" => "\"", "apos" => "'"}

  defp decoded(text) do
    if :binary.match(text, "&") == :nomatch,
      do: text,
      else: Regex.replace(~r/&(#x[0-9a-fA-F]{1,6}|#[0-9]{1,7}|[a-z]{2,4});/, text, &entity/2)
  end

  defp entity(_, "#x" <> hex), do: character(String.to_integer(hex, 16))
  defp entity(_, "#" <> number), do: character(String.to_integer(number))
  defp entity(all, name), do: @entities[name] || all

  defp character(n) when n in 0xD800..0xDFFF or n > 0x10FFFF, do: ""
  defp character(n), do: <<n::utf8>>

  ## Plain text

  defp decode(<<0xEF, 0xBB, 0xBF, text::binary>>), do: decode(text)
  defp decode(<<0xFF, 0xFE, text::binary>>), do: wide(text, {:utf16, :little})
  defp decode(<<0xFE, 0xFF, text::binary>>), do: wide(text, {:utf16, :big})

  # Nobody writes down the old encoding. Russian text has mostly letters above 127,
  # Turkish only a few.
  defp decode(text) do
    if String.valid?(text) do
      text
    else
      start = binary_part(text, 0, min(byte_size(text), 65_536))
      high = for(<<c <- start>>, c >= 0xC0, do: c) |> length()
      low = for(<<c <- start>>, c in ?a..?z or c in ?A..?Z, do: c) |> length()
      table = if high > low, do: cyrillic(), else: turkish()
      for <<c <- text>>, into: "", do: if(c < 128, do: <<c>>, else: elem(table, c - 128))
    end
  end

  defp wide(text, encoding) do
    case :unicode.characters_to_binary(text, encoding) do
      text when is_binary(text) -> text
      {_, start, _} -> start
    end
  end

  # Windows-1251 and Windows-1254 from 128 on. A sign that is not used is a space.
  @cyrillic String.graphemes(
              "ЂЃ‚ѓ„…†‡€‰Љ‹ЊЌЋЏђ‘’“”•–— ™љ›њќћџ\u00A0ЎўЈ¤Ґ¦§Ё©Є«¬ ®Ї°±Ііґµ¶·ё№є»јЅѕї"
            ) ++ Enum.map(0x410..0x44F, &<<&1::utf8>>)
  @latin String.graphemes("€ ‚ƒ„…†‡ˆ‰Š‹Œ    ‘’“”•–—˜™š›œ  Ÿ") ++
           Enum.map(0xA0..0xFF, fn c ->
             letters = %{
               0xD0 => "Ğ",
               0xDD => "İ",
               0xDE => "Ş",
               0xF0 => "ğ",
               0xFD => "ı",
               0xFE => "ş"
             }

             letters[c] || <<c::utf8>>
           end)
  128 = length(@cyrillic)
  128 = length(@latin)
  @cyrillic List.to_tuple(@cyrillic)
  @latin List.to_tuple(@latin)
  defp cyrillic, do: @cyrillic
  defp turkish, do: @latin

  # PostgreSQL stores no zero byte, and nobody reads the other control characters.
  defp clean(text) do
    text =
      text
      |> IO.iodata_to_binary()
      |> shorten()
      |> String.replace(["\r\n", "\r", "\f", "\v", "\u2028", "\u2029"], "\n")

    text = Regex.replace(~r/[^\n\t\P{Cc}]+/u, text, " ")
    text = Regex.replace(~r/[ \t]*\n(?:[ \t\x{A0}]*\n)+/u, text, "\n\n")
    text |> String.trim() |> shorten()
  end

  defp shorten(text) when byte_size(text) <= @longest, do: text
  defp shorten(text), do: text |> binary_part(0, @longest) |> whole()

  defp whole(text) do
    end_ = binary_part(text, byte_size(text) - 4, 4)
    cut = Enum.find(0..3, 0, &(end_ |> binary_part(0, 4 - &1) |> ends_whole?()))
    binary_part(text, 0, byte_size(text) - cut)
  end

  # The last character of these bytes has all of its bytes.
  defp ends_whole?(bytes) do
    Enum.any?(1..byte_size(bytes)//1, fn n ->
      match?([_], String.codepoints(binary_part(bytes, byte_size(bytes) - n, n))) and
        String.valid?(binary_part(bytes, byte_size(bytes) - n, n))
    end)
  end
end
