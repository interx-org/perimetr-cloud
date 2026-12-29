defmodule PerimetrCloud.PlaceTest do
  # On Windows the programs and the data are in different folders: the service
  # must not be able to change its own programs.
  use ExUnit.Case, async: true
  alias PerimetrCloud.{Refused, Runtime}

  setup do
    top =
      System.tmp_dir!() |> Path.join("place-" <> PerimetrCloud.Files.random(4)) |> Path.expand()

    package = Path.join(top, "programs/releases/0123456789ab")
    data = Path.join(top, "data")
    for path <- [package, data], do: File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(top) end)
    %{top: top, package: package, data: data}
  end

  test "the data is beside the releases unless the host names its folder", c do
    assert Runtime.home!(c.package, nil) == Path.join(c.top, "programs")
    assert Runtime.home!(c.package, c.data) == c.data
  end

  test "a folder that is missing, relative or shared with the programs is refused", c do
    programs = Path.join(c.top, "programs")

    for wrong <- ["", "data", Path.join(c.top, "missing"), programs, c.package, c.top] do
      assert_raise Refused, fn -> Runtime.home!(c.package, wrong) end
    end
  end
end
