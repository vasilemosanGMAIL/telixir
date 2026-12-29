defmodule Telixir.Test.Assertions do
  # Each helper works on a live chat and on a Telixir.Test.Fake one (`fake:` in
  # Telixir.Test.Case):
  # the count is the two backends, and splitting by backend would split the public module.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  What a `Telixir.Test.Case` test checks in its chat, imported in its tests: the bot's next
  message, an edit, a button press's answer, or silence. Each records what came in, and a
  failure shows the whole conversation so far.

      assert_reply(chat, ~r/Choose the type/)
      assert_reply(chat, "Submitted", timeout: 60_000, skip: 1)
      assert_answer(chat, "Saved")
      assert_replies(chat, [~r/Received/, ~r/Confirmed/], refute: ~r/Rejected/)
      refute_reply(chat, ~r/Rejected/, timeout: 2_000)
      refute_reply(chat, timeout: 2_000)

  A pattern is a regex or a string (contained in the message's text, `""` for none), or a
  function of the `Telixir.Message` that returns a truthy value. They mean the same live and on
  a fake (`Telixir.Test.Case`'s `:fake`), and in `Telixir.Test.Fake`'s own assertions (`Telixir.Test.Match`).

  The names say what the test's chat gets (a reply, an edit, an answer). `Telixir.Test.Fake`'s
  assertions say what the bot did instead (`assert_sent/4`, `assert_edited/4`,
  `assert_answered/3`): the subject differs, and so does the name.
  """

  alias Telixir.Test.Chat
  alias Telixir.Test.Fake
  alias Telixir.Test.Match
  alias Telixir.Test.Replies

  @typedoc "What a message must match (see `Telixir.Test.Match`)."
  @type pattern :: Match.pattern()

  @doc """
  Waits for the chat's next message and checks it matches `pattern`; returns it.

  Options: `:timeout` (ms; default the chat's: 10 s live, 1 s on a fake), `:skip` (how many
  other messages may come first, default 0: bots often send an instruction before what you
  wait for).
  """
  @spec assert_reply(Chat.t(), pattern(), keyword()) :: Telixir.Message.t()
  def assert_reply(%Chat{} = chat, pattern, opts \\ []) do
    opts = Keyword.validate!(opts, timeout: chat.timeout, skip: 0)
    pattern = Match.check!(pattern, chat.redact)
    timeout = opts[:timeout]
    skip = opts[:skip]

    case chat.fake do
      {fake, user} ->
        fake_message(chat, :received, fn ->
          Fake.assert_sent(fake, user, pattern, timeout: timeout, skip: skip)
        end)

      nil ->
        deadline = System.monotonic_time(:millisecond) + timeout
        wait_for(chat, {pattern, skip}, deadline, timeout)
    end
  end

  defp wait_for(chat, {pattern, skip}, deadline, timeout) do
    left = max(deadline - System.monotonic_time(:millisecond), 1)

    case Telixir.Conversation.get_response(chat.conversation, timeout: left) do
      {:ok, message} ->
        :ok = Chat.record(chat, {:received, message})

        cond do
          Match.message?(message, pattern) ->
            message

          skip > 0 ->
            wait_for(chat, {pattern, skip - 1}, deadline, timeout)

          true ->
            Chat.fail!(
              chat,
              "expected a reply matching #{describe(pattern)}, got: #{Chat.describe(chat, message)}"
            )
        end

      {:error, %Telixir.Error{type: :timeout}} ->
        Chat.fail!(chat, "no reply matching #{describe(pattern)} within #{timeout} ms")

      {:error, error} ->
        Chat.fail!(chat, "waiting for a reply failed: #{Exception.message(error)}")
    end
  end

  @doc """
  Waits for messages matching `patterns`, in that order, and returns them, one per pattern.
  Other messages may come before, between them (unlike `assert_reply/3`, which counts them with
  `:skip`): all are read, and the transcript has them.

      [_received, confirmed] =
        assert_replies(chat, [~r/Received/, ~r/Confirmed/], refute: ~r/Rejected/)

  Each message counts for one pattern at most. Options: `:timeout` (ms, for all of them; default
  the chat's), `:refute` (a pattern no message may match until the last one arrives: one that
  does fails the test at once). For what comes after, use `refute_reply/3`.
  """
  @spec assert_replies(Chat.t(), [pattern(), ...], keyword()) :: [Telixir.Message.t(), ...]
  def assert_replies(%Chat{} = chat, [_first | _rest] = patterns, opts \\ []),
    do: Replies.sequence(chat, patterns, opts)

  @doc """
  Checks that no message matching `pattern` arrives within `:timeout` ms (default 1 s live, 100 ms
  on a fake). Others may: "after the confirmation, no rejection" is

      assert_reply(chat, ~r/Confirmed/)
      refute_reply(chat, ~r/Rejected/, timeout: 5_000)

  It waits the whole `:timeout`, and returns the messages that came, oldest first. They're read:
  a later `assert_reply/3` waits for the ones after them. The transcript has them all. Edits
  aren't checked, nor are messages still unread when the time is up: give a bot that sends many
  a longer `:timeout`.
  """
  @spec refute_reply(Chat.t(), pattern(), keyword()) :: [Telixir.Message.t()]
  def refute_reply(%Chat{} = chat, pattern, opts), do: Replies.refute(chat, pattern, opts)

  @doc """
  Checks that no message at all arrives within `:timeout` ms (default 1 s live, 100 ms on a fake,
  where the bot answers at once). With a pattern instead of options, only a message that matches
  it fails: see `refute_reply/3`.
  """
  @spec refute_reply(Chat.t(), keyword() | pattern()) :: :ok | [Telixir.Message.t()]
  def refute_reply(chat, opts \\ [])

  def refute_reply(%Chat{} = chat, pattern) when not is_list(pattern),
    do: refute_reply(chat, pattern, [])

  def refute_reply(%Chat{fake: {fake, user}} = chat, opts) do
    timeout = Keyword.validate!(opts, timeout: 100)[:timeout]
    fake_none(chat, fn -> Fake.refute_sent(fake, user, timeout: timeout) end)
  end

  def refute_reply(%Chat{} = chat, opts) do
    timeout = Keyword.validate!(opts, timeout: 1_000)[:timeout]

    case Telixir.Conversation.get_response(chat.conversation, timeout: max(timeout, 1)) do
      {:ok, message} ->
        :ok = Chat.record(chat, {:received, message})
        Chat.fail!(chat, "expected no reply, got: #{Chat.describe(chat, message)}")

      {:error, %Telixir.Error{type: :timeout}} ->
        :ok

      {:error, error} ->
        Chat.fail!(chat, "waiting failed: #{Exception.message(error)}")
    end
  end

  @doc """
  Waits for the next edit of a message from the chat and checks it matches `pattern`;
  returns the edited message. Options: `:timeout`, `:message` (only that message's edits).
  """
  @spec assert_edit(Chat.t(), pattern(), keyword()) :: Telixir.Message.t()
  def assert_edit(%Chat{} = chat, pattern, opts \\ []) do
    opts = Keyword.validate!(opts, [:message, timeout: chat.timeout])
    pattern = Match.check!(pattern, chat.redact)
    timeout = opts[:timeout]

    case chat.fake do
      {fake, user} ->
        expected = edit_of(opts[:message], pattern)

        fake_message(chat, :edited, fn ->
          Fake.assert_edited(fake, user, expected, timeout: timeout)
        end)

      nil ->
        live_edit(chat, pattern, Keyword.take(opts, [:timeout, :message]))
    end
  end

  defp live_edit(chat, pattern, edit_opts) do
    case Telixir.Conversation.get_edit(chat.conversation, edit_opts) do
      {:ok, message} ->
        :ok = Chat.record(chat, {:edited, message})
        edited(chat, message, pattern)

      {:error, %Telixir.Error{type: :timeout}} ->
        Chat.fail!(
          chat,
          "no edit matching #{describe(pattern)} within #{edit_opts[:timeout]} ms"
        )

      {:error, error} ->
        Chat.fail!(chat, "waiting for an edit failed: #{Exception.message(error)}")
    end
  end

  defp edited(chat, message, pattern) do
    if Match.message?(message, pattern),
      do: message,
      else:
        Chat.fail!(
          chat,
          "expected an edit matching #{describe(pattern)}, got: #{Chat.describe(chat, message)}"
        )
  end

  defp edit_of(nil, pattern), do: pattern

  defp edit_of(message, pattern) do
    id = message_id(message)
    fn edited -> edited.id == id and Match.message?(edited, pattern) end
  end

  defp message_id(%{id: id}), do: id
  defp message_id(id) when is_integer(id), do: id

  @doc """
  Checks the bot answered a button press `Telixir.Test.Buttons.click!/3` made with text matching
  `expected` (a string it contains, a regex, or `nil` for an answer without text); returns
  the `Telixir.CallbackAnswer`. `click!/3` already waited for the answer, so this doesn't wait.
  Each answer is checked once, oldest first.

      chat |> assert_reply(~r/Choose/) |> click!("House")
      assert_answer(chat, "Saved")
  """
  @spec assert_answer(Chat.t(), String.t() | Regex.t() | nil) :: Telixir.CallbackAnswer.t()
  def assert_answer(%Chat{} = chat, expected) do
    # Before the match, which runs in the transcript's process.
    :ok = Match.check_text!(expected)

    case Chat.take_answer(chat, &Match.text?(&1.text, expected)) do
      %Telixir.CallbackAnswer{} = answer ->
        answer

      nil ->
        Chat.fail!(chat, "expected a button press answered with #{describe_answer(expected)}")
    end
  end

  defp describe_answer(nil), do: "no text"
  defp describe_answer(expected), do: describe(expected)

  @doc "The test's conversation so far, as text (also printed by failed assertions)."
  @spec transcript(Chat.t()) :: String.t()
  defdelegate transcript(chat), to: Chat

  # A fake's assertion, recorded in the transcript; its failure shows the transcript too.
  # A fake's assertion failure is reported with the chat's transcript, like a live one.
  defp fake_message(chat, kind, fun) do
    %Telixir.Message{} = message = fun.()
    :ok = Chat.record(chat, {kind, message})
    message
  rescue
    error in ExUnit.AssertionError -> Chat.fail!(chat, String.trim(error.message))
  end

  defp fake_none(chat, fun) do
    :ok = fun.()
  rescue
    error in ExUnit.AssertionError -> Chat.fail!(chat, String.trim(error.message))
  end

  defp describe(%Regex{} = regex), do: inspect(regex)
  defp describe(text) when is_binary(text), do: inspect(text)
  defp describe(_fun), do: "the given function"
end
