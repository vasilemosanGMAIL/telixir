defmodule Telixir.Chat do
  @moduledoc """
  A group or channel.

    * `id` - Bot API style (`Telixir.Peer`): `-id` for a basic group, `-100...` for a channel or
      supergroup; pass it, or the struct, wherever a `peer` goes
    * `type` - `:group` (a basic group), `:supergroup` or `:channel` (broadcast)
    * `title`, `username` (without `@`, or `nil`)
    * `forbidden?` - the account was removed from it or banned; only id and title are known
    * `access_hash` - what requests about a channel need (`nil` for basic groups, and for
      a channel seen only in passing, whose hash Telegram accepts nowhere else)
    * `raw` - the TL `Chat` object, for fields not mapped here; left out of `inspect/1`
  """

  @derive {Inspect, except: [:raw]}
  @enforce_keys [:id, :type]
  defstruct [:id, :type, :title, :username, :access_hash, forbidden?: false, raw: nil]

  @type t :: %__MODULE__{
          id: integer(),
          type: :group | :supergroup | :channel,
          title: String.t() | nil,
          username: String.t() | nil,
          access_hash: integer() | nil,
          forbidden?: boolean(),
          raw: map() | nil
        }

  @doc """
  Builds a chat from a TL `Chat` object (`chat`, `chatForbidden`, `channel`,
  `channelForbidden`). Returns `nil` for `chatEmpty`.

  ## Examples

      iex> chat = Telixir.Chat.from_tl(%{_: :channel, id: 5, title: "News", username: "news",
      ...>   access_hash: 9, flags: []})
      iex> {chat.id, chat.type, chat.username}
      {-1000000000005, :channel, "news"}

  """
  @spec from_tl(map()) :: t() | nil
  def from_tl(%{_: :chat, id: id} = chat),
    do: %__MODULE__{id: Telixir.Peer.id(:chat, id), type: :group, title: chat.title, raw: chat}

  def from_tl(%{_: :chatForbidden, id: id} = chat) do
    %__MODULE__{
      id: Telixir.Peer.id(:chat, id),
      type: :group,
      title: chat.title,
      forbidden?: true,
      raw: chat
    }
  end

  def from_tl(%{_: kind, id: id} = channel) when kind in [:channel, :channelForbidden] do
    %__MODULE__{
      id: Telixir.Peer.id(:channel, id),
      type: channel_type(channel),
      title: channel.title,
      username: Map.get(channel, :username),
      access_hash: if(Telixir.TL.flag?(channel, :min), do: nil, else: channel.access_hash),
      forbidden?: kind == :channelForbidden,
      raw: channel
    }
  end

  def from_tl(%{_: :chatEmpty}), do: nil

  defp channel_type(channel) do
    if Telixir.TL.flag?(channel, :megagroup) or Telixir.TL.flag?(channel, :gigagroup),
      do: :supergroup,
      else: :channel
  end
end
