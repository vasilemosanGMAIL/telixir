defmodule Telixir.Client.MessageParts do
  @moduledoc """
  The typed parts of a `Telixir.Message` built from a TL `message` (`Telixir.Message.from_tl/4`): its
  dates, the message it replies to, where it was forwarded from, its `Telixir.Entity` list, its
  media (a `Telixir.Photo`, a `Telixir.Document`, or the TL for other kinds), its album, its
  `Telixir.Button` rows and its reactions.
  """

  @typedoc "A `Telixir.Message` field set from the TL message's own parts."
  @type field ::
          :action
          | :album_id
          | :buttons
          | :date
          | :edit_date
          | :entities
          | :media
          | :reply_to_id
          | :forwarded_from
          | :reactions

  @typedoc "A map with those fields: a `Telixir.Message`."
  @type fields :: %{required(field()) => term(), optional(atom()) => term()}

  @doc """
  `message` (a `Telixir.Message`, or any map with its fields) with the fields that come from the
  TL message's own parts. A plain map update: no field-by-field `struct/2` on the path every
  received message takes.
  """
  @spec put(fields(), %{required(:date) => integer() | nil, optional(atom()) => term()}) ::
          fields()
  def put(fields, message) do
    markup = Map.get(message, :reply_markup)

    %{
      fields
      | action: Map.get(message, :action),
        date: datetime(message.date),
        edit_date: datetime(Map.get(message, :edit_date)),
        reply_to_id: reply_to_id(Map.get(message, :reply_to)),
        forwarded_from: forwarded_from(Map.get(message, :fwd_from)),
        entities: entities(Map.get(message, :entities)),
        media: media(Map.get(message, :media)),
        album_id: Map.get(message, :grouped_id),
        buttons: Telixir.Button.rows(markup),
        reactions: reactions(Map.get(message, :reactions))
    }
  end

  defp forwarded_from(%{_: :messageFwdHeader} = header) do
    from = Map.get(header, :from_id)

    %{
      id: from && Telixir.Peer.from_tl(from),
      name: Map.get(header, :from_name),
      date: datetime(Map.get(header, :date))
    }
  end

  defp forwarded_from(_none), do: nil

  # Most first, as the apps show them.
  defp reactions(%{_: :messageReactions, results: results} = reactions) do
    mine = mine(reactions)

    counted =
      for %{_: :reactionCount, reaction: reaction, count: count} = result <- results,
          (named = reaction(reaction)) != nil,
          do: %{reaction: named, count: count, chosen?: chosen?(named, result, mine)}

    Enum.sort_by(counted, & &1.count, :desc)
  end

  defp reactions(_none), do: []

  # A `min` copy (shared, as in channel updates) leaves this account's choices out: unknown.
  # Paid ones are this account's when it's among the top reactors.
  defp mine(%{min: true}), do: :unknown

  defp mine(reactions) do
    reactors = Map.get(reactions, :top_reactors) || []
    Enum.any?(reactors, &(Map.get(&1, :my) == true))
  end

  defp chosen?(_named, _result, :unknown), do: nil
  defp chosen?(:paid, _result, paid_mine?), do: paid_mine?
  defp chosen?(_named, result, _paid_mine?), do: Map.get(result, :chosen_order) != nil

  defp reaction(%{_: :reactionEmoji, emoticon: emoji}), do: emoji
  defp reaction(%{_: :reactionCustomEmoji, document_id: id}), do: {:custom, id}
  defp reaction(%{_: :reactionPaid}), do: :paid
  defp reaction(_empty), do: nil

  defp media(%{_: :messageMediaPhoto} = media), do: Telixir.Photo.from_tl(media)
  defp media(%{_: :messageMediaDocument} = media), do: Telixir.Document.from_tl(media)
  defp media(%{_: :messageMediaContact} = media), do: Telixir.Contact.from_tl(media)
  defp media(%{_: :messageMediaGeo} = media), do: Telixir.Location.from_tl(media)
  defp media(%{_: :messageMediaEmpty}), do: nil
  defp media(other), do: other

  defp entities(nil), do: []
  defp entities(entities), do: Enum.map(entities, &Telixir.Entity.from_tl/1)

  defp reply_to_id(%{_: :messageReplyHeader} = header), do: Map.get(header, :reply_to_msg_id)
  defp reply_to_id(_none), do: nil

  defp datetime(nil), do: nil
  defp datetime(unix), do: DateTime.from_unix!(unix)
end
