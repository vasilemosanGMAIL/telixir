defmodule Telixir.Client.Handler.Calls do
  @moduledoc """
  What a `Telixir.Handler` callback gets for each kind of update a chat's worker runs: the typed
  value (`Telixir.Message`, `Telixir.Callback`, `Telixir.Deleted`, `Telixir.MemberUpdate`), built in the worker,
  and which callback it goes to. A message that is a command for this bot goes to
  `handle_command/4`; the rest to `handle_message/2`.
  """

  alias Telixir.Client.Requests

  @doc "Runs the callback for `update`, of `kind`, with the chat's state; returns its result."
  @spec call(map(), atom(), term(), map(), integer() | nil) :: term()
  def call(state, :other, update, entities, _self_id),
    do: state.config.module.handle_update(update, entities, state.chat)

  def call(state, :delete, update, _entities, _self_id) do
    chat_id = if state.key == :global, do: nil, else: state.key

    deleted = %Telixir.Deleted{
      chat_id: chat_id,
      message_ids: update.messages,
      client: state.config.client
    }

    state.config.module.handle_delete(deleted, state.chat)
  end

  def call(state, :callback, update, entities, _self_id) do
    callback = Telixir.Callback.from_tl(update, entities, state.config.client)
    state.config.module.handle_callback(callback, state.chat)
  end

  def call(state, :member, update, entities, _self_id) do
    change = Telixir.MemberUpdate.from_tl(update, entities, state.config.client)
    state.config.module.handle_member(change, state.chat)
  end

  def call(state, :limited, {:callback, update}, entities, _self_id) do
    callback = Telixir.Callback.from_tl(update, entities, state.config.client)
    state.config.module.handle_limited(callback, state.chat)
  end

  def call(state, :limited, {:message, update}, entities, self_id) do
    message = Telixir.Message.from_tl(update.message, entities, state.config.client, self_id)
    state.config.module.handle_limited(message, state.chat)
  end

  def call(state, kind, update, entities, self_id) do
    message = Telixir.Message.from_tl(update.message, entities, state.config.client, self_id)

    case kind do
      :message -> on_message(state, message)
      :edit -> state.config.module.handle_edit(message, state.chat)
    end
  end

  # A command for this bot goes to handle_command/4; the rest to handle_message/2.
  defp on_message(%{config: %{wants: wants, module: module}} = state, message) do
    with true <- wants.command,
         {name, args} <- Telixir.Message.command(message, username(state, message)) do
      module.handle_command(name, args, message, state.chat)
    else
      _not_a_command ->
        if wants.handle_message, do: module.handle_message(message, state.chat), else: :ok
    end
  end

  # Only a command naming a bot needs the account's username: Telixir.me/2 caches it.
  defp username(state, %Telixir.Message{text: "/" <> rest}) do
    with true <- String.contains?(rest, "@"),
         {:ok, %Telixir.User{username: username}} <-
           Requests.me(state.config.client) do
      username
    else
      _none -> nil
    end
  end

  defp username(_state, _message), do: nil
end
