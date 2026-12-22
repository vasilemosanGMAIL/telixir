defmodule Telixir.Client.BotCommands do
  @moduledoc """
  A bot's command menu, in the caller's process: `Telixir.set_commands/3`, `Telixir.get_commands/2`
  and `Telixir.delete_commands/2` (`bots.setBotCommands`, `bots.getBotCommands`,
  `bots.resetBotCommands`).

  A menu belongs to a scope and a language, as in the Bot API: Telegram shows a user the
  menu of the narrowest scope that has one, in their language or else the one without a
  language.
  """

  alias Telixir.Client.Members.Target
  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver

  @default_timeout 30_000
  @options [scope: :default, lang: "", timeout: @default_timeout]
  @max_commands 100

  @typedoc """
  Who sees a menu: everyone (`:default`), private chats (`:private_chats`), groups
  (`:group_chats`), the admins of every group (`:group_admins`), one chat (`{:chat, peer}`),
  its admins (`{:chat_admins, peer}`) or one member of it (`{:chat_member, chat, user}`).
  """
  @type scope ::
          :default
          | :private_chats
          | :group_chats
          | :group_admins
          | {:chat, Telixir.Peer.t()}
          | {:chat_admins, Telixir.Peer.t()}
          | {:chat_member, Telixir.Peer.t(), Telixir.Peer.t()}

  @typedoc "A command, without its slash, and its description."
  @type command :: {String.t(), String.t()}

  @doc "See `Telixir.set_commands/3`."
  @spec set(term(), [command()], keyword()) :: :ok | {:error, Telixir.Error.t()}
  def set(client, commands, opts) do
    opts = options!(opts)
    tl = commands!(commands)

    done(
      request(client, opts, fn scope ->
        %{_: :"bots.setBotCommands", scope: scope, lang_code: opts[:lang], commands: tl}
      end)
    )
  end

  @doc "See `Telixir.get_commands/2`."
  @spec get(term(), keyword()) :: {:ok, [command()]} | {:error, Telixir.Error.t()}
  def get(client, opts) do
    opts = options!(opts)

    with {:ok, commands} <-
           request(client, opts, &%{_: :"bots.getBotCommands", scope: &1, lang_code: opts[:lang]}) do
      {:ok, for(%{command: command, description: text} <- commands, do: {command, text})}
    end
  end

  @doc "See `Telixir.delete_commands/2`."
  @spec delete(term(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def delete(client, opts) do
    opts = options!(opts)

    done(
      request(client, opts, &%{_: :"bots.resetBotCommands", scope: &1, lang_code: opts[:lang]})
    )
  end

  defp done({:ok, _true}), do: :ok
  defp done({:error, _error} = error), do: error

  # Resolves the scope's peers, builds the request, and sends it.
  defp request(client, opts, build) do
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, scope} <- scope(client, opts[:scope], deadline),
         do: Requests.invoke(client, build.(scope), timeout: Requests.left(deadline))
  end

  defp scope(_client, :default, _deadline), do: {:ok, %{_: :botCommandScopeDefault}}
  defp scope(_client, :private_chats, _deadline), do: {:ok, %{_: :botCommandScopeUsers}}
  defp scope(_client, :group_chats, _deadline), do: {:ok, %{_: :botCommandScopeChats}}
  defp scope(_client, :group_admins, _deadline), do: {:ok, %{_: :botCommandScopeChatAdmins}}

  defp scope(client, {:chat, peer}, deadline),
    do: with_peer(client, peer, deadline, &%{_: :botCommandScopePeer, peer: &1})

  defp scope(client, {:chat_admins, peer}, deadline),
    do: with_peer(client, peer, deadline, &%{_: :botCommandScopePeerAdmins, peer: &1})

  defp scope(client, {:chat_member, chat, user}, deadline) do
    with {:ok, {peer, _id}} <- Resolver.resolve(client, chat, Requests.left(deadline)),
         {:ok, {_peer, input_user, _user_id}} <- Target.user(client, user, deadline) do
      {:ok, %{_: :botCommandScopePeerUser, peer: peer, user_id: input_user}}
    end
  end

  defp with_peer(client, peer, deadline, build) do
    with {:ok, {input, _id}} <- Resolver.resolve(client, peer, Requests.left(deadline)),
         do: {:ok, build.(input)}
  end

  # Values are shown: a menu holds no secret.
  defp options!(opts) do
    opts = Keyword.validate!(opts, @options)
    :ok = scope!(opts[:scope])
    :ok = lang!(opts[:lang])
    opts
  end

  defp scope!(scope) when scope in [:default, :private_chats, :group_chats, :group_admins],
    do: :ok

  defp scope!({kind, _peer}) when kind in [:chat, :chat_admins], do: :ok
  defp scope!({:chat_member, _chat, _user}), do: :ok

  defp scope!(other),
    do: raise(ArgumentError, "scope: not a command scope, got: #{inspect(other)}")

  defp lang!(lang) when is_binary(lang) do
    if lang == "" or Regex.match?(~r/\A[a-z]{2}\z/, lang),
      do: :ok,
      else: raise(ArgumentError, "lang: expects \"\" or a two-letter code, got: #{inspect(lang)}")
  end

  defp lang!(other),
    do: raise(ArgumentError, "lang: expects \"\" or a two-letter code, got: #{inspect(other)}")

  defp commands!(commands) when is_list(commands) and length(commands) <= @max_commands,
    do: Enum.map(commands, &command!/1)

  defp commands!(commands) when is_list(commands),
    do: raise(ArgumentError, "a menu takes at most #{@max_commands} commands")

  defp commands!(other),
    do:
      raise(
        ArgumentError,
        "commands: expects a list of {command, description}, got: #{inspect(other)}"
      )

  defp command!({"/" <> command, description}), do: command!({command, description})

  defp command!({command, description}) when is_binary(command) and is_binary(description) do
    cond do
      not Regex.match?(~r/\A[a-z0-9_]{1,32}\z/, command) ->
        raise ArgumentError,
              "command #{inspect(command)}: 1 to 32 lowercase letters, digits or underscores"

      String.length(description) not in 1..256 ->
        raise ArgumentError, "command #{inspect(command)}: a description of 1 to 256 characters"

      true ->
        %{_: :botCommand, command: command, description: description}
    end
  end

  defp command!(other),
    do: raise(ArgumentError, "expects {command, description}, got: #{inspect(other)}")
end
