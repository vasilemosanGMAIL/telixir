defmodule Telixir.Contact do
  @moduledoc ~S"""
  A shared contact in a message (`Telixir.Message.media`): what a user sends by pressing a
  `Telixir.Button.request_phone/1` button, or a contact card.

      def handle_message(%Telixir.Message{media: %Telixir.Contact{user_id: id} = contact} = msg, _state)
          when id == msg.sender_id do
        MyApp.Leads.save_phone(msg.sender_id, contact.phone)
      end

  A press of a `request_phone/1` button sends the user's own contact, so its `user_id` is the
  sender's; a forwarded card can be anyone's.

    * `phone` - the number as sent (a secret: left out of `inspect/1`)
    * `first_name`, `last_name` - as the sender has them
    * `user_id` - the contact's Telegram user id, or `nil` when they aren't on Telegram
    * `raw` - the TL `messageMediaContact`; left out of `inspect/1`
  """

  @derive {Inspect, except: [:phone, :raw]}
  defstruct [:phone, :first_name, :last_name, :user_id, raw: nil]

  @type t :: %__MODULE__{
          phone: String.t(),
          first_name: String.t(),
          last_name: String.t(),
          user_id: integer() | nil,
          raw: map() | nil
        }

  @doc """
  The contact of a TL `messageMediaContact`.

  ## Examples

      iex> media = %{_: :messageMediaContact, phone_number: "+31600000000", first_name: "Ana",
      ...>   last_name: "", vcard: "", user_id: 1000}
      iex> contact = Telixir.Contact.from_tl(media)
      iex> {contact.first_name, contact.user_id}
      {"Ana", 1000}
      iex> inspect(contact) =~ "+316"
      false
  """
  @spec from_tl(map()) :: t()
  def from_tl(%{_: :messageMediaContact} = media) do
    %__MODULE__{
      phone: media.phone_number,
      first_name: media.first_name,
      last_name: media.last_name,
      user_id: user_id(media.user_id),
      raw: media
    }
  end

  # Telegram sends 0 for a contact that isn't a Telegram user.
  defp user_id(0), do: nil
  defp user_id(id), do: id
end
