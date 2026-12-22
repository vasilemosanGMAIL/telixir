defmodule Telixir.Test.Fake.DialogsGuideTest do
  # Runs guides/dialogs.md's example handler, read from the guide, so the guide can't drift
  # from the code.
  use ExUnit.Case, async: true

  alias Telixir.Test.Fake

  @guide Path.expand("../../../../../../guides/dialogs.md", __DIR__)
  @external_resource @guide

  [module_code | _rest] =
    @guide
    |> File.read!()
    |> String.split("```elixir\n")
    |> Enum.drop(1)
    |> Enum.map(&hd(String.split(&1, "\n```")))

  Code.compile_string(module_code, @guide)

  test "the guide's dialog, step by step" do
    fake = Fake.start(handlers: [MyApp.Viewing])

    Fake.deliver(fake, "@ana", "/viewing")
    Fake.assert_sent(fake, "@ana", "Which listing? Send its number.")
    Fake.deliver(fake, "@ana", "forty-two")
    Fake.assert_sent(fake, "@ana", "Send the listing's number, like 42.")
    Fake.deliver(fake, "@ana", "42")
    question = Fake.assert_sent(fake, "@ana", "Which day?")
    assert %Telixir.CallbackAnswer{text: "Booked"} = Fake.click(fake, question, "Friday")
    Fake.assert_edited(fake, "@ana", "Viewing of 42: friday")

    # The dialog is over: the same buttons have expired, and a number is just a message.
    assert %Telixir.CallbackAnswer{text: "This has expired" <> _rest} =
             Fake.click(fake, question, "Friday")

    Fake.deliver(fake, "@ana", "42")
    Fake.refute_sent(fake, "@ana")
  end

  test "/cancel, an unknown command, and chats with their own step" do
    fake = Fake.start(handlers: [MyApp.Viewing])

    Fake.deliver(fake, "@ana", "/viewing")
    Fake.assert_sent(fake, "@ana", "Which listing? Send its number.")
    Fake.deliver(fake, "@bo", "/help")
    Fake.assert_sent(fake, "@bo", "Try /viewing")
    Fake.deliver(fake, "@bo", "42")
    Fake.refute_sent(fake, "@bo")

    Fake.deliver(fake, "@ana", "/cancel")
    Fake.assert_sent(fake, "@ana", "Cancelled.")
    Fake.deliver(fake, "@ana", "42")
    Fake.refute_sent(fake, "@ana")
  end
end
