defmodule Telixir.Test.SecurityLiveTest do
  use Telixir.Test.Case,
    async: false,
    chat: "@listings_bot",
    account: :agent,
    pace: 0,
    redact: &TelixirTestSecurityMask.mask/1

  alias Telixir.Test.Case
  alias Telixir.Test.Case.Setup
  alias Telixir.Test.Chat
  alias Telixir.Test.Cleanup
  alias Telixir.Test.Suite

  @marker "PRIVATE-AUDIT-MARKER"

  test "cleanup warnings follow the case policy, including redactor failures", %{chat: chat} do
    fake = Suite.get(:agent)
    send!(chat, "silent")
    FakeTelegram.fail(fake.state, :"messages.deleteMessages", [{403, @marker}])
    log = ExUnit.CaptureLog.capture_log(fn -> Cleanup.run(chat) end)
    refute log =~ @marker
    assert log =~ "[masked]"
    broken = %{chat | redact: fn text -> raise text end}
    FakeTelegram.fail(fake.state, :"messages.deleteMessages", [{403, @marker}])
    failed = ExUnit.CaptureLog.capture_log(fn -> Cleanup.run(broken) end)
    refute failed =~ @marker
    assert failed =~ "details omitted"
  end

  test "a reopened teardown inherits redaction and registered messages", %{chat: chat} do
    sent = send!(chat, "silent")

    Case.on_exit_chat(chat, fn fresh ->
      assert Chat.tracked?(fresh, sent)
      assert %Telixir.Message{text: "Updated by teardown"} = edit!(sent, "Updated by teardown")
      Chat.record(fresh, {:sent, @marker})
      refute Chat.transcript(fresh) =~ @marker
      refute Chat.export_transcript(fresh) =~ @marker
      error = assert_raise ExUnit.AssertionError, fn -> Chat.fail!(fresh, @marker) end
      refute error.message =~ @marker
      assert error.message =~ "[masked]"
    end)
  end

  test "setup failures apply the configured redactor before raising" do
    opts = [
      account: :"PRIVATE-AUDIT-MARKER",
      chat: "@listings_bot",
      redact: &TelixirTestSecurityMask.mask/1
    ]

    error = assert_raise ArgumentError, fn -> Setup.start_account(opts) end
    refute error.message =~ @marker
    assert error.message =~ "[masked]"
  end
end
