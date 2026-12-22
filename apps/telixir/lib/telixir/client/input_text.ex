defmodule Telixir.Client.InputText do
  @moduledoc """
  The text and entities a send carries, from what `Telixir.send_message/4` was given: a string
  (plain, or parsed with `:parse_mode`, or with raw `:entities`) or a `Telixir.Text`. Entities
  become TL; a `:text_mention` needs the user's access hash, read from the peer cache.
  """

  alias Telixir.Client.Lookup
  alias Telixir.Client.Peers

  @typedoc "A text to send: a string, a `Telixir.Text`, or `nil` for none."
  @type text :: String.t() | Telixir.Text.t() | nil

  @doc """
  The text and TL entities for `text` with `opts` (`:parse_mode`, `:entities`). Bad markup is
  an error; mixing a `Telixir.Text` with either option, or both options, raises `ArgumentError`.
  """
  @spec build(term(), text(), keyword()) ::
          {:ok, String.t() | nil, [map()]} | {:error, Telixir.Error.t()}
  def build(_client, nil, _opts), do: {:ok, nil, []}

  def build(client, text, opts) do
    with {:ok, %Telixir.Text{text: string, entities: entities}} <- formatted(text, opts),
         {:ok, tl} <- to_tl(client, entities) do
      {:ok, string, tl}
    end
  end

  defp formatted(%Telixir.Text{} = text, opts) do
    if opts[:parse_mode] || opts[:entities],
      do:
        raise(ArgumentError, "a Telixir.Text carries its entities: no :parse_mode or :entities"),
      else: {:ok, text}
  end

  defp formatted(text, opts) when is_binary(text) do
    case {Keyword.get(opts, :parse_mode), Keyword.get(opts, :entities)} do
      {nil, nil} ->
        {:ok, %Telixir.Text{text: text}}

      {nil, entities} when is_list(entities) ->
        {:ok, %Telixir.Text{text: text, entities: entities}}

      {:markdown, nil} ->
        Telixir.Text.markdown(text)

      {:html, nil} ->
        Telixir.Text.html(text)

      {mode, nil} ->
        raise ArgumentError,
              "invalid :parse_mode #{inspect(mode)}: expected :markdown, :html or nil"

      {_mode, _entities} ->
        raise ArgumentError, "give :parse_mode or :entities, not both"
    end
  end

  defp to_tl(_client, []), do: {:ok, []}

  defp to_tl(client, entities) do
    result =
      Enum.reduce_while(entities, {:ok, []}, fn entity, {:ok, acc} ->
        case entity_to_tl(client, entity) do
          {:ok, tl} -> {:cont, {:ok, [tl | acc]}}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)

    reverse(result)
  end

  defp reverse({:ok, list}), do: {:ok, Enum.reverse(list)}
  defp reverse(error), do: error

  defp entity_to_tl(client, %Telixir.Entity{type: :text_mention, user_id: id} = entity) do
    with {:ok, peers} <- Lookup.peers(client),
         {:ok, %{access_hash: hash}} <- user(peers, id) do
      {:ok, Telixir.Entity.to_tl(entity, %{_: :inputUser, user_id: id, access_hash: hash})}
    end
  end

  defp entity_to_tl(_client, %Telixir.Entity{} = entity), do: {:ok, Telixir.Entity.to_tl(entity)}
  defp entity_to_tl(_client, %{_: _name} = tl), do: {:ok, tl}

  defp entity_to_tl(_client, other) do
    raise ArgumentError,
          "expected Telixir.Entity structs or TL MessageEntity maps, got: #{inspect(other)}"
  end

  defp user(peers, id) do
    case Peers.input_peer(peers, {:user, id}) do
      {:ok, input} ->
        {:ok, input}

      :error ->
        message =
          "user #{id}, mentioned in the text, isn't in the peer cache: Telegram needs its access hash"

        {:error, Telixir.Error.new(:peer_unknown, message)}
    end
  end
end
