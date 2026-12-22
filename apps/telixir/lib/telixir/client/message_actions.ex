defmodule Telixir.Client.MessageActions do
  @moduledoc """
  What's done to a message or a chat, besides sending and editing, in the caller's process:
  pinning (`Telixir.pin_message/2`, `Telixir.unpin_message/2`), reacting (`Telixir.react/3`) and marking as
  read (`Telixir.mark_read/3`).

  Their answers move the account's update sequences: `Updates` objects and, for reading,
  `messages.affectedMessages`, which `Telixir.Client.Requests` hands to the updates engine.
  """

  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver

  @default_timeout 30_000
  @max_id 2_147_483_647

  @doc "See `Telixir.pin_message/2` and `Telixir.unpin_message/2`."
  @spec pin(Telixir.Message.t(), boolean(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def pin(%Telixir.Message{client: client, id: id} = message, pin?, opts) do
    allowed = if pin?, do: [silent: false, for_me_only: false], else: []
    opts = Keyword.validate!(opts, [timeout: @default_timeout] ++ allowed)
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, input} <- chat_input(message, Requests.left(deadline)) do
      request = %{
        _: :"messages.updatePinnedMessage",
        peer: input,
        id: id,
        unpin: not pin?,
        silent: opts[:silent] == true,
        pm_oneside: opts[:for_me_only] == true
      }

      done(Requests.invoke(client, request, timeout: Requests.left(deadline)))
    end
  end

  @doc "See `Telixir.react/3`."
  @spec react(Telixir.Message.t(), term(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def react(%Telixir.Message{client: client, id: id} = message, reactions, opts) do
    opts = Keyword.validate!(opts, big: false, timeout: @default_timeout)
    chosen = reactions!(reactions)
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, input} <- chat_input(message, Requests.left(deadline)) do
      # No reaction field at all takes this account's reactions off.
      request = %{
        _: :"messages.sendReaction",
        peer: input,
        msg_id: id,
        reaction: if(chosen != [], do: chosen),
        big: opts[:big] == true
      }

      done(Requests.invoke(client, request, timeout: Requests.left(deadline)))
    end
  end

  @doc "See `Telixir.mark_read/3`."
  @spec mark_read(term(), Telixir.Peer.t(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def mark_read(client, peer, opts) do
    opts = Keyword.validate!(opts, max_id: 0, timeout: @default_timeout)
    max_id = opts[:max_id]

    unless is_integer(max_id) and max_id in 0..@max_id,
      do:
        raise(
          ArgumentError,
          "max_id: must be a message id, or 0 for all, got: #{inspect(max_id)}"
        )

    deadline = Requests.deadline(opts[:timeout])

    with {:ok, {input, _chat_id}} <- Resolver.resolve(client, peer, Requests.left(deadline)) do
      request = read_request(input, max_id)
      done(Requests.invoke(client, request, timeout: Requests.left(deadline)))
    end
  end

  @doc "The `InputPeer` of a message's chat: from its chat (which carries a channel's hash)."
  @spec chat_input(Telixir.Message.t(), timeout()) :: {:ok, map()} | {:error, Telixir.Error.t()}
  def chat_input(%Telixir.Message{client: client} = message, timeout) do
    chat = message.chat || message.chat_id

    with {:ok, {input, _chat_id}} <- Resolver.resolve(client, chat, timeout), do: {:ok, input}
  end

  defp read_request(%{_: :inputPeerChannel, channel_id: id, access_hash: hash}, max_id) do
    channel = %{_: :inputChannel, channel_id: id, access_hash: hash}
    %{_: :"channels.readHistory", channel: channel, max_id: max_id}
  end

  defp read_request(input, max_id), do: %{_: :"messages.readHistory", peer: input, max_id: max_id}

  # "👍", {:custom, document_id}, or a list of them; nil or [] for none. Paid reactions are
  # messages.sendPaidReaction, not this.
  defp reactions!(nil), do: []
  defp reactions!(list) when is_list(list), do: Enum.map(list, &reaction!/1)
  defp reactions!(one), do: [reaction!(one)]

  defp reaction!(emoji) when is_binary(emoji) and emoji != "",
    do: %{_: :reactionEmoji, emoticon: emoji}

  defp reaction!({:custom, id}) when is_integer(id),
    do: %{_: :reactionCustomEmoji, document_id: id}

  defp reaction!(other) do
    raise ArgumentError,
          "a reaction is an emoji string or {:custom, document_id}, got: #{inspect(other)}"
  end

  defp done({:ok, _answer}), do: :ok
  defp done({:error, error}), do: {:error, error}
end
