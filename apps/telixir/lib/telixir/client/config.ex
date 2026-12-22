defmodule Telixir.Client.Config do
  @moduledoc """
  A client's options, checked once, before the client process starts. `inspect/1` hides the
  API hash, the bot token and the storage options (which may hold a key), so start calls in
  supervisor reports and crash reports never show them.

  The options are documented in `Telixir`'s moduledoc ("Options").
  """

  alias Telixir.MTProto.Transport
  alias Telixir.TL.Api

  @derive {Inspect, except: [:api_hash, :bot_token, :storage, :proxy]}
  @enforce_keys [:name, :api_id, :api_hash]
  defstruct [
    :name,
    :api_id,
    :api_hash,
    :owner,
    :rsa_keys,
    :dc,
    :storage,
    :proxy,
    :bot_token,
    test: false,
    obfuscated: false,
    device_model: "Elixir",
    system_version: "OTP",
    app_version: "0.1.0",
    lang_code: "en",
    system_lang_code: "en-US",
    max_pending: 1024,
    flood_sleep_threshold: 60,
    server_error_backoff: 1_000,
    keepalive: 60_000
  ]

  @type t :: %__MODULE__{
          name: term(),
          api_id: pos_integer(),
          api_hash: String.t(),
          owner: pid() | nil,
          rsa_keys: [Telixir.MTProto.Crypto.RSA.t()] | nil,
          dc: {pos_integer(), :inet.ip_address(), :inet.port_number()} | nil,
          storage: {module(), keyword()},
          proxy: Transport.proxy() | nil,
          bot_token: String.t() | nil,
          test: boolean(),
          obfuscated: boolean(),
          device_model: String.t(),
          system_version: String.t(),
          app_version: String.t(),
          lang_code: String.t(),
          system_lang_code: String.t(),
          max_pending: pos_integer(),
          flood_sleep_threshold: non_neg_integer(),
          server_error_backoff: non_neg_integer(),
          keepalive: 1_000..70_000
        }

  @strings [:device_model, :system_version, :app_version, :lang_code, :system_lang_code]
  @known [:name, :api_id, :api_hash, :storage, :owner, :rsa_keys, :dc, :test, :proxy] ++
           [:obfuscated, :bot_token] ++
           [:max_pending, :flood_sleep_threshold, :server_error_backoff, :keepalive | @strings]
  @sorted Enum.sort(@known)
  @known_list Enum.map_join(@sorted, ", ", &inspect/1)

  @doc """
  Builds the config from start options. Raises `ArgumentError` for a missing, unknown or bad
  option. The message never shows a value, since `:api_hash` and `:storage` hold secrets.
  """
  @spec new!(keyword()) :: t()
  def new!(opts) when is_list(opts) do
    Enum.each(opts, fn {key, value} -> check!(key, value) end)

    Enum.each([:name, :api_id, :api_hash], fn key ->
      unless Keyword.has_key?(opts, key) do
        raise ArgumentError,
              "missing option #{inspect(key)} (required: :name, :api_id, :api_hash)"
      end
    end)

    # The storage default is set here, not in defstruct: a module in a struct default is a
    # compile-time dependency.
    opts = Keyword.update(opts, :proxy, nil, &proxy!/1)
    transport = Keyword.take(opts, [:proxy, :obfuscated])
    :ok = Transport.validate!(transport)
    struct!(__MODULE__, Keyword.put_new(opts, :storage, {Telixir.Storage.Memory, []}))
  end

  # The forms a user writes (a host as a string, a secret in hex as in a proxy link) to
  # Telixir.MTProto.Transport's. Errors never show the value: a secret or password may be in it.
  defp proxy!(nil), do: nil
  defp proxy!({:socks5, host, port}), do: proxy!({:socks5, host, port, []})
  defp proxy!({:socks5, host, port, opts}), do: {:socks5, host(host), port, opts}
  defp proxy!({:mtproxy, host, port, secret}), do: {:mtproxy, host(host), port, secret!(secret)}

  defp proxy!(_other),
    do:
      raise(
        ArgumentError,
        "invalid :proxy: expected {:socks5, host, port} or {:mtproxy, host, port, secret}"
      )

  defp host(host) when is_binary(host), do: String.to_charlist(host)
  defp host(host), do: host

  # A link's secret, in hex (32 digits, 34 with "dd" first, or "ee", 32 digits and the domain)
  # or, as fake-TLS links often have it, in base64 (URL-safe or not). Raw bytes pass as they
  # are: shorter than 22, or starting with 0xdd or 0xee, which neither alphabet has.
  # Telixir.MTProto.Transport.validate!/1 checks what comes out.
  defp secret!(<<prefix, _rest::binary>> = raw) when prefix in [0xDD, 0xEE], do: raw

  defp secret!(secret) when is_binary(secret) and byte_size(secret) >= 22 do
    with :error <- Base.decode16(secret, case: :mixed),
         :error <- Base.url_decode64(secret, padding: false),
         :error <- Base.decode64(secret, padding: false) do
      raise ArgumentError, "invalid :proxy: the MTProxy secret isn't hex or base64"
    else
      {:ok, bytes} -> bytes
    end
  end

  defp secret!(secret), do: secret

  defp check!(key, value) when key in @known do
    unless valid?(key, value) do
      raise ArgumentError, "invalid #{inspect(key)}: expected #{expected(key)}"
    end
  end

  defp check!(key, _value) do
    raise ArgumentError,
          "unknown option #{inspect(key)}#{suggestion(key)}; known: #{@known_list}"
  end

  defp valid?(:name, _any), do: true
  defp valid?(:api_id, value), do: is_integer(value) and value > 0
  defp valid?(:api_hash, value), do: is_binary(value) and value != ""
  defp valid?(:storage, {module, opts}), do: is_atom(module) and is_list(opts)
  defp valid?(:test, value), do: is_boolean(value)
  defp valid?(:obfuscated, value), do: is_boolean(value)
  defp valid?(:bot_token, value), do: is_nil(value) or bot_token?(value)
  # Checked in detail by proxy!/1 and Telixir.MTProto.Transport.validate!/1.
  defp valid?(:proxy, _value), do: true
  defp valid?(:owner, value), do: is_nil(value) or is_pid(value)
  defp valid?(:rsa_keys, value), do: is_nil(value) or is_list(value)
  defp valid?(:dc, {id, ip, port}), do: is_integer(id) and is_tuple(ip) and is_integer(port)
  defp valid?(:dc, value), do: is_nil(value)
  defp valid?(:max_pending, value), do: is_integer(value) and value > 0
  defp valid?(:flood_sleep_threshold, value), do: is_integer(value) and value >= 0
  defp valid?(:server_error_backoff, value), do: is_integer(value) and value >= 0
  defp valid?(:keepalive, value), do: is_integer(value) and value in 1_000..70_000
  defp valid?(key, value) when key in @strings, do: is_binary(value)
  defp valid?(_key, _value), do: false

  defp expected(:api_id), do: "a positive integer (from my.telegram.org)"
  defp expected(:api_hash), do: "a non-empty string (from my.telegram.org)"

  defp expected(:storage),
    do: "{module, keyword}, such as {Telixir.Storage.File, path: ..., key: ...}"

  defp expected(:test), do: "a boolean"
  defp expected(:obfuscated), do: "a boolean"
  defp expected(:bot_token), do: ~s("<bot id>:<secret>", as @BotFather gives it)
  defp expected(:owner), do: "a pid or nil"
  defp expected(:rsa_keys), do: "a list of keys or nil"
  defp expected(:dc), do: "{dc_id, ip_tuple, port} or nil"
  defp expected(:max_pending), do: "a positive integer"
  defp expected(:flood_sleep_threshold), do: "a non-negative integer (seconds)"
  defp expected(:server_error_backoff), do: "a non-negative integer (ms)"
  defp expected(:keepalive), do: "an integer from 1000 to 70000 (ms)"
  defp expected(_string), do: "a string"

  defp suggestion(key) do
    name = to_string(key)
    best = Enum.max_by(@known, &String.jaro_distance(name, to_string(&1)))
    score = String.jaro_distance(name, to_string(best))
    if score > 0.8, do: " (did you mean #{inspect(best)}?)", else: ""
  end

  @doc ~S"""
  Whether `token` has the shape of a bot token, `"<bot id>:<secret>"`.

      iex> Telixir.Client.Config.bot_token?("123456:AAE-secret")
      true
      iex> Telixir.Client.Config.bot_token?("abc:secret")
      false
  """
  @spec bot_token?(term()) :: boolean()
  def bot_token?(token) when is_binary(token) do
    case String.split(token, ":", parts: 2) do
      [id, secret] -> id != "" and secret != "" and String.match?(id, ~r/^[0-9]+$/)
      _other -> false
    end
  end

  def bot_token?(_token), do: false

  @doc """
  The bot's user id, which a bot token starts with.

      iex> Telixir.Client.Config.bot_id("123456:AAE-secret")
      123456
  """
  @spec bot_id(String.t()) :: pos_integer()
  def bot_id(token) do
    [id, _secret] = String.split(token, ":", parts: 2)
    String.to_integer(id)
  end

  @doc """
  Wraps a request in `invokeWithLayer(initConnection(...))`, which every new connection must
  send first.
  """
  @spec wrap(t(), Api.object()) :: Api.object()
  def wrap(%__MODULE__{} = config, query) do
    %{
      _: :invokeWithLayer,
      layer: Api.layer(),
      query: %{
        _: :initConnection,
        api_id: config.api_id,
        device_model: config.device_model,
        system_version: config.system_version,
        app_version: config.app_version,
        system_lang_code: config.system_lang_code,
        lang_pack: "",
        lang_code: config.lang_code,
        query: query
      }
    }
  end
end
