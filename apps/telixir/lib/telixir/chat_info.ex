defmodule Telixir.ChatInfo do
  @moduledoc """
  What `Telixir.get_chat_info/3` reads about a user, bot, group or channel, beyond `Telixir.User` and
  `Telixir.Chat`: its description, how many members it has, its pinned message, its invite link,
  a bot's description and commands.

    * `chat` - the `Telixir.User` or `Telixir.Chat` itself
    * `about` - a user's bio, a group's or channel's description, a bot's short "about"
      (`nil` when empty)
    * `members_count` - members of a group or channel; `nil` for a user, or when Telegram
      hides it (a channel you don't admin may)
    * `admins_count`, `online_count` - for supergroups and channels, when Telegram says
    * `pinned_message_id` - the newest pinned message, or `nil`
    * `invite_link` - the chat's primary invite link, for admins who can see it
    * `linked_chat_id` - a channel's discussion group, or a group's channel
    * `slow_mode` - seconds a member must wait between messages in a supergroup, or `nil`
    * `common_chats_count` - groups you share with a user
    * `bot_description` - the text a bot shows before its first /start
    * `bot_commands` - a bot's command menu for you, as `{command, description}`
    * `raw` - the TL `UserFull` or `ChatFull`, for anything else

  `inspect/1` leaves out `raw` (it holds the users' phone numbers) and `invite_link` (anyone
  who has it can join).
  """

  @derive {Inspect, except: [:raw, :invite_link]}
  defstruct [
    :chat,
    :about,
    :members_count,
    :admins_count,
    :online_count,
    :pinned_message_id,
    :invite_link,
    :linked_chat_id,
    :slow_mode,
    :common_chats_count,
    :bot_description,
    bot_commands: [],
    raw: nil
  ]

  @type t :: %__MODULE__{
          chat: Telixir.User.t() | Telixir.Chat.t(),
          about: String.t() | nil,
          members_count: non_neg_integer() | nil,
          admins_count: non_neg_integer() | nil,
          online_count: non_neg_integer() | nil,
          pinned_message_id: integer() | nil,
          invite_link: String.t() | nil,
          linked_chat_id: integer() | nil,
          slow_mode: pos_integer() | nil,
          common_chats_count: non_neg_integer() | nil,
          bot_description: String.t() | nil,
          bot_commands: [{String.t(), String.t()}],
          raw: map() | nil
        }

  @doc """
  Builds the info from a TL `UserFull` or `ChatFull` and the user or chat it's about.

  ## Examples

      iex> user = %Telixir.User{id: 7, first_name: "Ana"}
      iex> info = Telixir.ChatInfo.from_tl(%{_: :userFull, id: 7, about: "Agent", pinned_msg_id: 12,
      ...>   common_chats_count: 2, bot_info: nil, flags: []}, user)
      iex> {info.about, info.pinned_message_id, info.common_chats_count, info.members_count}
      {"Agent", 12, 2, nil}

  """
  @spec from_tl(map(), Telixir.User.t() | Telixir.Chat.t()) :: t()
  def from_tl(%{_: :userFull} = full, chat) do
    {description, commands} = bot(full[:bot_info])

    %__MODULE__{
      chat: chat,
      about: text(full[:about]),
      pinned_message_id: full[:pinned_msg_id],
      common_chats_count: full[:common_chats_count],
      bot_description: description,
      bot_commands: commands,
      raw: full
    }
  end

  def from_tl(%{_: :channelFull} = full, chat) do
    {description, commands} = bots(full[:bot_info])

    %__MODULE__{
      chat: chat,
      about: text(full[:about]),
      members_count: full[:participants_count],
      admins_count: full[:admins_count],
      online_count: full[:online_count],
      pinned_message_id: full[:pinned_msg_id],
      invite_link: link(full[:exported_invite]),
      linked_chat_id: full[:linked_chat_id] && Telixir.Peer.id(:channel, full.linked_chat_id),
      slow_mode: positive(full[:slowmode_seconds]),
      bot_description: description,
      bot_commands: commands,
      raw: full
    }
  end

  def from_tl(%{_: :chatFull} = full, chat) do
    {description, commands} = bots(full[:bot_info])

    %__MODULE__{
      chat: chat,
      about: text(full[:about]),
      members_count: count(full[:participants]),
      pinned_message_id: full[:pinned_msg_id],
      invite_link: link(full[:exported_invite]),
      bot_description: description,
      bot_commands: commands,
      raw: full
    }
  end

  # A group's info lists each of its bots; the description is the first's.
  defp bots([first | _rest]), do: bot(first)
  defp bots(_none), do: {nil, []}

  defp bot(%{_: :botInfo} = info) do
    commands = for %{command: name, description: text} <- info[:commands] || [], do: {name, text}
    {text(info[:description]), commands}
  end

  defp bot(_none), do: {nil, []}

  defp count(%{_: :chatParticipants, participants: participants}), do: length(participants)
  defp count(_hidden), do: nil

  defp link(%{_: :chatInviteExported, link: link}), do: link
  defp link(_none), do: nil

  defp text(""), do: nil
  defp text(text), do: text

  defp positive(seconds) when is_integer(seconds) and seconds > 0, do: seconds
  defp positive(_none), do: nil
end
