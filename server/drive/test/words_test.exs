defmodule PerimetrDrive.WordsTest do
  use ExUnit.Case, async: true
  alias PerimetrDrive.Words

  test "a text becomes plain words, a number inside a designation is a word of its own" do
    assert Words.index("Счёт № INV-2026/0042, ООО «Василёк»").plain ==
             "счет inv 2026 0042 ооо василек"

    # The dictionary for Turkish needs the letters that are folded for the comparison.
    turkish = Words.index("İŞ sözleşmesi, IŞIK Kitabı")
    assert turkish.plain == "is sozlesmesi isik kitabi"
    assert "sözleşmesi" in turkish.latin and "kitabı" in turkish.latin
    assert Words.index("АБ123 от 5 мая").pieces == ["аб", "123"]
    # A soft hyphen is invisible, and nobody looks for a kilometre of base64.
    assert Words.index("дого\u00ADвор " <> String.duplicate("x", 5000)).plain == "договор"
    assert Words.index("\u0000\u0007 … —").plain == ""
  end

  test "a question is a list of words, only a designation stays together" do
    assert words("договоры  Аренды") == [["договоры"], ["аренды"]]
    assert words("INV-2026/0042") == [["inv", "2026", "0042"]]
    assert words("бизнес-план") == [["бизнес"], ["план"]]
    assert words("«Василёк», василек") == [["василек"]]
    assert words("%'_") == []
    assert length(Words.ask(Enum.map_join(1..60, " ", &"с#{&1}а"))) == 12
  end

  defp words(text), do: Enum.map(Words.ask(text), & &1.words)

  # What the dictionaries of PostgreSQL answer.
  @stems %{
    "договоры" => ["договор"],
    "аренды" => ["аренд"],
    "день" => ["ден"],
    "и" => :stop,
    "kitabi" => ["kitap"]
  }

  test "a word is found by its beginning or by its stem, a designation only as it is" do
    assert [%{query: "'договоры':* | 'договор'", name: "договоры|договор"}] = plan("договоры")
    # A stem of three letters is in too many names.
    assert [%{query: "'день':* | 'ден'", name: "день"}] = plan("день")
    assert [%{query: "'inv' <-> '2026' <-> '0042':*", name: name}] = plan("INV-2026/0042")
    assert "inv-2026_0042.pdf" =~ Regex.compile!(name, "u")
    refute "inv-2026.pdf" =~ Regex.compile!(name, "u")
    # One letter begins half of all words.
    assert [%{query: "'5'"}] = plan("5")
  end

  test "words like «и» do not narrow a question, unless there is nothing else" do
    assert [%{query: "'договоры':*" <> _}] = plan("и договоры")
    assert [%{query: "'и'"}] = plan("и")
  end

  test "signs without a word are looked for in names, literally" do
    assert [%{query: nil, name: name}] = plan("'_%")
    assert "a'_%b" =~ Regex.compile!(name, "u")
    refute "abc" =~ Regex.compile!(name, "u")
  end

  defp plan(text), do: Words.plan(text, @stems)

  test "an extract shows the words in their sentence and keeps the text as it was" do
    body = String.duplicate("Пустая строка. ", 40) <> "Подписан Договор\n аренды <b>офиса</b> 17."
    parts = Words.extract(body, plan("договоры аренды"))
    assert for({:hit, t} <- parts, do: t) == ["Договор", "аренды"]
    text = Enum.map_join(parts, &elem(&1, 1))
    assert text =~ "Подписан Договор аренды <b>офиса</b> 17."
    assert String.starts_with?(text, "…")
    assert String.length(text) < 330

    assert [{:text, _}, {:hit, "INV-2026/0042"}, {:text, _}] =
             Words.extract("счёт INV-2026/0042 оплачен", plan("inv-2026/0042"))

    assert [{:text, "к "}, {:hit, "Василёк"}] = Words.extract("к Василёк", plan("василек"))
    assert [{:hit, "KITABI"}, {:text, " al"}] = Words.extract("KITABI al", plan("kitabi"))
    # The match may be a form that is not recognised here. Then the beginning is shown.
    assert Words.extract("совсем другое", plan("договоры")) == [{:text, "совсем другое"}]
    assert Words.extract("", plan("договоры")) == []
  end

  test "an extract of a long text without spaces stays short" do
    body = String.duplicate("а", 20_000) <> " договор " <> String.duplicate("б", 20_000)
    text = body |> Words.extract(plan("договоры")) |> Enum.map_join(&elem(&1, 1))
    assert text =~ "договор"
    assert String.length(text) < 330
  end

  test "parts end between words and lose nothing" do
    text = Enum.map_join(1..3000, " ", &"слово#{&1}")
    parts = Words.parts(text, 4096)
    assert length(parts) > 5
    assert Enum.all?(parts, &(byte_size(&1) <= 4096 and String.valid?(&1)))
    assert parts |> Enum.join(" ") |> String.split() == String.split(text)

    solid = String.duplicate("ж", 5000)
    assert solid |> Words.parts(4096) |> Enum.join() == solid
    assert Words.parts("", 4096) == []
    assert Words.parts(" \n ", 4096) == []
  end
end
