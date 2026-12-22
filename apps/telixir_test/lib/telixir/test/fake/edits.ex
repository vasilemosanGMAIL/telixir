defmodule Telixir.Test.Fake.Edits do
  @moduledoc false

  alias Telixir.Client.InputText
  alias Telixir.Client.Requests
  alias Telixir.Client.SendRequest
  alias Telixir.Test.Fake.Server
  alias Telixir.Test.Fake.Telegram
  alias Telixir.Test.Fake.View

  @options [:parse_mode, :entities, :link_preview, :timeout, :buttons, :from]

  @doc false
  @spec edit(View.fake(), Telixir.Message.t(), InputText.text(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def edit(fake, message, text, opts) do
    opts = Keyword.validate!(opts, @options)
    timeout = Keyword.get(opts, :timeout, 30_000)
    _deadline = Requests.deadline(timeout)

    if message.client == fake.client do
      actor = View.user(fake, Keyword.get(opts, :from, message.sender))

      with {:ok, string, entities} <- InputText.build(fake.client, text, opts) do
        input = %{_: :inputPeerUser, user_id: message.chat_id, access_hash: 0}
        request = SendRequest.edit(input, message.id, {string, entities}, opts)
        update(fake, actor.id, message, request)
      end
    else
      {:error, Telixir.Error.new(:invalid_data, "the message belongs to another fake")}
    end
  end

  defp update(fake, actor, message, request) do
    result =
      Server.update(fake.server, fn state ->
        case Telegram.revise(state, actor, message, request) do
          {{:error, code, text}, next} ->
            {{:error, Telixir.Error.from_rpc(code, text)}, [], next}

          {updates, next} ->
            raw = Map.fetch!(next.messages, message.id)
            {{:ok, raw, next}, [updates], next}
        end
      end)

    case result do
      {:ok, raw, state} -> {:ok, View.message(fake, state, raw)}
      {:error, error} -> {:error, error}
    end
  end
end
