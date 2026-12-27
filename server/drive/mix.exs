defmodule PerimetrDrive.MixProject do
  use Mix.Project

  def project do
    [
      app: :perimetr_drive,
      version: "0.1.0-qa.1",
      elixir: "~> 1.14",
      deps: [],
      test_ignore_filters: [~r{^test/(fixtures|support|parent)/}]
    ]
  end

  def application, do: [extra_applications: [:crypto]]
end
