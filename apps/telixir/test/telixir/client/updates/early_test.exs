defmodule Telixir.Client.Updates.EarlyTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Updates.Early
  alias Telixir.Client.Updates.Sync

  doctest Early

  @server %{pts: 20, qts: 5, seq: 9, date: 1}

  test "each common sequence starts before its earliest update, whatever the order" do
    updates = [%{_: :updateDeleteMessages, messages: [1], pts: 19, pts_count: 1}, qts(5), qts(4)]

    later = container([%{hd(updates) | pts: 20}], 9)
    earlier = container(updates, 8)
    early = Enum.reduce([later, earlier], Early.new(), &Early.note(&2, &1))

    assert early == %{pts: 18, qts: 3, seq: 7}
    assert Early.start(early, @server) == %{pts: 18, qts: 3, seq: 7, date: 1}
  end

  test "channels and unnumbered updates don't move the start" do
    channel = %{
      _: :updateDeleteChannelMessages,
      channel_id: 3,
      messages: [1],
      pts: 4,
      pts_count: 1
    }

    typing = %{_: :updateUserTyping, user_id: 1}
    zero = %{_: :updateDeleteMessages, messages: [], pts: 0, pts_count: 0}
    unnumbered = container([channel, typing, zero], 0)
    assert Early.note(%{}, unnumbered) == %{}
    assert Early.note(%{}, %{_: :updatesTooLong}) == %{}
    assert Early.start(%{}, @server) == @server
  end

  test "behind until every sequence reaches the server's state" do
    level = Sync.new(@server, 1)
    refute Early.behind?(level, @server)

    for key <- [:pts, :qts, :seq] do
      before = Map.update!(@server, key, &(&1 - 1))
      sync = Sync.new(before, 1)
      assert Early.behind?(sync, @server)
    end
  end

  test "a logged-out client's updates are outside every sequence" do
    refute Early.account?(%{_: :updateShort, update: %{_: :updateLoginToken}})
    encrypted = qts(1)
    empty = container([], 0)
    assert Early.account?(%{_: :updateShort, update: encrypted})
    assert Early.account?(empty)
  end

  defp qts(number), do: %{_: :updateNewEncryptedMessage, qts: number}

  defp container(updates, seq),
    do: %{_: :updates, updates: updates, users: [], chats: [], seq: seq, date: 0}
end
