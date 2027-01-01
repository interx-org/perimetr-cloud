defmodule PerimetrEdge.MixProject do
  use Mix.Project

  # No dependencies: whatever runs on a server in the internet is to be read here.
  def project do
    [
      app: :perimetr_edge,
      version: "0.1.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      releases: [perimetr_edge: [include_erts: true]],
      deps: []
    ]
  end

  def application do
    [mod: {PerimetrEdge.Application, []}, extra_applications: [:logger, :crypto, :ssl]]
  end
end
