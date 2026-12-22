defmodule Telixir.Client.Handler.Crash do
  @moduledoc """
  What a handler worker (`Telixir.Client.Handler.Worker`) reports when a callback raises, throws
  or exits: a `[:telixir, :handler, :exception]` telemetry event and a log line.

  The update and the exception's fields may hold message text: only the exception's name,
  the update type and the code locations go out, unless the handler was started with
  `crash_details: true` (tests and development), which adds the exception's message.

  A chat's id is a person's Telegram id in a private chat: personal data (GDPR). Log lines
  say "a chat" unless `crash_details` is on (`chat/2`). The telemetry event has it as
  `:chat`, for a handler that decides to keep it.
  """

  require Logger

  @typedoc "What was caught: `{kind, reason, stacktrace}`."
  @type caught :: {:error | :throw | :exit, term(), Exception.stacktrace()}

  @typedoc "Where it happened: the worker's handler config and chat key."
  @type where :: %{config: map(), key: term()}

  @doc """
  How a log line names chat `key`: `"chat 42"` with `crash_details: true`, `"the global
  chat"` for `:global`, else `"a chat"`, since a private chat's id is a person's.

  ## Examples

      iex> Telixir.Client.Handler.Crash.chat(%{crash_details: false}, 42)
      "a chat"
      iex> Telixir.Client.Handler.Crash.chat(%{crash_details: true}, 42)
      "chat 42"

  """
  @spec chat(%{crash_details: boolean()}, term()) :: String.t()
  def chat(_config, :global), do: "the global chat"
  def chat(%{crash_details: true}, key), do: "chat #{inspect(key)}"
  def chat(_config, _key), do: "a chat"

  @doc "Reports a callback that crashed on an update of `type`; the chat starts again."
  @spec update(where(), atom(), atom(), caught()) :: :ok
  def update(where, callback, type, {kind, reason, stack} = caught) do
    :ok = event(where, callback, type, caught)

    Logger.error(
      "Telixir.Handler #{inspect(where.config.module)} crashed on #{type} in " <>
        "#{chat(where.config, where.key)}: " <>
        "#{what(kind, reason, stack)}#{details(where, kind, reason)}; " <>
        "the update was skipped and the chat starts again from init_chat/2" <>
        "#{if where.config.crash_details, do: "", else: " (content not logged)"}\n" <>
        Exception.format_stacktrace(arity_only(stack))
    )
  end

  @doc "Reports an `init_chat/2` that crashed: the worker stops and its update is skipped."
  @spec init_chat(where(), caught()) :: :ok
  def init_chat(where, {kind, reason, stack} = caught) do
    :ok = event(where, :init_chat, nil, caught)

    Logger.error(
      "Telixir.Handler #{inspect(where.config.module)}: #{chat(where.config, where.key)} " <>
        "couldn't start " <>
        "(#{name(kind, reason, stack)} in init_chat/2); its update was skipped"
    )
  end

  defp event(where, callback, update, {kind, reason, stack}) do
    metadata = %{
      client: where.config.client,
      handler: where.config.module,
      chat: where.key,
      callback: callback,
      update: update,
      kind: kind,
      error: error_name(kind, reason, stack),
      stacktrace: arity_only(stack)
    }

    detailed =
      if where.config.crash_details,
        do: Map.put(metadata, :message, message(kind, reason, stack)),
        else: metadata

    :telemetry.execute(
      [:telixir, :handler, :exception],
      %{system_time: System.system_time()},
      detailed
    )
  end

  # Only with crash_details: true (tests and development): it can quote the update.
  defp details(%{config: %{crash_details: true}}, kind, reason),
    do: " " <> message(kind, reason, [])

  defp details(_where, _kind, _reason), do: ""

  defp message(:error, reason, stack) do
    exception = Exception.normalize(:error, reason, stack)
    Exception.message(exception)
  end

  defp message(kind, reason, _stack), do: Exception.format_banner(kind, reason)

  defp what(:error, reason, stack) do
    %{__struct__: name} = Exception.normalize(:error, reason, stack)
    "** (#{inspect(name)})"
  end

  defp what(kind, _reason, _stack), do: "** (#{kind})"

  defp name(kind, reason, stack) do
    error = error_name(kind, reason, stack)
    to_name(error)
  end

  defp to_name(module_or_kind) when module_or_kind in [:throw, :exit], do: "#{module_or_kind}"
  defp to_name(module), do: inspect(module)

  # The exception's module, or :throw / :exit.
  defp error_name(:error, reason, stack) do
    %{__struct__: name} = Exception.normalize(:error, reason, stack)
    name
  end

  defp error_name(kind, _reason, _stack), do: kind

  # Arguments can hold the update: only their count is kept.
  defp arity_only(stack) do
    for entry <- stack do
      case entry do
        {module, function, args, location} when is_list(args) ->
          {module, function, length(args), location}

        other ->
          other
      end
    end
  end
end
