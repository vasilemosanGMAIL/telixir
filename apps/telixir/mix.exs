defmodule Telixir.MixProject do
  use Mix.Project

  @version "0.3.1"
  @source_url "https://github.com/vasilemosanGMAIL/telixir"

  def project do
    [
      app: :telixir,
      version: @version,
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "A Telegram client for user accounts and bots, over native MTProto: no NIFs and no sidecar.",
      package: package(),
      source_url: @source_url,
      docs: docs(),
      # Application.start/2 runs before cover starts, so it can never be counted.
      test_coverage: [summary: [threshold: 90], ignore_modules: [Telixir.Client.Application]],
      # Support files are loaded by test_helper.exs, not run as tests.
      test_ignore_filters: [&String.starts_with?(&1, "test/support/")]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :crypto] ++ test_applications(Mix.env()),
      mod: {Telixir.Client.Application, []}
    ]
  end

  # The fake servers in the tests generate an RSA key pair.
  defp test_applications(:test), do: [:public_key]
  defp test_applications(_env), do: []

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

  # The package's own pages on hexdocs.pm: the introduction and guides of the whole project.
  # The root mix.exs builds one site for all four packages.
  defp docs do
    [
      main: "readme",
      source_url_pattern: &source_url/2,
      extras:
        ["../../README.md"] ++
          Path.wildcard("../../guides/*.md") ++
          [
            "../../bench/RESULTS.md": [title: "Benchmark results"],
            "../../CHANGELOG.md": [],
            "../../CONTRIBUTING.md": [title: "Contributing"],
            "../../SECURITY.md": [title: "Security"],
            "../../LICENSE": [title: "License"]
          ],
      groups_for_extras: [Guides: ~r{guides/}]
    ]
  end

  # At the tag of this version. The guides are outside this app's folder.
  defp source_url("../../" <> path, line), do: repository_url(path, line)
  defp source_url(path, line), do: repository_url("apps/telixir/#{path}", line)
  defp repository_url(path, line), do: "#{@source_url}/blob/v#{@version}/#{path}#L#{line}"

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ex_doc, "~> 0.40", only: [:dev, :test], runtime: false},
      sibling(:telixir_tl),
      sibling(:telixir_mtproto),
      # The `[:telixir, ...]` events (Telixir.Telemetry): the standard the BEAM's metrics and tracing
      # tools attach to. Pure Erlang, no NIF and no dependencies of its own.
      {:telemetry, "~> 1.3"},
      {:sobelow, "~> 0.18", only: [:dev, :test], runtime: false},
      {:stream_data, "~> 1.2", only: :test}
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
