defmodule PerimetrBase.MixProject do
  use Mix.Project

  def project do
    [
      app: :perimetr_base,
      version: "0.2.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      releases: [perimetr_base: [include_erts: true]],
      deps: [
        {:perimetr_drive, "== 0.1.0-qa.1", path: "../drive"},
        {:bandit, "1.15.0"},
        {:plug, "1.21.0"},
        {:plug_crypto, "2.2.1"},
        {:phoenix_html, "4.4.0"},
        {:phoenix, "1.8.19"},
        {:phoenix_live_view, "1.2.18"},
        {:ecto_sql, "~> 3.13"},
        {:postgrex, "~> 0.21"},
        {:jason, "1.4.5"},
        {:mint, "1.12.1"},
        {:mint_web_socket, "1.0.6"}
      ]
    ]
  end

  def application do
    [mod: {PerimetrBase.Application, []}, extra_applications: [:logger, :crypto, :ssl, :xmerl]]
  end
end
