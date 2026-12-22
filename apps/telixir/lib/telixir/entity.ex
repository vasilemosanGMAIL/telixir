defmodule Telixir.Entity do
  @moduledoc """
  A piece of a message's text with a meaning: formatting (bold, a link, ...) or something
  Telegram detected (a mention, a URL, a phone number, ...).

    * `type` - one of `t:type/0`
    * `offset`, `length` - where it is, in UTF-16 code units as Telegram counts them; use
      `text/2` to get the text it covers
    * `url` - for `:text_link`
    * `user_id` - for `:text_mention` (a link to a user without a username)
    * `language` - for `:pre` (`""` when none)
    * `custom_emoji_id` - for `:custom_emoji`
    * `expandable?` - for `:blockquote`: shown collapsed

  Build formatted text with `Telixir.Text` rather than by hand.
  """

  alias Telixir.Client.Text.UTF16

  @enforce_keys [:type, :offset, :length]
  defstruct [
    :type,
    :offset,
    :length,
    :url,
    :user_id,
    :language,
    :custom_emoji_id,
    expandable?: false
  ]

  @typedoc "What an entity is."
  @type type ::
          :bold
          | :italic
          | :underline
          | :strike
          | :spoiler
          | :code
          | :pre
          | :text_link
          | :text_mention
          | :custom_emoji
          | :blockquote
          | :mention
          | :hashtag
          | :cashtag
          | :bot_command
          | :url
          | :email
          | :phone
          | :bank_card
          | :formatted_date
          | :diff_insert
          | :diff_replace
          | :diff_delete
          | :ton_address
          | :unknown

  @type t :: %__MODULE__{
          type: type(),
          offset: non_neg_integer(),
          length: non_neg_integer(),
          url: String.t() | nil,
          user_id: integer() | nil,
          language: String.t() | nil,
          custom_emoji_id: integer() | nil,
          expandable?: boolean()
        }

  @plain %{
    messageEntityBold: :bold,
    messageEntityItalic: :italic,
    messageEntityUnderline: :underline,
    messageEntityStrike: :strike,
    messageEntitySpoiler: :spoiler,
    messageEntityCode: :code,
    messageEntityMention: :mention,
    messageEntityHashtag: :hashtag,
    messageEntityCashtag: :cashtag,
    messageEntityBotCommand: :bot_command,
    messageEntityUrl: :url,
    messageEntityEmail: :email,
    messageEntityPhone: :phone,
    messageEntityBankCard: :bank_card,
    messageEntityFormattedDate: :formatted_date,
    messageEntityDiffInsert: :diff_insert,
    messageEntityDiffReplace: :diff_replace,
    messageEntityDiffDelete: :diff_delete,
    messageEntityTonAddress: :ton_address,
    messageEntityUnknown: :unknown
  }

  @to_tl Map.new(@plain, fn {name, type} -> {type, name} end)

  @doc """
  The entity for a TL `MessageEntity`.

  ## Examples

      iex> Telixir.Entity.from_tl(%{_: :messageEntityTextUrl, offset: 0, length: 4, url: "https://t.me"})
      %Telixir.Entity{type: :text_link, offset: 0, length: 4, url: "https://t.me"}

  """
  @spec from_tl(map()) :: t()
  def from_tl(%{_: name, offset: offset, length: length} = entity) do
    base = %__MODULE__{type: :unknown, offset: offset, length: length}
    with_fields(base, name, entity)
  end

  defp with_fields(base, :messageEntityPre, entity),
    do: %{base | type: :pre, language: entity.language || ""}

  defp with_fields(base, :messageEntityTextUrl, entity),
    do: %{base | type: :text_link, url: entity.url}

  defp with_fields(base, :messageEntityMentionName, entity),
    do: %{base | type: :text_mention, user_id: entity.user_id}

  defp with_fields(base, :inputMessageEntityMentionName, %{user_id: input}),
    do: %{base | type: :text_mention, user_id: input_user_id(input)}

  defp with_fields(base, :messageEntityCustomEmoji, entity),
    do: %{base | type: :custom_emoji, custom_emoji_id: entity.document_id}

  defp with_fields(base, :messageEntityBlockquote, entity),
    do: %{base | type: :blockquote, expandable?: Map.get(entity, :collapsed) == true}

  defp with_fields(base, name, _entity), do: %{base | type: Map.get(@plain, name, :unknown)}

  defp input_user_id(%{user_id: id}), do: id
  defp input_user_id(_self_or_other), do: nil

  @doc """
  The TL `MessageEntity` to send for `entity`. A `:text_mention` needs the user's `InputUser`
  (Telegram wants its access hash), given as `input_user`.

  ## Examples

      iex> Telixir.Entity.to_tl(%Telixir.Entity{type: :bold, offset: 0, length: 2})
      %{_: :messageEntityBold, offset: 0, length: 2}

  """
  @spec to_tl(t(), map() | nil) :: map()
  def to_tl(entity, input_user \\ nil)

  def to_tl(%__MODULE__{type: :text_mention} = entity, %{} = input_user),
    do: tl(:inputMessageEntityMentionName, entity, user_id: input_user)

  def to_tl(%__MODULE__{type: :pre} = entity, _input_user),
    do: tl(:messageEntityPre, entity, language: entity.language || "")

  def to_tl(%__MODULE__{type: :text_link} = entity, _input_user),
    do: tl(:messageEntityTextUrl, entity, url: entity.url)

  def to_tl(%__MODULE__{type: :custom_emoji} = entity, _input_user),
    do: tl(:messageEntityCustomEmoji, entity, document_id: entity.custom_emoji_id)

  def to_tl(%__MODULE__{type: :blockquote} = entity, _input_user),
    do: tl(:messageEntityBlockquote, entity, collapsed: entity.expandable?)

  def to_tl(%__MODULE__{type: type} = entity, _input_user),
    do: tl(Map.get(@to_tl, type, :messageEntityUnknown), entity, [])

  defp tl(name, entity, fields) do
    Map.merge(%{_: name, offset: entity.offset, length: entity.length}, Map.new(fields))
  end

  @doc """
  The text `entity` covers in `text` (a string, `Telixir.Text` or `Telixir.Message`).

  ## Examples

      iex> message = Telixir.Text.concat(["Hi ", Telixir.Text.bold("Ana 👋"), "!"])
      iex> [bold] = message.entities
      iex> Telixir.Entity.text(bold, message)
      "Ana 👋"

  """
  @spec text(t(), String.t() | Telixir.Text.t() | Telixir.Message.t()) :: String.t()
  def text(%__MODULE__{offset: offset, length: length}, %{text: text}) when is_binary(text),
    do: UTF16.slice(text, offset, length)

  def text(%__MODULE__{offset: offset, length: length}, text) when is_binary(text),
    do: UTF16.slice(text, offset, length)
end
