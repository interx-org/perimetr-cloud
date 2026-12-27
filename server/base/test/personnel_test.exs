defmodule PerimetrBase.PersonnelTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.Personnel

  test "optional independent strings preserve significant zeroes, omissions and explicit clears" do
    assert Personnel.validate(%{}) == {:ok, %{}}

    data = %{
      "surname" => " Иванова ",
      "personnel_number" => "00042",
      "extension" => "0007",
      "given_name" => " "
    }

    assert {:ok, saved} = Personnel.validate(data)

    assert saved == %{
             "surname" => "Иванова",
             "personnel_number" => "00042",
             "extension" => "0007"
           }

    assert Personnel.validate(%{"surname" => ""}, saved) == {:ok, Map.delete(saved, "surname")}
  end

  test "real ISO dates and chronological order apply even across partial edits" do
    saved = %{
      "birth_date" => "2000-02-29",
      "hire_date" => "2020-12-31",
      "termination_date" => "2020-12-31"
    }

    assert Personnel.validate(saved) == {:ok, saved}

    for value <- [
          "1900-02-29",
          "2021-04-31",
          "0000-01-01",
          "2020-1-02",
          "2020-12-31T12:00",
          "2021-01-01"
        ] do
      assert Personnel.validate(%{"hire_date" => value}, saved) == :error
    end

    assert Personnel.validate(%{"birth_date" => "2020-12-31"}, saved) == :error

    assert Personnel.validate(%{"hire_date" => "", "termination_date" => "1999-01-01"}, saved) ==
             :error

    assert Personnel.validate(%{"termination_date" => "2020-01-01"}) ==
             {:ok, %{"termination_date" => "2020-01-01"}}
  end

  test "only bounded safe single-line text is accepted" do
    full = String.duplicate("я", 128)
    assert Personnel.validate(%{"max" => full}) == {:ok, %{"max" => full}}

    for value <- [
          full <> "a",
          "bad\t",
          "x\r\ny",
          "\u0000",
          "\u007f",
          "\u2028",
          "\u202e",
          <<255>>,
          1,
          nil,
          ["ok"],
          %{}
        ] do
      assert Personnel.validate(%{"max" => value}) == :error
    end

    for bad <- [nil, [], "", %{"name" => "test"}, %{"role" => "owner"}, %{"_unused_foo" => ""}] do
      assert Personnel.validate(bad) == :error
    end
  end

  test "an unsafe field does not discard other safe controls in a correction draft" do
    valid = %{"work_schedule" => "Вторая смена", "personnel_number" => "00010"}
    mixed = Map.merge(valid, %{"password" => "excluded", "max" => "bad\t", "telegram" => ["bad"]})
    assert Personnel.draft(mixed) == valid
    assert Personnel.validate(mixed) == :error
  end

  test "draft keeps incomplete known text but never credentials or arbitrary structure" do
    data = %{"hire_date" => "2020-02-3", "surname" => String.duplicate("ю", 150)}
    assert Personnel.draft(data) == data
    assert Personnel.draft(%{"password" => "secret"}) == nil
    assert Personnel.draft(%{"surname" => ["x"]}) == nil
    assert Personnel.draft(%{"max" => String.duplicate("a", 1025)}) == nil
  end
end
