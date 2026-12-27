defmodule PerimetrBase.StructureTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.Structure

  @saved %{
    "entity_id" => "8",
    "primary_office_id" => "7",
    "supervisor_id" => "1",
    "extra_department_ids" => ["2", "11"]
  }

  test "partial edits preserve omitted fields and explicit blanks clear only selected links" do
    assert {:ok, @saved} == Structure.validate(%{}, @saved, ["7"], "3")

    assert {:ok, %{@saved | "entity_id" => "", "extra_department_ids" => []}} ==
             Structure.validate(
               %{"entity_id" => "", "extra_department_ids" => [""]},
               @saved,
               ["7"],
               "3"
             )

    assert {:ok, @saved} ==
             Structure.validate(
               %{@saved | "extra_department_ids" => ["", "11", "2"]},
               %{},
               ["7"],
               ""
             )
  end

  test "membership and primary department constraints apply even on omission" do
    assert {:error, :primary_office} == Structure.validate(%{}, @saved, ["8"], "")
    assert {:error, :extra_department} == Structure.validate(%{}, @saved, ["7"], "11")

    assert {:ok, %{"primary_office_id" => ""}} =
             Structure.validate(%{"primary_office_id" => ""}, @saved, [], "")
  end

  test "strict positive decimal ids, shapes, sentinel and set size" do
    for bad <- [
          nil,
          0,
          "0",
          "+1",
          "-1",
          "01",
          " 1",
          "1\n",
          "а",
          "1234567890123456789",
          ["1"],
          %{},
          <<255>>
        ],
        key <- ~w(entity_id primary_office_id supervisor_id) do
      assert {:error, :structure_invalid} == Structure.validate(%{key => bad}, %{}, [], "")
    end

    for bad <- [
          "1",
          ["", ""],
          ["1", ""],
          ["3", "3"],
          ["01"],
          [["1"]],
          [nil],
          %{},
          Enum.map(1..65, &to_string/1)
        ] do
      assert {:error, :structure_invalid} ==
               Structure.validate(%{"extra_department_ids" => bad}, %{}, [], "")
    end

    for bad <- [nil, "x", [], %{"role" => "manager"}, %{"_unused_entity_id" => ""}] do
      assert {:error, :structure_invalid} == Structure.validate(bad, %{}, [], "")
    end

    assert {:ok, _} =
             Structure.validate(
               %{"extra_department_ids" => ["" | Enum.map(1..64, &to_string/1)]},
               %{},
               [],
               ""
             )
  end

  test "self, indirect and disconnected cycles fail while chains ending at owner or unassigned pass" do
    assert Structure.acyclic?(%{2 => 1, 3 => 2, 4 => 3, 5 => nil, 6 => 3})
    refute Structure.acyclic?(%{2 => 2})
    refute Structure.acyclic?(%{2 => 1, 3 => 4, 4 => 5, 5 => 3})
    refute Structure.acyclic?(%{2 => 3, 3 => 4, 4 => 3})
  end

  test "invalid controls do not erase safe draft siblings or echo arbitrary input" do
    assert %{"entity_id" => "8", "extra_department_ids" => ["2"]} ==
             Structure.draft(%{
               "entity_id" => "8",
               "supervisor_id" => "<unsafe>",
               "extra_department_ids" => ["", "2"],
               "password" => "never"
             })

    assert %{} == Structure.draft(["bad"])
  end

  test "keep an over-limit checkbox draft so the owner can remove individual selections" do
    ids = Enum.map(1..65, &to_string/1)
    changes = %{"extra_department_ids" => ["" | ids]}
    assert {:error, :structure_invalid} = Structure.validate(changes, %{}, [], "")
    assert %{"extra_department_ids" => ^ids} = Structure.draft(changes)
  end
end
