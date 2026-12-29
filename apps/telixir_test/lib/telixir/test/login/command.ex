defmodule Telixir.Test.Login.Command do
  @moduledoc false

  @doc """
  How to log `account` in, for messages. The Mix environment is the user's choice (dev, test,
  uat...), so it's described, not named: Mix knows the task only where the package is.
  """
  @spec text(atom()) :: String.t()
  def text(account) do
    "`mix telixir.login #{account}`, in the Mix environment of your choice (MIX_ENV) that has " <>
      "telixir_test and this account's config"
  end
end
