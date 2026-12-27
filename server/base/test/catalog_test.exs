defmodule PerimetrBase.CatalogTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.Catalog

  test "all details are optional, canonical and bounded, including drafts" do
    for kind <- ~w(entities offices departments) do
      assert Catalog.validate(kind, %{}) == {:ok, %{}}
      assert Catalog.validate(kind, %{"phone" => " +123 "}) == {:ok, %{"phone" => "+123"}}

      for bad <- [nil, 1, %{}, [], <<255>>, "12\n34", "abc", String.duplicate("1", 257)] do
        assert {:error, "phone"} = Catalog.validate(kind, %{"phone" => bad})
      end

      for bad <- [
            nil,
            [],
            %{"role" => "manager"},
            %{"manager_id" => "0"},
            %{"manager_id" => "+1"}
          ] do
        assert {:error, _} = Catalog.validate(kind, bad)
      end

      assert is_nil(
               Catalog.draft(kind, %{"details" => %{"phone" => String.duplicate("x", 1025)}})
             )
    end

    assert {:ok, %{}} = Catalog.validate("entities", %{"email" => "  "})
    refute Catalog.valid_metadata?("entities", %{"email" => ""})
    refute Catalog.valid_metadata?("entities", %{"manager_id" => "1"})
    refute Catalog.valid_metadata?("offices", %{"city" => " City "})
  end

  test "fully blank browser groups save without introducing metadata" do
    for kind <- ~w(entities offices departments) do
      fields =
        for {_, group} <- Catalog.groups(kind), {key, _} <- group, into: %{} do
          {key, if(key in ~w(entity_ids office_ids), do: [""], else: "")}
        end

      assert {:ok, details} = Catalog.validate(kind, fields)
      assert Catalog.metadata(kind, details) == %{}
      assert Enum.all?(details, fn {_, v} -> v == [] end)
    end
  end

  test "entity forms distinguish individual and company identifiers, keep leading zeroes" do
    company = %{
      "entity_type" => "legal",
      "inn" => "0123456789",
      "kpp" => "1234AB789",
      "ogrn" => "1234567890123",
      "okpo" => "01234567",
      "registered_on" => "2024-02-29",
      "vat" => "yes",
      "status" => "archived",
      "site" => "https://qa.invalid"
    }

    person = %{
      "entity_type" => "ip",
      "inn" => "012345678901",
      "ogrnip" => "123456789012345",
      "okpo" => "0123456789"
    }

    for details <- [company, person],
        do: assert(Catalog.validate("entities", details) == {:ok, details})

    for {base, changes} <- [
          {company, person |> Map.take(["ogrnip"])},
          {person, Map.take(company, ["kpp"])},
          {person, Map.take(company, ["ogrn"])},
          {company, %{"inn" => "012345678A"}},
          {person, %{"inn" => "1234567890"}},
          {company, %{"okpo" => "1234567890"}},
          {company, %{"registered_on" => "2023-02-29"}},
          {company, %{"entity_type" => "other"}},
          {person, %{"site" => "https://user@qa.invalid"}},
          {company, %{"status" => "disabled"}},
          {company, %{"vat" => "maybe"}},
          {company, %{"email" => "wrong"}}
        ] do
      assert {:error, _} = Catalog.validate("entities", Map.merge(base, changes))
    end
  end

  test "VAT percentage is optional, bounded and distinct from exemption" do
    for rate <- ["0", "5", "7.5", "12,25", "100"] do
      fields = %{"vat_rate" => rate, "vat" => "yes"}
      assert {:ok, ^fields} = Catalog.validate("entities", fields)
    end

    assert {:ok, %{"vat_rate" => "0"}} = Catalog.validate("entities", %{"vat_rate" => "0"})

    for rate <- ["-1", "101", "100.01", "7.000", "10%", "1e1", "2,", "5 6"] do
      assert {:error, "vat_rate"} = Catalog.validate("entities", %{"vat_rate" => rate})
    end

    assert {:error, "vat_rate"} =
             Catalog.validate("entities", %{"vat" => "no", "vat_rate" => "0"})

    assert {:ok, %{"vat" => "no"}} =
             Catalog.validate("entities", %{"vat" => "no", "vat_rate" => ""})
  end

  test "three optional bank groups are structured and strictly bounded" do
    bank = %{
      "bank_1" => "Банк",
      "bic_1" => "000000001",
      "account_1" => String.duplicate("0", 20),
      "correspondent_1" => String.duplicate("1", 20),
      "bank_2" => "Второй",
      "account_2" => String.duplicate("2", 20)
    }

    assert Catalog.validate("entities", bank) == {:ok, bank}

    for {key, value} <- [
          {"bic_1", "12"},
          {"account_2", "invalid"},
          {"correspondent_1", "1"},
          {"bank_4", "extra"}
        ] do
      assert {:error, _} = Catalog.validate("entities", Map.put(bank, key, value))
    end
  end

  test "coordinates come in pairs, links are bounded sets, staff values are IDs" do
    office = %{
      "latitude" => "-90",
      "longitude" => "180.000",
      "timezone" => "Europe/Moscow",
      "site_type" => "warehouse",
      "entity_ids" => ["1", "2"],
      "manager_id" => "1"
    }

    assert Catalog.validate("offices", office) == {:ok, office}

    for {key, value} <- [
          {"latitude", ""},
          {"longitude", "-180.00001"},
          {"latitude", "90.0001"},
          {"latitude", "1e2"},
          {"timezone", "unknown"},
          {"site_type", "unknown"},
          {"entity_ids", ["1", "1"]},
          {"entity_ids", ["-1"]},
          {"entity_ids", "1"},
          {"entity_ids", Enum.map(1..65, &to_string/1)}
        ] do
      assert {:error, _} = Catalog.validate("offices", Map.put(office, key, value))
    end

    for key <- ~w(parent_id manager_id deputy_id extension email) do
      assert {:error, _} = Catalog.validate("departments", %{key => "abc"})
    end

    assert {:error, _} = Catalog.validate("departments", %{"office_ids" => [%{}]})
  end

  test "LiveView draft keeps incomplete fields and checkbox sentinels, excluding change markers" do
    fields = %{
      "name" => "Черновик",
      "entity_id" => "1",
      "details" => %{
        "latitude" => "-",
        "entity_ids" => ["", "2"],
        "city" => "Город"
      }
    }

    raw = put_in(fields, ["details", "_unused_city"], "")
    assert Catalog.draft("offices", raw) == fields
    assert Catalog.draft("offices", put_in(raw, ["details", "city"], %{})) == nil

    assert {:ok, %{"entity_ids" => ["2"]}} =
             Catalog.validate("offices", %{"entity_ids" => ["", "2"]})

    assert {:ok, %{"office_ids" => []}} = Catalog.validate("departments", %{"office_ids" => [""]})
    assert {:error, _} = Catalog.validate("departments", %{"office_ids" => ["1", ""]})
  end

  test "walk terminates at roots and rejects both direct and indirect cycles" do
    parents = %{"1" => "2", "2" => "3", "4" => "5", "5" => "4"}
    assert Catalog.acyclic?(parents, "1")
    refute Catalog.acyclic?(parents, "4")
    refute Catalog.acyclic?(Map.put(parents, "3", "1"), "1")
    refute Catalog.acyclic?(Map.put(parents, "3", "3"), "1")
  end
end
