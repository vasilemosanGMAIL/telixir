defmodule Telixir.UpdatesChannelsTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Peers
  alias Telixir.Client.Updates.Sync

  doctest Telixir.Client.Peers

  @channel 500
  @start %{pts: 10, qts: 3, seq: 5, date: 100, channels: %{@channel => 20}}
  @no_entities %{users: [], chats: []}

  defp sync, do: Sync.new(@start, 42)
  defp delivered(deliveries), do: for({update, _entities} <- deliveries, do: update)
  defp short(update), do: %{_: :updateShort, update: update, date: 0}

  defp message(channel, id),
    do: %{_: :message, id: id, peer_id: %{_: :peerChannel, channel_id: channel}}

  defp post(pts, channel \\ @channel),
    do: %{_: :updateNewChannelMessage, message: message(channel, pts), pts: pts, pts_count: 1}

  defp id_or_kind(%{message: %{id: id}}), do: id
  defp id_or_kind(%{_: :updateChannelMessageViews}), do: :views

  defp unordered(updates),
    do: %{_: :updates, updates: updates, users: [], chats: [], date: 0, seq: 0}

  describe "channel sequences" do
    test "apply in order per channel; a gap waits; duplicates are dropped" do
      {[], waiting, []} = Sync.handle(sync(), unordered([post(22)]))
      assert Sync.gap?(waiting)
      assert Sync.gaps(waiting) == [{:channel_difference, @channel}]

      {out, filled, []} = Sync.handle(waiting, unordered([post(21)]))
      assert delivered(out) == [post(21), post(22)]
      refute Sync.gap?(filled)
      assert Sync.gaps(filled) == []

      assert {[], ^filled, []} = Sync.handle(filled, unordered([post(22)]))
      assert Sync.saved(filled).channels == %{@channel => 22}
      assert Sync.channel_pts(filled, @channel) == 22
      assert Sync.channel_pts(filled, 999) == nil
    end

    test "channel updates don't touch the common pts; updates with only a channel_id apply" do
      views = %{_: :updateChannelMessageViews, channel_id: @channel, id: 1, views: 9}

      deleted = %{
        _: :updateDeleteChannelMessages,
        channel_id: 7,
        messages: [1],
        pts: 3,
        pts_count: 1
      }

      {out, next, []} = Sync.handle(sync(), unordered([views, deleted, post(21)]))
      assert delivered(out) == [views, deleted, post(21)]
      assert %{pts: 10, channels: %{@channel => 21, 7 => 3}} = Sync.saved(next)
    end

    test "a channel difference delivers what was missed; covered ones that waited are dropped" do
      {[], first_gap, []} = Sync.handle(sync(), unordered([post(23)]))
      {[], waiting, []} = Sync.handle(first_gap, unordered([post(25)]))

      # The server sends 21..23; 23 was waiting (covered), 25 still waits for 24.
      difference = %{
        _: :"updates.channelDifference",
        final: false,
        pts: 23,
        new_messages: for(id <- 21..23, do: message(@channel, id)),
        other_updates: [%{_: :updateChannelMessageViews, channel_id: @channel, id: 1, views: 2}],
        users: [],
        chats: []
      }

      {out, partial, actions} = Sync.channel_difference(waiting, @channel, difference)
      assert actions == [{:channel_difference, @channel}]
      updates = delivered(out)
      assert [21, 22, 23, :views] = Enum.map(updates, &id_or_kind/1)
      assert [{%{_: :updateNewChannelMessage, pts: 0}, @no_entities} | _rest] = out
      assert Sync.gap?(partial)

      # The next update fills 24 and releases 25.
      {more, done, []} = Sync.handle(partial, unordered([post(24)]))
      assert delivered(more) == [post(24), post(25)]
      refute Sync.gap?(done)
      assert Sync.channel_pts(done, @channel) == 25
    end

    test "too long: skip to the dialog's pts and tell subscribers" do
      too_long = %{
        _: :"updates.channelDifferenceTooLong",
        final: true,
        dialog: %{_: :dialog, pts: 900},
        messages: [],
        users: [],
        chats: []
      }

      {[notice], next, []} = Sync.channel_difference(sync(), @channel, too_long)
      assert {%{_: :updateChannelTooLong, channel_id: @channel, pts: 900}, _entities} = notice
      assert Sync.channel_pts(next, @channel) == 900
    end

    test "updateChannelTooLong asks for that channel's difference" do
      known = %{_: :updateChannelTooLong, channel_id: @channel, pts: nil}
      {[], stale, [{:channel_difference, @channel}]} = Sync.handle(sync(), short(known))
      assert Sync.gap?(stale)
      assert Sync.gaps(stale) == [{:channel_difference, @channel}]

      # An unknown channel starts at the pts the server gives; without one, it's passed on.
      new = %{known | channel_id: 600, pts: 40}
      {[], with_new, [{:channel_difference, 600}]} = Sync.handle(sync(), short(new))
      assert Sync.channel_pts(with_new, 600) == 40

      blind = %{known | channel_id: 700}
      assert {[{^blind, _entities}], _sync, []} = Sync.handle(sync(), short(blind))
    end

    test "a final difference settles a stale channel" do
      known = %{_: :updateChannelTooLong, channel_id: @channel, pts: nil}
      {[], stale, _actions} = Sync.handle(sync(), short(known))
      empty = %{_: :"updates.channelDifferenceEmpty", final: true, pts: 20}
      {[], settled, []} = Sync.channel_difference(stale, @channel, empty)
      refute Sync.gap?(settled)
    end

    test "a forgotten channel delivers what waited and starts again from its next update" do
      {[], first_gap, []} = Sync.handle(sync(), unordered([post(24)]))
      {[], waiting, []} = Sync.handle(first_gap, unordered([post(22)]))

      {out, forgotten, []} = Sync.forget_channel(waiting, @channel)
      assert delivered(out) == [post(22), post(24)]
      refute Sync.gap?(forgotten)
      assert Sync.saved(forgotten).channels == %{}
      assert {[], ^forgotten, []} = Sync.forget_channel(forgotten, @channel)

      {[_post], restarted, []} = Sync.handle(forgotten, unordered([post(30)]))
      assert Sync.channel_pts(restarted, @channel) == 30
    end

    test "the common difference routes channel updates to their channel" do
      difference = %{
        _: :"updates.difference",
        new_messages: [],
        new_encrypted_messages: [],
        other_updates: [
          %{_: :updateChannelTooLong, channel_id: @channel, pts: nil},
          post(21),
          post(21),
          %{_: :updateUserTyping, user_id: 7}
        ],
        users: [],
        chats: [],
        state: %{_: :"updates.state", pts: 10, qts: 3, seq: 5, date: 150, unread_count: 0}
      }

      {out, next, actions} = Sync.difference(sync(), difference)
      assert delivered(out) == [post(21), %{_: :updateUserTyping, user_id: 7}]
      assert actions == [{:channel_difference, @channel}]
      assert Sync.channel_pts(next, @channel) == 21
    end
  end

  describe "peer cache" do
    test "a min peer never replaces a full one; channels need a full hash" do
      peers = Peers.new()

      :ok =
        Peers.store(peers, %{
          users: [%{_: :user, id: 1, access_hash: 10, min: false}],
          chats: [
            %{_: :channel, id: 2, access_hash: 20, min: true},
            %{_: :channelForbidden, id: 3, access_hash: 30},
            %{_: :chat, id: 4}
          ]
        })

      :ok =
        Peers.store(peers, %{users: [%{_: :user, id: 1, access_hash: 11, min: true}], chats: []})

      assert Peers.access_hash(peers, {:user, 1}) == {:ok, 10}

      assert Peers.input_channel(peers, 2) == :error
      assert {:ok, %{_: :inputChannel, access_hash: 30}} = Peers.input_channel(peers, 3)
      assert Peers.input_channel(peers, 4) == :error

      :ok =
        Peers.store(peers, %{
          chats: [%{_: :channel, id: 2, access_hash: 21, min: false}],
          users: []
        })

      assert {:ok, %{access_hash: 21}} = Peers.input_channel(peers, 2)
      assert Peers.store(peers, %{_: :updateShort}) == :ok
    end
  end
end
