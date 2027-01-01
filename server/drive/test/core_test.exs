defmodule PerimetrDrive.CoreTest do
  use DriveQA.Scenarios
  use DriveQA.DataPlane
  use DriveQA.Outside

  defp build_drive do
    repo = DriveQA.Memory.start()
    DriveQA.Base.start(repo, "space")
    %{PerimetrDrive.new(repo, DriveQA.Base) | store: DriveQA.Memory}
  end

  # The store in memory takes what a person from outside sees from the plain rules of the
  # model, so about that this check says nothing: it would compare the model with itself.
  # It checks what the Drive works out on its own, which are the answers about rights:
  # viewers, openings, the preview of a move and who sees again what leaves the bin. What
  # is seen is checked in the real database, see base/test/drive_rights_test.exs.
  @tag timeout: 300_000
  test "after random steps the answers about rights are what the plain rules say" do
    DriveQA.Random.run(
      fn ->
        if :ets.whereis(DriveQA.Base) != :undefined, do: :ets.delete(DriveQA.Base)
        build_drive()
      end,
      3,
      40
    )
  end
end
