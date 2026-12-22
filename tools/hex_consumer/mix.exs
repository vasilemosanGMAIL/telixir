defmodule Telixir.HexConsumer.MixProject do
  use Mix.Project

  # A new project that installs the packages as the README says (see tools/packages.sh).
  def project do
    [
      app: :telixir_hex_consumer,
      version: "0.0.0",
      elixir: "~> 1.18",
      deps: [
        {:telixir, requirement()},
        {:telixir_test, requirement()}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp requirement, do: "~> " <> System.fetch_env!("TELIXIR_VERSION")
end
