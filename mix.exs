defmodule TelixirUmbrella.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      name: "Telixir",
      version: "0.3.0",
      source_url: "https://github.com/vasilemosanGMAIL/telixir",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      dialyzer: dialyzer(),
      docs: docs()
    ]
  end

  def cli do
    envs = [:precommit, :"ci.static", :"ci.test", :"ci.dialyzer", :"test.e2e"]
    [preferred_envs: Enum.map(envs, &{&1, :test})]
  end

  # Root deps are dev/test tooling only (`runtime: false`); they never ship with the library,
  # so the no-NIF rule in CLAUDE.md (which covers runtime deps) doesn't apply to them.
  defp deps do
    [
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: [:dev, :test], runtime: false},
      # Benchmarks in bench/ run from the root: `mix run bench/<name>.exs`.
      {:benchee, "~> 1.5", only: :dev}
      # EQRCode (the QR codes of `mix telixir.login` and live_login.exs --qr) is an optional
      # dependency of apps/telixir_test.
    ]
  end

  defp dialyzer do
    [
      plt_core_path: "priv/plts",
      plt_local_path: "priv/plts",
      plt_add_apps: [:ex_unit, :mix],
      flags: [
        :error_handling,
        :extra_return,
        :missing_return,
        :unmatched_returns,
        :underspecs,
        :unknown
      ],
      list_unused_filters: true
    ]
  end

  # Public modules first, by topic; the internals (Telixir.Client.*, MTProto.*) last, in groups of
  # their own, so the sidebar shows what users call.
  defp docs do
    [
      main: "readme",
      extras: [
        "README.md",
        "guides/accounts-and-storage.md",
        "guides/messages.md",
        "guides/bots.md",
        "guides/dialogs.md",
        "guides/phoenix.md",
        "guides/testing.md",
        "guides/protocol-support.md",
        "guides/migrating.md",
        "guides/upgrading.md",
        "guides/updating-the-tl-layer.md",
        "bench/RESULTS.md": [title: "Benchmark results"],
        "CHANGELOG.md": [],
        "CONTRIBUTING.md": [title: "Contributing"],
        "SECURITY.md": [title: "Security"],
        LICENSE: [title: "License"]
      ],
      groups_for_extras: [Guides: ~r{^guides/}],
      groups_for_modules: [
        Client: [
          Telixir,
          Telixir.Auth,
          Telixir.Auth.CodeSent,
          Telixir.Auth.QrCode,
          Telixir.Peer,
          Telixir.Error,
          Telixir.Telemetry
        ],
        "Messages and chats": [
          Telixir.Message,
          Telixir.Text,
          Telixir.Entity,
          Telixir.Photo,
          Telixir.Document,
          Telixir.Contact,
          Telixir.Location,
          Telixir.Button,
          Telixir.Callback,
          Telixir.CallbackAnswer,
          Telixir.Deleted,
          Telixir.Chat,
          Telixir.ChatInfo,
          Telixir.User,
          Telixir.Dialog
        ],
        "Groups and members": [Telixir.Member, Telixir.MemberUpdate, Telixir.Invite],
        "Updates and conversations": [Telixir.Handler, Telixir.Conversation],
        Storage: [
          Telixir.Storage,
          Telixir.Session,
          Telixir.Storage.File,
          Telixir.Storage.Memory,
          Telixir.Storage.String,
          Telixir.Storage.Data,
          Telixir.Storage.Peer
        ],
        "Testing bots": ~r/^Telixir\.Test(?!\.Fake\.)/,
        "TL schema": ~r/^Telixir\.TL/,
        "Internals: client": [~r/^Telixir\.Client/],
        "Internals: fake Telegram": ~r/^Telixir\.Test\.Fake\./,
        "Internals: MTProto": ~r/^Telixir\.MTProto/
      ]
    ]
  end

  defp aliases do
    [
      # CI runs the three parts of precommit as parallel jobs.
      precommit: ["ci.static", "ci.test", "ci.dialyzer"],
      "ci.static": static_checks(),
      "ci.test": ["test --warnings-as-errors --cover"],
      "ci.dialyzer": ["dialyzer"],
      # Telegram test DCs only; excluded from the default `mix test` (see test_helper.exs).
      "test.e2e": ["test --only telegram_e2e"],
      # The live suite: real Telegram, your own account (see apps/telixir_test/live/run.exs).
      "test.live": ["run apps/telixir_test/live/run.exs"]
    ]
  end

  defp static_checks do
    [
      "compile --warnings-as-errors --all-warnings",
      "format --check-formatted",
      "deps.unlock --check-unused",
      "xref graph --label compile-connected --fail-above 0",
      &xref_cycles/1,
      "credo --strict",
      # Per app: Sobelow can't scan an umbrella root, and its --root flag crashes on Windows paths.
      "cmd mix sobelow --private --skip --exit low",
      &hex_audit/1,
      "deps.audit",
      "docs --warnings-as-errors"
    ]
  end

  # A second `xref` in the same alias is skipped (Mix runs a task once per invocation), so rerun it.
  defp xref_cycles(_args) do
    Mix.Task.rerun("xref", ["graph", "--format", "cycles", "--fail-above", "0"])
  end

  # Hex tasks aren't loaded inside aliases, so run the audit (retired packages) as a subprocess.
  defp hex_audit(_args) do
    case Mix.shell().cmd("mix hex.audit") do
      0 -> :ok
      status -> Mix.raise("mix hex.audit failed (exit #{status})")
    end
  end
end
