defmodule Telixir.Test.LifecycleTest do
  use Telixir.Test.Case,
    async: false,
    chat: "@listings_bot",
    account: :agent,
    pace: 0,
    request_timeout: 500

  alias Telixir.Test.Case
  alias Telixir.Test.Case.Setup
  alias Telixir.Test.Chat
  alias Telixir.Test.Suite
  alias Telixir.Test.Teardown

  test "exit hook receives a working conversation after its owner exits", %{chat: chat} do
    original = chat.conversation.pid

    Case.on_exit_chat(chat, fn fresh ->
      assert fresh.conversation.pid != original
      monitor = Process.monitor(original)
      assert_receive {:DOWN, ^monitor, :process, ^original, :noproc}
      send!(fresh, "/cancel")
      assert_reply(fresh, "Nothing to cancel")
    end)
  end

  test "teardown closes a new conversation even if the callback raises", %{chat: chat} do
    owner = self()

    assert_raise RuntimeError, "cleanup failed", fn ->
      Teardown.run(chat, fn fresh ->
        send(owner, {:conversation, fresh.conversation.pid})
        raise "cleanup failed"
      end)
    end

    assert_receive {:conversation, pid}
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :noproc}
    refute Process.get(Chat)
  end

  test "failure to reopen fails with the original transcript", %{chat: chat} do
    send!(chat, "before failure")
    assert_reply(chat, "Echo: before failure")
    :ok = Telixir.Conversation.close(chat.conversation)
    unavailable = %{chat.conversation | peer: "@missing_bot"}
    stale = %{chat | conversation: unavailable}

    error =
      assert_raise ExUnit.AssertionError, fn ->
        Teardown.run(stale, fn _fresh -> flunk("must not run") end)
      end

    assert error.message =~ "opening the teardown conversation failed"
    assert error.message =~ "before failure"
  end

  test "cleanup includes messages sent by the exit hook", %{chat: chat, telixir_client: client} do
    fake = Suite.get(:agent)
    Chat.close(chat)
    previous = FakeTelegram.deleted(fake)
    before = length(previous)

    on_exit(fn ->
      deleted = FakeTelegram.deleted(fake)
      assert [%{id: ids}] = Enum.drop(deleted, before)
      assert length(ids) == 4
    end)

    opts = [chat: "@listings_bot", account: :agent, pace: 0, cleanup: true]
    %{chat: clean} = Setup.open_chat(%{telixir_client: client}, opts)

    Case.on_exit_chat(clean, fn fresh ->
      send!(fresh, "/cancel")
      assert_reply(fresh, "Nothing to cancel")
    end)

    send!(clean, "hello")
    assert_reply(clean, "Echo: hello")
  end

  test "pacing is preserved when a chat is closed and reopened", %{
    chat: chat,
    telixir_client: client
  } do
    Chat.close(chat)
    {:ok, first} = Chat.open(client, "@listings_bot", pace: 100, account: :shared)
    Chat.pace(first)
    reservations = :sys.get_state(Telixir.Test.Pacer)
    slot = Map.fetch!(reservations, first.pace_key)
    Chat.close(first)
    {:ok, second} = Chat.open(client, 7, pace: 100, account: :shared)
    assert second.pace_key == first.pace_key
    Chat.pace(second)
    assert System.monotonic_time(:millisecond) >= slot + 100
    Chat.close(second)
  end
end
