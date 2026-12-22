defmodule Telixir.Conversation do
  # The conversation API in one module, like the Telixir facade: text, photos, files and albums,
  # the waits, open and close. Its specs name those types: that's what the count measures.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc ~S"""
  A conversation in one chat, step by step: send, then wait for what comes back. Open one
  with `Telixir.conversation/4`:

      {:ok, answer} =
        Telixir.conversation(:lead_client, "@agent_42", fn conv ->
          Telixir.Conversation.send_message!(conv, "Is the flat on Oudegracht still free?")
          %Telixir.Message{text: answer} = Telixir.Conversation.get_response!(conv)
          answer
        end)

  It listens from the moment it opens, so a reply that arrives before you ask for it is
  kept. Each message is returned once, in order, including replies that came before your
  latest send; a message that doesn't match a wait (`get_reply/2` for another message, say)
  stays for a later one. Waits time out after the conversation's `:timeout` (30 s by
  default), or the `timeout:` given to the call.

  Conversations are for scripts, tests and one-off flows. A dialogue with people that lasts
  (a lead answering questions over a day) belongs in `Telixir.Handler` per-chat state, and its
  steps in your database: a conversation blocks its caller, and ends with it.
  """

  alias Telixir.Client.Album
  alias Telixir.Client.Media
  alias Telixir.Client.MessageActions
  alias Telixir.Client.Messages

  @enforce_keys [:client, :chat_id, :peer, :pid, :timeout]
  defstruct [:client, :chat_id, :peer, :pid, :timeout]

  @typedoc """
  An open conversation: its `client` and `chat_id`. `peer` is how it was named (sends go
  there), `pid` the process holding what arrived, `timeout` the default for waits.
  """
  @type t :: %__MODULE__{
          client: term(),
          chat_id: integer(),
          peer: Telixir.Peer.t(),
          pid: pid(),
          timeout: pos_integer()
        }

  @doc """
  Opens a conversation in `peer`'s chat without a function around it, for when it must stay
  open across steps of the caller's own (an ExUnit test and its setup, say). Takes the
  options of `Telixir.conversation/4`. It ends with `close/1`, or when the calling process exits.

      {:ok, conv} = Telixir.Conversation.open(:lead_client, "@agent_42")
      Telixir.Conversation.send_message!(conv, "Hi")
      :ok = Telixir.Conversation.close(conv)

  `Telixir.conversation/4` is the safer form when a function fits: it always closes.
  """
  @spec open(Telixir.client(), Telixir.Peer.t(), keyword()) ::
          {:ok, t()} | {:error, Telixir.Error.t()}
  defdelegate open(client, peer, opts \\ []), to: Telixir.Client.Conversation.Runner

  @doc "Like `open/3`, but returns the conversation or raises `Telixir.Error`."
  @spec open!(Telixir.client(), Telixir.Peer.t(), keyword()) :: t()
  def open!(client, peer, opts \\ []) do
    case open(client, peer, opts) do
      {:ok, conversation} -> conversation
      {:error, error} -> raise error
    end
  end

  @doc "Closes a conversation from `open/3`; closing one that has ended already is fine."
  @spec close(t()) :: :ok
  defdelegate close(conversation), to: Telixir.Client.Conversation.Runner

  @doc """
  Sends `text` (a string or `Telixir.Text`) in the conversation's chat; takes the options of
  `Telixir.send_message/4`. Replies to it are what `get_reply/2` waits for by default.
  """
  @spec send_message(t(), String.t() | Telixir.Text.t(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def send_message(%__MODULE__{} = conversation, text, opts \\ []) do
    if_open(conversation, fn ->
      result = Messages.send_message(conversation.client, conversation.peer, text, opts)
      sent(conversation, result)
    end)
  end

  @doc "Sends a photo in the conversation's chat; takes the options of `Telixir.send_photo/4`."
  @spec send_photo(t(), Telixir.file(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def send_photo(%__MODULE__{} = conversation, file, opts \\ []) do
    if_open(conversation, fn ->
      result =
        Media.send_media(
          conversation.client,
          conversation.peer,
          :photo,
          file,
          opts
        )

      sent(conversation, result)
    end)
  end

  @doc "Sends a file in the conversation's chat; takes the options of `Telixir.send_document/4`."
  @spec send_document(t(), Telixir.file(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def send_document(%__MODULE__{} = conversation, file, opts \\ []) do
    if_open(conversation, fn ->
      result =
        Media.send_media(
          conversation.client,
          conversation.peer,
          :document,
          file,
          opts
        )

      sent(conversation, result)
    end)
  end

  @doc "Sends an album in the conversation's chat; takes the options of `Telixir.send_album/4`."
  @spec send_album(t(), [Telixir.album_item()], keyword()) ::
          {:ok, [Telixir.Message.t()]} | {:error, Telixir.Error.t()}
  def send_album(%__MODULE__{} = conversation, files, opts \\ []) do
    if_open(conversation, fn ->
      result =
        Album.send_album(conversation.client, conversation.peer, files, opts)

      sent_all(conversation, result)
    end)
  end

  @doc "Like `send_photo/3`, but returns the message or raises `Telixir.Error`."
  @spec send_photo!(t(), Telixir.file(), keyword()) :: Telixir.Message.t()
  def send_photo!(conversation, file, opts \\ []), do: ok!(send_photo(conversation, file, opts))

  @doc "Like `send_document/3`, but returns the message or raises `Telixir.Error`."
  @spec send_document!(t(), Telixir.file(), keyword()) :: Telixir.Message.t()
  def send_document!(conversation, file, opts \\ []),
    do: ok!(send_document(conversation, file, opts))

  @doc "Like `send_album/3`, but returns the messages or raises `Telixir.Error`."
  @spec send_album!(t(), [Telixir.album_item()], keyword()) :: [Telixir.Message.t()]
  def send_album!(conversation, files, opts \\ []) do
    case send_album(conversation, files, opts) do
      {:ok, messages} -> messages
      {:error, error} -> raise error
    end
  end

  # A closed conversation sends nothing: a send that went out but then failed to register
  # would tempt a caller to send it again.
  defp if_open(conversation, send) do
    if Process.alive?(conversation.pid),
      do: send.(),
      else: {:error, Telixir.Error.new(:conversation_closed, "the conversation has ended")}
  end

  # Tells the conversation what it sent: in Saved Messages that's how it tells its own
  # messages from the answers, and replies are matched to the last one.
  defp sent_all(conversation, {:ok, messages}) do
    Enum.reduce_while(messages, {:ok, messages}, fn message, ok ->
      case call(conversation, {:sent, message.id}, conversation.timeout) do
        :ok -> {:cont, ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp sent_all(_conversation, {:error, error}), do: {:error, error}

  defp sent(conversation, {:ok, message}) do
    with :ok <- call(conversation, {:sent, message.id}, conversation.timeout),
         do: {:ok, message}
  end

  defp sent(_conversation, {:error, error}), do: {:error, error}

  @doc "Like `send_message/3`, but returns the message or raises `Telixir.Error`."
  @spec send_message!(t(), String.t() | Telixir.Text.t(), keyword()) :: Telixir.Message.t()
  def send_message!(conversation, text, opts \\ []),
    do: ok!(send_message(conversation, text, opts))

  @doc """
  The next message from the other side, waiting for it if none has arrived. Options:
  `timeout:` (ms).
  """
  @spec get_response(t(), keyword()) :: {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def get_response(%__MODULE__{} = conversation, opts \\ []),
    do: wait(conversation, :response, opts)

  @doc "Like `get_response/2`, but returns the message or raises `Telixir.Error`."
  @spec get_response!(t(), keyword()) :: Telixir.Message.t()
  def get_response!(conversation, opts \\ []), do: ok!(get_response(conversation, opts))

  @doc """
  The next message that replies to `to:` (a message or id; default the last one sent with
  `send_message/3`). Options: `to:`, `timeout:`.
  """
  @spec get_reply(t(), keyword()) :: {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def get_reply(%__MODULE__{} = conversation, opts \\ []) do
    case id(Keyword.get(opts, :to), conversation) do
      nil -> {:error, Telixir.Error.new(:nothing_sent, "nothing was sent to wait for a reply to")}
      {:error, error} -> {:error, error}
      id -> wait(conversation, {:reply, id}, opts)
    end
  end

  @doc "Like `get_reply/2`, but returns the message or raises `Telixir.Error`."
  @spec get_reply!(t(), keyword()) :: Telixir.Message.t()
  def get_reply!(conversation, opts \\ []), do: ok!(get_reply(conversation, opts))

  @doc """
  The next edit of a message from the other side, as the edited `Telixir.Message`. Options:
  `message:` (a message or id: only its edits), `timeout:`.
  """
  @spec get_edit(t(), keyword()) :: {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def get_edit(%__MODULE__{} = conversation, opts \\ []) do
    message = Keyword.get(opts, :message)
    wait(conversation, {:edit, message_id(message)}, opts)
  end

  @doc "Like `get_edit/2`, but returns the message or raises `Telixir.Error`."
  @spec get_edit!(t(), keyword()) :: Telixir.Message.t()
  def get_edit!(conversation, opts \\ []), do: ok!(get_edit(conversation, opts))

  @doc """
  Waits until the other side has read `message:` (default the last one sent). Options:
  `message:`, `timeout:`.
  """
  @spec wait_read(t(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def wait_read(%__MODULE__{} = conversation, opts \\ []) do
    case id(Keyword.get(opts, :message), conversation) do
      nil ->
        {:error, Telixir.Error.new(:nothing_sent, "nothing was sent to wait for its reading")}

      {:error, error} ->
        {:error, error}

      id ->
        with {:ok, :read} <- wait(conversation, {:read, id}, opts), do: :ok
    end
  end

  @doc "Like `wait_read/2`, but returns `:ok` or raises `Telixir.Error`."
  @spec wait_read!(t(), keyword()) :: :ok
  def wait_read!(conversation, opts \\ []), do: done!(wait_read(conversation, opts))

  @doc """
  Marks what the other side sent so far as read. Options: `timeout:` (ms; default the
  conversation's).
  """
  @spec mark_read(t(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def mark_read(%__MODULE__{} = conversation, opts \\ []) do
    opts = Keyword.validate!(opts, timeout: conversation.timeout)

    case call(conversation, :last_in, opts[:timeout]) do
      nil -> :ok
      {:error, error} -> {:error, error}
      max_id -> read_history(conversation, max_id, opts[:timeout])
    end
  end

  @doc "Like `mark_read/2`, but returns `:ok` or raises `Telixir.Error`."
  @spec mark_read!(t(), keyword()) :: :ok
  def mark_read!(conversation, opts \\ []), do: done!(mark_read(conversation, opts))

  defp read_history(%__MODULE__{client: client, peer: peer}, max_id, timeout),
    do: MessageActions.mark_read(client, peer, max_id: max_id, timeout: timeout)

  defp wait(conversation, wait, opts) do
    timeout = Keyword.get(opts, :timeout, conversation.timeout)
    call(conversation, {:wait, wait, timeout}, timeout + 1_000)
  end

  defp call(conversation, message, timeout) do
    GenServer.call(conversation.pid, message, timeout)
  catch
    :exit, {:timeout, _call} ->
      {:error, Telixir.Error.new(:timeout, "the conversation didn't answer in time")}

    :exit, _reason ->
      {:error, Telixir.Error.new(:conversation_closed, "the conversation has ended")}
  end

  # The message a wait is about: given, or the last one sent (asked of the server).
  defp id(nil, conversation), do: call(conversation, :last_sent, conversation.timeout)
  defp id(message, _conversation), do: message_id(message)

  defp message_id(%Telixir.Message{id: id}), do: id
  defp message_id(id), do: id

  # Separate helpers per result type: Dialyzer merges the results a shared one sees.
  defp ok!({:ok, message}), do: message
  defp ok!({:error, error}), do: raise(error)

  defp done!(:ok), do: :ok
  defp done!({:error, error}), do: raise(error)
end
