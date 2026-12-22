defmodule Telixir.Session do
  @moduledoc ~S"""
  A logged-in session as a string, sealed with a key: to run an account somewhere without
  its storage (a CI job, another node), or to move it to other storage.

      key = Base.decode64!(System.fetch_env!("TG_SESSION_KEY"))
      {:ok, session} = Telixir.Session.export(:agent_42, key: key)

      # In CI, with the string and the key as secrets:
      {Telixir,
       name: :ci_agent,
       api_id: api_id,
       api_hash: api_hash,
       storage: {Telixir.Storage.String, session: System.fetch_env!("TG_SESSION"), key: key}}

  The string holds the account's auth keys: anyone with it and the key is logged in as the
  account. Keep both as secrets (never in the repository or a log), and log the session out
  (`Telixir.log_out/2`) to end it. It's AES-256-GCM encrypted and authenticated, like
  `Telixir.Storage.File`: a changed character or a wrong key is
  `{:error, %Telixir.Error{type: :decrypt_failed}}`.

  It holds the session only, not the peer cache: chats are found again by username, phone,
  or from updates.

  ## Coming from Telethon or Pyrogram

  `from_string/2` reads their session strings, so an account logged in with them keeps
  working without logging in again:

      {:ok, data} = Telixir.Session.from_string(pyrogram_string, from: :pyrogram)
      {:ok, session} = Telixir.Session.seal(data, key: key)
      # then {Telixir.Storage.String, session: session, key: key}, as above

  A Telethon `StringSession` doesn't hold the account's user id: give it as `:user_id` (in
  Telethon, `(await client.get_me()).id`). Use the same `api_id` as before. Stop the other
  library first: two clients on one auth key at once make Telegram drop updates.
  """

  alias Telixir.Client.Client
  alias Telixir.Client.Sealed
  alias Telixir.Client.SessionImport
  alias Telixir.Storage.Data

  @aad "tg-session-v1"

  @doc """
  The session of logged-in `client`, sealed with `:key` (32 bytes, required). Returns
  `{:error, %Telixir.Error{type: :unauthorized}}` before login.
  """
  @spec export(Telixir.client(), keyword()) :: {:ok, String.t()} | {:error, Telixir.Error.t()}
  def export(client, opts) do
    key = key!(opts, :export)

    with {:ok, data} <- Client.session_data(client), do: {:ok, encode(data, key)}
  end

  @doc "Like `export/2`, but returns the string or raises `Telixir.Error`."
  @spec export!(Telixir.client(), keyword()) :: String.t()
  def export!(client, opts) do
    case export(client, opts) do
      {:ok, session} -> session
      {:error, error} -> raise error
    end
  end

  @doc """
  The `Telixir.Storage.Data` in a string from `export/2`, opened with the same `:key`.
  `Telixir.Storage.String` does this when the client starts. A changed string or another key is
  `:decrypt_failed`; a string that opens but holds data this version can't read,
  `:invalid_data`.
  """
  @spec parse(String.t(), keyword()) ::
          {:ok, Data.t()} | {:error, Telixir.Error.t()}
  def parse(session, opts) when is_binary(session) do
    key = key!(opts, :parse)

    with {:ok, sealed} <- decode64(session),
         {:ok, %Data{} = data} <- Sealed.open(sealed, key, @aad) do
      {:ok, data}
    else
      {:ok, _other} -> {:error, error(:invalid_data)}
      {:error, reason} -> {:error, error(reason)}
    end
  end

  @doc "Like `parse/2`, but returns the data or raises `Telixir.Error`."
  @spec parse!(String.t(), keyword()) :: Data.t()
  def parse!(session, opts) do
    case parse(session, opts) do
      {:ok, data} -> data
      {:error, error} -> raise error
    end
  end

  defp error(:decrypt_failed),
    do:
      Telixir.Error.new(:decrypt_failed, "the session doesn't open with this key, or was changed")

  defp error(:invalid_data),
    do: Telixir.Error.new(:invalid_data, "the session holds data this version can't read")

  @doc """
  The `Telixir.Storage.Data` in another library's session string. Options:

    * `:from` - `:telethon` (a `StringSession`) or `:pyrogram` (`export_session_string()`,
      including its two older formats); required
    * `:user_id` - the account's user id, required for `:telethon`, whose string lacks it
    * `:test` - `true` for a session on Telegram's test DCs (Telethon's string doesn't say;
      Pyrogram's does)
    * `:trust_address` - `true` to connect where a Telethon string says (default `false`:
      a known DC is reached at Telegram's own address, so a string from someone else can't
      point the client at their server). For a proxy or a local test server.

  Returns `{:error, %Telixir.Error{type: :invalid_session}}` for a string that isn't one, and
  `type: :unknown_dc` for a Pyrogram session on a DC this library has no address for.
  """
  @spec from_string(String.t(), keyword()) :: {:ok, Data.t()} | {:error, Telixir.Error.t()}
  def from_string(string, opts) when is_binary(string) do
    opts = Keyword.validate!(opts, [:from, :user_id, test: false, trust_address: false])

    case {opts[:from], opts[:user_id]} do
      {:telethon, id} when is_integer(id) and id > 0 ->
        import_error(SessionImport.read(string, :telethon, opts))

      {:telethon, _none} ->
        raise ArgumentError, "a Telethon session needs :user_id, the account's id"

      {:pyrogram, _id} ->
        import_error(SessionImport.read(string, :pyrogram, opts))

      {other, _id} ->
        raise ArgumentError, ":from must be :telethon or :pyrogram, got: #{inspect(other)}"
    end
  end

  @doc """
  `data` (from `from_string/2`, or a storage) as a string for `Telixir.Storage.String`, sealed
  with `:key` (32 bytes, required), like `export/2`.
  """
  @spec seal(Data.t(), keyword()) :: {:ok, String.t()}
  def seal(%Data{} = data, opts) do
    key = key!(opts, :seal)
    {:ok, encode(data, key)}
  end

  @doc "Like `from_string/2`, but returns the data or raises `Telixir.Error`."
  @spec from_string!(String.t(), keyword()) :: Data.t()
  def from_string!(string, opts) do
    case from_string(string, opts) do
      {:ok, data} -> data
      {:error, error} -> raise error
    end
  end

  @doc "Like `seal/2`, but returns the string."
  @spec seal!(Data.t(), keyword()) :: String.t()
  def seal!(%Data{} = data, opts) do
    {:ok, session} = seal(data, opts)
    session
  end

  defp import_error({:ok, data}), do: {:ok, data}

  defp import_error({:error, :invalid_session}),
    do: {:error, Telixir.Error.new(:invalid_session, "not a session string of that library")}

  defp import_error({:error, :unknown_dc}),
    do:
      {:error,
       Telixir.Error.new(:unknown_dc, "the session's DC has no address this library knows")}

  defp encode(data, key) do
    sealed = Sealed.seal(data, key, @aad)
    binary = :erlang.iolist_to_binary(sealed)
    Base.url_encode64(binary, padding: false)
  end

  defp decode64(session) do
    trimmed = String.trim(session)

    case Base.url_decode64(trimmed, padding: false) do
      {:ok, sealed} -> {:ok, sealed}
      :error -> {:error, :decrypt_failed}
    end
  end

  # The message never shows the key.
  defp key!(opts, function) do
    case Keyword.fetch(opts, :key) do
      {:ok, <<_bytes::256>> = key} -> key
      _missing -> raise ArgumentError, "Telixir.Session.#{function}/2 needs :key, 32 bytes"
    end
  end
end
