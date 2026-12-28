Code.require_file("../office_fixtures.exs", __DIR__)
Code.require_file("../office_legacy.exs", __DIR__)

defmodule PerimetrCloud.Office.LegacyTest do
  use ExUnit.Case, async: true
  alias PerimetrCloud.Office.{Legacy, Ole}
  import PerimetrCloud.OfficeFixtures
  import PerimetrCloud.OfficeLegacy

  @plain %{protected: false, macros: false}

  test "the container gives its streams, short and long ones, and only its own" do
    long = :crypto.strong_rand_bytes(9000)

    {:ok, file} =
      Ole.open(ole([{"Short", "abc"}, {"Long", long}, {["Pool", "Inner"], "x"}, {"Empty", ""}]))

    assert Enum.sort(Ole.names(file)) == ["Empty", "Long", "Pool", "Short"]
    assert "Inner" in Ole.all(file)
    assert Ole.read(file, "Short") == "abc"
    assert Ole.read(file, "Long") == long
    assert Ole.read(file, "Long", 5) == binary_part(long, 0, 5)
    assert Ole.read(file, "Empty") == ""
    assert Ole.read(file, "Inner") == nil
    assert Ole.read(file, "Pool") == nil
  end

  test "a damaged container is an error or shorter, never a crash or an endless loop" do
    whole = doc(extra: [{"1Table", "table"}])
    assert Ole.open("") == :error
    assert Ole.open(binary_part(whole, 0, 511)) == :error
    assert Ole.open(binary_part(whole, 0, 512)) == :error
    # Every sector is followed by itself.
    <<head::binary-size(512), _::binary-size(512), rest::binary>> = whole
    loop = for(n <- 0..127, into: "", do: <<n::little-32>>)
    with {:ok, file} <- Ole.open(head <> loop <> rest), do: Ole.read(file, "WordDocument")

    :rand.seed(:exsss, {1, 2, 3})

    for _ <- 1..400 do
      at = :rand.uniform(byte_size(whole)) - 1
      <<a::binary-size(^at), _, b::binary>> = whole
      Legacy.inspect("doc", a <> <<:rand.uniform(256) - 1>> <> b)
      Legacy.inspect("doc", binary_part(whole, 0, at))
    end
  end

  test "the type comes from the content and must fit the name" do
    assert Legacy.inspect("doc", doc()) == {:ok, Map.put(@plain, :type, "doc")}
    assert Legacy.inspect("xls", xls()) == {:ok, Map.put(@plain, :type, "xls")}
    assert Legacy.inspect("xls", xls(stream: "Book")) == {:ok, Map.put(@plain, :type, "xls")}
    assert Legacy.inspect("ppt", ppt()) == {:ok, Map.put(@plain, :type, "ppt")}
    assert {:ok, %{type: "rtf"}} = Legacy.inspect("doc", "{\\rtf1 text}")
    assert {:ok, %{type: "docx"}} = Legacy.inspect("doc", docx("x"))

    assert {:ok, %{type: "xlsx"}} =
             Legacy.inspect("xls", package("xl/workbook.xml", "<x/>"))

    assert {:ok, %{type: "html"}} =
             Legacy.inspect("doc", "\uFEFF \r\n<!DOCTYPE html><html><body>x</body></html>")

    # A workbook inside a text is part of the text.
    assert {:ok, %{type: "doc"}} =
             Legacy.inspect("doc", doc(extra: [{["ObjectPool", "_1", "Workbook"], "x"}]))

    for {ext, data} <- [
          {"doc", xls()},
          {"xls", doc()},
          {"ppt", doc()},
          {"xls", docx("x")},
          {"ppt", "{\\rtf1 text}"},
          {"doc", "%PDF-1.7"},
          {"doc", "plain text"},
          {"doc", ""},
          {"doc", ole([{"Other", "x"}])},
          {"doc", zip([{"a", "b"}])}
        ],
        do: assert(Legacy.inspect(ext, data) == :error)
  end

  test "a password is found in every format" do
    for {ext, data} <- [
          {"doc", doc(password: true)},
          {"xls", xls(password: true)},
          {"ppt", ppt(password: true)},
          {"doc", ole([{"EncryptedPackage", "x"}, {"EncryptionInfo", "x"}])}
        ],
        do: assert({:ok, %{protected: true}} = Legacy.inspect(ext, data))
  end

  test "macros are found in every format" do
    for {ext, data} <- [
          {"doc", doc(extra: [{["Macros", "VBA", "_VBA_PROJECT"], "x"}])},
          {"xls", xls(extra: [{["_VBA_PROJECT_CUR", "VBA", "dir"], "x"}])},
          # A sheet of the macros of Excel 4.
          {"xls", xls(sheet: 1)},
          {"ppt", ppt(macros: 1)},
          {"doc", docx("x", extra: [{"word/vbaProject.bin", "x"}])}
        ],
        do: assert({:ok, %{macros: true}} = Legacy.inspect(ext, data))

    assert {:ok, %{macros: false}} = Legacy.inspect("ppt", ppt(macros: 0))
    assert {:ok, %{macros: false}} = Legacy.inspect("xls", xls(sheet: 2))
  end
end
