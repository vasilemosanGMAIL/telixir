defmodule Telixir.Error do
  @moduledoc """
  Everything that goes wrong comes back as `{:error, %Telixir.Error{}}`.

    * `type` - an atom to match on (`t:type/0`, below)
    * `code` - the RPC error code (`420`, `400`, ...), or `nil` for an error of the library
    * `message` - the server's text (`"FLOOD_WAIT_30"`), or a description
    * `value` - the number in errors like `FLOOD_WAIT_30` (seconds) or `PHONE_MIGRATE_4` (DC)

      case Telixir.Auth.sign_in(client, sent, code) do
        {:error, %Telixir.Error{type: :phone_code_invalid}} -> ask_again()
        {:error, %Telixir.Error{type: :flood_wait, value: seconds}} -> retry_in(seconds)
        ...
      end

  A raised error (the `!` functions) reads as a sentence with the server's text after it:
  `** (Telixir.Error) too many requests: wait 30 s (FLOOD_WAIT_30)`.

  ## Types

  From Telegram: a known RPC error becomes its name in lower case (`FLOOD_WAIT_30` is
  `:flood_wait`, `PHONE_CODE_INVALID` is `:phone_code_invalid`, `MESSAGE_NOT_MODIFIED` is
  `:message_not_modified`, ...; `t:type/0` and `types/0` list them), and any other is
  `:rpc_error`, with its text in `message`, so server strings never become atoms.

  From the library:

  | Type | When |
  |---|---|
  | `:network` | the connection to Telegram failed |
  | `:timeout` | no answer before the request's deadline |
  | `:protocol` | Telegram sent what MTProto doesn't allow |
  | `:not_started` | the client isn't running |
  | `:overloaded` | the session's limit of requests in flight was reached |
  | `:unauthorized` | the client isn't logged in |
  | `:payment_required` | a paid sign-up is needed before Telegram sends a code |
  | `:password_required` | `Telixir.login!/2` or `Telixir.qr_login!/2`: 2FA is on and no `:password` was given |
  | `:sign_up_required` | the number has no account and no `:first_name` was given |
  | `:qr_expired` | nobody scanned the QR code in time |
  | `:account_mismatch` | the client is logged in as another account |
  | `:decrypt_failed` | a sealed session (`Telixir.Session`) that doesn't open with the key, or was changed |
  | `:invalid_data` | a session that opens but holds data this version can't read |
  | `:invalid_session` | not a session string of that library (`Telixir.Session.from_string/2`) |
  | `:unknown_dc` | an imported session on a DC with no known address |
  | `:peer_invalid` | not a form of peer (`Telixir.Peer`) |
  | `:peer_unknown` | an id the peer cache doesn't know |
  | `:message_not_found` | the message is gone (`Telixir.callback_message/2`) |
  | `:nothing_sent` | Telegram's answer holds no new message |
  | `:invalid_markup` | Markdown or HTML that doesn't parse (`Telixir.Text`) |
  | `:file_too_big` | a file over Telegram's size limit |
  | `:file_invalid` | a file that can't be read or isn't what it should be |
  | `:button_not_found` | no such button under the message (`Telixir.click/3`) |
  | `:button_unsupported` | a button `Telixir.click/3` can't press |
  | `:conversation_open` | the chat already has a conversation |
  | `:conversation_closed` | the conversation was closed |
  | `:conversation_overflow` | too many messages waited unread in a conversation |
  | `:wait_pending` | a conversation is already waiting for something |
  | `:supergroup_required` | a basic group can't do it (`Telixir.restrict/5`) |
  | `:method_not_faked` | `Telixir.Test.Fake` doesn't fake the call (its log names the method) |
  """

  defexception [:type, :code, :message, :value]

  @type t :: %__MODULE__{
          type: type(),
          code: integer() | nil,
          message: String.t(),
          value: integer() | nil
        }

  # Server error texts that get their own atom. Others keep `type: :rpc_error` and their text,
  # so server strings never become atoms.
  @known ~w(
    ACCESS_TOKEN_EXPIRED ACCESS_TOKEN_INVALID AUTH_BYTES_INVALID AUTH_KEY_DUPLICATED AUTH_KEY_INVALID AUTH_KEY_PERM_EMPTY
    AUTH_KEY_UNREGISTERED AUTH_RESTART BOT_RESPONSE_TIMEOUT BUTTON_DATA_INVALID
    DC_ID_INVALID FILE_REFERENCE_EXPIRED FILE_TOKEN_INVALID REQUEST_TOKEN_INVALID
    FILE_REFERENCE_INVALID LIMIT_INVALID LOCATION_INVALID OFFSET_INVALID
    API_ID_INVALID API_ID_PUBLISHED_FLOOD CHANNEL_INVALID CHANNEL_PRIVATE CHAT_ADMIN_REQUIRED
    CHAT_WRITE_FORBIDDEN CONNECTION_NOT_INITED ENTITY_BOUNDS_INVALID FILE_MIGRATE
    FIRSTNAME_INVALID FLOOD_PREMIUM_WAIT FLOOD_WAIT INPUT_USER_DEACTIVATED LASTNAME_INVALID
    MESSAGE_EMPTY MESSAGE_ID_INVALID MESSAGE_NOT_MODIFIED MESSAGE_TOO_LONG NETWORK_MIGRATE PASSWORD_HASH_INVALID PEER_FLOOD
    PEER_ID_INVALID PHONE_CODE_EMPTY PHONE_CODE_EXPIRED PHONE_CODE_HASH_EMPTY PHONE_CODE_INVALID
    PHONE_MIGRATE PHONE_NOT_OCCUPIED PHONE_NUMBER_BANNED PHONE_NUMBER_FLOOD
    PHONE_NUMBER_INVALID PHONE_NUMBER_OCCUPIED PHONE_NUMBER_UNOCCUPIED PHONE_PASSWORD_FLOOD
    QUERY_ID_INVALID REPLY_MARKUP_INVALID
    SCHEDULE_DATE_INVALID SCHEDULE_TOO_MUCH SESSION_EXPIRED SESSION_PASSWORD_NEEDED
    SESSION_REVOKED SLOWMODE_WAIT SRP_ID_INVALID SRP_PASSWORD_CHANGED STATS_MIGRATE
    USER_BANNED_IN_CHANNEL USER_DEACTIVATED USER_DEACTIVATED_BAN USER_IS_BLOCKED USER_MIGRATE
    USERNAME_INVALID USERNAME_NOT_OCCUPIED YOU_BLOCKED_USER METHOD_NOT_FAKED
    ADMINS_TOO_MUCH CHANNELS_TOO_MUCH CHAT_NOT_MODIFIED INVITE_HASH_EXPIRED INVITE_HASH_INVALID
    INVITE_REQUEST_SENT RIGHT_FORBIDDEN USER_ADMIN_INVALID USER_ALREADY_PARTICIPANT USER_CREATOR
    USER_NOT_PARTICIPANT USER_PRIVACY_RESTRICTED USERS_TOO_MUCH
    ABOUT_TOO_LONG USERNAME_NOT_MODIFIED USERNAME_OCCUPIED USERNAME_PURCHASE_AVAILABLE
  )

  # The library's own types, documented in the moduledoc's table.
  @library [
    :network,
    :timeout,
    :protocol,
    :not_started,
    :overloaded,
    :unauthorized,
    :payment_required,
    :password_required,
    :sign_up_required,
    :qr_expired,
    :account_mismatch,
    :decrypt_failed,
    :invalid_data,
    :invalid_session,
    :unknown_dc,
    :peer_invalid,
    :peer_unknown,
    :message_not_found,
    :nothing_sent,
    :invalid_markup,
    :file_too_big,
    :file_invalid,
    :button_not_found,
    :button_unsupported,
    :conversation_open,
    :conversation_closed,
    :conversation_overflow,
    :wait_pending,
    :supergroup_required,
    :rpc_error
  ]

  # What the most common server errors mean, for `message/1`.
  @described %{
    peer_flood: "Telegram limits this account's messages to people it hasn't talked to",
    phone_code_invalid: "the login code is wrong",
    phone_code_expired: "the login code expired: send a new one",
    phone_number_invalid: "the phone number isn't valid",
    phone_number_banned: "the phone number is banned",
    password_hash_invalid: "the 2FA password is wrong",
    session_password_needed: "2FA is on: the password is needed",
    access_token_invalid: "the bot token is wrong",
    auth_key_unregistered: "the session was logged out",
    session_revoked: "the session was logged out from another device",
    user_deactivated: "the account was deleted",
    user_deactivated_ban: "the account was banned",
    message_not_modified: "the edit changes nothing",
    message_id_invalid: "no such message",
    message_empty: "the message is empty",
    message_too_long: "the message is too long",
    query_id_invalid: "the button press was already answered, or answered too late",
    bot_response_timeout: "the bot didn't answer the button press in time",
    button_data_invalid: "the button's data isn't valid",
    reply_markup_invalid: "the buttons aren't valid here",
    peer_id_invalid: "the chat isn't known to this account",
    username_not_occupied: "no one has this username",
    username_invalid: "the username isn't valid",
    chat_write_forbidden: "this account can't write in the chat",
    chat_admin_required: "this needs an admin of the chat",
    user_is_blocked: "the user blocked this account",
    you_blocked_user: "this account blocked the user",
    channel_private: "the channel is private, or this account was removed from it",
    file_reference_expired: "the file reference expired: get the message again",
    schedule_date_invalid: "the schedule date isn't valid",
    user_not_participant: "the user isn't a member of the chat",
    user_admin_invalid: "this account isn't allowed to change that admin",
    right_forbidden: "this account can't give rights it doesn't have",
    user_creator: "the chat's creator can't be changed this way",
    user_already_participant: "this account is already a member",
    invite_hash_expired: "the invite link expired",
    invite_hash_invalid: "the invite link isn't valid",
    invite_request_sent: "the request to join was sent: an admin must approve it",
    channels_too_much: "this account is in too many channels and supergroups",
    user_privacy_restricted: "the user's privacy settings don't allow it",
    method_not_faked: "Telixir.Test.Fake doesn't fake this call (its log names the method)"
  }

  @types Map.new(@known, fn name ->
           # A fixed list, at compile time: no server string becomes an atom.
           # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
           type = String.to_atom(String.downcase(name))
           {name, type}
         end)

  @all_types @types
             |> Map.values()
             |> Enum.sort()
             |> Enum.concat(@library)

  @typedoc "What went wrong: a known RPC error, or one of the library's (see the table)."
  @type type :: unquote(Enum.reduce(Enum.reverse(@all_types), &{:|, [], [&1, &2]}))

  # 401 errors after which the account is no longer logged in.
  @logged_out [
    :auth_key_unregistered,
    :auth_key_invalid,
    :session_revoked,
    :session_expired,
    :user_deactivated,
    :user_deactivated_ban
  ]

  @doc """
  Builds the error for an RPC error.

  ## Examples

      iex> Telixir.Error.from_rpc(420, "FLOOD_WAIT_30")
      %Telixir.Error{type: :flood_wait, code: 420, message: "FLOOD_WAIT_30", value: 30}

      iex> Telixir.Error.from_rpc(400, "SOMETHING_NEW")
      %Telixir.Error{type: :rpc_error, code: 400, message: "SOMETHING_NEW", value: nil}

  """
  @spec from_rpc(integer(), String.t()) :: t()
  def from_rpc(code, message) do
    {name, value} = split_value(message)

    %__MODULE__{
      type: Map.get(@types, name, :rpc_error),
      code: code,
      message: message,
      value: value
    }
  end

  @doc """
  Whether `error` is one of Telegram's own transient failures, worth sending the same request
  again for: an internal error (500, such as `INTERNAL` or `RPC_CALL_FAIL`), no backend worker
  (`-500`, `"No workers running"`), or a backend timeout (`-503`, `"Timeout"`). `Telixir.invoke/3`
  retries them itself. `AUTH_RESTART` is a 500 too, but it asks for a new login flow, which
  sending the same request can't give.

  ## Examples

      iex> Telixir.Error.server_error?(Telixir.Error.from_rpc(500, "INTERNAL"))
      true
      iex> Telixir.Error.server_error?(Telixir.Error.from_rpc(-503, "Timeout"))
      true
      iex> Telixir.Error.server_error?(Telixir.Error.from_rpc(500, "AUTH_RESTART"))
      false
      iex> Telixir.Error.server_error?(Telixir.Error.from_rpc(400, "PEER_ID_INVALID"))
      false

  """
  @spec server_error?(t()) :: boolean()
  def server_error?(%__MODULE__{code: code, type: type}),
    do: code in [500, -500, -503] and type != :auth_restart

  @doc "Builds the error for a protocol or network failure."
  @spec from_mtproto(Telixir.MTProto.Error.t()) :: t()
  def from_mtproto(%Telixir.MTProto.Error{reason: {:rpc, code, message}}),
    do: from_rpc(code, message)

  def from_mtproto(%Telixir.MTProto.Error{reason: :timeout}),
    do: new(:timeout, "no answer before the request deadline")

  def from_mtproto(%Telixir.MTProto.Error{reason: :overloaded}),
    do: new(:overloaded, "the session request limit was reached")

  def from_mtproto(%Telixir.MTProto.Error{reason: {:socket, _reason}} = error),
    do: %__MODULE__{type: :network, message: Exception.message(error)}

  def from_mtproto(%Telixir.MTProto.Error{} = error),
    do: %__MODULE__{type: :protocol, message: Exception.message(error)}

  @doc "An error that isn't from the server."
  @spec new(type(), String.t()) :: t()
  def new(type, message), do: %__MODULE__{type: type, message: message}

  @doc "Whether the error means the account is logged out (key revoked, session expired, ...)."
  @spec logged_out?(t()) :: boolean()
  def logged_out?(%__MODULE__{type: type}), do: type in @logged_out

  @doc """
  Every type an error can have: the known RPC errors, then the library's own.

      iex> :flood_wait in Telixir.Error.types() and :peer_unknown in Telixir.Error.types()
      true

  """
  @spec types() :: nonempty_list(type())
  def types, do: @all_types

  @doc """
  The error as a sentence: what it means, then the server's text in brackets. An error of
  the library is its description.

  ## Examples

      iex> Exception.message(Telixir.Error.from_rpc(420, "FLOOD_WAIT_30"))
      "too many requests: wait 30 s (FLOOD_WAIT_30)"

      iex> Exception.message(Telixir.Error.from_rpc(400, "SOMETHING_NEW"))
      "Telegram refused the request (400 SOMETHING_NEW)"

      iex> Exception.message(Telixir.Error.new(:peer_unknown, "no access hash for user 42"))
      "no access hash for user 42"

  """
  @impl Exception
  def message(%__MODULE__{code: nil, message: message}), do: message

  def message(%__MODULE__{type: :rpc_error, code: code, message: message}),
    do: "Telegram refused the request (#{code} #{message})"

  def message(%__MODULE__{type: type, message: message, value: value}),
    do: "#{describe(type, value)} (#{message})"

  defp describe(type, seconds) when type in [:flood_wait, :flood_premium_wait] and seconds != nil,
    do: "too many requests: wait #{seconds} s"

  defp describe(:slowmode_wait, seconds) when seconds != nil,
    do: "the chat's slow mode: wait #{seconds} s"

  defp describe(type, _value), do: Map.get(@described, type, "Telegram refused the request")

  defp split_value(message) do
    case Regex.run(~r/^([A-Z_]+?)_(\d+)$/, message) do
      [_all, name, digits] -> {name, String.to_integer(digits)}
      nil -> {message, nil}
    end
  end
end
