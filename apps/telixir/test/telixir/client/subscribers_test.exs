defmodule Telixir.Client.SubscribersTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Subscribers

  defp update(id, user_id) do
    message = %{_: :message, id: id, peer_id: %{_: :peerUser, user_id: user_id}, out: false}
    %{_: :updateNewMessage, message: message, pts: id, pts_count: 1}
  end

  test "with no subscriber and no conversation, a batch isn't even trimmed" do
    name = {:subscribers_test, make_ref()}
    # Entities without users or chats would fail the trim: it doesn't run.
    unreadable = %{}

    assert Subscribers.deliver(name, [{update(1, 7), unreadable}, {update(2, 7), unreadable}]) ==
             :ok
  end

  test "a subscriber gets each update with only the users it names" do
    name = {:subscribers_test, make_ref()}
    :ok = Subscribers.subscribe(name)
    users = for id <- 1..20, do: %{_: :user, id: id}
    entities = %{users: users, chats: []}

    assert Subscribers.deliver(name, [{update(1, 7), entities}, {update(2, 9), entities}]) == :ok

    assert_receive {:telixir_update, ^name, %{pts: 1}, %{users: [%{id: 7}], chats: []}}
    assert_receive {:telixir_update, ^name, %{pts: 2}, %{users: [%{id: 9}], chats: []}}
  end
end
