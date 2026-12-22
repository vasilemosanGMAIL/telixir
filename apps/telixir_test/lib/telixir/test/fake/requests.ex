defmodule Telixir.Test.Fake.Requests do
  @moduledoc """
  The requests `Telixir.Test.Fake.Telegram` hands on: members (`Telixir.Test.Fake.MemberRequests`),
  profiles (`Telixir.Test.Fake.ProfileRequests`), contacts and searches
  (`Telixir.Test.Fake.ContactRequests`) and the bot's command menus (`Telixir.Test.Fake.Commands`). Anything else isn't faked
  (`METHOD_NOT_FAKED`).
  """

  alias Telixir.Test.Fake.Commands
  alias Telixir.Test.Fake.ContactRequests
  alias Telixir.Test.Fake.MemberRequests
  alias Telixir.Test.Fake.ProfileRequests

  @member_methods [
    :"channels.getParticipants",
    :"channels.getParticipant",
    :"messages.getFullChat",
    :"channels.editBanned",
    :"channels.editAdmin",
    :"messages.deleteChatUser",
    :"messages.editChatAdmin",
    :"channels.leaveChannel",
    :"messages.exportChatInvite"
  ]

  @profile_methods [
    :"users.getFullUser",
    :"channels.getFullChannel",
    :"account.updateProfile",
    :"account.updateUsername"
  ]

  @contact_methods [
    :"contacts.getContacts",
    :"contacts.importContacts",
    :"contacts.deleteContacts",
    :"contacts.block",
    :"contacts.unblock",
    :"contacts.search",
    :"messages.searchGlobal"
  ]

  @command_methods [:"bots.setBotCommands", :"bots.getBotCommands", :"bots.resetBotCommands"]

  @doc "Answers `request`, or refuses it as not faked."
  @spec handle(map(), map()) :: {term(), map()}
  def handle(%{_: name} = request, state) when name in @member_methods,
    do: MemberRequests.handle(request, state)

  def handle(%{_: name} = request, state) when name in @profile_methods,
    do: ProfileRequests.handle(request, state)

  def handle(%{_: name} = request, state) when name in @contact_methods,
    do: ContactRequests.handle(request, state)

  def handle(%{_: name} = request, state) when name in @command_methods,
    do: Commands.handle(request, state)

  def handle(%{_: _method}, state), do: {{:error, 400, "METHOD_NOT_FAKED"}, state}
end
