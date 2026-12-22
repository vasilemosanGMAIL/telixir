defmodule Telixir.UpdatesSyncTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Updates.Sync

  doctest Telixir.Client.Updates.Kind

  @start %{pts: 10, qts: 3, seq: 5, date: 100, channels: %{}}

  defp sync, do: Sync.new(@start, 42)
  defp message(id), do: %{_: :message, id: id, peer_id: %{_: :peerUser, user_id: 7}}

  defp new_message(pts),
    do: %{_: :updateNewMessage, message: message(pts), pts: pts, pts_count: 1}

  defp short(update), do: %{_: :updateShort, update: update, date: 0}
  defp delivered(deliveries), do: for({update, _entities} <- deliveries, do: update)

  defp container(updates, seq_start, seq) do
    %{
      _: :updatesCombined,
      updates: updates,
      users: [%{_: :user, id: 7}],
      chats: [],
      date: 200,
      seq_start: seq_start,
      seq: seq
    }
  end

  test "pts updates apply in order; a gap waits, then the missing one releases both" do
    {[first], one, []} = Sync.handle(sync(), short(new_message(11)))
    assert first == {new_message(11), %{users: [], chats: []}}

    {[], waiting, []} = Sync.handle(one, short(new_message(13)))
    assert Sync.gap?(waiting)

    {out, filled, []} = Sync.handle(waiting, short(new_message(12)))
    assert delivered(out) == [new_message(12), new_message(13)]
    refute Sync.gap?(filled)
    assert Sync.saved(filled) == %{@start | pts: 13}
  end

  test "containers follow seq; unordered ones (seq_start 0) and pts-less updates apply at once" do
    typing = %{_: :updateUserTyping, user_id: 7}

    {[], waiting, []} = Sync.handle(sync(), container([new_message(12)], 7, 7))
    assert Sync.gap?(waiting)

    {out, ordered, []} = Sync.handle(waiting, container([new_message(11), typing], 6, 6))
    assert delivered(out) == [new_message(11), typing, new_message(12)]
    assert %{seq: 7, date: 200, pts: 12} = Sync.saved(ordered)
    assert [{_update, %{users: [%{id: 7}]}} | _rest] = out

    {[{^typing, _entities}], _sync, []} = Sync.handle(ordered, container([typing], 0, 0))
  end

  test "qts updates apply in order; a new channel starts at its first update" do
    encrypted = %{_: :updateNewEncryptedMessage, qts: 4}

    channel = %{
      _: :updateNewChannelMessage,
      pts: 99,
      pts_count: 1,
      message: %{peer_id: %{_: :peerChannel, channel_id: 500}}
    }

    {out, sync, []} = Sync.handle(sync(), container([encrypted, channel], 0, 0))
    assert delivered(out) == [encrypted, channel]
    assert %{qts: 4, channels: %{500 => 99}} = Sync.saved(sync)
  end

  test "short messages become updateNewMessage; our own outgoing ones get our id as sender" do
    incoming = %{
      _: :updateShortMessage,
      out: false,
      mentioned: false,
      media_unread: false,
      silent: false,
      id: 5,
      user_id: 7,
      message: "hi",
      pts: 11,
      pts_count: 1,
      date: 300,
      fwd_from: nil,
      via_bot_id: nil,
      reply_to: nil,
      entities: nil,
      ttl_period: nil
    }

    {[{received, _entities}], sync, []} = Sync.handle(sync(), incoming)

    assert %{
             _: :updateNewMessage,
             pts: 11,
             message: %{id: 5, message: "hi", from_id: %{user_id: 7}, peer_id: %{user_id: 7}}
           } = received

    outgoing = %{incoming | out: true, id: 6, pts: 12}
    {[{sent, _entities}], _sync, []} = Sync.handle(sync, outgoing)
    assert %{message: %{from_id: %{user_id: 42}, peer_id: %{user_id: 7}}} = sent

    group = Map.merge(incoming, %{_: :updateShortChatMessage, from_id: 8, chat_id: 9, pts: 11})
    {[{chat, _entities}], _sync, []} = Sync.handle(sync(), Map.delete(group, :user_id))
    assert %{message: %{from_id: %{user_id: 8}, peer_id: %{_: :peerChat, chat_id: 9}}} = chat
  end

  test "updatesTooLong and unknown objects ask for a difference" do
    assert {[], _sync, [:difference]} = Sync.handle(sync(), %{_: :updatesTooLong})
    assert {[], _sync, [:difference]} = Sync.handle(sync(), %{_: :somethingNew})
  end

  test "a difference delivers what was missed, then what waited, without duplicates" do
    {[], first, []} = Sync.handle(sync(), short(new_message(13)))
    {[], waiting, []} = Sync.handle(first, short(new_message(15)))

    # The server sends 11..13; 13 was already waiting (covered), 15 still waits for 14.
    difference = %{
      _: :"updates.difference",
      new_messages: [message(11), message(12), message(13)],
      new_encrypted_messages: [],
      other_updates: [%{_: :updateUserTyping, user_id: 7}],
      users: [],
      chats: [],
      state: %{_: :"updates.state", pts: 13, qts: 3, seq: 5, date: 150, unread_count: 0}
    }

    {out, caught_up, []} = Sync.difference(waiting, difference)
    [eleven, twelve, thirteen, _typing] = delivered(out)
    assert %{message: %{id: 11}, pts: 0} = eleven
    assert [%{id: 12}, %{id: 13}] = [twelve.message, thirteen.message]

    assert Sync.gap?(caught_up)
    {more, done, []} = Sync.handle(caught_up, short(new_message(14)))
    assert delivered(more) == [new_message(14), new_message(15)]
    assert Sync.saved(done) == %{@start | pts: 15, date: 150}
  end

  test "slices ask for more, empty differences move seq and date, too long refetches" do
    slice = %{
      _: :"updates.differenceSlice",
      new_messages: [message(11)],
      new_encrypted_messages: [],
      other_updates: [],
      users: [],
      chats: [],
      intermediate_state: %{pts: 11, qts: 3, seq: 5, date: 120}
    }

    assert {[_one], %{date: 120}, [:difference]} = Sync.difference(sync(), slice)

    empty = %{_: :"updates.differenceEmpty", date: 130, seq: 6}
    assert {[], sync, []} = Sync.difference(sync(), empty)
    assert %{seq: 6, date: 130, pts: 10} = Sync.saved(sync)

    # Too long: skip to the pts it gives and keep asking from there.
    {[], waiting, []} = Sync.handle(sync(), short(new_message(600)))
    too_long = %{_: :"updates.differenceTooLong", pts: 599}
    {[released], skipped, [:difference]} = Sync.difference(waiting, too_long)
    assert released == {new_message(600), %{users: [], chats: []}}
    assert Sync.saved(skipped).pts == 600
  end
end
