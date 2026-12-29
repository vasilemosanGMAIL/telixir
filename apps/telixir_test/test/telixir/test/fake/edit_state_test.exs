defmodule Telixir.Test.Fake.EditStateTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.Fake.Telegram

  setup do
    initial = Telegram.new(%{id: 100, first_name: "Bot", username: "bot", bot?: true}, 1)
    {actor, known} = Telegram.user(initial, "@ana")
    {message, composed} = Telegram.compose(known, actor, "original", [])
    {_updates, state} = Telegram.release(composed, message.id)
    %{state: state, actor: actor.id, target: %{id: message.id, chat_id: actor.id}}
  end

  test "an incoming edit advances state without appearing in the bot outbox", context do
    %{state: state, actor: actor, target: target} = context
    {updates, next} = Telegram.revise(state, actor, target, %{message: "changed"})
    assert is_map(updates)
    assert next.messages[target.id].message == "changed"
    assert next.pts > state.pts
    assert next.outbox == state.outbox
  end

  test "wrong sender, chat and id leave every state field unchanged", context do
    %{state: state, actor: actor, target: target} = context

    for {sender, requested, text} <- [
          {actor + 1, target, "MESSAGE_AUTHOR_REQUIRED"},
          {actor, %{target | chat_id: actor + 1}, "MESSAGE_ID_INVALID"},
          {actor, %{target | id: -1}, "MESSAGE_ID_INVALID"}
        ] do
      assert {{:error, _code, ^text}, ^state} =
               Telegram.revise(state, sender, requested, %{message: "intrusion"})
    end
  end

  test "markup-only edits preserve entities and unchanged requests preserve the state", context do
    %{state: state, actor: actor, target: target} = context
    entities = [%{_: :messageEntityBold, offset: 0, length: 9}]
    request = %{message: "formatted", entities: entities}
    {_updates, formatted} = Telegram.revise(state, actor, target, request)
    markup = %{_: :replyInlineMarkup, rows: []}
    decoded = %{message: nil, entities: nil, reply_markup: markup}
    {_updates, changed} = Telegram.revise(formatted, actor, target, decoded)
    assert changed.messages[target.id].message == "formatted"
    assert changed.messages[target.id].entities == entities

    assert {{:error, 400, "MESSAGE_NOT_MODIFIED"}, ^changed} =
             Telegram.revise(changed, actor, target, %{reply_markup: markup})

    {_updates, plain} = Telegram.revise(changed, actor, target, %{message: "plain"})
    assert plain.messages[target.id].entities == nil
  end
end
