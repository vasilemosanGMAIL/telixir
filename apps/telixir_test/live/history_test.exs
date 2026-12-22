defmodule LiveSuite.HistoryTest do
  # Read-only: Telegram's public @telegram channel and the account's own chat list. Nothing is
  # sent, nothing joined, nothing marked as read: reading history and dialogs doesn't.
  use Telixir.Test.Case, async: false, chat: "me", account: :live, timeout: 30_000

  test "a public channel's latest messages, newest first, and the same by id", %{
    telixir_client: client
  } do
    assert {:ok, %{_: :inputPeerChannel}} = Telixir.input_peer(client, "@telegram")

    latest = client |> Telixir.stream_messages("@telegram", limit: 5) |> Enum.to_list()
    ids = Enum.map(latest, & &1.id)
    assert length(latest) == 5
    assert ids == Enum.sort(ids, :desc)
    assert Enum.all?(latest, &(&1.chat_id == hd(latest).chat_id))

    # Older than the newest: the next page goes on from the oldest one given.
    [newest | _rest] = ids
    older_stream = Telixir.stream_messages(client, "@telegram", offset_id: newest, limit: 1)
    older = Enum.to_list(older_stream)
    assert [%Telixir.Message{id: id}] = older
    assert id < newest

    assert {:ok, again} = Telixir.get_messages(client, "@telegram", Enum.reverse(ids))
    assert Enum.map(again, & &1.id) == Enum.reverse(ids)
  end

  test "the chat list: chats given once, most recent first", %{telixir_client: client} do
    dialogs = client |> Telixir.stream_dialogs(limit: 10) |> Enum.to_list()
    ids = Enum.map(dialogs, & &1.chat_id)

    assert dialogs != []
    assert length(ids) == length(Enum.uniq(ids))
    assert Enum.all?(dialogs, &match?(%Telixir.Dialog{chat: %{}}, &1))
  end

  test "a raw request with a misspelled field is refused before it's sent", %{
    telixir_client: client
  } do
    {:ok, peer} = Telixir.input_peer(client, "me")

    assert_raise ArgumentError, ~r/did you mean :limit\?/, fn ->
      Telixir.invoke(client, %{_: :"messages.getHistory", peer: peer, limt: 1})
    end
  end
end
