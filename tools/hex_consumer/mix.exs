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
        | eqrcode(System.get_env("EQRCODE_VERSION"))
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp eqrcode(nil), do: []
  defp eqrcode(version), do: [{:eqrcode, version}]

  defp requirement, do: "~> " <> System.fetch_env!("TELIXIR_VERSION")
end
