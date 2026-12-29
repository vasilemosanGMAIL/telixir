defmodule Telixir.Test.Replies do
  # Works on a live chat and on a Telixir.Test.Fake one, like Telixir.Test.Assertions: the count
  # is the two backends.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc false

  # Reads a chat's messages one by one, live or on a fake, for the assertions of
  # Telixir.Test.Assertions that let others come between. Each is recorded, so the transcript
  # has everything the bot said.

  alias Telixir.Test.Chat
  alias Telixir.Test.Fake
  alias Telixir.Test.Match

  @doc "See `Telixir.Test.Assertions.assert_replies/3`."
  @spec sequence(Chat.t(), [Match.pattern(), ...], keyword()) :: [Telixir.Message.t(), ...]
  def sequence(chat, patterns, opts) do
    opts = Keyword.validate!(opts, [:refute, timeout: chat.timeout])
    timeout = opts[:timeout]
    patterns = for pattern <- patterns, do: Match.check!(pattern, chat.redact)
    # `refute: nil` is no pattern, not "no text".
    refuted = Match.check!(opts[:refute], chat.redact)
    collect(chat, patterns, {refuted, deadline(timeout), timeout}, [])
  end

  defp collect(_chat, [], _limits, found), do: Enum.reverse(found)

  defp collect(chat, [pattern | rest] = patterns, {refuted, deadline, timeout} = limits, found) do
    case next(chat, deadline) do
      nil ->
        Chat.fail!(
          chat,
          "no reply matching #{describe(pattern)} within #{timeout} ms " <>
            "(#{length(found)} of #{length(found) + length(patterns)} expected replies came)"
        )

      message ->
        if refuted != nil, do: :ok = allowed!(chat, message, refuted)

        if Match.message?(message, pattern),
          do: collect(chat, rest, limits, [message | found]),
          else: collect(chat, patterns, limits, found)
    end
  end

  @doc "See `Telixir.Test.Assertions.refute_reply/3`."
  @spec refute(Chat.t(), Match.pattern(), keyword()) :: [Telixir.Message.t()]
  def refute(chat, pattern, opts) do
    default = if chat.fake, do: 100, else: 1_000
    timeout = Keyword.validate!(opts, timeout: default)[:timeout]
    others(chat, Match.check!(pattern, chat.redact), deadline(timeout), [])
  end

  defp others(chat, pattern, deadline, found) do
    case next(chat, deadline) do
      nil ->
        Enum.reverse(found)

      message ->
        :ok = allowed!(chat, message, pattern)
        others(chat, pattern, deadline, [message | found])
    end
  end

  defp allowed!(chat, message, pattern) do
    if Match.message?(message, pattern) do
      Chat.fail!(
        chat,
        "expected no reply matching #{describe(pattern)}, got: #{Chat.describe(chat, message)}"
      )
    else
      :ok
    end
  end

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + max(timeout, 1)

  # The chat's next message, recorded; nil when none comes before `deadline`. A bot that never
  # stops talking doesn't move it.
  defp next(chat, deadline) do
    left = deadline - System.monotonic_time(:millisecond)

    case left > 0 && read(chat, left) do
      false ->
        nil

      nil ->
        nil

      %Telixir.Message{} = message ->
        :ok = Chat.record(chat, {:received, message})
        message
    end
  end

  defp read(%Chat{fake: {fake, user}} = chat, left) do
    Fake.Assertions.next_sent(fake, user, left)
  rescue
    # A handler that crashed.
    error in ExUnit.AssertionError -> Chat.fail!(chat, String.trim(error.message))
  end

  defp read(chat, left) do
    case Telixir.Conversation.get_response(chat.conversation, timeout: left) do
      {:ok, message} ->
        message

      {:error, %Telixir.Error{type: :timeout}} ->
        nil

      {:error, error} ->
        Chat.fail!(chat, "waiting for a reply failed: #{Exception.message(error)}")
    end
  end

  defp describe(fun) when is_function(fun), do: "the given function"
  defp describe(pattern), do: inspect(pattern)
end
