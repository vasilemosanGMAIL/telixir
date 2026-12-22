defmodule Telixir.Peer do
  @moduledoc """
  The ways to name a user, group or channel. Every function that takes a `peer` accepts:

    * `"me"` or `"self"` - the logged-in account (its Saved Messages)
    * `"@username"`, `"username"`, or a link: `"t.me/username"`, `"https://t.me/username"`
    * `"+999 66 1 2345"` - a phone number (of a contact, or a user who allows it)
    * an id - Bot API style, the same as mtcute, Telethon and Pyrogram use: a user's id as is,
      a basic group's as `-id`, a channel's or supergroup's as `-100` followed by its id
      (`-1001234567890`)
    * a `%Telixir.User{}`, a `%Telixir.Chat{}`, a `%Telixir.Message{}` or a `%Telixir.Callback{}` (its chat)

  Ids and usernames are looked up in the account's peer cache first, which every result and
  update fills, and is saved with the session when the storage supports it. A username or
  phone that isn't cached is asked from Telegram once. A bare id that was never seen can't be
  used: Telegram needs the access hash that comes with the user or channel.
  """

  @channel_offset 1_000_000_000_000
  # Usernames start with a letter: digits alone are an id (an integer) or a phone ("+...").
  @link ~r{^(?:https?://)?(?:www\.)?(?:t|telegram)\.me/(?:s/)?@?([A-Za-z][A-Za-z0-9_]*)/?$}
  @username ~r/^@?([A-Za-z][A-Za-z0-9_]{2,31})$/

  @typedoc "Any form of peer that functions accept (see the moduledoc)."
  @type t ::
          String.t()
          | integer()
          | Telixir.User.t()
          | Telixir.Chat.t()
          | Telixir.Message.t()
          | Telixir.Callback.t()

  @typedoc "What a peer is: a user, a basic group or a channel (supergroups are channels)."
  @type kind :: :user | :chat | :channel

  @doc """
  What a peer string names, before any lookup: the account itself, a username (lowercase,
  without `@`) or a phone number (digits only; spaces, dashes and brackets are dropped).

  ## Examples

      iex> Telixir.Peer.parse("https://t.me/Durov")
      {:username, "durov"}
      iex> Telixir.Peer.parse(" +999 (66) 1-2345 ")
      {:phone, "9996612345"}
      iex> Telixir.Peer.parse("me")
      :self
      iex> Telixir.Peer.parse("not a peer")
      :error
      iex> Telixir.Peer.parse("9996612345")
      :error

  """
  @spec parse(String.t()) :: :self | {:username, String.t()} | {:phone, String.t()} | :error
  def parse(text) when is_binary(text) do
    case String.trim(text) do
      self when self in ["me", "self"] -> :self
      "+" <> phone -> phone(phone)
      trimmed -> username(trimmed)
    end
  end

  defp username(text) do
    case Regex.run(@link, text) || Regex.run(@username, text) do
      [_whole, name] -> {:username, String.downcase(name, :ascii)}
      nil -> :error
    end
  end

  defp phone(phone) do
    digits = String.replace(phone, ~r/[\s\-()]/, "")
    if digits =~ ~r/^\d{5,15}$/, do: {:phone, digits}, else: :error
  end

  @doc """
  The Bot API style id of a peer.

  ## Examples

      iex> Telixir.Peer.id(:user, 777)
      777
      iex> Telixir.Peer.id(:chat, 777)
      -777
      iex> Telixir.Peer.id(:channel, 1234567890)
      -1001234567890

  """
  @spec id(kind(), integer()) :: integer()
  def id(:user, id), do: id
  def id(:chat, id), do: -id
  def id(:channel, id), do: -(@channel_offset + id)

  @doc """
  What a Bot API style id names, and its id in the API.

  ## Examples

      iex> Telixir.Peer.split_id(777)
      {:user, 777}
      iex> Telixir.Peer.split_id(-777)
      {:chat, 777}
      iex> Telixir.Peer.split_id(-1001234567890)
      {:channel, 1234567890}

  """
  @spec split_id(integer()) :: {kind(), integer()}
  def split_id(id) when id > 0, do: {:user, id}
  def split_id(id) when id < -@channel_offset, do: {:channel, -id - @channel_offset}
  def split_id(id) when id < 0, do: {:chat, -id}

  @doc """
  The Bot API style id of a TL `Peer` (`peerUser`, `peerChat`, `peerChannel`).

  ## Examples

      iex> Telixir.Peer.from_tl(%{_: :peerChannel, channel_id: 5})
      -1000000000005

  """
  @spec from_tl(map()) :: integer()
  def from_tl(%{_: :peerUser, user_id: id}), do: id
  def from_tl(%{_: :peerChat, chat_id: id}), do: id(:chat, id)
  def from_tl(%{_: :peerChannel, channel_id: id}), do: id(:channel, id)

  @doc """
  The TL `Peer` of a Bot API style id.

  ## Examples

      iex> Telixir.Peer.to_tl(-777)
      %{_: :peerChat, chat_id: 777}

  """
  @spec to_tl(integer()) ::
          %{_: :peerUser, user_id: integer()}
          | %{_: :peerChat, chat_id: integer()}
          | %{_: :peerChannel, channel_id: integer()}
  def to_tl(id) do
    case split_id(id) do
      {:user, user_id} -> %{_: :peerUser, user_id: user_id}
      {:chat, chat_id} -> %{_: :peerChat, chat_id: chat_id}
      {:channel, channel_id} -> %{_: :peerChannel, channel_id: channel_id}
    end
  end
end
