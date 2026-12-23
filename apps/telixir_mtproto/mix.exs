defmodule Telixir.MTProto.MixProject do
  use Mix.Project

  @version "0.3.1"
  @source_url "https://github.com/vasilemosanGMAIL/telixir"

  def project do
    [
      app: :telixir_mtproto,
      version: @version,
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "MTProto 2.0 in pure Elixir: auth keys, AES-IGE, transports and the encrypted session.",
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
      # :public_key (OTP) reads the PEM keys of CDN DCs (Telixir.MTProto.Crypto.RSA.from_pem/1).
      extra_applications: [:logger, :crypto, :public_key]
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
      source_url_pattern:
        "#{@source_url}/blob/v#{@version}/apps/telixir_mtproto/%{path}#L%{line}",
      extras: ["README.md"]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ex_doc, "~> 0.40", only: [:dev, :test], runtime: false},
      sibling(:telixir_tl),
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
