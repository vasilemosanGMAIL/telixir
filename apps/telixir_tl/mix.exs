defmodule Telixir.TL.MixProject do
  use Mix.Project

  @version "0.3.2"
  @source_url "https://github.com/vasilemosanGMAIL/telixir"

  def project do
    [
      app: :telixir_tl,
      version: @version,
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "TL schema parser and compile-time binary codecs for Telegram's API (MTProto type language).",
      package: package(),
      source_url: @source_url,
      docs: docs(),
      test_coverage: [summary: [threshold: 90]],
      # Support files are loaded by test_helper.exs, not run as tests.
      test_ignore_filters: [&String.starts_with?(&1, "test/support/")]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp package do
    [
      files: ~w(lib schema mix.exs README.md LICENSE NOTICE),
      licenses: ["Apache-2.0", "BSL-1.0"],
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
      source_url_pattern: "#{@source_url}/blob/v#{@version}/apps/telixir_tl/%{path}#L%{line}",
      extras: ["README.md"]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ex_doc, "~> 0.40", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.18", only: [:dev, :test], runtime: false},
      {:stream_data, "~> 1.2", only: :test}
    ]
  end
end
