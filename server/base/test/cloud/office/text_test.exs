Code.require_file("../office_fixtures.exs", __DIR__)
Code.require_file("../office_legacy.exs", __DIR__)

defmodule PerimetrCloud.Office.TextTest do
  use ExUnit.Case, async: true
  import PerimetrCloud.OfficeFixtures
  alias PerimetrCloud.Office.Text
  alias PerimetrCloud.OfficeLegacy

  # A file of the new formats is read without the engine.
  defp read(ext, data), do: Text.read(ext, data, fn _, _, _ -> flunk("asked the engine") end)

  defp word(xml, extra \\ []) do
    package("word/document.xml", "<w:document><w:body>#{xml}</w:body></w:document>", extra: extra)
  end

  defp p(text), do: "<w:p><w:r><w:t>#{text}</w:t></w:r></w:p>"

  test "Word: words cut by formatting, tables, headers, notes and comments" do
    body =
      ~s(<w:p><w:r><w:t xml:space="preserve">Дого</w:t></w:r><w:r><w:rPr><w:b/></w:rPr><w:t>вор &amp; акт</w:t></w:r></w:p>) <>
        "<w:tbl><w:tr><w:tc>#{p("Офис")}</w:tc><w:tc>#{p("48&#160;м&#xB2;")}</w:tc></w:tr></w:tbl>" <>
        "<w:p><w:r><w:t>до</w:t><w:tab/><w:t>после</w:t><w:br/><w:t>ниже</w:t></w:r></w:p>" <>
        "<w:p><w:del><w:r><w:delText>вычеркнуто</w:delText></w:r></w:del><w:r><w:instrText>PAGE</w:instrText></w:r></w:p>" <>
        "<mc:AlternateContent><mc:Choice>#{p("врезка")}</mc:Choice><mc:Fallback>#{p("врезка")}</mc:Fallback></mc:AlternateContent>"

    extra = [
      {"word/header2.xml", "<w:hdr>#{p("вверху")}</w:hdr>"},
      {"word/footer1.xml", "<w:ftr>#{p("внизу")}</w:ftr>"},
      {"word/footnotes.xml", "<w:footnotes>#{p("сноска")}</w:footnotes>"},
      {"word/endnotes.xml", "<w:endnotes>#{p("концевая")}</w:endnotes>"},
      {"word/comments.xml", "<w:comments>#{p("примечание")}</w:comments>"},
      {"word/styles.xml", "<w:styles>#{p("стиль")}</w:styles>"},
      {"word/media/image1.png", "PNG"}
    ]

    assert {:ok, text} = read("docx", word(body, extra))
    assert text =~ "Договор & акт\nОфис\n48\u00A0м²\nдо после\nниже"
    for word <- ~w(вверху внизу сноска концевая примечание), do: assert(text =~ word)
    for word <- ~w(вычеркнуто PAGE стиль), do: refute(text =~ word)
    assert length(String.split(text, "врезка")) == 2
  end

  test "Excel: all sheets with their names, texts and numbers in their rows" do
    book =
      ~s(<workbook><sheets><sheet name="Продажи &amp; план" sheetId="1" r:id="rId4"/>) <>
        ~s(<sheet sheetId="2" r:id="rId7" name="Склад"/></sheets></workbook>)

    links =
      ~s(<Relationships><Relationship Id="rId7" Target="/xl/worksheets/sheet1.xml"/>) <>
        ~s(<Relationship Target="worksheets/sheet77.xml" Id="rId4"/></Relationships>)

    strings =
      "<sst><si><t>Месяц</t></si><si><r><t>Окт</t></r><r><t>ябрь</t></r><rPh><t>фонетика</t></rPh></si><si/></sst>"

    first =
      ~s|<worksheet><sheetData><row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c><c t="s"><v>99</v></c></row>| <>
        ~s|<row><c><f>SUM(A1)</f><v>120000</v></c><c t="str"><v>итог</v></c><c t="b"><v>1</v></c><c t="e"><v>#N/A</v></c></row></sheetData></worksheet>|

    second =
      ~s|<worksheet><sheetData><row><c t="inlineStr"><is><t>второйлист</t></is></c><c/></row></sheetData></worksheet>|

    file =
      package("xl/workbook.xml", book,
        extra: [
          {"xl/_rels/workbook.xml.rels", links},
          {"xl/sharedStrings.xml", strings},
          {"xl/worksheets/sheet77.xml", first},
          {"xl/worksheets/sheet1.xml", second},
          {"xl/comments1.xml", "<comments><text><t>заметка</t></text></comments>"},
          {"xl/drawings/drawing1.xml", "<d><a:p><a:t>надпись</a:t></a:p></d>"}
        ]
      )

    assert {:ok, text} = read("xlsx", file)

    assert text ==
             "Продажи & план\nМесяц Октябрь\n120000 итог\n\nСклад\nвторойлист\n\nзаметка\n\nнадпись"
  end

  test "PowerPoint: slides in their order with their notes" do
    slide = &"<p:sld><a:p><a:r><a:t>#{&1}</a:t></a:r></a:p></p:sld>"

    file =
      package("ppt/presentation.xml", "<p/>",
        extra: [
          {"ppt/slides/slide10.xml", slide.("десятый")},
          {"ppt/slides/slide2.xml", slide.("второй")},
          {"ppt/notesSlides/notesSlide1.xml", slide.("заметка")},
          {"ppt/slideMasters/slideMaster1.xml", slide.("Образец заголовка")}
        ]
      )

    assert read("pptx", file) == {:ok, "второй\n\nдесятый\n\nзаметка"}
  end

  test "plain text in the encodings of old programs" do
    assert read("txt", "\uFEFFпривет\r\n\r\n\r\n\r\nмир\0") == {:ok, "привет\n\nмир"}
    # Windows-1251, Windows-1254 and both kinds of UTF-16.
    assert read("txt", <<0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2, " 5 ", 0xB9, 0xB8>>) ==
             {:ok, "Привет 5 №ё"}

    assert read("csv", <<"s", 0xF6, "zle", 0xFE, "me; ", 0xDD, "stanbul">>) ==
             {:ok, "sözleşme; İstanbul"}

    assert read("txt", <<0xFF, 0xFE, "д"::utf16-little>>) == {:ok, "д"}
    assert read("txt", <<0xFE, 0xFF, "д"::utf16-big>>) == {:ok, "д"}
    assert read("md", "# Заметки\n") == {:ok, "# Заметки"}
    assert read("txt", "") == {:ok, ""}
    # A cut UTF-16 and a picture under the name of a text are no reason to fail.
    assert {:ok, _} = read("txt", <<0xFF, 0xFE, 0x34>>)
    assert {:ok, _} = read("txt", :crypto.strong_rand_bytes(5000))
  end

  test "old files and PDF go through the engine once" do
    me = self()

    convert = fn type, new, data ->
      send(me, {type, new, byte_size(data)})

      case new do
        "docx" -> {:ok, word(p("старый"))}
        "xlsx" -> {:ok, "not a file"}
        "txt" -> {:ok, "\uFEFFСчёт\f\n \n"}
        "pptx" -> :error
      end
    end

    doc = OfficeLegacy.ole([{"WordDocument", :binary.copy(<<0>>, 5000)}])
    xls = OfficeLegacy.ole([{"Workbook", :binary.copy(<<0>>, 5000)}])
    ppt = OfficeLegacy.ole([{"PowerPoint Document", :binary.copy(<<0>>, 5000)}])
    assert Text.read("doc", doc, convert) == {:ok, "старый"}
    assert_received {"doc", "docx", _}
    assert Text.read("doc", "{\\rtf1 x}", convert) == {:ok, "старый"}
    assert_received {"rtf", "docx", _}
    assert Text.read("xls", xls, convert) == {:error, :damaged}
    assert Text.read("ppt", ppt, convert) == {:error, :failed}
    assert Text.read("pdf", pdf("x"), convert) == {:ok, "Счёт"}
    assert_received {"pdf", "txt", _}
    # The new format under the old name.
    assert read("doc", word(p("новый"))) == {:ok, "новый"}
  end

  test "files that cannot be read say why, and the engine never sees them" do
    locked = OfficeLegacy.ole([{"EncryptedPackage", "x"}, {"EncryptionInfo", "x"}])
    <<head::binary-size(10), _::16, tail::binary>> = :binary.copy(<<0>>, 5000)
    protected = OfficeLegacy.ole([{"WordDocument", head <> <<0x0100::little-16>> <> tail}])

    for ext <- ~w(docx xlsx pptx), do: assert(read(ext, locked) == {:error, :protected})
    assert read("doc", protected) == {:error, :protected}

    for {ext, data} <- [
          {"docx", "PK\x03\x04 broken"},
          {"docx", "text"},
          {"docx", zip([{"other.txt", "x"}])},
          {"xlsx", ""},
          {"doc", <<0xD0CF11E0A1B11AE1::64, 1, 2, 3>>},
          {"doc", "text"},
          {"pdf", "text"},
          {"docx", word(p("x"), [{"word/header1.xml", <<255, 255>>}, {"word/z.xml", ""}])}
        ],
        do: assert({ext, read(ext, data)} == {ext, {:error, :damaged}})
  end

  test "a password of a PDF is told apart from damage and from a scan" do
    file = pdf("x", more: "/Encrypt 5 0 R")
    assert Text.read("pdf", file, fn _, _, _ -> {:ok, ""} end) == {:error, :protected}
    # Without a password for reading the engine reads it.
    assert Text.read("pdf", file, fn _, _, _ -> {:ok, "видно"} end) == {:ok, "видно"}
    assert Text.read("pdf", pdf("x"), fn _, _, _ -> {:ok, "\f \n"} end) == {:ok, ""}
    # Something behind the end does not matter while there is a text.
    long = pdf("x") <> "\nother bytes"
    assert Text.read("pdf", long, fn _, _, _ -> {:ok, "видно"} end) == {:ok, "видно"}

    for answer <- [{:ok, ""}, :error],
        do:
          assert(Text.read("pdf", "%PDF-1.7 cut", fn _, _, _ -> answer end) == {:error, :damaged})

    assert Text.read("pdf", pdf("x"), fn _, _, _ -> :error end) == {:error, :failed}
  end

  test "a bomb and a huge file are refused before they are unpacked" do
    huge = word("", [{"word/header1.xml", "x"}, {"word/media/a", "x"}])
    assert {:ok, ""} = read("docx", huge)

    many = :binary.copy(<<0>>, 101 * 1_048_576)
    bomb = package("word/document.xml", many)
    assert byte_size(bomb) < 200_000
    assert read("docx", bomb) == {:error, :large}

    # The same with a directory that calls it small: it stops at that size.
    lying = zip([{"[Content_Types].xml", "<T/>"}, {"word/document.xml", many}], size: 100)
    {time, result} = :timer.tc(fn -> read("docx", lying) end)
    assert result == {:error, :damaged}
    assert time < 2_000_000

    assert Text.read("txt", :binary.copy("x", Text.limit() + 1)) == {:error, :large}
  end

  # The reader gets two minutes for one file, see PerimetrBase.DriveSearch.
  @tag timeout: 180_000
  test "of a very long text only the beginning is kept, at the end of a character" do
    long = :binary.copy("ж ", 6 * 1_048_576)
    assert {:ok, text} = read("txt", long)
    assert byte_size(text) <= Text.longest() and byte_size(text) > Text.longest() - 10
    assert String.valid?(text)

    row = "<row>" <> :binary.copy("<c><v>1234567</v></c>", 1000) <> "</row>"
    sheet = "<worksheet>" <> :binary.copy(row, 1500) <> "</worksheet>"
    file = package("xl/workbook.xml", "<w/>", extra: [{"xl/worksheets/sheet1.xml", sheet}])
    {time, {:ok, text}} = :timer.tc(fn -> read("xlsx", file) end)
    assert byte_size(text) <= Text.longest() and byte_size(text) > 1_000_000
    assert time < 90_000_000
  end
end
