defmodule Telixir.Test.Fake.Objects do
  @moduledoc """
  The TL objects `Telixir.Test.Fake` answers with, built by hand with the fields the client reads.
  Optional fields are left out, as Telegram does; the tests check each against the schema
  (`Telixir.TL.Check`), so a new layer that adds a required field fails there, not in a user's test.
  """

  alias Telixir.TL.Api

  @date 1_700_000_000
  @channel_offset 1_000_000_000_000

  # The client reads the DC list and the limits; the other required fields are numbers but
  # these.
  @config_fields %{
    date: @date,
    expires: @date + 3_600,
    test_mode: true,
    this_dc: 2,
    dc_txt_domain_name: "",
    me_url_prefix: "https://t.me/",
    chat_size_max: 200,
    megagroup_size_max: 200_000,
    message_length_max: 4_096,
    caption_length_max: 1_024
  }

  @doc "The `config` of a test DC 2 at `port` on localhost."
  @spec config(:inet.port_number()) :: map()
  def config(port) do
    {required, _optional, _objects} = Api.__fields__(:config)
    zeros = Map.new(required, &{&1, 0})

    option = %{_: :dcOption, id: 2, ip_address: "127.0.0.1", port: port}
    fields = Map.merge(zeros, @config_fields)
    Map.merge(fields, %{_: :config, dc_options: [option]})
  end

  @doc "A TL `user`: `fields` holds `id`, `access_hash`, names and `bot?`."
  @spec user(map()) :: map()
  def user(fields) do
    base = %{
      _: :user,
      id: fields.id,
      access_hash: fields.access_hash,
      first_name: fields.first_name,
      flags: flags(self: fields[:self?], bot: fields.bot?)
    }

    base
    |> put(:username, fields[:username])
    |> put(:last_name, fields[:last_name])
    |> bot_info(fields.bot?)
  end

  # `bot` and `bot_info_version` share a flag: one without the other can't be encoded.
  defp bot_info(user, true), do: Map.put(user, :bot_info_version, 1)
  defp bot_info(user, _person), do: user

  @doc """
  A TL `message` in chat `chat_id` (Bot API style: a user's id, or a basic group's negative
  id), from user `from_id`, with an optional `media` (a TL `MessageMedia`).
  """
  @spec message(map()) :: map()
  def message(fields) do
    base = %{
      _: :message,
      id: fields.id,
      peer_id: peer(fields.chat_id),
      from_id: %{_: :peerUser, user_id: fields.from_id},
      flags: flags(out: fields.out?),
      date: @date + fields.id,
      message: fields.text
    }

    base
    |> put(:reply_to, reply_header(fields[:reply_to]))
    |> put(:reply_markup, fields[:reply_markup])
    |> put(:entities, fields[:entities])
    |> put(:edit_date, fields[:edit_date])
    |> put(:media, fields[:media])
    |> put(:grouped_id, fields[:grouped_id])
  end

  @doc "A TL `messageEmpty`: what `messages.getMessages` gives for an id with no message."
  @spec message_empty(integer()) :: map()
  def message_empty(id), do: %{_: :messageEmpty, id: id}

  @doc "A TL basic group `chat`: `fields` holds its `id` (positive, as TL has it) and `title`."
  @spec chat(map()) :: map()
  def chat(fields) do
    %{
      _: :chat,
      id: fields.id,
      title: fields.title,
      photo: %{_: :chatPhotoEmpty},
      participants_count: 2,
      date: @date,
      version: 1
    }
  end

  @doc """
  A TL supergroup `channel`: `fields` holds its `id` (positive, as TL has it), `title` and
  `access_hash`.
  """
  @spec channel(map()) :: map()
  def channel(fields) do
    %{
      _: :channel,
      id: fields.id,
      access_hash: fields.access_hash,
      title: fields.title,
      photo: %{_: :chatPhotoEmpty},
      date: @date,
      flags: [:megagroup]
    }
  end

  @doc "A TL `messageMediaPhoto` with a made-up photo `id` of `size` bytes."
  @spec photo(integer(), non_neg_integer()) :: map()
  def photo(id, size) do
    photo = %{
      _: :photo,
      id: id,
      access_hash: id * 3,
      file_reference: "ref",
      date: @date,
      sizes: [%{_: :photoSize, type: "y", w: 1280, h: 960, size: size}],
      dc_id: 2
    }

    %{_: :messageMediaPhoto, photo: photo}
  end

  @doc """
  A TL `messageMediaDocument` with a made-up document `id` of `size` bytes, its MIME type and
  TL attributes (`documentAttributeFilename`, ...).
  """
  @spec document(integer(), non_neg_integer(), String.t(), [map()]) :: map()
  def document(id, size, mime_type, attributes) do
    document = %{
      _: :document,
      id: id,
      access_hash: id * 3,
      file_reference: "ref",
      date: @date,
      mime_type: mime_type,
      size: size,
      dc_id: 2,
      attributes: attributes
    }

    %{_: :messageMediaDocument, document: document}
  end

  @doc "A TL `messageMediaContact`: `user_id` 0 for someone not on Telegram."
  @spec contact(String.t(), String.t(), integer()) :: map()
  def contact(phone, first_name, user_id) do
    %{
      _: :messageMediaContact,
      phone_number: phone,
      first_name: first_name,
      last_name: "",
      vcard: "",
      user_id: user_id
    }
  end

  @doc "A TL `messageMediaGeo` at `latitude`, `longitude`."
  @spec location(float(), float()) :: map()
  def location(latitude, longitude),
    do: %{
      _: :messageMediaGeo,
      geo: %{_: :geoPoint, lat: latitude, long: longitude, access_hash: 0}
    }

  defp reply_header(nil), do: nil
  defp reply_header(id), do: %{_: :messageReplyHeader, reply_to_msg_id: id}

  @doc "An `updates` object with `updates` and the `users` and `chats` they refer to."
  @spec updates([map()], [map()], [map()]) :: map()
  def updates(updates, users, chats \\ []),
    do: %{_: :updates, updates: updates, users: users, chats: chats, date: @date, seq: 0}

  @doc "`messages.messages` with `messages` and the `users` and `chats` they refer to."
  @spec messages([map()], [map()], [map()]) :: map()
  def messages(messages, users, chats),
    do: %{_: :"messages.messages", messages: messages, topics: [], users: users, chats: chats}

  @doc "The answer to `messages.sendMessage` in a private chat: message `id`, at `pts`."
  @spec short_sent(pos_integer(), pos_integer()) :: map()
  def short_sent(id, pts),
    do: %{_: :updateShortSentMessage, out: true, id: id, pts: pts, pts_count: 1, date: @date + id}

  @doc "`updates.state` at `pts` and `qts`."
  @spec state(non_neg_integer(), non_neg_integer()) :: map()
  def state(pts, qts),
    do: %{_: :"updates.state", pts: pts, qts: qts, date: @date, seq: 0, unread_count: 0}

  @doc "`updates.differenceEmpty`."
  @spec difference_empty() :: %{_: :"updates.differenceEmpty", date: integer(), seq: 0}
  def difference_empty,
    do: %{_: :"updates.differenceEmpty", date: System.os_time(:second), seq: 0}

  @doc "`messages.affectedMessages` at `pts`, moved by `count`."
  @spec affected(non_neg_integer(), non_neg_integer()) :: map()
  def affected(pts, count), do: %{_: :"messages.affectedMessages", pts: pts, pts_count: count}

  @doc "`contacts.resolvedPeer` for a TL `user`."
  @spec resolved(%{required(:id) => integer(), optional(atom()) => term()}) :: %{
          _: :"contacts.resolvedPeer",
          peer: map(),
          users: [map(), ...],
          chats: []
        }
  def resolved(%{id: id} = user),
    do: %{_: :"contacts.resolvedPeer", peer: peer(id), users: [user], chats: []}

  @doc """
  The TL `Peer` of chat `id`, Bot API style: `peerUser`, `peerChat` for a negative id, or
  `peerChannel` for a supergroup's.
  """
  @spec peer(integer()) :: map()
  def peer(id) when id < -@channel_offset,
    do: %{_: :peerChannel, channel_id: -id - @channel_offset}

  def peer(id) when id < 0, do: %{_: :peerChat, chat_id: -id}
  def peer(id), do: %{_: :peerUser, user_id: id}

  @doc "The chat id of a TL `Peer`, Bot API style: the inverse of `peer/1`."
  @spec chat_id(map()) :: integer()
  def chat_id(%{_: :peerChannel, channel_id: id}), do: -id - @channel_offset
  def chat_id(%{_: :peerChat, chat_id: id}), do: -id
  def chat_id(%{_: :peerUser, user_id: id}), do: id

  @doc """
  `object` as the client would decode it, with every field (absent optional ones as `nil`):
  for building `Telixir.*` structs in the test process from what the fake sent.
  """
  @spec full(Api.object()) :: Api.object()
  def full(object) do
    encoded = Api.encode(object)
    binary = IO.iodata_to_binary(encoded)
    {:ok, %{} = decoded} = Api.decode(binary)
    decoded
  end

  # `user` and `message` keep their set flags as a list, in schema order (Telixir.TL.flag?/2).
  defp flags(flags), do: for({name, true} <- flags, do: name)

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)
end
