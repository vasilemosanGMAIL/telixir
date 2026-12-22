# The examples of README.md and guides/, run against Telixir.Test.Fake: when one changes, change the other.
defmodule MyApp.Offers do
  @moduledoc false
  @spec render(String.t()) :: String.t()
  def render(query), do: "3 homes for #{query}"

  @spec types() :: [[Telixir.Button.t()]]
  def types,
    do: [
      [
        Telixir.Button.callback("House", "type:house"),
        Telixir.Button.callback("Flat", "type:flat")
      ]
    ]
end

defmodule MyApp.Leads do
  @moduledoc false
  @spec record(integer(), term(), String.t() | nil) :: term()
  def record(chat_id, _sender, text), do: send(:readme_test, {:lead, chat_id, text})
end

defmodule MyApp.AgentInbox do
  @moduledoc false
  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{text: "/offer " <> query} = msg, _state),
    do: Telixir.reply(msg, MyApp.Offers.render(query))

  def handle_message(%Telixir.Message{} = msg, count) do
    MyApp.Leads.record(msg.chat_id, msg.sender, msg.text)
    {:state, (count || 0) + 1}
  end
end

defmodule MyApp.ShopBot do
  @moduledoc false
  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{} = msg, _state) do
    case Telixir.Message.command(msg) do
      {"start", _args} ->
        Telixir.reply(msg, "Hi! Try /offer 3 rooms")

      {"offer", query} ->
        Telixir.reply(msg, MyApp.Offers.render(query), buttons: MyApp.Offers.types())

      _other ->
        :ok
    end
  end

  @impl Telixir.Handler
  def handle_callback(%Telixir.Callback{data: "type:" <> type} = callback, _state) do
    Telixir.answer(callback, "Saved")
    Telixir.edit_message(callback, "Type: #{type}", buttons: [])
  end
end

defmodule MyApp.EchoBot do
  @moduledoc false
  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{text: "/start" <> _rest} = msg, _state),
    do: Telixir.reply(msg, "Send me something")

  def handle_message(msg, _state), do: Telixir.reply(msg, "You said: #{msg.text}")
end

defmodule Telixir.Test.ReadmeExamplesTest do
  # async: false: the AgentInbox example reports to a registered test process.
  use ExUnit.Case, async: false

  alias Telixir.Test.Fake

  test "Quick start, with a bot" do
    fake = Fake.start(handlers: [MyApp.EchoBot])

    Fake.deliver(fake, "@ana", "/start")
    Fake.assert_sent(fake, "@ana", "Send me something")
    Fake.deliver(fake, "@ana", "hi")
    Fake.assert_sent(fake, "@ana", "You said: hi")
  end

  test "Test a bot offline" do
    fake = Fake.start(handlers: [MyApp.ShopBot])

    Fake.deliver(fake, "@ana", "/offer 3 rooms")
    offer = Fake.assert_sent(fake, "@ana", ~r/3 rooms/)

    Fake.click(fake, offer, "House")
    Fake.assert_answered(fake, "Saved")
    Fake.assert_edited(fake, "@ana", "Type: house")
  end

  test "Handle messages" do
    Process.register(self(), :readme_test)
    fake = Fake.start(handlers: [MyApp.AgentInbox])
    Fake.deliver(fake, "@ana", "/offer Utrecht")
    Fake.assert_sent(fake, "@ana", "3 homes for Utrecht")
    Fake.deliver(fake, "@ana", "hello")
    assert_receive {:lead, _chat, "hello"}
  end
end

defmodule Telixir.Test.ReadmeClientTest do
  use ExUnit.Case, async: true
  import Telixir.Text, only: :sigils

  alias Telixir.Test.Fake

  test "Send a message, format, buttons, pin, mark read, typing, get_messages, message/4" do
    fake = Fake.start(users: ["@ana"], me: [bot?: false, username: "agent_42"])
    c = fake.client

    {:ok, message} = Telixir.send_message(c, "@ana", "Lunch at 13:00?")
    {:ok, _reply} = Telixir.reply(message, "Confirmed", silent: true)

    lead = "@ana"
    lead_name = "Ana_fan"
    time = "15:00"
    count = 3
    url = "https://example.com"
    template = "**Hi**"

    {:ok, %{text: "Hi Ana_fan, the meeting is at 15:00"}} =
      Telixir.send_message(c, lead, ~m"Hi **#{lead_name}**, the meeting is at #{time}")

    {:ok, _found} =
      Telixir.send_message(
        c,
        lead,
        ~h|<b>Found</b> #{count} results, <a href="#{url}">see them</a>|
      )

    {:ok, _hi} =
      Telixir.send_message(c, lead, Telixir.Text.concat(["Hi ", Telixir.Text.bold(lead_name)]))

    {:ok, %{text: "Hi"}} = Telixir.send_message(c, lead, template, parse_mode: :markdown)

    {:ok, _which} =
      Telixir.send_message(c, "@ana", "Which type?",
        buttons: [
          [
            Telixir.Button.callback("House", "type:house"),
            Telixir.Button.callback("Flat", "type:flat")
          ],
          [Telixir.Button.url("All listings", "https://example.com/listings")]
        ]
      )

    {:ok, _photo} =
      Telixir.send_photo(c, "@ana", {:binary, "jpg", "menu.jpg"}, caption: "The menu")

    {:ok, _edited} = Telixir.edit_message(message, "Lunch moved to 13:30")
    :ok = Telixir.pin_message(message, silent: true)
    :ok = Telixir.unpin_message(message)
    :ok = Telixir.mark_read(c, "@ana")
    {:ok, "rendered"} = Telixir.typing(c, "@ana", fn -> "rendered" end)

    {:ok, [first, nil]} = Telixir.get_messages(c, "@ana", [message.id, 99_999])
    assert first.id == message.id

    {:ok, stored} = Telixir.message(c, "@ana", message.id)
    {:ok, _moved} = Telixir.edit_message(stored, "Moved again")
    {:ok, 2} = Telixir.delete_messages(c, "@ana", [message, stored.id + 1])

    {:ok, %Telixir.User{}} = Telixir.me(c)
    {:ok, peer} = Telixir.input_peer(c, "@ana")
    assert %{_: :inputPeerUser} = peer
  end
end

defmodule Telixir.Test.ReadmeConversationTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.Fake

  test "Wait for an answer" do
    fake = Fake.start(users: ["@agent_42"], me: [bot?: false])

    task =
      Task.async(fn ->
        Telixir.conversation(fake.client, "@agent_42", fn conv ->
          Telixir.Conversation.send_message!(conv, "Is the room free on Friday?")
          Telixir.Conversation.get_response!(conv).text
        end)
      end)

    Fake.assert_sent(fake, "@agent_42", "Friday")
    Fake.deliver(fake, "@agent_42", "Yes, until noon")
    assert {:ok, "Yes, until noon"} = Task.await(task)
  end
end
