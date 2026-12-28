Code.require_file("../office_fixtures.exs", __DIR__)

defmodule PerimetrCloud.Office.PackageTest do
  use ExUnit.Case, async: true
  alias PerimetrCloud.Office.Package
  import PerimetrCloud.OfficeFixtures

  test "timestamps do not matter, content, media and relations do" do
    {:ok, parts} = Package.parts("docx", docx("text"))
    assert {:ok, ^parts} = Package.parts("docx", docx("text", time: 12_345))
    assert {:ok, other} = Package.parts("docx", docx("text", extra: [{"word/media/a.png", "x"}]))
    assert other != parts
    assert {:ok, changed} = Package.parts("docx", docx("text!"))
    assert Package.request_id(changed) != Package.request_id(parts)
    assert Package.request_id(parts) =~ ~r/\A[0-9a-f]{64}\z/
  end

  # Receipts of the Python version name a request by this value.
  test "the request ID is the one the Python version computed" do
    digest = &:crypto.hash(:sha256, &1)
    parts = [{"a", digest.("1")}, {"b/я", digest.("2")}]

    expected =
      :crypto.hash(:sha256, ["a", 0, digest.("1"), "b/я", 0, digest.("2")])
      |> Base.encode16(case: :lower)

    assert Package.request_id(parts) == expected
  end

  test "all three editable formats, each with its own main part" do
    for {ext, main} <- [
          {"docx", "word/document.xml"},
          {"xlsx", "xl/workbook.xml"},
          {"pptx", "ppt/presentation.xml"}
        ] do
      assert {:ok, [_, _, _]} = Package.parts(ext, package(main, "<a/>"))

      for wrong <- ["docx", "xlsx", "pptx"] -- [ext],
          do: assert(Package.parts(wrong, package(main, "<a/>")) == :error)
    end
  end

  test "a PDF must be whole; it never goes through the ZIP checks" do
    good = pdf("text")
    assert {:ok, [{"document.pdf", digest}] = parts} = Package.parts("pdf", good)
    assert digest == :crypto.hash(:sha256, good)
    assert Package.request_id(parts) =~ ~r/\A[0-9a-f]{64}\z/

    # What the engine writes: a new section after the untouched original.
    more = "5 0 obj\n<< /Type /XRef /Root 1 0 R >>\nstream\nx\nendstream\nendobj\n"
    update = good <> more <> "startxref\r\n#{byte_size(good)}\r\n%%EOF"
    assert {:ok, _} = Package.parts("pdf", update)

    for bad <- [
          "",
          "%PDF-1.7",
          docx("text"),
          "x" <> good,
          binary_part(good, 0, byte_size(good) - 7),
          binary_part(good, 0, div(byte_size(good), 2)),
          good <> "5 0 obj",
          String.replace(good, "/Root", "/Rood"),
          String.replace(good, ~r/startxref\n\d+/, "startxref\n999999"),
          String.replace(good, ~r/startxref\n\d+/, "startxref\n3")
        ],
        do: assert(Package.parts("pdf", bad) == :error)

    assert Package.parts("docx", good) == :error
  end

  test "refuses what is not a plain package" do
    good = docx("text")
    main = "word/document.xml"

    for bad <- [
          "",
          "PK",
          binary_part(good, 0, byte_size(good) - 1),
          good <> "x",
          docx("text", extra: [{"/abs", "x"}]),
          docx("text", extra: [{"a/../b", "x"}]),
          docx("text", extra: [{"word/VbaProject.bin", "x"}]),
          docx("text", extra: [{"a" <> <<0>> <> "b", "x"}]),
          docx("text", extra: [{main, "x"}]),
          docx("text", extra: for(i <- 1..2998, do: {"p#{i}", ""})),
          docx("text", flags: 1),
          package(main, "<a>"),
          package(main, "<a/><b/>"),
          package(main, "<!DOCTYPE a><a/>"),
          package(main, ~s(<!DOCTYPE a [<!ENTITY b "c">]><a>&b;</a>)),
          package(main, ""),
          zip([{"[Content_Types].xml", "<a/>"}, {main, "<a/>"}])
        ],
        do: assert(Package.parts("docx", bad) == :error)
  end

  test "a changed byte, a wrong size and a wrong CRC are found" do
    good =
      zip(
        [
          {"[Content_Types].xml", "<a/>"},
          {"_rels/.rels", "<a/>"},
          {"word/document.xml", "<a>same</a>"}
        ],
        method: 0
      )

    assert {:ok, _} = Package.parts("docx", good)
    assert Package.parts("docx", String.replace(good, "same", "sama")) == :error
    assert Package.parts("docx", docx("t", size: 3)) == :error
    assert Package.parts("docx", docx("t", crc: 1)) == :error
  end

  test "an archive that claims or holds too much is refused before it is unpacked" do
    bomb = [{"[Content_Types].xml", "<a/>"}, {"big", :binary.copy(<<0>>, 2_000_000)}]
    assert Package.entries(zip(bomb), 10, 1_999_999) == :error
    assert {:ok, [_, big]} = Package.entries(zip(bomb), 10, 3_000_000)
    assert_raise MatchError, fn -> Package.read!(zip(bomb), %{big | size: 1000}) end
  end

  test "names without the UTF-8 flag are in the DOS code page" do
    {:ok, [entry]} = Package.entries(zip([{<<0x80, ?a>>, "x"}], raw: true), 5, 100)
    assert entry.name == "Ça"
  end
end
