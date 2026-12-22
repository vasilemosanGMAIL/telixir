defmodule Telixir.Auth do
  # The login facade: each way in (QR code, login code, 2FA, bot token) names the types of
  # its steps (CodeSent, the QR loop, SRP) and the checks around them: that's what the count
  # measures, and splitting it would split the public module.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc ~S"""
  Logging in: by QR code, by a login code with callbacks or step by step, or as a bot with
  its token.

  **Prefer `qr_login/2` for user accounts.** Telegram often doesn't deliver login codes to
  third-party apps: `send_code/3` succeeds with type `:app`, but no code appears in the
  account's apps. Users of every major client library have reported this since January 2026,
  and setting `:system_lang_code` or retrying doesn't reliably help. Retrying too often can
  also get the number rate-limited. QR login needs no code: the user scans it in a Telegram
  app where they're already logged in.

  Login code with callbacks, for scripts and tests (`Telixir.login/2` is the same function):

      {:ok, user} =
        Telixir.Auth.login(:agent_42,
          phone: "+15555550100",
          code: fn _sent -> IO.gets("Code: ") |> String.trim() end,
          password: fn hint -> IO.gets("Password (#{hint}): ") |> String.trim() end,
          first_name: "Ana"
        )

  Step by step, for UIs such as a LiveView form, where each answer arrives in a later event:

      {:ok, sent} = Telixir.Auth.send_code(:agent_42, phone)
      # ... the user types the code ...
      case Telixir.Auth.sign_in(:agent_42, sent, code) do
        {:ok, user} -> logged_in(user)
        {:password_required, %{hint: hint}} -> ask_password(hint)  # then check_password/3
        {:sign_up_required, sent} -> ask_name(sent)                # then sign_up/4
        {:error, %Telixir.Error{type: :phone_code_invalid}} -> ask_again()
      end

  A bot logs in with the token [@BotFather](https://t.me/BotFather) gave it:

      {:ok, %Telixir.User{bot?: true}} = Telixir.login(:shop_bot, bot_token: System.fetch_env!("BOT_TOKEN"))

  Phone numbers, bot tokens and passwords are secrets: `Telixir.Auth.CodeSent` hides the phone from `inspect/1`,
  and passwords are only used to compute the SRP proof (`Telixir.MTProto.Crypto.SRP`); they're never
  sent or stored.
  """

  alias Telixir.Auth.CodeSent
  alias Telixir.Auth.QrCode
  alias Telixir.Client.Client
  alias Telixir.Client.LoginCheck
  alias Telixir.Client.QrLogin
  alias Telixir.Client.Requests
  alias Telixir.MTProto.Crypto.SRP

  @default_timeout 30_000

  @typedoc """
  How `login/2`, `qr_login/2` and `start_qr_login/2` end: logged in, waiting for the 2FA
  password (`check_password/3` finishes), or an error.
  """
  @type login_result ::
          {:ok, Telixir.User.t()}
          | {:password_required, %{hint: String.t()}}
          | {:error, Telixir.Error.t()}

  @typedoc "What `start_qr_login/2` sends, as `{:telixir_login, login, event}`."
  @type login_event :: {:qr, QrCode.t()} | login_result()

  @typedoc "The result of a sign-in step."
  @type sign_in_result ::
          {:ok, Telixir.User.t()}
          | {:password_required, %{hint: String.t()}}
          | {:sign_up_required, CodeSent.t()}
          | {:error, Telixir.Error.t()}

  @doc """
  Logs in with callbacks, signing up when the number is new.

  Options:

    * `:phone` - the number, international format (required, unless `:bot_token`)
    * `:code` - `fn sent -> code end` or `fn -> code end` (required with `:phone`)
    * `:bot_token` - log in as a bot instead, with the token from @BotFather. Give either
      `:phone` or `:bot_token`
    * `:password` - `fn hint -> password end`, or the password; needed if 2FA is on.
      Without it, a 2FA account returns `{:password_required, %{hint: hint}}` (as
      `sign_in/4` does), and `check_password/3` finishes the login
    * `:first_name`, `:last_name` - to sign up a number that has no account. Without
      `:first_name`, such a number returns `{:error, %Telixir.Error{type: :sign_up_required}}`
      (no account is created)

  When the client is already logged in, returns the current user (or bot) without sending a
  code or the token, if it's the account asked for: a session of another account (a user for
  `:bot_token`, another bot, a bot or another number for `:phone`) returns
  `{:error, %Telixir.Error{type: :account_mismatch}}`; log out or use other storage. A wrong token
  returns `{:error, %Telixir.Error{type: :access_token_invalid}}`.

  A bot can also log in by itself: start its client with `bot_token: token` (see
  `Telixir`'s options), and it retries until the network lets it.
  When the account lives on another DC, the client moves there.
  """
  @spec login(Telixir.client(), keyword()) :: login_result()
  def login(client, opts) do
    :ok = known!(opts, [:phone, :code, :bot_token, :password, :first_name, :last_name], :login)
    how = LoginCheck.method!(opts)

    cond do
      Requests.authorized?(client) -> LoginCheck.current(client, how, opts)
      how == :bot_token -> bot_login(client, Keyword.fetch!(opts, :bot_token))
      true -> login_with_code(client, opts)
    end
  end

  # Like Keyword.validate!/2, but the message names only the unknown keys: the values are
  # secrets (a token, a password).
  defp known!(opts, allowed, function) do
    case Keyword.keys(opts) -- allowed do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "Telixir.Auth.#{function}/2: unknown options #{inspect(unknown)}; " <>
                "it takes #{inspect(allowed)}"
    end
  end

  defp bot_login(client, token) do
    with %{api_id: api_id, api_hash: api_hash} <- Client.config(client) do
      request = %{
        _: :"auth.importBotAuthorization",
        flags: 0,
        api_id: api_id,
        api_hash: api_hash,
        bot_auth_token: token
      }

      authorized(client, Requests.invoke(client, request))
    end
  end

  @doc ~S"""
  Logs in by QR code, with no login code: the user scans it in a Telegram app where they're
  already logged in (Settings → Devices → Link Desktop Device).

      {:ok, user} =
        Telixir.Auth.qr_login(:agent_42,
          qr: fn %Telixir.Auth.QrCode{url: url} -> MyApp.show_qr(url) end,
          password: fn hint -> IO.gets("Password (#{hint}): ") |> String.trim() end
        )

  Options:

    * `:qr` - `fn %Telixir.Auth.QrCode{} -> any end` (required): show `url` as a QR code. Codes
      expire after about 30 seconds; it's called again with each new one
    * `:password` - `fn hint -> password end`, or the password; needed if 2FA is on.
      Without it, a 2FA account returns `{:password_required, %{hint: hint}}`, and
      `check_password/3` finishes the login
    * `:timeout` - how long to wait for the scan, in ms (default `120_000`); then
      `{:error, %Telixir.Error{type: :qr_expired}}`

  It waits in the calling process; from a LiveView, use `start_qr_login/2`. When the account
  lives on another DC, the client moves there. When the client is already logged in,
  returns the current user without a QR code.
  """
  @spec qr_login(Telixir.client(), keyword()) :: login_result()
  def qr_login(client, opts) do
    :ok = known!(opts, [:qr, :password, :timeout], :qr_login)

    unless is_function(opts[:qr], 1),
      do: raise(ArgumentError, "Telixir.Auth.qr_login/2 needs :qr, a function of one argument")

    if Requests.authorized?(client),
      do: Requests.me(client),
      else: qr_scan(client, opts)
  end

  @doc ~S"""
  Starts `qr_login/2` in a process linked to the caller, and returns at once: for a
  LiveView, which must not block. Each QR code, and then how it ended, come to `:notify`
  (default the caller) as `{:telixir_login, login, event}`:

    * `{:qr, %Telixir.Auth.QrCode{}}` - show `url` as a QR code; a new one comes when it expires
    * `{:ok, %Telixir.User{}}` - logged in
    * `{:password_required, %{hint: hint}}` - ask for the 2FA password, then
      `check_password/3` finishes
    * `{:error, %Telixir.Error{}}` - such as `:qr_expired` after `:timeout`

  Options: `:notify` (a pid), `:timeout` (as in `qr_login/2`).

      def mount(_params, _session, socket) do
        if connected?(socket), do: {:ok, _login} = Telixir.Auth.start_qr_login(:agent_42)
        {:ok, assign(socket, qr: nil)}
      end

      def handle_info({:telixir_login, _login, {:qr, code}}, socket),
        do: {:noreply, assign(socket, qr: code.url)}

      def handle_info({:telixir_login, _login, {:ok, user}}, socket),
        do: {:noreply, push_navigate(socket, to: ~p"/agents/#{user.id}")}

      def handle_info({:telixir_login, _login, {:password_required, %{hint: hint}}}, socket),
        do: {:noreply, assign(socket, qr: nil, hint: hint)}

  When the caller exits, the login stops with it; `cancel_qr_login/1` stops it before.
  """
  @spec start_qr_login(Telixir.client(), keyword()) :: {:ok, pid()}
  def start_qr_login(client, opts \\ []) do
    :ok = known!(opts, [:notify, :timeout], :start_qr_login)
    notify = Keyword.get(opts, :notify, self())
    timeout = Keyword.take(opts, [:timeout])

    Task.start_link(fn ->
      login = self()
      show = fn code -> send(notify, {:telixir_login, login, {:qr, code}}) end
      send(notify, {:telixir_login, login, qr_login(client, [qr: show] ++ timeout)})
    end)
  end

  @doc "Stops a login `start_qr_login/2` started; nothing more comes from it."
  @spec cancel_qr_login(pid()) :: :ok
  def cancel_qr_login(login) when is_pid(login) do
    Process.unlink(login)
    Process.exit(login, :shutdown)
    :ok
  end

  @doc """
  Sends a login code to `phone` (by app, SMS, ...).

  Returns `{:error, %Telixir.Error{type: :payment_required}}` when Telegram asks for a paid sign-up
  before it sends a code to this number. Options: `:timeout` (ms, default 30 s).
  """
  @spec send_code(Telixir.client(), String.t(), keyword()) ::
          {:ok, CodeSent.t()} | {:error, Telixir.Error.t()}
  def send_code(client, phone, opts \\ []) do
    deadline = deadline(opts)

    # Client.config/1 returns an error for a client that isn't running.
    with %{api_id: api_id, api_hash: api_hash} <- Client.config(client) do
      request = %{
        _: :"auth.sendCode",
        phone_number: phone,
        api_id: api_id,
        api_hash: api_hash,
        settings: %{_: :codeSettings}
      }

      result = invoke(client, request, deadline)
      code_sent(result, phone)
    end
  end

  @doc "Signs in with the code the user received. Options: `:timeout` (ms, default 30 s)."
  @spec sign_in(Telixir.client(), CodeSent.t(), String.t(), keyword()) :: sign_in_result()
  def sign_in(client, %CodeSent{} = sent, code, opts \\ []) do
    deadline = deadline(opts)

    request = %{
      _: :"auth.signIn",
      phone_number: sent.phone,
      phone_code_hash: sent.phone_code_hash,
      phone_code: code
    }

    case invoke(client, request, deadline) do
      {:ok, %{_: :"auth.authorizationSignUpRequired"}} ->
        {:sign_up_required, sent}

      {:error, %Telixir.Error{type: :session_password_needed}} ->
        password_required(client, deadline)

      other ->
        authorized(client, other)
    end
  end

  @doc """
  Signs up a number that has no account yet (after `{:sign_up_required, sent}`). Options:
  `:last_name` (default none), `:timeout` (ms, default 30 s).
  """
  @spec sign_up(Telixir.client(), CodeSent.t(), String.t(), keyword()) ::
          {:ok, Telixir.User.t()} | {:error, Telixir.Error.t()}
  def sign_up(client, %CodeSent{} = sent, first_name, opts \\ []) do
    opts = Keyword.validate!(opts, last_name: "", timeout: @default_timeout)

    request = %{
      _: :"auth.signUp",
      phone_number: sent.phone,
      phone_code_hash: sent.phone_code_hash,
      first_name: first_name,
      last_name: opts[:last_name]
    }

    authorized(client, invoke(client, request, deadline(timeout: opts[:timeout])))
  end

  @doc """
  Finishes logging in with the 2FA password (after `{:password_required, _}`). Options:
  `:timeout` (ms for the whole call, default 30 s).
  """
  @spec check_password(Telixir.client(), String.t(), keyword()) ::
          {:ok, Telixir.User.t()} | {:error, Telixir.Error.t()}
  def check_password(client, password, opts \\ []) do
    deadline = deadline(opts)

    with {:ok, check} <- password_check(client, password!(password), deadline) do
      request = %{_: :"auth.checkPassword", password: check}
      authorized(client, invoke(client, request, deadline))
    end
  end

  @doc """
  Turns 2FA on, or changes the password. Pass `current:` when a password is already set.

  Options: `:current`, `:hint`, `:timeout` (ms for the whole call, default 30 s).
  """
  @spec set_password(Telixir.client(), String.t(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def set_password(client, password, opts \\ []) do
    opts = Keyword.validate!(opts, current: nil, hint: "", timeout: @default_timeout)
    new = password!(password)
    current = optional_password!(opts[:current])
    deadline = deadline(timeout: opts[:timeout])

    with {:ok, state} <- invoke(client, %{_: :"account.getPassword"}, deadline),
         {:ok, check} <- current_check(state, current),
         {:ok, settings} <- new_settings(state, new, opts[:hint]) do
      update_password(client, check, settings, deadline)
    end
  end

  defp new_settings(state, password, hint) do
    with {:ok, algo} <- known_algo(state.new_algo),
         salt1 = algo.salt1 <> :crypto.strong_rand_bytes(32),
         {:ok, verifier} <- new_verifier(password, salt1, algo) do
      settings = %{
        _: :"account.passwordInputSettings",
        new_algo: %{algo | salt1: salt1},
        new_password_hash: verifier,
        hint: hint
      }

      {:ok, settings}
    end
  end

  defp new_verifier(password, salt1, algo) do
    case SRP.verifier(password, salt1, algo.salt2, algo.g, algo.p) do
      {:ok, verifier} -> {:ok, verifier}
      {:error, check} -> {:error, Telixir.Error.new(:protocol, "unsafe 2FA parameters: #{check}")}
    end
  end

  @doc "Turns 2FA off. Options: `:timeout` (ms for the whole call, default 30 s)."
  @spec remove_password(Telixir.client(), String.t(), keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def remove_password(client, current, opts \\ []) do
    deadline = deadline(opts)

    with {:ok, check} <- password_check(client, password!(current), deadline) do
      settings = %{
        _: :"account.passwordInputSettings",
        new_algo: %{_: :passwordKdfAlgoUnknown},
        new_password_hash: "",
        hint: ""
      }

      update_password(client, check, settings, deadline)
    end
  end

  defp login_with_code(client, opts) do
    phone = Keyword.fetch!(opts, :phone)

    with {:ok, sent} <- send_code(client, phone) do
      code = ask(Keyword.fetch!(opts, :code), sent)

      client
      |> sign_in(sent, code)
      |> continue(client, sent, opts)
    end
  end

  defp qr_scan(client, opts) do
    result = QrLogin.run(client, opts)
    qr_password(result, client, opts)
  end

  defp qr_password({:password_required, %{hint: hint}}, client, opts),
    do: with_password(client, Keyword.get(opts, :password), hint)

  defp qr_password(result, _client, _opts), do: result

  defp code_sent({:ok, %{_: :"auth.sentCode"} = sent}, phone),
    do: {:ok, CodeSent.from_tl(phone, sent)}

  defp code_sent({:ok, %{_: :"auth.sentCodePaymentRequired"}}, _phone),
    do: {:error, Telixir.Error.new(:payment_required, "Telegram asks for a paid sign-up first")}

  # auth.sentCodeSuccess only answers requests carrying future auth tokens, which we never send.
  defp code_sent({:ok, %{_: other}}, _phone),
    do: {:error, Telixir.Error.new(:protocol, "unexpected answer #{other}")}

  defp code_sent({:error, error}, _phone), do: {:error, error}

  defp continue({:password_required, %{hint: hint}}, client, _sent, opts),
    do: with_password(client, Keyword.get(opts, :password), hint)

  defp continue({:sign_up_required, sent}, client, _sent, opts) do
    case Keyword.get(opts, :first_name) do
      nil ->
        {:error,
         Telixir.Error.new(:sign_up_required, "the number has no account: pass :first_name")}

      first_name ->
        sign_up(client, sent, first_name, last_name: Keyword.get(opts, :last_name, ""))
    end
  end

  defp continue(result, _client, _sent, _opts), do: result

  defp ask(callback, argument) when is_function(callback, 1), do: callback.(argument)
  defp ask(callback, _argument) when is_function(callback, 0), do: callback.()
  defp ask(value, _argument) when is_binary(value), do: value

  # Not the value: it may be a secret (a code, a password).
  defp ask(other, _argument) do
    raise ArgumentError,
          "expected a string or a function returning one, got #{type_name(other)}"
  end

  # The code was accepted; the server now waits for the password (check_password/3).
  defp with_password(_client, nil, hint), do: {:password_required, %{hint: hint}}

  defp with_password(client, password, hint), do: check_password(client, ask(password, hint))

  # A password is used only as a string. Another type raises without showing it (a
  # FunctionClauseError would print it, and it's a secret).
  defp password!(password) when is_binary(password), do: password

  defp password!(other) do
    raise ArgumentError,
          "a 2FA password is a string, got #{type_name(other)} (its value isn't shown)"
  end

  defp optional_password!(nil), do: nil
  defp optional_password!(password), do: password!(password)

  defp type_name(value) when is_list(value), do: "a list"
  defp type_name(value) when is_atom(value), do: "an atom"
  defp type_name(value) when is_integer(value), do: "an integer"
  defp type_name(value) when is_struct(value), do: "a #{inspect(value.__struct__)}"
  defp type_name(_value), do: "another type"

  defp password_required(client, deadline) do
    case invoke(client, %{_: :"account.getPassword"}, deadline) do
      {:ok, state} -> {:password_required, %{hint: state.hint || ""}}
      {:error, error} -> {:error, error}
    end
  end

  defp password_check(client, password, deadline) do
    with {:ok, state} <- invoke(client, %{_: :"account.getPassword"}, deadline) do
      current_check(state, password)
    end
  end

  defp current_check(%{has_password: false}, _password),
    do: {:ok, %{_: :inputCheckPasswordEmpty}}

  defp current_check(%{has_password: true}, nil),
    do: {:error, Telixir.Error.new(:password_required, "the account has a 2FA password: pass it")}

  defp current_check(%{has_password: true} = state, password) do
    with {:ok, algo} <- known_algo(state.current_algo) do
      proof_check(state, algo, password)
    end
  end

  # The one algorithm Telegram uses; an account set up with another (a future one) can't be
  # checked by this version.
  defp known_algo(%{_: :passwordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow} = a),
    do: {:ok, a}

  defp known_algo(%{_: name}),
    do: {:error, Telixir.Error.new(:protocol, "unsupported 2FA password algorithm #{name}")}

  defp proof_check(state, algo, password) do
    params = %{
      salt1: algo.salt1,
      salt2: algo.salt2,
      g: algo.g,
      p: algo.p,
      srp_b: state.srp_B,
      srp_id: state.srp_id
    }

    case SRP.proof(params, password) do
      {:ok, proof} ->
        {:ok, %{_: :inputCheckPasswordSRP, srp_id: proof.srp_id, A: proof.a, M1: proof.m1}}

      {:error, check} ->
        {:error, Telixir.Error.new(:protocol, "unsafe 2FA parameters: #{check}")}
    end
  end

  defp update_password(client, check, settings, deadline) do
    request = %{_: :"account.updatePasswordSettings", password: check, new_settings: settings}

    case invoke(client, request, deadline) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, Telixir.Error.new(:protocol, "the password wasn't changed")}
      {:error, error} -> {:error, error}
    end
  end

  # A step's :timeout covers all its requests: each gets what is left of it.
  defp deadline(opts) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)
    Requests.deadline(opts[:timeout])
  end

  defp invoke(client, request, deadline),
    do: Requests.invoke(client, request, timeout: Requests.left(deadline))

  defp authorized(client, {:ok, %{_: :"auth.authorization", user: user}}) do
    tg_user = Telixir.User.from_tl(user)

    with :ok <- Client.authorized(client, tg_user) do
      {:ok, tg_user}
    end
  end

  defp authorized(_client, {:ok, other}),
    do: {:error, Telixir.Error.new(:protocol, "unexpected answer #{inspect(other._)}")}

  defp authorized(_client, {:error, error}), do: {:error, error}
end

defmodule Telixir.Auth.CodeSent do
  @moduledoc """
  A login code is on its way: pass this to `Telixir.Auth.sign_in/4`. `type` says how the code was
  sent (`:app`, `:sms`, `:call`, ...), and `length` how many digits it has (`nil` when the
  type has no code to type, such as `:set_up_email`). `inspect/1` hides the phone number.
  """

  @derive {Inspect, except: [:phone]}
  @enforce_keys [:phone, :phone_code_hash, :type]
  defstruct [:phone, :phone_code_hash, :type, :length, :timeout]

  @type t :: %__MODULE__{
          phone: String.t(),
          phone_code_hash: String.t(),
          type: atom(),
          length: pos_integer() | nil,
          timeout: pos_integer() | nil
        }

  @types %{
    "auth.sentCodeTypeApp": :app,
    "auth.sentCodeTypeSms": :sms,
    "auth.sentCodeTypeCall": :call,
    "auth.sentCodeTypeFlashCall": :flash_call,
    "auth.sentCodeTypeMissedCall": :missed_call,
    "auth.sentCodeTypeEmailCode": :email,
    "auth.sentCodeTypeFragmentSms": :fragment_sms,
    "auth.sentCodeTypeFirebaseSms": :firebase_sms,
    "auth.sentCodeTypeSetUpEmailRequired": :set_up_email
  }

  @doc "Builds it from the phone and a TL `auth.sentCode`."
  @spec from_tl(String.t(), map()) :: t()
  def from_tl(phone, %{_: :"auth.sentCode"} = sent) do
    %__MODULE__{
      phone: phone,
      phone_code_hash: sent.phone_code_hash,
      type: Map.get(@types, sent.type._, :other),
      length: Map.get(sent.type, :length),
      timeout: sent.timeout
    }
  end
end
