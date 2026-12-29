defmodule Telixir.Test.Chat do
  # The chat of a test, live (a Telixir.Conversation) or on a Telixir.Test.Fake: the count is the
  # two
  # backends, and splitting by backend would split the public struct's functions.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  The chat a test talks to (a bot, usually): an open `Telixir.Conversation` with it, plus what the
  helpers of `Telixir.Test.Actions` and `Telixir.Test.Assertions` need around it.

    * the **transcript** (`Telixir.Test.Transcript`): what was sent, received and pressed, in
      order, which failed assertions print so you see where the flow went wrong
    * the **pace**: the least time between two sends (default 500 ms), so a long suite
      stays within Telegram's flood limits
    * the **timeout**: how long a wait lasts by default (10 s)
    * the **messages** the test sent and read (the reset's too), which `Telixir.Test.Cleanup`
      deletes

  `Telixir.Test.Case` opens one per test; `open/3` and `close/1` are there for suites that build
  their own setup. With `Telixir.Test.Case`'s `:fake`, the chat is played on a `Telixir.Test.Fake`
  instead (`open_fake/3`): there's no conversation, and the helpers deliver to the fake and
  read from it. The chat lasts until `close/1`, so its messages can still be deleted after
  the test process ended (in `ExUnit.Callbacks.on_exit/1`).
  """

  alias Telixir.Test.Pacer
  alias Telixir.Test.Transcript
  alias Telixir.Test.Transcript.Redaction
  alias Telixir.Test.Transcript.Text

  @enforce_keys [:conversation, :label, :log, :pace, :timeout]
  defstruct [
    :conversation,
    :label,
    :log,
    :pace,
    :timeout,
    :pace_key,
    :request_timeout,
    :redact,
    fake: nil
  ]

  @type t :: %__MODULE__{
          conversation: Telixir.Conversation.t() | nil,
          label: String.t(),
          log: pid(),
          pace: non_neg_integer(),
          timeout: pos_integer(),
          request_timeout: pos_integer() | nil,
          pace_key: term(),
          redact: (binary() -> binary()) | nil,
          fake: nil | {Telixir.Test.Fake.t(), String.t()}
        }

  @doc """
  Opens a chat with `peer` for `client`, from the caller (its conversation ends when the
  caller exits; the rest at `close/1`), and makes it the caller's current chat
  (`Telixir.Test.Buttons.click!/3` records there). Options: `:pace` (ms, default 500), `:timeout`
  (ms, default 10 s), `:request_timeout` (ms, optional; see `request_options/2`), and
  `:account` (a shared pacing identity, default `client`). Pacing is shared across chats
  opened for the same account and resolved peer, including later tests and teardowns.
  `:redact` is an optional arity-one string redactor for all Telixir.Test diagnostic text and
  exports; it is inherited by teardown. The default keeps conversation text.
  """
  @spec open(term(), Telixir.Peer.t(), keyword()) :: {:ok, t()} | {:error, Telixir.Error.t()}
  def open(client, peer, opts \\ []) do
    opts = Keyword.validate!(opts, [:pace, :timeout, :request_timeout, :account, :redact])
    validate_timing!(opts)
    timeout = Keyword.get(opts, :timeout, 10_000)
    request_timeout = Keyword.get(opts, :request_timeout, timeout)

    with {:ok, conversation} <- Telixir.Conversation.open(client, peer, timeout: request_timeout) do
      # Not linked: Telixir.Test.Cleanup reads it after the test process ended. close/1 stops it.
      {:ok, log} = Agent.start(fn -> %{events: [], ids: [], tracked: MapSet.new()} end)

      chat = %__MODULE__{
        conversation: conversation,
        label: label(peer),
        log: log,
        pace: Keyword.get(opts, :pace, 500),
        timeout: timeout,
        request_timeout: opts[:request_timeout],
        redact: opts[:redact],
        pace_key: {Keyword.get(opts, :account, client), conversation.chat_id}
      }

      _previous = Process.put(__MODULE__, chat)
      {:ok, chat}
    end
  end

  @doc """
  A chat played on `fake`: the test is `user` (`"@username"`), talking to the fake's client,
  shown as `label` in the transcript. Makes it the caller's current chat. Option: `:timeout`
  (ms, default 1 s: the fake answers at once), `:request_timeout` and `:redact` as live.
  """
  @spec open_fake(Telixir.Test.Fake.t(), String.t(), keyword()) :: {:ok, t()}
  def open_fake(fake, user, opts) do
    opts = Keyword.validate!(opts, [:label, :timeout, :request_timeout, :redact])
    validate_timing!(opts)
    {:ok, log} = Agent.start(fn -> %{events: [], ids: [], tracked: MapSet.new()} end)
    # Named like a live chat's: `chat: 12345` reads "chat 12345".
    label = Keyword.get(opts, :label, "the bot")

    chat = %__MODULE__{
      conversation: nil,
      label: label(label),
      log: log,
      pace: 0,
      timeout: Keyword.get(opts, :timeout, 1_000),
      request_timeout: opts[:request_timeout],
      redact: opts[:redact],
      fake: {fake, user}
    }

    _previous = Process.put(__MODULE__, chat)
    {:ok, chat}
  end

  @doc "Closes the chat's conversation and transcript."
  @spec close(t()) :: :ok
  def close(%__MODULE__{} = chat) do
    :ok = if chat.conversation, do: Telixir.Conversation.close(chat.conversation), else: :ok
    if Process.alive?(chat.log), do: Agent.stop(chat.log)
    :ok
  end

  @typedoc "A message (a `Telixir.Message`): only its id is kept."
  @type message :: %{:id => integer(), optional(atom()) => term()}

  @doc """
  Adds `event` to the transcript; a message received or edited is also noted for
  `Telixir.Test.Cleanup`.
  """
  @spec record(t(), Transcript.event()) :: :ok
  def record(%__MODULE__{log: log}, event) do
    ids = ids_of(event)
    Agent.update(log, &%{&1 | events: [event | &1.events], ids: ids ++ &1.ids})
  end

  defp ids_of({kind, %{id: id}}) when kind in [:received, :edited], do: [id]
  defp ids_of(_event), do: []

  @doc """
  Notes messages sent in the chat for `Telixir.Test.Cleanup`. The helpers do it; call it for
  messages a test sends with `Telixir` functions directly (`Telixir.reply/3`, say). This explicitly
  adopts them for outgoing editing and for message cleanup.
  """
  @spec track(t(), [message()]) :: :ok
  def track(%__MODULE__{log: log}, messages) do
    ids = for %{id: id} <- messages, do: id
    adopted = MapSet.new(ids)
    Agent.update(log, &%{&1 | ids: ids ++ &1.ids, tracked: MapSet.union(&1.tracked, adopted)})
  end

  @doc """
  Whether a message was registered with `track/2` (send helpers register automatically).
  Merely receiving a reply or edit does not register it for outgoing editing.

      Telixir.Test.Chat.tracked?(chat, sent_message)
  """
  @spec tracked?(t(), message()) :: boolean()
  def tracked?(%__MODULE__{log: log}, %{id: id}),
    do: Agent.get(log, &MapSet.member?(&1.tracked, id))

  @doc "The ids of the messages noted so far (`track/2`, `record/2`), newest first."
  @spec message_ids(t()) :: [integer()]
  def message_ids(%__MODULE__{log: log}), do: Agent.get(log, & &1.ids)

  @doc "Waits until the pace allows the next send, and notes the send."
  @spec pace(t()) :: :ok
  def pace(%__MODULE__{pace_key: key, pace: pace}), do: Pacer.wait(key, pace)

  @doc """
  Applies the chat's `:request_timeout` unless `opts` already has `:timeout`. Without a
  configured timeout, keeps the underlying operation's default (30 s for text, 5 min for
  media). This does not change the timeout of reply assertions.

      Telixir.edit_message(message, "Updated", Telixir.Test.Chat.request_options(chat))
  """
  @spec request_options(t(), keyword()) :: keyword()
  def request_options(chat, opts \\ [])
  def request_options(%__MODULE__{request_timeout: nil}, opts), do: opts

  def request_options(%__MODULE__{request_timeout: timeout}, opts),
    do: Keyword.put_new(opts, :timeout, timeout)

  defp validate_timing!(opts) do
    for key <- [:timeout, :request_timeout], Keyword.has_key?(opts, key) do
      unless is_integer(opts[key]) and opts[key] > 0,
        do: raise(ArgumentError, "#{key} must be a positive integer in milliseconds")
    end

    unless is_nil(opts[:redact]) or is_function(opts[:redact], 1),
      do: raise(ArgumentError, "redact must be an arity-one function returning a string")

    pace = Keyword.get(opts, :pace, 0)

    unless is_integer(pace) and pace >= 0,
      do: raise(ArgumentError, "pace must be a non-negative integer in milliseconds")
  end

  @doc """
  Sends `command` and reads the answers until the chat is quiet for a second, and the edits
  that came with them, so a test starts clean; none of it goes in the transcript. A send
  that fails fails the test, with the reason.
  """
  @spec reset(t(), String.t()) :: :ok
  def reset(%__MODULE__{} = chat, command) do
    :ok = pace(chat)

    opts = request_options(chat)

    case Telixir.Conversation.send_message(chat.conversation, command, opts) do
      {:ok, sent} ->
        :ok = track(chat, [sent])
        drain(chat)

      {:error, %Telixir.Error{message: message}} ->
        fail!(chat, "the reset command failed: #{message}")
    end
  end

  # Answers until a quiet second, then the edits that came with them: a test starts with
  # nothing waiting.
  @doc false
  @spec drain(t()) :: :ok
  def drain(chat) do
    case Telixir.Conversation.get_response(chat.conversation, timeout: 1_000) do
      {:ok, answer} ->
        :ok = track(chat, [answer])
        drain(chat)

      {:error, _quiet} ->
        drain_edits(chat)
    end
  end

  defp drain_edits(chat) do
    case Telixir.Conversation.get_edit(chat.conversation, timeout: 1) do
      {:ok, _edit} -> drain_edits(chat)
      {:error, _none} -> :ok
    end
  end

  @doc "The transcript so far, as text (`Telixir.Test.Transcript`)."
  @spec transcript(t()) :: String.t()
  def transcript(%__MODULE__{} = chat) do
    events = Agent.get(chat.log, &:lists.reverse(&1.events))
    Transcript.format(chat.label, events, redact: chat.redact)
  end

  @doc """
  Exports the transcript as JSON (default) or a map with `format: :map`, using the options
  of `Telixir.Test.Transcript.export/3`. Call before `close/1`; only explicit text summaries and
  message metadata are included. The chat's redaction policy always applies; an extra
  `:redact` function adds masking for this export without weakening the chat policy.

      json = Telixir.Test.Chat.export_transcript(chat, redact: &MyApp.TestRedaction.mask/1)
      File.write!("telegram-transcript.json", json)
  """
  @spec export_transcript(t(), keyword()) :: String.t() | map()
  def export_transcript(%__MODULE__{} = chat, opts \\ []) do
    events = Agent.get(chat.log, &:lists.reverse(&1.events))
    extra = Keyword.get(opts, :redact)

    unless is_nil(extra) or is_function(extra, 1),
      do: raise(ArgumentError, "redact must be an arity-one function returning a string")

    policy = fn text ->
      text
      |> Text.redact(chat.redact)
      |> Text.redact(extra)
    end

    Transcript.export(chat.label, events, Keyword.put(opts, :redact, policy))
  end

  @doc """
  The oldest answer to a button press (recorded by `Telixir.Test.Buttons.click!/3`) that matches
  `fun` and no earlier call took; it and the ones before it are taken. `nil` if there's none.
  """
  @spec take_answer(t(), (Telixir.CallbackAnswer.t() -> boolean())) ::
          Telixir.CallbackAnswer.t() | nil
  def take_answer(%__MODULE__{log: log}, fun) do
    Agent.get_and_update(log, fn state ->
      taken = Map.get(state, :taken_answers, 0)
      answers = for {:answered, answer} <- :lists.reverse(state.events), do: answer
      {_seen, waiting} = Enum.split(answers, taken)

      case Enum.find_index(waiting, fun) do
        nil -> {nil, state}
        index -> {Enum.at(waiting, index), Map.put(state, :taken_answers, taken + index + 1)}
      end
    end)
  end

  @doc """
  Safely renders helper diagnostic text with the chat's redactor and escaped controls.
  A faulty redactor returns a fixed placeholder, without its original exception/input.

      Telixir.Test.Chat.diagnostic(chat, "cleanup failed")
  """
  @spec diagnostic(t(), binary()) :: String.t()
  def diagnostic(%__MODULE__{redact: redact}, message), do: Text.diagnostic(message, redact)

  # A message in one line for a failure's reason, masked before it's shortened and escaped, as in
  # the transcript: a redactor may not know half a phone number.
  @doc false
  @spec describe(t(), Telixir.Message.t()) :: String.t()
  def describe(%__MODULE__{redact: redact}, message) do
    [{:received, safe}] = Redaction.events([{:received, message}], redact)
    Transcript.describe(safe)
  rescue
    _faulty_redactor -> "a message (redaction failed; details omitted)"
  end

  @doc "Fails the test with `message` and the transcript, using the chat's redactor."
  @spec fail!(t(), String.t()) :: no_return()
  def fail!(%__MODULE__{} = chat, message) do
    details = failure_details(chat, message)
    raise ExUnit.AssertionError, message: details
  end

  defp failure_details(chat, message) do
    reason = diagnostic(chat, message)
    reason <> "\n\n" <> transcript(chat)
  rescue
    _error -> "Telixir.Test failure: diagnostic redaction failed; details omitted"
  catch
    _kind, _reason -> "Telixir.Test failure: diagnostic redaction failed; details omitted"
  end

  defp label(peer) when is_binary(peer), do: peer
  defp label(peer) when is_integer(peer), do: "chat #{peer}"
  defp label(%{id: id}), do: "chat #{id}"
end
