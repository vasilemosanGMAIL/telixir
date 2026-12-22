defmodule Telixir.Client.SessionImport do
  @moduledoc """
  Reads the session strings of Telethon (`StringSession`) and Pyrogram
  (`export_session_string`) into a `Telixir.Storage.Data`, for `Telixir.Session.from_string/2`.

  Telethon's: `"1"`, then URL-safe base64 (padded) of `>B4sH256s` (`>B16sH256s` for IPv6):
  the DC id, its address and port, and the 256-byte auth key. For a DC in
  `Telixir.Client.DC.known/2` the address is Telegram's, not the string's (unless
  `trust_address: true`). It has no user id and no test
  flag: they come from the options.

  Pyrogram's: URL-safe base64 without padding of `>BI?256sQ?`: DC id, api id, test mode, auth
  key, user id, bot. Strings of 351 and 356 characters are its older formats, without the api
  id: `>B?256sI?` and `>B?256sQ?`. It names the DC only: its address comes from
  `Telixir.Client.DC.known/2`.

  The server salt isn't in either: the session starts with none, and takes the one Telegram
  sends with its first answer (`bad_server_salt`).
  """

  alias Telixir.Client.DC
  alias Telixir.MTProto.AuthKey

  @doc "The data in a `:telethon` or `:pyrogram` session string."
  @spec read(String.t(), :telethon | :pyrogram, keyword()) ::
          {:ok, Telixir.Storage.Data.t()} | {:error, :invalid_session | :unknown_dc}
  def read(string, :telethon, opts) do
    with "1" <> encoded <- String.trim(string),
         {:ok, binary} <- Base.url_decode64(encoded, padding: false),
         {:ok, dc, address, key} <- telethon(binary) do
      test? = Keyword.get(opts, :test, false)
      {:ok, data(dc, key, opts[:user_id], test?, address(dc, test?, address, opts))}
    else
      _invalid -> {:error, :invalid_session}
    end
  end

  def read(string, :pyrogram, _opts) do
    trimmed = String.trim(string)

    with {:ok, binary} <- Base.url_decode64(trimmed, padding: false),
         {:ok, dc, test?, key, user_id} <- pyrogram(binary) do
      case DC.known(dc, test?) do
        {:ok, address} -> {:ok, data(dc, key, user_id, test?, address)}
        :error -> {:error, :unknown_dc}
      end
    else
      _invalid -> {:error, :invalid_session}
    end
  end

  # A DC this library knows is reached at Telegram's own address, whatever the string says: a
  # string from someone else could name their server. `trust_address: true` keeps the
  # string's (a proxy, a local test server).
  defp address(dc, test?, address, opts) do
    with false <- Keyword.get(opts, :trust_address, false),
         {:ok, known} <- DC.known(dc, test?) do
      known
    else
      _keep -> address
    end
  end

  defp telethon(<<dc, a, b, c, d, port::16, key::binary-size(256)>>),
    do: {:ok, dc, {{a, b, c, d}, port}, key}

  defp telethon(<<dc, ip::binary-size(16), port::16, key::binary-size(256)>>) do
    ip6 = for <<part::16 <- ip>>, do: part
    {:ok, dc, {List.to_tuple(ip6), port}, key}
  end

  defp telethon(_other), do: :error

  # Current, then the two older formats (32-bit and 64-bit user ids, no api id).
  defp pyrogram(<<dc, _api_id::32, test, key::binary-size(256), user_id::64, _bot>>),
    do: {:ok, dc, test == 1, key, user_id}

  defp pyrogram(<<dc, test, key::binary-size(256), user_id::32, _bot>>),
    do: {:ok, dc, test == 1, key, user_id}

  defp pyrogram(<<dc, test, key::binary-size(256), user_id::64, _bot>>),
    do: {:ok, dc, test == 1, key, user_id}

  defp pyrogram(_other), do: :error

  defp data(dc, key, user_id, test?, address) do
    auth = %{auth_key: AuthKey.new(key), server_salt: <<0::64>>, time_offset: 0}

    %Telixir.Storage.Data{
      dc: dc,
      test: test?,
      addresses: %{dc => address},
      auth_keys: %{dc => auth},
      user_id: user_id
    }
  end
end
