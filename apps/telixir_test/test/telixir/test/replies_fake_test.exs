defmodule Telixir.Test.RepliesFakeTest.Bot do
  @moduledoc false
  use Telixir.Handler

  # "a|b" is answered with "a", then "b".
  @impl Telixir.Handler
  def handle_message(%Telixir.Message{text: "boom"}, _state), do: raise("boom")
  def handle_message(%Telixir.Message{text: "silent"}, _state), do: :ok

  # Never stops by itself.
  def handle_message(%Telixir.Message{text: "forever"} = message, state) do
    {:ok, _sent} = Telixir.reply(message, "and another thing")
    handle_message(message, state)
  end

  def handle_message(%Telixir.Message{media: nil, text: text} = message, _state) do
    for part <- String.split(text, "|"), do: {:ok, _sent} = Telixir.reply(message, part)
    :ok
  end

  def handle_message(%Telixir.Message{} = message, _state),
    do: Telixir.reply(message, "album #{message.album_id}: #{message.text}")
end

defmodule Telixir.Test.RepliesFakeTest do
  use Telixir.Test.Case,
    async: true,
    chat: "@offers_bot",
    fake: [handlers: [Telixir.Test.RepliesFakeTest.Bot], as: "@ana"]

  alias Telixir.Test.Fake

  test "assert_replies: in order, others between, one message per pattern", %{chat: chat} do
    send!(chat, "Received|tip|Confirmed|Confirmed again")

    assert [%Telixir.Message{text: "Received"}, %Telixir.Message{text: "Confirmed"}] =
             assert_replies(chat, [~r/Received/, "Confirmed"], refute: ~r/Rejected/)

    assert_reply(chat, "Confirmed again")

    for line <- ["Received", "tip", "Confirmed", "Confirmed again"],
        do: assert(transcript(chat) =~ ~s(← "#{line}"))
  end

  test "assert_replies: the wrong order, or one too few, fails with the transcript", %{chat: chat} do
    send!(chat, "Confirmed|Received")

    error =
      assert_raise ExUnit.AssertionError, fn ->
        assert_replies(chat, ["Received", "Confirmed"], timeout: 100)
      end

    assert error.message =~ ~s(no reply matching "Confirmed" within 100 ms)
    assert error.message =~ "(1 of 2 expected replies came)"
    assert error.message =~ ~s(← "Confirmed"\n  ← "Received")

    send!(chat, "Same")

    assert_raise ExUnit.AssertionError, ~r/1 of 2/, fn ->
      assert_replies(chat, ["Same", "Same"], timeout: 100)
    end
  end

  test "assert_replies: a refuted message fails at once, even if a pattern matches it", %{
    chat: chat
  } do
    send!(chat, "Received|Rejected: no photo|Confirmed")

    error =
      assert_raise ExUnit.AssertionError, fn ->
        assert_replies(chat, ["Received", ~r/Confirmed|Rejected/],
          refute: ~r/Rejected/,
          timeout: 60_000
        )
      end

    assert error.message =~
             ~s(expected no reply matching ~r/Rejected/, got: "Rejected: no photo")

    assert error.message =~ ~s(← "Received"\n  ← "Rejected: no photo")
    # The rest is still there to read.
    assert_reply(chat, "Confirmed")
  end

  test "refute_reply with a pattern: others may come, and are returned", %{chat: chat} do
    send!(chat, "Confirmed|tip one|tip two")
    assert_reply(chat, "Confirmed")

    assert [%Telixir.Message{text: "tip one"}, %Telixir.Message{text: "tip two"}] =
             refute_reply(chat, ~r/Rejected/, timeout: 300)

    assert transcript(chat) =~ ~s(← "tip one"\n  ← "tip two")
    assert refute_reply(chat, "Rejected") == []
    assert :ok = refute_reply(chat)
  end

  test "refute_reply with a pattern: a match fails before the timeout", %{chat: chat} do
    send!(chat, "Confirmed|tip|Rejected")
    assert_reply(chat, "Confirmed")

    error =
      assert_raise ExUnit.AssertionError, fn ->
        refute_reply(chat, &(&1.text == "Rejected"), timeout: 60_000)
      end

    assert error.message =~ ~s(expected no reply matching the given function, got: "Rejected")
    assert error.message =~ ~s(← "Confirmed"\n  ← "tip"\n  ← "Rejected")
  end

  test "assert_replies: one timeout for all, however many others come", %{fake: fake, chat: chat} do
    # Something else every 40 ms, for longer than the timeout.
    chatter =
      start_supervised!(
        {Task,
         fn ->
           for number <- 1..500 do
             Fake.deliver(fake, "@ana", "tip #{number}")
             Process.sleep(40)
           end
         end}
      )

    started = System.monotonic_time(:millisecond)

    assert_raise ExUnit.AssertionError, ~r/within 300 ms/, fn ->
      assert_replies(chat, ["Confirmed"], timeout: 300)
    end

    assert System.monotonic_time(:millisecond) - started < 5_000
    assert Process.alive?(chatter)
  end

  test "a bot that never stops doesn't outlast the timeout", %{chat: chat} do
    send!(chat, "forever")
    started = System.monotonic_time(:millisecond)
    assert [_message | _more] = refute_reply(chat, "Rejected", timeout: 200)

    assert_raise ExUnit.AssertionError, ~r/within 200 ms/, fn ->
      assert_replies(chat, ["Confirmed"], timeout: 200)
    end

    assert System.monotonic_time(:millisecond) - started < 10_000
  end

  test "it waits the whole timeout", %{chat: chat} do
    started = System.monotonic_time(:millisecond)
    assert refute_reply(chat, "x", timeout: 150) == []
    assert System.monotonic_time(:millisecond) - started >= 150
  end

  test "a handler's crash fails them, and unknown options raise", %{chat: chat} do
    send!(chat, "boom")

    error =
      assert_raise ExUnit.AssertionError, fn -> refute_reply(chat, "Rejected", timeout: 5_000) end

    assert error.message =~ "crashed"
    assert error.message =~ "→ boom"

    # Before anything is read: with a silent bot, a wrong pattern would check nothing.
    for check <- [
          fn -> assert_replies(chat, ["x"], refute: [~r/a/, ~r/b/]) end,
          fn -> assert_replies(chat, ["x", :y]) end,
          fn -> refute_reply(chat, [~r/a/], timeout: 10) end,
          fn -> assert_reply(chat, [~r/a/]) end,
          fn -> assert_edit(chat, [~r/a/]) end
        ],
        do: assert_raise(ArgumentError, ~r/a pattern is a string/, check)

    assert_raise ArgumentError, fn -> refute_reply(chat, "x", timout: 1) end
    assert_raise ArgumentError, fn -> assert_replies(chat, ["x"], timout: 1) end
  end

  test "several photos are one album, one is none", %{chat: chat} do
    photo = {:binary, "p", "room.jpg"}
    [first, second] = send_photos!(chat, [photo, photo], caption: "3 rooms")
    assert first.album_id != nil and first.album_id == second.album_id
    assert_replies(chat, ["album #{first.album_id}: 3 rooms", "album #{first.album_id}: "])

    [%Telixir.Message{album_id: nil}] = send_photos!(chat, [photo])
    assert_reply(chat, "album : ")
    assert_raise ArgumentError, ~r/2 to 10 files, got 0/, fn -> send_photos!(chat, []) end

    plan = {:binary, "p", "plan.pdf"}
    [one, two] = send_files!(chat, [plan, plan])
    assert one.album_id != nil and one.album_id == two.album_id
    assert_raise ArgumentError, ~r/got 0/, fn -> send_files!(chat, []) end
    eleven = List.duplicate(plan, 11)
    assert_raise ArgumentError, ~r/got 11/, fn -> send_files!(chat, eleven) end
  end

  test "Fake.refute_sent with a pattern leaves the others for later", %{chat: chat, fake: fake} do
    send!(chat, "Confirmed|tip")
    assert :ok = Fake.refute_sent(fake, "@ana", ~r/Rejected/)
    assert :ok = Fake.refute_sent(fake, "@ana", ~r/Rejected/, timeout: 10)
    assert_reply(chat, "Confirmed")

    send!(chat, "Rejected")

    error =
      assert_raise ExUnit.AssertionError, fn ->
        Fake.refute_sent(fake, "@ana", ~r/Rejected/, timeout: 60_000)
      end

    send!(chat, "boom")

    assert_raise ExUnit.AssertionError, ~r/crashed/, fn ->
      Fake.refute_sent(fake, "@ana", "never said", timeout: 5_000)
    end

    assert error.message =~ ~s(no message sent to "@ana" matching ~r/Rejected/, got ["tip", "Rej)
  end
end
