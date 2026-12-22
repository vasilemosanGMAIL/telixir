defmodule Telixir.E2ETest do
  # Logs in to Telegram's test DC 2 with a test number (99966 2 YYYY). The code is the DC
  # number repeated; Telegram has changed its length before (22222, 222222), so the test
  # repeats it as many times as the `auth.sentCode` says.
  # Excluded by default; run `mix test.e2e` with TG_API_ID and TG_API_HASH set to your app's
  # values from my.telegram.org.
  #
  # Known Telegram-side problem (reported by several clients since October 2026): the test DCs
  # send a 5-digit SMS code for 99966 numbers and then reject 22222 with PHONE_CODE_INVALID,
  # apparently because random test accounts are no longer created. Until that changes, check
  # the login flow with your own account on production: scripts/live_login.exs.
  #
  # The credentials never appear in failure output: they live in a closure (which prints as
  # #Function<...>), are added only when a client starts, and every failure message is built
  # from error types and server texts, never from options or arguments.
  use ExUnit.Case, async: true

  @moduletag :telegram_e2e
  @moduletag :tmp_dir
  @moduletag timeout: 300_000
  @attempts 5

  # Errors that only mean this test number can't be used (someone else's 2FA password, a ban,
  # a per-number limit): try another number. Anything else stops the test with its reason.
  @number_unusable [
    :password_hash_invalid,
    :phone_number_banned,
    :phone_number_flood,
    :phone_password_flood,
    :payment_required,
    :user_deactivated,
    :user_deactivated_ban
  ]

  setup do
    case {System.get_env("TG_API_ID"), System.get_env("TG_API_HASH")} do
      {id, hash} when is_binary(id) and is_binary(hash) ->
        api_id = api_id!(id)
        {:ok, credentials: fn -> [api_id: api_id, api_hash: hash] end}

      _missing ->
        flunk("set TG_API_ID and TG_API_HASH (from my.telegram.org) to run the E2E tests")
    end
  end

  test "logs in with 2FA and stays logged in after a restart", %{
    credentials: credentials,
    tmp_dir: dir
  } do
    storage =
      {Telixir.Storage.File,
       path: Path.join(dir, "e2e.session"), key: :crypto.strong_rand_bytes(32)}

    opts = [name: {:e2e, make_ref()}, test: true, storage: storage]
    password = "e2e-" <> random_hex(6)

    # Test numbers are shared by every developer; skip ones someone protected with a password.
    {phone, user} = fresh_login(opts, credentials)

    first = start(opts, credentials)
    assert Telixir.Auth.set_password(first, password, hint: "e2e") == :ok
    assert Telixir.log_out(first) == :ok
    stop(opts)

    # Log in again: now the password is needed.
    second = start(opts, credentials)
    refute Telixir.authorized?(second)

    assert {:ok, %Telixir.User{id: id}} =
             Telixir.login(second,
               phone: phone,
               code: &code/1,
               password: fn "e2e" -> password end
             )

    assert id == user.id
    stop(opts)

    # A new process with the same storage is still logged in, without a code.
    third = start(opts, credentials)
    assert Telixir.authorized?(third)
    assert {:ok, %Telixir.User{id: ^id}} = Telixir.me(third)

    assert Telixir.Auth.remove_password(third, password) == :ok
    assert Telixir.log_out(third) == :ok
  end

  defp api_id!(text) do
    case Integer.parse(text) do
      {id, ""} -> id
      _other -> flunk("TG_API_ID must be your app's numeric api_id from my.telegram.org")
    end
  end

  defp fresh_login(opts, credentials, tried \\ [])

  defp fresh_login(_opts, _credentials, tried) when length(tried) == @attempts do
    flunk("no usable test number after #{@attempts} tries: " <> list(tried))
  end

  defp fresh_login(opts, credentials, tried) do
    phone = "999662" <> Integer.to_string(:rand.uniform(9_000) + 999)

    case try_number(opts, credentials, phone) do
      {{:ok, user}, _sent} ->
        {phone, user}

      {{:error, %Telixir.Error{type: type} = error}, sent} when type in @number_unusable ->
        fresh_login(opts, credentials, [explain(error, sent) | tried])

      {{:error, %Telixir.Error{} = error}, sent} ->
        flunk("login failed: #{explain(error, sent)}" <> earlier(tried))
    end
  end

  # One login with a fresh client: the result, and how the code was sent (if it was).
  defp try_number(opts, credentials, phone) do
    client = start(opts, credentials)

    result =
      Telixir.login(client,
        phone: phone,
        code: &code/1,
        first_name: "E2E",
        password: fn _hint -> "not our password" end
      )

    stop(opts)
    {result, last_code_sent()}
  end

  # The test DC's code: the DC number, repeated as many times as Telegram says. Records how
  # the code was sent, for failure messages.
  defp code(%Telixir.Auth.CodeSent{type: type, length: length}) do
    send(self(), {:code_sent, type, length})
    String.duplicate("2", length || 5)
  end

  defp last_code_sent(last \\ nil) do
    receive do
      {:code_sent, type, length} -> last_code_sent({type, length})
    after
      0 -> last
    end
  end

  defp explain(%Telixir.Error{type: type, code: code, message: message}, sent),
    do: "#{type} (#{code || "no code"}: #{message})" <> code_info(sent)

  defp code_info(nil), do: ", before any code was sent"
  defp code_info({type, nil}), do: ", code sent by #{type} without a length"
  defp code_info({type, length}), do: ", #{length}-digit code sent by #{type}"

  defp earlier([]), do: ""
  defp earlier(tried), do: " (after skipping numbers: " <> list(tried) <> ")"

  # Newest first in `tried`; oldest first in messages.
  defp list(tried) do
    tried
    |> Enum.reverse()
    |> Enum.join("; ")
  end

  defp random_hex(bytes) do
    bytes
    |> :crypto.strong_rand_bytes()
    |> Base.encode16()
  end

  # start_supervised's error includes the child spec; Telixir.child_spec/1 keeps the checked
  # config
  # there, whose inspect/1 hides the API hash and storage key. Only the reason is shown.
  defp start(opts, credentials) do
    case start_supervised({Telixir, opts ++ credentials.()}, id: opts[:name]) do
      {:ok, _pid} -> opts[:name]
      {:error, {reason, _child}} -> flunk("the client didn't start: #{inspect(reason)}")
      {:error, reason} -> flunk("the client didn't start: #{inspect(reason)}")
    end
  end

  defp stop(opts), do: stop_supervised(opts[:name])
end
