defmodule Telixir.Test.Fake.ContactsTest do
  # Contacts, blocking and searches on Telixir.Test.Fake, for a user account.
  use ExUnit.Case, async: true

  alias Telixir.Test.Fake
  alias Telixir.Test.Fake.ContactRequests
  alias Telixir.Test.Fake.Server

  setup do
    %{fake: Fake.start(me: %{first_name: "Agent", bot?: false})}
  end

  test "adds contacts by phone, lists and deletes them", %{fake: fake} do
    ana = Fake.user(fake, "@ana_visser")

    contacts = [
      %Telixir.Contact{phone: "+99966 #{ana.id}", first_name: "Ana"},
      %Telixir.Contact{phone: "+31687654321", first_name: "Nobody"}
    ]

    assert {:ok, [%Telixir.User{id: id}, nil]} = Telixir.add_contacts(fake.client, contacts)
    assert id == ana.id
    assert [%Telixir.User{id: ^id}] = Fake.contacts(fake)
    assert {:ok, [%Telixir.User{id: ^id}]} = Telixir.get_contacts(fake.client)

    assert :ok = Telixir.delete_contacts(fake.client, ["@ana_visser"])
    assert Fake.contacts(fake) == []
    assert {:ok, []} = Telixir.get_contacts(fake.client)
  end

  test "blocks and unblocks", %{fake: fake} do
    bo = Fake.user(fake, "@bo_homes")

    assert :ok = Telixir.block(fake.client, "@bo_homes")
    assert [%Telixir.User{id: id}] = Fake.blocked(fake)
    assert id == bo.id
    assert :ok = Telixir.unblock(fake.client, "@bo_homes")
    assert Fake.blocked(fake) == []
  end

  test "searches chats: contacts first, then users and groups", %{fake: fake} do
    ana = Fake.user(fake, "@ana_utrecht")
    Fake.user(fake, "@utrecht_homes")
    Fake.supergroup(fake, "Utrecht rentals")
    Fake.group(fake, "Family")

    {:ok, _added} =
      Telixir.add_contacts(fake.client, [
        %Telixir.Contact{phone: "+99966#{ana.id}", first_name: "Ana"}
      ])

    assert {:ok, [first, second, third]} = Telixir.search_chats(fake.client, "utrecht")
    assert %Telixir.User{username: "ana_utrecht"} = first
    assert %Telixir.User{username: "utrecht_homes"} = second
    assert %Telixir.Chat{type: :supergroup, title: "Utrecht rentals"} = third
    assert {:ok, [%Telixir.Chat{title: "Family"}]} = Telixir.search_chats(fake.client, "fam")
    assert {:ok, [_one]} = Telixir.search_chats(fake.client, "utrecht", limit: 1)
  end

  test "searches messages in every chat, newest first", %{fake: fake} do
    group = Fake.group(fake, "Family")
    Fake.deliver(fake, "@ana_visser", "3 rooms near the park")
    Fake.deliver(fake, "@bo_homes", "Who has 3 ROOMS?", chat: group)
    Fake.deliver(fake, "@bo_homes", "2 rooms")

    stream = Telixir.search_messages(fake.client, "3 rooms")
    found = Enum.to_list(stream)
    assert Enum.map(found, & &1.text) == ["Who has 3 ROOMS?", "3 rooms near the park"]
    assert [%Telixir.Message{chat_id: chat_id}, %Telixir.Message{}] = found
    assert chat_id == group.id
  end

  test "a bot is refused, as by Telegram" do
    fake = Fake.start()

    assert {:error, %Telixir.Error{message: "BOT_METHOD_INVALID"}} =
             Telixir.get_contacts(fake.client)

    assert {:error, %Telixir.Error{}} = Telixir.search_chats(fake.client, "x")
  end

  test "blocking something other than a user is refused", %{fake: fake} do
    state = Server.state(fake.server)
    request = %{_: :"contacts.block", id: %{_: :inputPeerChat, chat_id: 1}}
    assert {{:error, 400, "PEER_ID_INVALID"}, _state} = ContactRequests.handle(request, state)
  end
end
