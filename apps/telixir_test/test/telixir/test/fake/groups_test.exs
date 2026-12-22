defmodule Telixir.Test.Fake.GroupsTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.Fake

  # A moderating bot, as an app would write it: welcomes, bans spam, mutes, promotes.
  defmodule ModBot do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_member(%Telixir.MemberUpdate{change: :joined, user: user} = update, _state),
      do: Telixir.send_message(update.client, update.chat_id, "Welcome, #{user.first_name}")

    def handle_member(%Telixir.MemberUpdate{change: change, user_id: user_id} = update, _state),
      do: Telixir.send_message(update.client, update.chat_id, "#{change}: #{user_id}")

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{text: "cheap pills" <> _rest} = message, _state) do
      :ok = Telixir.ban(message.client, message.chat_id, message.sender_id)
      {:ok, 1} = Telixir.delete_messages(message.client, message.chat_id, [message.id])
      :ok
    end

    def handle_message(%Telixir.Message{text: "/mute"} = message, _state) do
      :ok = Telixir.restrict(message.client, message.chat_id, message.sender_id, [:send_messages])
      Telixir.reply(message, "Muted")
    end

    def handle_message(%Telixir.Message{text: "/mod"} = message, _state) do
      :ok =
        Telixir.promote(message.client, message.chat_id, message.sender_id, [:delete_messages],
          rank: "Mod"
        )

      Telixir.reply(message, "Promoted")
    end

    def handle_message(%Telixir.Message{text: "/admins"} = message, _state) do
      admins = Telixir.stream_members(message.client, message.chat_id, filter: :admins)
      Telixir.reply(message, "#{Enum.count(admins)} admins")
    end

    def handle_message(%Telixir.Message{} = message, _state),
      do: Telixir.reply(message, "Got: #{message.text}")
  end

  setup do
    fake = Fake.start(handlers: [ModBot])
    %{fake: fake, group: Fake.supergroup(fake, "Listings Amsterdam")}
  end

  describe "a supergroup" do
    test "is a Telixir.Chat the client can use, and its messages arrive in order", %{
      fake: fake,
      group: group
    } do
      assert %Telixir.Chat{type: :supergroup, title: "Listings Amsterdam", access_hash: hash} =
               group

      assert is_integer(hash)
      assert Fake.supergroup(fake, "listings amsterdam") == group

      for text <- ["one", "two", "three"], do: Fake.deliver(fake, "@ana", text, chat: group)

      for text <- ["one", "two", "three"], do: Fake.assert_sent(fake, group, "Got: #{text}")

      assert Fake.deliver(fake, "@bo", "four", chat: {:supergroup, "Listings Amsterdam"}).chat_id ==
               group.id

      Fake.assert_sent(fake, group, "Got: four")
    end

    test "has the account as an admin with every right", %{fake: fake, group: group} do
      assert %Telixir.Member{status: :admin, rights: rights} =
               Fake.member(fake, group, Fake.me(fake))

      assert rights == Telixir.Member.admin_rights()
      assert :ban_users in rights
      assert Fake.member(fake, group, "@nobody") == nil
    end

    test "pins a message in its own sequence", %{fake: fake, group: group} do
      Fake.deliver(fake, "@ana", "hello", chat: group)
      reply = Fake.assert_sent(fake, group, "Got: hello")

      assert :ok = Telixir.pin_message(reply)
      assert [%Telixir.Message{id: id}] = Fake.pinned(fake)
      assert id == reply.id

      # The supergroup's pts moved: a next message still arrives.
      Fake.deliver(fake, "@ana", "after", chat: group)
      Fake.assert_sent(fake, group, "Got: after")
    end
  end

  describe "members" do
    test "joining and leaving reach handle_member", %{fake: fake, group: group} do
      assert %Telixir.Member{status: :member, user: %Telixir.User{username: "ana"}} =
               Fake.join(fake, "@ana", group)

      Fake.assert_sent(fake, group, "Welcome, Ana")

      assert :ok = Fake.leave(fake, "@ana", group)
      ana = Fake.user(fake, "@ana")
      Fake.assert_sent(fake, group, "left: #{ana.id}")
      assert Fake.member(fake, group, "@ana") == nil
    end

    # A supergroup's plain member carries no inviter in TL; a basic group's does.
    test "someone added by another user records who added them", %{fake: fake} do
      family = Fake.group(fake, "Family")
      bo = Fake.user(fake, "@bo")
      assert %Telixir.Member{invited_by: invited_by} = Fake.join(fake, "@ana", family, by: "@bo")
      assert invited_by == bo.id
    end

    test "a user posting joins quietly", %{fake: fake, group: group} do
      Fake.deliver(fake, "@ana", "hi", chat: group)
      Fake.assert_sent(fake, group, "Got: hi")
      Fake.refute_sent(fake, group)
      assert %Telixir.Member{status: :member} = Fake.member(fake, group, "@ana")
    end

    test "a ban removes the user and the message, and they can't post or join again", %{
      fake: fake,
      group: group
    } do
      Fake.join(fake, "@spammer", group)
      Fake.assert_sent(fake, group, "Welcome, Spammer")

      spam = Fake.deliver(fake, "@spammer", "cheap pills here", chat: group)
      spammer = Fake.user(fake, "@spammer")
      Fake.assert_sent(fake, group, "banned: #{spammer.id}")

      me = Fake.me(fake)

      assert %Telixir.Member{status: :banned, banned_by: banned_by} =
               Fake.member(fake, group, "@spammer")

      assert banned_by == me.id
      assert spam.id in Fake.deleted(fake)

      assert_raise ArgumentError, ~r/@spammer is banned from "Listings Amsterdam"/, fn ->
        Fake.deliver(fake, "@spammer", "again", chat: group)
      end

      assert_raise ArgumentError, ~r/banned/, fn -> Fake.join(fake, "@spammer", group) end
    end

    test "a muted user can't send, and an unban lets them back", %{fake: fake, group: group} do
      Fake.deliver(fake, "@ana", "/mute", chat: group)
      Fake.assert_sent(fake, group, "Muted")
      ana = Fake.user(fake, "@ana")
      Fake.assert_sent(fake, group, "restricted: #{ana.id}")

      assert %Telixir.Member{status: :restricted, restrictions: [:send_messages]} =
               Fake.member(fake, group, "@ana")

      assert_raise ArgumentError, ~r/may not send messages in/, fn ->
        Fake.deliver(fake, "@ana", "hello?", chat: group)
      end

      assert :ok = Telixir.unban(fake.client, group, ana)
      Fake.assert_sent(fake, group, "updated: #{ana.id}")
      assert %Telixir.Member{status: :member} = Fake.member(fake, group, "@ana")
    end

    test "a promotion shows in the admins list", %{fake: fake, group: group} do
      Fake.deliver(fake, "@ana", "/mod", chat: group)
      Fake.assert_sent(fake, group, "Promoted")
      ana = Fake.user(fake, "@ana")
      Fake.assert_sent(fake, group, "promoted: #{ana.id}")

      assert %Telixir.Member{status: :admin, rights: [:delete_messages], rank: "Mod"} =
               Fake.member(fake, group, "@ana")

      Fake.deliver(fake, "@ana", "/admins", chat: group)
      Fake.assert_sent(fake, group, "2 admins")
    end

    test "the client lists, searches and finds members", %{fake: fake, group: group} do
      for name <- ["@ana", "@anton", "@bo"], do: Fake.join(fake, name, group)

      ids = fn opts ->
        members = Telixir.stream_members(fake.client, group, opts)
        Enum.map(members, & &1.user_id)
      end

      [ana, anton, bo] = for name <- ["@ana", "@anton", "@bo"], do: Fake.user(fake, name).id
      assert ids.([]) -- [Fake.me(fake).id] == [ana, anton, bo]
      assert ids.(search: "an") == [ana, anton]
      assert length(ids.(limit: 2)) == 2

      assert {:ok, %Telixir.Member{status: :member}} = Telixir.get_member(fake.client, group, bo)
      outsider = Fake.user(fake, "@outsider")

      assert {:error, %Telixir.Error{type: :user_not_participant}} =
               Telixir.get_member(fake.client, group, outsider)
    end

    test "the client leaves, and makes invite links", %{fake: fake, group: group} do
      assert {:ok, %Telixir.Invite{link: "https://t.me/+fake1", usage_limit: 5}} =
               Telixir.create_invite_link(fake.client, group, usage_limit: 5)

      assert {:ok, %Telixir.Invite{link: "https://t.me/+fake2", request_needed?: true}} =
               Telixir.create_invite_link(fake.client, group, request_needed: true)

      assert :ok = Telixir.leave_chat(fake.client, group)
      assert Fake.member(fake, group, Fake.me(fake)) == nil
    end
  end

  describe "refusals and reversals" do
    test "the fake refuses as Telegram does, and undoes bans, mutes and promotions", %{
      fake: fake,
      group: group
    } do
      ana = Fake.user(fake, "@ana")
      Fake.join(fake, "@ana", group)

      assert :ok = Telixir.promote(fake.client, group, ana, [:pin_messages])
      assert :ok = Telixir.promote(fake.client, group, ana, [])
      assert %Telixir.Member{status: :member} = Fake.member(fake, group, ana)
      # Taking rights from a plain member changes nothing.
      assert :ok = Telixir.promote(fake.client, group, ana, [])

      assert :ok = Telixir.ban(fake.client, group, ana)
      assert :ok = Telixir.unban(fake.client, group, ana)
      assert Fake.member(fake, group, ana) == nil

      family = Fake.group(fake, "Family")

      assert {:error, %Telixir.Error{type: :user_not_participant}} =
               Telixir.kick(fake.client, family, ana)

      assert :ok = Telixir.promote(fake.client, family, ana, [])
      assert %Telixir.Member{status: :member} = Fake.member(fake, family, ana)

      assert {:ok, %Telixir.Invite{link: "https://t.me/+fake1"}} =
               Telixir.create_invite_link(fake.client, family)

      assert :ok = Telixir.leave_chat(fake.client, family)
      assert Fake.member(fake, family, Fake.me(fake)) == nil
    end
  end

  describe "a basic group" do
    test "lists its members, makes admins and removes members", %{fake: fake} do
      group = Fake.group(fake, "Family")
      Fake.join(fake, "@ana", group)
      Fake.assert_sent(fake, group, "Welcome, Ana")
      ana = Fake.user(fake, "@ana")

      members = Telixir.stream_members(fake.client, group)
      assert Enum.map(members, & &1.user_id) == [Fake.me(fake).id, ana.id]

      assert :ok = Telixir.promote(fake.client, group, ana, [:ban_users])
      assert %Telixir.Member{status: :admin} = Fake.member(fake, group, ana)

      assert :ok = Telixir.kick(fake.client, group, ana)
      Fake.assert_sent(fake, group, "left: #{ana.id}")
      assert Fake.member(fake, group, ana) == nil

      assert {:error, %Telixir.Error{type: :supergroup_required}} =
               Telixir.restrict(fake.client, group, ana, [:send_media])
    end
  end
end
