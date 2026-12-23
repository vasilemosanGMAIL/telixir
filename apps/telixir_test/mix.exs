defmodule Telixir.Test.MixProject do
  use Mix.Project

  @version "0.3.1"
  @source_url "https://github.com/vasilemosanGMAIL/telixir"

  def project do
    [
      app: :telixir_test,
      version: @version,
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "Tests of Telegram bots from ExUnit: offline on a fake Telegram, or live with a real account.",
      package: package(),
      source_url: @source_url,
      docs: docs(),
      test_coverage: [summary: [threshold: 90]],
      test_ignore_filters: [&String.starts_with?(&1, "test/support/")]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      mod: {Telixir.Test.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp package do
    [
      files: ~w(lib mix.exs README.md LICENSE NOTICE),
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      }
    ]
  end

  # The package's own pages on hexdocs.pm. The root mix.exs builds one site for all four.
  defp docs do
    [
      main: "readme",
      # This app's folder in the repository, at the tag of this version.
      source_url_pattern: "#{@source_url}/blob/v#{@version}/apps/telixir_test/%{path}#L%{line}",
      extras: ["README.md"]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ex_doc, "~> 0.40", only: [:dev, :test], runtime: false},
      sibling(:telixir),
      # Draws the QR code of `mix telixir.login`: pure Elixir (no NIF), and optional, so a
      # project that logs in by phone doesn't need it.
      {:eqrcode, "~> 0.2.1 or ~> 0.3.0", optional: true},
      {:sobelow, "~> 0.18", only: [:dev, :test], runtime: false}
    ]
  end

  # Hex takes only versioned dependencies. TELIXIR_PUBLISH=1 is for building and publishing the
  # packages (CONTRIBUTING.md, "Releasing"); everything else uses the umbrella's own apps.
  defp sibling(app) do
    if System.get_env("TELIXIR_PUBLISH") == "1",
      do: {app, "~> #{@version}"},
      else: {app, in_umbrella: true}
  end
end
