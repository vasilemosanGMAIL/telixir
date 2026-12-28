defmodule Telixir.Test.Case.Ready do
  @moduledoc false

  # The `:ready` check of Telixir.Test.Case: once per run for an account, chat and command. The
  # result is kept, so with a bot that's down only the first module waits for its timeout.

  alias Telixir.Test.Actions
  alias Telixir.Test.Assertions
  alias Telixir.Test.Chat
  alias Telixir.Test.Cleanup

  # A bot that was down answers what it had missed first: any number of other messages may
  # come before the one that's waited for.
  @any 1_000_000

  @type result :: :ok | {:error, String.t()}

  @doc "The process that keeps the run's results, for the application's supervisor."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_opts),
    do: %{id: __MODULE__, start: {Agent, :start_link, [Map, :new, [], [name: __MODULE__]]}}

  @doc """
  Runs the check of `opts[:ready]` on the chat `open` returns, or gives the result it had in
  this run. The error is the failure's text, redacted already.
  """
  @spec check(keyword(), (-> {:ok, Chat.t()} | {:error, Telixir.Error.t()})) ::
          result() | {:error, Telixir.Error.t()}
  def check(opts, open) do
    case parse!(opts[:ready]) do
      nil -> :ok
      {command, pattern, timeout} -> once(opts, open, {command, pattern, timeout})
    end
  end

  defp once(opts, open, {command, _pattern, _timeout} = ready) do
    key = {opts[:account], opts[:chat], command}

    case Agent.get(__MODULE__, &Map.fetch(&1, key)) do
      {:ok, :ok} -> :ok
      {:ok, {:error, message}} -> {:error, "(checked earlier in this run) " <> message}
      :error -> first(key, opts, open, ready)
    end
  end

  defp first(key, opts, open, ready) do
    with {:ok, chat} <- open.() do
      result = ask(chat, ready, opts[:cleanup] == true)
      # The next run of the same VM (from IEx, say) checks again.
      ExUnit.after_suite(fn _result -> Agent.update(__MODULE__, &Map.delete(&1, key)) end)
      :ok = Agent.update(__MODULE__, &Map.put(&1, key, result))
      result
    end
  end

  defp ask(chat, {command, pattern, timeout}, cleanup?) do
    _sent = Actions.send!(chat, command)
    wait = if timeout, do: [timeout: timeout], else: []
    _reply = Assertions.assert_reply(chat, pattern, [skip: @any] ++ wait)
    # What else the bot had to say doesn't reach the first test.
    Chat.drain(chat)
  rescue
    error in ExUnit.AssertionError -> {:error, error.message}
  after
    if cleanup?, do: :ok = Cleanup.run(chat)
    :ok = Chat.close(chat)
  end

  defp parse!(nil), do: nil
  defp parse!({command, pattern}), do: parse!({command, pattern, []})

  defp parse!({command, pattern, opts}) when is_binary(command) and is_list(opts) do
    timeout = Keyword.validate!(opts, [:timeout])[:timeout]

    unless is_nil(timeout) or (is_integer(timeout) and timeout > 0),
      do: raise(ArgumentError, "ready's timeout must be a positive integer in milliseconds")

    {command, pattern, timeout}
  end

  defp parse!(_other) do
    raise ArgumentError,
          "ready must be {command, pattern} or {command, pattern, timeout: ms}, such as " <>
            ~s|{"/help", ~r/Commands/, timeout: 60_000}|
  end
end
