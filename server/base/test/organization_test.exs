defmodule PerimetrBase.OrganizationTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.Organization

  @minimal %{"name" => "  Организация  ", "version" => "1"}

  test "legacy organization language and literal Russian data round trip unchanged" do
    fields = Map.merge(@minimal, %{"language" => "kk", "activity" => "Сотрудники"})
    assert {:ok, "Организация", 1, metadata} = Organization.validate(fields)
    assert metadata["language"] == "kk"
    assert metadata["activity"] == "Сотрудники"
    assert Organization.valid_metadata?(metadata)
  end

  test "only the name and edit version are required, metadata never contains identity" do
    assert {:ok, "Организация", 1, metadata} = Organization.validate(@minimal)
    assert metadata["language"] == "ru"
    assert metadata["working_days"] == []
    refute Map.has_key?(metadata, "name")
    refute Map.has_key?(metadata, "version")
    assert Organization.valid_metadata?(metadata)
    refute Organization.valid_metadata?(Map.put(metadata, "name", "Копия"))
    refute Organization.valid_metadata?(Map.put(metadata, "site", "file:///test"))
    refute Organization.valid_metadata?(nil)
  end

  test "site is optional but a URL requires a host" do
    for url <- ["https://", "http:///foo", "https://:8888"] do
      assert {:error, "site"} = Organization.validate(Map.put(@minimal, "site", url))
    end
  end

  test "normalize contacts and order the working week" do
    params =
      Map.merge(@minimal, %{
        "domain" => " Org.Example ",
        "site" => "https://org.example/company?a=1",
        "email" => "Office+qa@org.example",
        "phone" => "+7 (000) 123-45-67",
        "working_days" => ["5", "1"],
        "work_start" => "08:30",
        "work_end" => "17:00",
        "currency" => "RUB",
        "timezone" => "Europe/Moscow",
        "activity" => "  Логистика "
      })

    assert {:ok, _, _, data} = Organization.validate(params)
    assert data["domain"] == "org.example"
    assert data["working_days"] == ["1", "5"]
    assert data["activity"] == "Логистика"
    assert Organization.valid_metadata?(data)
  end

  test "reject malformed values, unsafe URLs, invalid choices and ambiguous hours" do
    for {key, values} <- [
          {"name", [" ", <<255>>, String.duplicate("я", 129), ["test"], "имя\0"]},
          {"version", ["", "-1", "0", "01", "2x", 1, nil, "99999999999999999999"]},
          {"activity", ["a\nb", %{}, String.duplicate(" ", 257)]},
          {"country", [<<0>>, ["ru"]]},
          {"site",
           [
             "//test.invalid",
             "javascript:alert(1)",
             "https://a:b@org.example",
             "http://a b.example",
             "https://org.example:99999",
             "ftp://org.example"
           ]},
          {"domain",
           ["-org.example", "a..b", "https://org.example", "user@test.example", "x.example:80"]},
          {"email", ["local", "a@@b.com", "a b@c.org", "a@b..c"]},
          {"phone", ["abc", "++++", "123<script>"]},
          {"timezone", ["Mars/Unknown", "../UTC"]},
          {"language", ["unknown"]},
          {"currency", ["XYZ", "123"]},
          {"working_days", ["1", ["1", "1"], ["0"], ["8"], [%{}]]},
          {"work_start", ["09:00"]},
          {"work_end", ["18:00"]}
        ],
        value <- values do
      assert {:error, ^key} = Organization.validate(Map.put(@minimal, key, value))
    end

    for {from, to} <- [
          {"9:00", "17:00"},
          {"09:60", "18:00"},
          {"18:00", "17:00"},
          {"09:00", "09:00"},
          {"09:00", "24:00"}
        ] do
      assert {:error, _} =
               Organization.validate(
                 Map.merge(@minimal, %{"work_start" => from, "work_end" => to})
               )
    end
  end
end
