defmodule PerimetrBase.DriveWireTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.DriveWire, as: W

  test "decode exactly once, reject aliases and unsafe components" do
    assert {:ok, ["ё #&%", "a+b"]} = W.path("/dav/%D0%B5%CC%88%20%23%26%25/a+b/")
    assert W.href(["ё #&%", "a+b"], false) == "/dav/%D1%91%20%23%26%25/a%2Bb"

    for bad <- ["%00", ".", "%2E%2e", "%2f", "a%5Cb", "%ff", "a//b", "%", "%zz", "x?y"] do
      assert {:error, _} = W.path("/dav/" <> bad)
    end
  end

  test "reject entities, shared locks and ambiguous or negated If syntax" do
    assert :ok = W.xml("<D:propfind xmlns:D=\"DAV:\"><D:allprop/></D:propfind>", :propfind)

    assert {:error, _} =
             W.xml("<!DOCTYPE x [<!ENTITY foo 'a'>]><propfind>&foo;</propfind>", :propfind)

    assert {:error, _} = W.xml("<lockinfo><shared/><write/></lockinfo>", :lock)
    token = "opaquelocktoken:" <> String.duplicate("a", 48)
    assert {:ok, ^token} = W.if_token("(<#{token}>)")

    for invalid <- ["(Not <#{token}>)", "(<#{token}>) (<> )", "<#{token}>"] do
      assert {:error, _} = W.if_token(invalid)
    end
  end

  test "one strict If list per tagged resource, including temporary saves" do
    token = "opaquelocktoken:" <> String.duplicate("a", 48)
    tag = ~s("#{String.duplicate("a", 32)}-2")
    parse = fn header -> W.conditions(header, "/dav/a", "/dav/b", &Function.identity/1) end
    assert {:ok, %{token: ^token}} = parse.("(<#{token}>)")

    assert {:ok, %{match: ^tag, destination_token: ^token}} =
             parse.("</dav/a> ([#{tag}]) </dav/b> (<#{token}>)")

    assert {:ok, %{destination_match: ^tag}} = parse.("</dav/b> ([#{tag}])")

    for value <- [
          "(Not <#{token}>)",
          "</dav/c> (<#{token}>)",
          "</dav/b> (<#{token}>) ([])",
          "</dav/a> (<#{token}>) </dav/a> ([#{tag}])",
          "(<#{token}>) garbage"
        ] do
      assert {:error, _} = parse.(value)
    end
  end
end
