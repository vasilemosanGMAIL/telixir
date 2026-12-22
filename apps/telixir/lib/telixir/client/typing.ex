defmodule Telixir.Client.Typing do
  @moduledoc """
  Chat actions, "typing…" and the like (`Telixir.send_action/4`, `Telixir.typing/4`), in the caller's
  process.

  Telegram shows an action for about 6 seconds. `typing/4` sends it from a process linked to
  the caller as the given function starts, then every 4.5 s (on a monotonic schedule, so a
  slow send doesn't stretch the period), and cancels it when the function returns, raises or
  exits. Nothing there waits on Telegram: the function starts at once, and the cancel goes
  from a process of its own, so a slow or flood-waited request never holds the caller. Those
  sends are best effort: one that fails isn't retried and doesn't stop the work, since an
  action is only a hint to the other side.
  """

  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver

  @every 4_500
  @every_range 1_000..5_500
  @default_timeout 30_000

  @actions %{
    typing: :sendMessageTypingAction,
    cancel: :sendMessageCancelAction,
    record_voice: :sendMessageRecordAudioAction,
    record_video: :sendMessageRecordVideoAction,
    record_round: :sendMessageRecordRoundAction,
    choose_sticker: :sendMessageChooseStickerAction,
    choose_contact: :sendMessageChooseContactAction,
    location: :sendMessageGeoLocationAction,
    upload_photo: :sendMessageUploadPhotoAction,
    upload_video: :sendMessageUploadVideoAction,
    upload_document: :sendMessageUploadDocumentAction,
    upload_voice: :sendMessageUploadAudioAction,
    upload_round: :sendMessageUploadRoundAction
  }

  @with_progress [
    :sendMessageUploadPhotoAction,
    :sendMessageUploadVideoAction,
    :sendMessageUploadDocumentAction,
    :sendMessageUploadAudioAction,
    :sendMessageUploadRoundAction
  ]

  @typedoc "An action, by name (see `Telixir.send_action/4`)."
  @type action :: atom()

  @doc "See `Telixir.send_action/4`."
  @spec send_action(term(), Telixir.Peer.t(), action(), keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def send_action(client, peer, action, opts) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)
    tl_action = action!(action)
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, {input, _chat_id}} <- Resolver.resolve(client, peer, Requests.left(deadline)),
         do: set(client, input, tl_action, Requests.left(deadline))
  end

  @doc "See `Telixir.typing/4`."
  @spec typing(term(), Telixir.Peer.t(), (-> result), keyword()) ::
          {:ok, result} | {:error, Telixir.Error.t()}
        when result: term()
  def typing(client, peer, fun, opts) when is_function(fun, 0) do
    opts = Keyword.validate!(opts, action: :typing, every: @every, timeout: @default_timeout)
    tl_action = action!(opts[:action])
    every = every!(opts[:every])

    with {:ok, {input, _chat_id}} <- Resolver.resolve(client, peer, opts[:timeout]),
         do: around(fun, {client, input, tl_action}, every)
  end

  @doc "The names of the actions `send_action/4` and `typing/4` take."
  @spec actions() :: [action()]
  def actions, do: Map.keys(@actions)

  defp action!(name) do
    case Map.fetch(@actions, name) do
      {:ok, kind} when kind in @with_progress ->
        %{_: kind, progress: 0}

      {:ok, kind} ->
        %{_: kind}

      :error ->
        raise ArgumentError, "unknown action #{inspect(name)}; one of #{inspect(actions())}"
    end
  end

  defp around(fun, target, every) do
    repeater = spawn_link(fn -> repeat(target, every, now()) end)

    try do
      {:ok, fun.()}
    after
      stop(repeater)
      cancel(target, every)
    end
  end

  # Under 1 s would flood the account; over 5.5 s the action fades between two sends.
  defp every!(ms) when is_integer(ms) and ms in @every_range, do: ms

  defp every!(other) do
    raise ArgumentError,
          "every: must be ms in #{inspect(@every_range)}, got: #{inspect(other)}"
  end

  # Each send waits at most `every`; the next one is due `every` after the last was due.
  defp repeat({client, input, action} = target, every, due) do
    _sent = set(client, input, action, every)
    next = due + every
    at = now()
    wait = max(next - at, 0)
    Process.sleep(wait)
    repeat(target, every, next)
  end

  # Not waited for: a slow or flood-waited cancel mustn't hold the caller, and a message sent
  # meanwhile clears the action anyway.
  defp cancel({client, input, _action}, every) do
    _pid = spawn(fn -> set(client, input, %{_: :sendMessageCancelAction}, every) end)
    :ok
  end

  defp now, do: System.monotonic_time(:millisecond)

  # Unlinked first: the repeater is killed, and the caller mustn't get that exit.
  defp stop(repeater) do
    true = Process.unlink(repeater)
    true = Process.exit(repeater, :kill)
    :ok
  end

  defp set(client, input, action, timeout) do
    request = %{_: :"messages.setTyping", peer: input, action: action}

    case Requests.invoke(client, request, timeout: timeout) do
      {:ok, _true} -> :ok
      {:error, error} -> {:error, error}
    end
  end
end
