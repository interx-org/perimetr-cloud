defmodule PerimetrBase.PositionTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.Position

  test "name-only templates are active, with no default proposals" do
    assert Position.validate(%{"name" => "  Мастер  "}) ==
             {:ok, "Мастер", %{"status" => "active", "proposals" => []}}

    for name <- [nil, "", "   ", "a\nb", "a\0", <<255>>, [], String.duplicate("я", 129)] do
      assert :error = Position.validate(%{"name" => name})
    end
  end

  test "normalizes multiline text and full form proposals without interpreting markup" do
    details = %{
      "category" => "  ",
      "responsibilities" => " Заказы ",
      "instruction" => " <b>Текст</b>\r\nПункт 2\n",
      "status" => "archived",
      "proposals" => ["", "all_contacts", "office_contacts"]
    }

    assert {:ok, "А", data} = Position.validate(%{"name" => "А", "details" => details})

    assert data == %{
             "responsibilities" => "Заказы",
             "instruction" => "<b>Текст</b>\nПункт 2",
             "status" => "archived",
             "proposals" => ~w(office_contacts all_contacts)
           }

    assert Position.validate(%{"name" => "А", "details" => data}) == {:ok, "А", data}

    assert {:ok, _, %{"proposals" => []}} =
             Position.validate(%{"name" => "А", "details" => %{"proposals" => [""]}})
  end

  test "rejects invalid shapes, fabricated capabilities and control characters" do
    for bad <- [
          nil,
          [],
          %{"role" => "manager"},
          %{"status" => "inactive"},
          %{"category" => "A\nB"},
          %{"instruction" => <<255>>},
          %{"instruction" => "A\0"},
          %{"responsibilities" => %{}},
          %{"instruction" => String.duplicate("x", 4097)},
          %{"proposals" => "all_contacts"},
          %{"proposals" => ["owner"]},
          %{"proposals" => ["all_contacts", "all_contacts"]},
          %{"proposals" => ["drive"]}
        ] do
      assert :error = Position.validate(%{"name" => "А", "details" => bad})
    end
  end

  test "review is bound to one current active template even with no proposals" do
    template = %{
      "id" => 12,
      "catalog_version" => "3",
      "details" => %{"status" => "active", "proposals" => []}
    }

    assert Position.review(template, ["12:3"]) == :ok
    assert Position.review(template, nil) == :position_review

    for other <- ["yes", ["12:2"], ["11:3"], ["12:3", "12:3"], [], %{}] do
      assert Position.review(template, other) == :stale
    end

    archived = put_in(template, ["details", "status"], "archived")
    assert Position.review(archived, ["12:3"]) == :stale
  end

  test "drafts retain incomplete allowed controls only" do
    data = %{"instruction" => "line 1\n  ", "proposals" => ["", "all_contacts"]}

    assert Position.draft(%{"name" => " ", "password" => "excluded", "details" => data}) ==
             %{"name" => " ", "details" => data}

    refute Position.draft(%{"details" => %{"role" => "owner"}})
    refute Position.draft(%{"details" => %{"instruction" => String.duplicate("x", 20000)}})
  end
end
