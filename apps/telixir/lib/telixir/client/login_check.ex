defmodule Telixir.Client.LoginCheck do
  @moduledoc """
  The checks around `Telixir.Auth.login/2`: which way it logs in, from its options, and, when the
  client is already logged in, whether that's the account asked for.
  """

  alias Telixir.Client.Config
  alias Telixir.Client.Requests

  @mismatch "the client is logged in as another account; log out, or use other storage"
  @bad_token ~s(invalid :bot_token: expected "<bot id>:<secret>" from @BotFather)

  @doc """
  `:phone` or `:bot_token`, from `Telixir.Auth.login/2`'s options. Raises `ArgumentError` when
  neither or both are given, or the token isn't one; the message never shows the token.
  """
  @spec method!(keyword()) :: :phone | :bot_token
  def method!(opts) do
    case {Keyword.has_key?(opts, :phone), Keyword.get(opts, :bot_token)} do
      {false, nil} ->
        raise ArgumentError, "pass :phone (with :code) or :bot_token"

      {true, nil} ->
        :phone

      {true, _token} ->
        raise ArgumentError, "pass :phone or :bot_token, not both"

      {false, token} ->
        if Config.bot_token?(token), do: :bot_token, else: raise(ArgumentError, @bad_token)
    end
  end

  @doc """
  The account a logged-in client is, if it's the one `opts` ask for (the bot of the token, or
  a user with that number); else `{:error, %Telixir.Error{type: :account_mismatch}}`.
  """
  @spec current(term(), :phone | :bot_token, keyword()) ::
          {:ok, Telixir.User.t()} | {:error, Telixir.Error.t()}
  def current(client, how, opts) do
    with {:ok, me} <- Requests.me(client) do
      if same_account?(me, how, opts),
        do: {:ok, me},
        else: {:error, Telixir.Error.new(:account_mismatch, @mismatch)}
    end
  end

  defp same_account?(%Telixir.User{bot?: bot?, id: id}, :bot_token, opts),
    do: bot? and id == Config.bot_id(opts[:bot_token])

  defp same_account?(%Telixir.User{bot?: true}, :phone, _opts), do: false
  defp same_account?(%Telixir.User{phone: nil}, :phone, _opts), do: true

  defp same_account?(%Telixir.User{phone: phone}, :phone, opts),
    do: digits(phone) == digits(opts[:phone])

  defp digits(phone), do: for(<<char <- phone>>, char in ?0..?9, into: "", do: <<char>>)
end
