defmodule Telixir.Test.Fake.Assertions do
  # Reads the fake's state (View, Server) and answers with Telixir structs and ExUnit errors:
  # the count is what an assertion touches, behind Telixir.Test.Fake's public functions.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  The assertions of `Telixir.Test.Fake`: they wait for what the client does, like
  `assert_receive`. The server tells a waiting assertion about each change
  (`Telixir.Test.Fake.Server.watch/1`), so it looks again only when there's something new. Each
  takes the first match no earlier assertion took, and a failure says what there was instead.

  A handler that crashed since the last assertion fails the next one, with the crash: its
  callback, the exception and its message (the fake's handlers run with
  `crash_details: true`), and where it was raised.
  """

  alias Telixir.Test.Fake.Server
  alias Telixir.Test.Fake.View
  alias Telixir.Test.Match

  @default_timeout 1_000
  @refute_timeout 100

  @doc """
  See `Telixir.Test.Fake.assert_sent/4` and `Telixir.Test.Fake.assert_edited/4`. With `skip: n`, only the
  first `n + 1` messages not taken yet may match, and the ones before the match are taken too
  (as a live chat reads them); without it, any message may.
  """
  @spec assert_message(View.fake(), View.kind(), {term(), term()}, keyword()) ::
          Telixir.Message.t()
  def assert_message(fake, kind, {to, expected}, opts) do
    opts = Keyword.validate!(opts, [:skip, timeout: @default_timeout])
    expected = Match.check!(expected)
    wanted = {View.chat_id(fake, to), to, expected, opts[:skip]}
    deadline = deadline(opts)
    watching(fake, fn -> await_message(fake, kind, wanted, deadline) end)
  end

  defp await_message(fake, kind, {chat_id, to, expected, skip} = wanted, deadline) do
    :ok = crashes!(fake)
    found = View.untaken(fake, kind, chat_id)

    case find(found, expected, skip) do
      {:ok, seq, message, before} ->
        for earlier <- [seq | before], do: :ok = View.take(fake, kind, earlier)
        message

      :too_far ->
        flunk(
          "expected a message #{verb(kind)} #{inspect(to)} matching #{inspect(expected)} " <>
            "within #{skip + 1}, got #{texts(found)}"
        )

      :none ->
        if wait?(deadline) do
          await_message(fake, kind, wanted, deadline)
        else
          flunk(
            "expected a message #{verb(kind)} #{inspect(to)} matching #{inspect(expected)}, " <>
              "got #{texts(found)}"
          )
        end
    end
  end

  defp find(found, expected, nil) do
    case Enum.find(found, fn {_seq, message} -> Match.message?(message, expected) end) do
      {seq, message} -> {:ok, seq, message, []}
      nil -> :none
    end
  end

  defp find(found, expected, skip) do
    {window, _later} = Enum.split(found, skip + 1)

    case Enum.find_index(window, fn {_seq, message} -> Match.message?(message, expected) end) do
      nil when length(window) > skip -> :too_far
      nil -> :none
      index -> skipped(window, index)
    end
  end

  defp skipped(window, index) do
    {seq, message} = Enum.at(window, index)
    before = for {earlier, _message} <- Enum.take(window, index), do: earlier
    {:ok, seq, message, before}
  end

  @doc "See `Telixir.Test.Fake.refute_sent/3`."
  @spec refute_sent(View.fake(), term(), keyword()) :: :ok
  def refute_sent(fake, to, opts) do
    opts = Keyword.validate!(opts, timeout: @refute_timeout)
    chat_id = View.chat_id(fake, to)
    deadline = deadline(opts)
    found = fn -> View.untaken(fake, :sent, chat_id) end
    watching(fake, fn -> await_nothing(fake, found, deadline, to) end)
  end

  @doc "See `Telixir.Test.Fake.refute_sent/4`."
  @spec refute_sent(View.fake(), term(), Match.pattern(), keyword()) :: :ok
  def refute_sent(fake, to, pattern, opts) do
    pattern = Match.check!(pattern)
    opts = Keyword.validate!(opts, timeout: @refute_timeout)
    chat_id = View.chat_id(fake, to)
    deadline = deadline(opts)
    watching(fake, fn -> await_no_match(fake, chat_id, {to, pattern}, deadline) end)
  end

  defp await_no_match(fake, chat_id, {to, pattern} = unwanted, deadline) do
    :ok = crashes!(fake)
    found = View.untaken(fake, :sent, chat_id)

    case find(found, pattern, nil) do
      {:ok, _seq, _message, _before} ->
        flunk(
          "expected no message sent to #{inspect(to)} matching #{inspect(pattern)}, " <>
            "got #{texts(found)}"
        )

      :none ->
        if wait?(deadline), do: await_no_match(fake, chat_id, unwanted, deadline), else: :ok
    end
  end

  @doc """
  The next message the client sends to `to` that no assertion took, and takes it; `nil` when
  none comes before `timeout` ms. For the
  assertions that read a chat in order (`Telixir.Test.Assertions.assert_replies/3`).
  """
  @spec next_sent(View.fake(), term(), non_neg_integer()) :: Telixir.Message.t() | nil
  def next_sent(fake, to, timeout) do
    chat_id = View.chat_id(fake, to)
    deadline = System.monotonic_time(:millisecond) + timeout
    watching(fake, fn -> await_next(fake, chat_id, deadline) end)
  end

  defp await_next(fake, chat_id, deadline) do
    :ok = crashes!(fake)

    case View.untaken(fake, :sent, chat_id) do
      [{seq, message} | _later] ->
        :ok = View.take(fake, :sent, seq)
        message

      [] ->
        if wait?(deadline), do: await_next(fake, chat_id, deadline)
    end
  end

  defp await_nothing(fake, found, deadline, to) do
    :ok = crashes!(fake)

    case found.() do
      [] ->
        if wait?(deadline), do: await_nothing(fake, found, deadline, to), else: :ok

      messages ->
        flunk("expected nothing sent to #{inspect(to)}, got #{texts(messages)}")
    end
  end

  @doc "See `Telixir.Test.Fake.assert_answered/3`."
  @spec assert_answered(View.fake(), String.t() | Regex.t() | nil, keyword()) :: map()
  def assert_answered(fake, expected, opts) do
    opts = Keyword.validate!(opts, [:from, timeout: @default_timeout])
    from = opts[:from] && View.user(fake, opts[:from]).id
    deadline = deadline(opts)
    watching(fake, fn -> await_answer(fake, {expected, from}, deadline) end)
  end

  defp await_answer(fake, {expected, from} = wanted, deadline) do
    :ok = crashes!(fake)
    answers = untaken_answers(fake, from)

    case Enum.find(answers, fn {answer, _index} -> Match.text?(answer.text, expected) end) do
      {answer, index} ->
        :ok = View.take(fake, :answers, index)
        answer

      nil ->
        texts = for {answer, _index} <- answers, do: answer.text

        if wait?(deadline),
          do: await_answer(fake, wanted, deadline),
          else: flunk("expected an answer #{inspect(expected)}, got #{inspect(texts)}")
    end
  end

  @doc "See `Telixir.Test.Fake.refute_answered/2`."
  @spec refute_answered(View.fake(), keyword()) :: :ok
  def refute_answered(fake, opts) do
    opts = Keyword.validate!(opts, [:from, timeout: @refute_timeout])
    from = opts[:from] && View.user(fake, opts[:from]).id
    deadline = deadline(opts)
    watching(fake, fn -> await_no_answer(fake, from, deadline) end)
  end

  defp await_no_answer(fake, from, deadline) do
    :ok = crashes!(fake)

    case untaken_answers(fake, from) do
      [] ->
        if wait?(deadline), do: await_no_answer(fake, from, deadline), else: :ok

      answers ->
        texts = for {answer, _index} <- answers, do: answer.text
        flunk("expected no answer to a button press, got #{inspect(texts)}")
    end
  end

  @doc """
  The answer to press `query_id`, once the client gives it, as a `Telixir.CallbackAnswer`; `nil`
  when none comes before `timeout` ms. It isn't taken: `assert_answered/3` still finds it.
  """
  @spec answer_to(View.fake(), non_neg_integer(), non_neg_integer()) ::
          Telixir.CallbackAnswer.t() | nil
  def answer_to(fake, query_id, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    watching(fake, fn -> await_answer_to(fake, query_id, deadline) end)
  end

  defp await_answer_to(fake, query_id, deadline) do
    :ok = crashes!(fake)

    answers = View.answers(fake)

    case Enum.find(answers, fn {answer, _index} -> answer.query_id == query_id end) do
      {answer, _index} ->
        %Telixir.CallbackAnswer{text: answer.text, alert?: answer.alert?, url: answer.url}

      nil ->
        if wait?(deadline), do: await_answer_to(fake, query_id, deadline)
    end
  end

  # The server tells the caller about each change while `fun` runs; nothing is left in its
  # mailbox after.
  defp watching(fake, fun) do
    :ok = Server.watch(fake.server)
    fun.()
  after
    :ok = Server.unwatch(fake.server)
    flush()
  end

  defp flush do
    receive do
      :telixir_fake_changed -> flush()
    after
      0 -> :ok
    end
  end

  defp untaken_answers(fake, from) do
    for {answer, index} <- View.answers(fake),
        from == nil or answer.from == from,
        not View.taken?(fake, :answers, index),
        do: {answer, index}
  end

  # A crash no assertion reported yet fails this one.
  defp crashes!(fake) do
    case View.untaken_crashes(fake) do
      [] ->
        :ok

      [{crash, index} | _more] ->
        :ok = View.take(fake, :crashes, index)
        flunk(describe_crash(crash))
    end
  end

  defp describe_crash(crash) do
    message = Map.get(crash, :message)
    exception = if crash.kind == :error, do: inspect(crash.error), else: "#{crash.kind}"

    "#{inspect(crash.handler)}.#{crash.callback} crashed" <>
      on(crash) <>
      ": ** (#{exception}) #{message}\n" <>
      Exception.format_stacktrace(crash.stacktrace)
  end

  defp on(%{update: nil, chat: chat}), do: " in chat #{inspect(chat)}"
  defp on(%{update: update, chat: chat}), do: " on #{update} in chat #{inspect(chat)}"

  defp verb(:sent), do: "sent to"
  defp verb(:edited), do: "edited in the chat with"

  defp deadline(opts), do: System.monotonic_time(:millisecond) + opts[:timeout]

  # Waits for the server's next change; false once `deadline` passed.
  defp wait?(deadline) do
    left = deadline - System.monotonic_time(:millisecond)

    left > 0 and
      receive do
        :telixir_fake_changed -> true
      after
        left -> false
      end
  end

  defp texts([]), do: "nothing"
  defp texts(found), do: inspect(for {_seq, message} <- found, do: message.text)

  @spec flunk(String.t()) :: no_return()
  defp flunk(message), do: raise(ExUnit.AssertionError, message: message)
end
