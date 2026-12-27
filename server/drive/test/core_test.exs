defmodule PerimetrDrive.CoreTest do
  use DriveQA.Scenarios
  use DriveQA.DataPlane

  defp build_drive do
    repo = DriveQA.Memory.start()
    DriveQA.Base.start(repo, "space")
    %{PerimetrDrive.new(repo, DriveQA.Base) | store: DriveQA.Memory}
  end
end
