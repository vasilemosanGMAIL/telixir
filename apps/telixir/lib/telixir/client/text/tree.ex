defmodule Telixir.Client.Text.Tree do
  @moduledoc """
  What the Markdown and HTML parsers produce, and how it becomes a `Telixir.Text`.

  A tree is a list of nodes:

    * `{:text, binary}` - text, already unescaped
    * `{:value, term}` - an interpolated value (a sigil's `\#{...}`, or a builder's argument):
      a string is inserted as plain text, never parsed; a `Telixir.Text` keeps its entities; a
      list is each of its items in turn; anything else goes through `to_string/1`
    * `{kind, attrs, children}` - an entity around `children`. `kind` is a `Telixir.Entity` type;
      a `:text_link`'s `attrs.url` is a list of `{:text, _}` and `{:value, _}` parts, which
      becomes a `:text_mention` (`tg://user?id=`) or `:custom_emoji` (`tg://emoji?id=`)
      when the URL says so. `:custom_emoji` has `attrs.id` the same way; `:pre` has
      `attrs.language`; `:blockquote` has `attrs.expandable?`

  Rendering is one pass that builds the text as iodata and counts UTF-16 units as it goes.
  An entity that ends up empty is left out (Telegram rejects those). Inside `:code` and
  `:pre`, interpolated `Telixir.Text` values keep their text only: Telegram allows nothing inside.

  Sigils parse at compile time: `quoted/1` turns a tree whose values are code into the code
  that renders it.
  """

  alias Telixir.Client.Text.UTF16

  # Named by atom, not alias: Telixir.Text calls this module, which mustn't depend on it back.
  @text :"Elixir.Telixir.Text"

  @type tree :: [tree_node()]
  @type tree_node :: {:text, binary()} | {:value, term()} | {atom(), map(), tree()}

  @doc "Renders `tree`: the text and its entities, sorted."
  @spec render(tree()) :: {String.t(), [Telixir.Entity.t()]}
  def render(tree) do
    {iodata, _length, entities} = walk(tree, {[], 0, []}, false)
    {IO.iodata_to_binary(iodata), sort(entities)}
  end

  @doc "Telegram's order for entities: by offset, then the longer (outer) one first."
  @spec sort([Telixir.Entity.t()]) :: [Telixir.Entity.t()]
  def sort(entities), do: Enum.sort_by(entities, &{&1.offset, -&1.length})

  defp walk([], acc, _flat?), do: acc

  defp walk([{:text, text} | rest], {iodata, length, entities}, flat?),
    do: walk(rest, {[iodata, text], length + UTF16.length(text), entities}, flat?)

  defp walk([{:value, value} | rest], acc, flat?), do: walk(rest, value(value, acc, flat?), flat?)

  defp walk([{kind, attrs, children} | rest], {_iodata, start, _entities} = acc, flat?) do
    {iodata, length, inner} = walk(children, acc, flat? or kind in [:code, :pre])
    walk(rest, {iodata, length, add(inner, kind, attrs, start, length - start)}, flat?)
  end

  defp value(text, {iodata, length, entities}, _flat?) when is_binary(text),
    do: {[iodata, text], length + UTF16.length(text), entities}

  # A Telixir.Text (or anything shaped like one, such as a Telixir.Message with text).
  defp value(%{text: text, entities: entities}, acc, true)
       when is_binary(text) and is_list(entities),
       do: value(text, acc, true)

  defp value(%{text: text, entities: inner}, {iodata, length, entities}, false)
       when is_binary(text) and is_list(inner) do
    shifted = Enum.map(inner, &%{&1 | offset: &1.offset + length})
    {[iodata, text], length + UTF16.length(text), shifted ++ entities}
  end

  defp value(list, acc, flat?) when is_list(list),
    do: Enum.reduce(list, acc, &value(&1, &2, flat?))

  defp value(other, acc, flat?), do: value(to_string(other), acc, flat?)

  defp add(entities, _kind, _attrs, _offset, 0), do: entities

  defp add(entities, kind, attrs, offset, length) do
    entity = entity(kind, attrs, %Telixir.Entity{type: kind, offset: offset, length: length})
    [entity | entities]
  end

  defp entity(:text_link, %{url: parts}, entity), do: link(join(parts), entity)
  defp entity(:custom_emoji, %{id: parts}, entity), do: emoji(join(parts), entity)
  defp entity(:pre, %{language: language}, entity), do: %{entity | language: language}

  defp entity(:blockquote, %{expandable?: expandable?}, entity),
    do: %{entity | expandable?: expandable?}

  defp entity(_kind, _attrs, entity), do: entity

  defp link("tg://user?id=" <> id = url, entity) do
    case Integer.parse(id) do
      {user_id, ""} -> %{entity | type: :text_mention, user_id: user_id}
      _other -> %{entity | url: url}
    end
  end

  defp link("tg://emoji?id=" <> id, entity), do: emoji(id, %{entity | type: :custom_emoji})
  defp link(url, entity), do: %{entity | url: url}

  defp emoji(id, entity) do
    case Integer.parse(id) do
      {emoji_id, ""} ->
        %{entity | custom_emoji_id: emoji_id}

      _other ->
        raise ArgumentError, "a custom emoji id must be an integer, got: #{inspect(id)}"
    end
  end

  defp join(parts), do: Enum.map_join(parts, &part/1)

  defp part({:text, text}), do: text
  defp part({:value, value}), do: to_string(value)

  @doc """
  The code that renders `tree`, whose `{:value, _}` nodes hold quoted expressions. A tree
  without values is rendered now, at compile time.
  """
  @spec quoted(tree()) :: Macro.t()
  def quoted(tree) do
    if values?(tree) do
      quote do: unquote(@text).render(unquote(quote_list(tree)))
    else
      {text, entities} = render(tree)
      Macro.escape(%{__struct__: @text, text: text, entities: entities})
    end
  end

  defp values?(tree), do: Enum.any?(tree, &value?/1)

  defp value?({:value, _value}), do: true
  defp value?({:text, _text}), do: false

  defp value?({_kind, attrs, children}),
    do:
      values?(children) or
        Enum.any?(attrs, fn {_key, value} -> is_list(value) and values?(value) end)

  defp quote_list(nodes), do: Enum.map(nodes, &quote_node/1)

  defp quote_node({:value, ast}), do: {:value, ast}
  defp quote_node({:text, _text} = text), do: text

  defp quote_node({kind, attrs, children}) do
    pairs = Enum.map(attrs, fn {key, value} -> {key, quote_attr(value)} end)
    {:{}, [], [kind, {:%{}, [], pairs}, quote_list(children)]}
  end

  defp quote_attr(parts) when is_list(parts), do: quote_list(parts)
  defp quote_attr(other), do: other
end
