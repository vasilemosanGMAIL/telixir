defmodule Telixir.Client.Updates.EntitiesTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Updates.Entities

  doctest Telixir.Client.Updates.Entities

  @users for id <- 1..10, do: %{_: :user, id: id}
  @chats for id <- 100..105, do: %{_: :channel, id: id}
  @entities %{users: @users, chats: @chats}

  defp trimmed(update) do
    [{^update, entities}, _other] =
      Entities.trim([{update, @entities}, {%{_: :other}, @entities}])

    {ids(entities.users), ids(entities.chats)}
  end

  defp ids(entities) do
    Enum.sort(for entity <- entities, do: entity.id)
  end

  test "keeps the sender, the chat, a forward's origin and mentioned users" do
    message = %{
      _: :message,
      peer_id: %{_: :peerChannel, channel_id: 101},
      from_id: %{_: :peerUser, user_id: 2},
      fwd_from: %{_: :messageFwdHeader, from_id: %{_: :peerUser, user_id: 3}},
      via_bot_id: 4,
      entities: [%{_: :messageEntityMentionName, offset: 0, length: 3, user_id: 5}],
      message: "user_id: 9 in the text is only text"
    }

    assert trimmed(%{_: :updateNewChannelMessage, message: message}) == {[2, 3, 4, 5], [101]}
  end

  test "keeps the users a service action lists, and the chat it moved to" do
    added = %{_: :messageActionChatAddUser, users: [6, 7]}
    migrated = %{_: :messageActionChatMigrateTo, channel_id: 102}

    service = %{
      _: :messageService,
      peer_id: %{_: :peerChat, chat_id: 103},
      from_id: %{_: :peerUser, user_id: 1},
      action: added
    }

    assert trimmed(%{_: :updateNewMessage, message: service}) == {[1, 6, 7], [103]}

    moved = %{service | action: migrated}
    assert trimmed(%{_: :updateNewMessage, message: moved}) == {[1], [102, 103]}
  end

  test "leaves one update, and small entities, as they are" do
    update = %{_: :updateNewMessage, message: %{peer_id: %{_: :peerUser, user_id: 1}}}
    assert [{^update, @entities}] = Entities.trim([{update, @entities}])

    small = %{users: Enum.take(@users, 2), chats: Enum.take(@chats, 2)}
    assert [{^update, ^small}, _second] = Entities.trim([{update, small}, {update, small}])
  end

  test "updates of different batches each get their own batch's entities" do
    update = %{_: :updateNewMessage, message: %{peer_id: %{_: :peerUser, user_id: 1}}}
    renamed = for user <- @users, do: Map.put(user, :first_name, "New")
    other = %{@entities | users: renamed}
    small = %{users: [%{_: :user, id: 2}], chats: []}

    deliveries = for entities <- [@entities, other, small, @entities], do: {update, entities}

    trimmed = for {^update, entities} <- Entities.trim(deliveries), do: entities
    assert [first, second, ^small, first] = trimmed
    assert first == %{users: [%{_: :user, id: 1}], chats: []}
    assert second == %{users: [%{_: :user, id: 1, first_name: "New"}], chats: []}
  end

  test "a basic group and a channel with the same id are both kept" do
    group = %{_: :chat, id: 100, title: "group"}
    entities = %{@entities | chats: [group | @chats]}
    update = %{_: :updateChatParticipants, participants: %{chat_id: 100}}

    [{^update, kept}, _other] = Entities.trim([{update, entities}, {%{_: :other}, entities}])

    assert kept.users == []
    assert Enum.sort_by(kept.chats, & &1._) == [%{_: :channel, id: 100}, group]
  end

  test "an id in no list is dropped without a crash" do
    message = %{
      _: :message,
      peer_id: %{_: :peerChannel, channel_id: 999},
      from_id: %{_: :peerUser, user_id: 77}
    }

    assert trimmed(%{_: :updateNewChannelMessage, message: message}) == {[], []}
  end
end
