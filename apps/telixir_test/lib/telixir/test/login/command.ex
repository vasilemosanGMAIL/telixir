defmodule Telixir.Test.Login.Command do
  @moduledoc false

  @doc """
  The shell command that logs `account` in, for messages. It names the Mix environment that's
  running: that's where the package and the account's config are, and it may be `:dev` only.
  """
  @spec text(atom()) :: String.t()
  def text(account), do: prefix(mix_running?()) <> "mix telixir.login #{account}"

  # The check is for releases, which have no Mix: this clause runs only when Mix does.
  # credo:disable-for-next-line Credo.Check.Warning.MixEnv
  defp prefix(true), do: "MIX_ENV=#{Mix.env()} "
  defp prefix(false), do: ""

  # Mix.env/0 fails without Mix (in a release, say). It's read when the message is made: when
  # the package compiles as a dependency, it's :prod.
  defp mix_running?, do: List.keymember?(Application.started_applications(), :mix, 0)
end
