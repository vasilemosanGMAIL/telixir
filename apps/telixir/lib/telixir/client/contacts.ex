defmodule Telixir.Client.Contacts do
  @moduledoc """
  The functions behind the account's contacts (`Telixir.get_contacts/2`, `Telixir.add_contacts/3`,
  `Telixir.delete_contacts/3`) and blocking (`Telixir.block/3`, `Telixir.unblock/3`). Run in the caller's
  process. They're for user accounts: Telegram refuses them to bots.
  """

  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver

  @default_timeout 30_000

  @doc "See `Telixir.get_contacts/2`."
  @spec get(term(), keyword()) :: {:ok, [Telixir.User.t()]} | {:error, Telixir.Error.t()}
  def get(client, opts) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)

    case Requests.invoke(client, %{_: :"contacts.getContacts", hash: 0}, timeout: opts[:timeout]) do
      {:ok, %{_: :"contacts.contacts", users: users}} ->
        _result = Requests.remember(client, %{users: users, chats: []})
        {:ok, Enum.map(users, &Telixir.User.from_tl/1)}

      {:ok, _other} ->
        {:error, Telixir.Error.new(:protocol, "contacts.getContacts: no contacts in the answer")}

      {:error, _error} = error ->
        error
    end
  end

  @doc "See `Telixir.add_contacts/3`."
  @spec add(term(), [Telixir.Contact.t()], keyword()) ::
          {:ok, [Telixir.User.t() | nil]} | {:error, Telixir.Error.t()}
  def add(client, contacts, opts) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)
    inputs = for pair <- Enum.with_index(contacts), do: input_contact!(pair)
    request = %{_: :"contacts.importContacts", contacts: inputs}

    case Requests.invoke(client, request, timeout: opts[:timeout]) do
      {:ok, %{_: :"contacts.importedContacts"} = result} ->
        _result = Requests.remember(client, %{users: result.users, chats: []})
        {:ok, imported(result, length(contacts))}

      {:ok, _other} ->
        {:error,
         Telixir.Error.new(:protocol, "contacts.importContacts: no contacts in the answer")}

      {:error, _error} = error ->
        error
    end
  end

  defp input_contact!({%Telixir.Contact{phone: phone, first_name: first} = contact, index})
       when is_binary(phone) and phone != "" and is_binary(first) and first != "" do
    %{
      _: :inputPhoneContact,
      client_id: index,
      phone: phone,
      first_name: first,
      last_name: contact.last_name || ""
    }
  end

  defp input_contact!({_other, index}) do
    raise ArgumentError,
          "a contact is a %Telixir.Contact{} with a phone and a first name: number #{index + 1} " <>
            "isn't (its value isn't shown, it may hold a phone number)"
  end

  # In the order asked: the user each phone belongs to, or nil for one not on Telegram.
  defp imported(%{imported: imported, users: users}, count) do
    by_id = Map.new(users, &{&1.id, Telixir.User.from_tl(&1)})
    by_index = Map.new(imported, &{&1.client_id, Map.get(by_id, &1.user_id)})
    for index <- 0..(count - 1)//1, do: Map.get(by_index, index)
  end

  @doc "See `Telixir.delete_contacts/3`."
  @spec delete(term(), [Telixir.Peer.t()], keyword()) :: :ok | {:error, Telixir.Error.t()}
  def delete(client, users, opts) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, inputs} <- input_users(client, users, deadline),
         {:ok, _updates} <-
           Requests.invoke(client, %{_: :"contacts.deleteContacts", id: inputs},
             timeout: Requests.left(deadline)
           ),
         do: :ok
  end

  defp input_users(client, users, deadline) do
    collected =
      Enum.reduce_while(users, {:ok, []}, fn user, {:ok, acc} ->
        case input_user(client, user, deadline) do
          {:ok, input} -> {:cont, {:ok, [input | acc]}}
          {:error, _error} = error -> {:halt, error}
        end
      end)

    with {:ok, inputs} <- collected, do: {:ok, Enum.reverse(inputs)}
  end

  defp input_user(client, user, deadline) do
    case Resolver.resolve(client, user, Requests.left(deadline)) do
      {:ok, {%{_: :inputPeerUser, user_id: id, access_hash: hash}, _id}} ->
        {:ok, %{_: :inputUser, user_id: id, access_hash: hash}}

      {:ok, {_input, id}} ->
        {:error, Telixir.Error.new(:peer_invalid, "#{id} isn't a contact: not another user")}

      {:error, _error} = error ->
        error
    end
  end

  @doc "See `Telixir.block/3` and `Telixir.unblock/3`."
  @spec block(term(), Telixir.Peer.t(), boolean(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def block(client, peer, block?, opts) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)
    deadline = Requests.deadline(opts[:timeout])
    method = if block?, do: :"contacts.block", else: :"contacts.unblock"

    with {:ok, {input, _id}} <- Resolver.resolve(client, peer, Requests.left(deadline)),
         {:ok, _true} <-
           Requests.invoke(client, %{_: method, id: input}, timeout: Requests.left(deadline)),
         do: :ok
  end
end
