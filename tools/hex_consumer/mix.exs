defmodule Telixir.HexConsumer.MixProject do
  use Mix.Project

  def project do
    [
      app: :telixir_hex_consumer,
      version: "0.0.0",
      elixir: "~> 1.20",
      deps: [
        {:telixir_test, System.fetch_env!("TELIXIR_CI_VERSION"), repo: "telixir_local"}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
