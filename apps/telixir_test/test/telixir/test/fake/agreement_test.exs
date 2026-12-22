defmodule Telixir.Test.Fake.AgreementTest do
  # telixir's tests run on FakeTelegram, users' tests on Telixir.Test.Fake: two models of the
  # same
  # Telegram. The same steps, through Telixir, on both: where both answer, they must answer alike.
  use ExUnit.Case, async: true

  alias Telixir.MTProto.FakeServer
  alias Telixir.Test.Fake

  @phone "+99966 2 1234"
  @ana_id 7_001

  for kind <- [:fake_telegram, :telixir_test_fake] do
    describe "#{kind}" do
      setup do
        {client, ana} = start(unquote(kind))
        %{client: client, ana: ana}
      end

      test "a username nobody has", %{client: client} do
        assert {:error, %Telixir.Error{type: :username_not_occupied}} =
                 Telixir.send_message(client, "@nobody_here", "Hi")
      end

      test "send, edit and delete a message to a user", %{client: client, ana: ana} do
        assert {:ok, %Telixir.User{id: ^ana, username: "ana_visser"}} =
                 Telixir.get_chat(client, "@ana_visser")

        assert {:ok, %Telixir.Message{} = sent} =
                 Telixir.send_message(client, "@ana_visser", "Viewing?")

        assert %{chat_id: ^ana, text: "Viewing?", outgoing?: true} = sent
        assert is_integer(sent.id) and sent.id > 0

        assert {:ok, stored} = Telixir.message(client, ana, sent.id)

        assert {:ok, %Telixir.Message{id: id, text: "Viewing at 15:00?"}} =
                 Telixir.edit_message(stored, "Viewing at 15:00?")

        assert id == sent.id
        assert {:ok, 1} = Telixir.delete_messages(client, "@ana_visser", [sent.id])
        assert :ok = Telixir.delete_message(sent)
      end
    end
  end

  defp start(:fake_telegram) do
    ana = FakeTelegram.directory_user(@ana_id, username: "ana_visser", first_name: "Ana")
    fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}}, directory: [ana])
    name = {:agreement_test, make_ref()}

    opts = [
      name: name,
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    start_supervised!({Telixir, opts}, id: name)
    {:ok, _me} = Telixir.login(name, phone: @phone, code: "22222")
    {name, @ana_id}
  end

  defp start(:telixir_test_fake) do
    fake = Fake.start(me: %{id: 42, first_name: "Agent", bot?: false})
    %Telixir.User{id: ana} = Fake.user(fake, "@ana_visser")
    {fake.client, ana}
  end
end
