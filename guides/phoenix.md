# Phoenix

A client is a child of your supervision tree, so a Phoenix app needs no extra service. This
guide starts a bot with the app, then shows how people can connect their own accounts from a
LiveView.

## A bot in the supervision tree

Read the secrets at runtime, in `config/runtime.exs`, and skip Telegram in tests:

```elixir
# config/runtime.exs
if config_env() != :test do
  config :my_app, :telegram,
    api_id: String.to_integer(System.fetch_env!("TG_API_ID")),
    api_hash: System.fetch_env!("TG_API_HASH"),
    bot_token: System.fetch_env!("TG_BOT_TOKEN"),
    session_key: Base.decode64!(System.fetch_env!("TG_SESSION_KEY")),
    session_path: System.get_env("TG_SESSION_PATH", "/var/lib/my_app/bot.session")
end
```

Start the client and its handlers in `application.ex`. With `bot_token:`, the client logs
the bot in by itself when it starts; a session that already holds the bot is used as it is:

```elixir
# lib/my_app/application.ex
def start(_type, _args) do
  children =
    [MyAppWeb.Telemetry, MyApp.Repo, {Phoenix.PubSub, name: MyApp.PubSub}] ++
      telegram(Application.get_env(:my_app, :telegram)) ++
      [MyAppWeb.Endpoint]

  Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
end

defp telegram(nil), do: []

defp telegram(config) do
  [
    {Telixir,
     name: MyApp.Bot,
     api_id: config[:api_id],
     api_hash: config[:api_hash],
     bot_token: config[:bot_token],
     storage: {Telixir.Storage.File, path: config[:session_path], key: config[:session_key]}},
    {MyApp.ShopBot, client: MyApp.Bot}
  ]
end
```

- `TG_SESSION_KEY` is 32 random bytes, Base64-encoded:
  `mix run -e 'IO.puts(Base.encode64(:crypto.strong_rand_bytes(32)))'`. Keep it, the API
  hash and the bot token in your secrets manager. Losing the key means logging in again.
- `session_path` must survive deploys (a volume, not the release directory).
- Run one node per account: two nodes with the same session would fight over it.
- On Windows, start the VM with `+MBmmbcs 1024` (`rel/vm.args.eex`, or `ELIXIR_ERL_OPTIONS`
  with `mix`). Windows has no carrier cache for the binary allocator, and without the flag,
  encrypting and decrypting in many processes at once stops scaling at about 8 cores. With
  it, 24 workers run 4.7× more message round trips
  (see `bench/RESULTS.md`).
- The login retries network errors, timeouts and Telegram's server errors with a growing
  pause (up to a minute), and waits out a flood wait. A wrong token is logged once (by its
  error type, never the token) and the client stays logged out.
- For a user account instead of a bot, log in once with `Telixir.qr_login/2` from `iex -S mix`
  (or a LiveView, with `Telixir.Auth`), and drop `bot_token:`.

## Let a person connect their account

Start the account's client first (see [Many accounts](accounts-and-storage.md#many-accounts)).
`Telixir.Auth.start_qr_login/2` then runs the login without blocking the LiveView, and sends it every step as
a message:

```elixir
defmodule MyAppWeb.ConnectLive do
  use MyAppWeb, :live_view

  @impl true
  def mount(_params, _session, socket) do
    client = {:agent, socket.assigns.current_user.id}
    if connected?(socket), do: {:ok, _login} = Telixir.Auth.start_qr_login(client)
    {:ok, assign(socket, client: client, qr: nil, hint: nil, error: nil)}
  end

  @impl true
  def handle_info({:telixir_login, _login, {:qr, code}}, socket),
    do: {:noreply, assign(socket, qr: code.url)}

  def handle_info({:telixir_login, _login, {:ok, _user}}, socket),
    do: {:noreply, push_navigate(socket, to: ~p"/")}

  def handle_info({:telixir_login, _login, {:password_required, %{hint: hint}}}, socket),
    do: {:noreply, assign(socket, qr: nil, hint: hint || "")}

  def handle_info({:telixir_login, _login, {:error, error}}, socket),
    do: {:noreply, assign(socket, qr: nil, error: Exception.message(error))}
end
```

- Draw `@qr` with a QR library such as `eqrcode`: `@qr |> EQRCode.encode() |> EQRCode.svg()`. A
  new code comes about every 30 seconds.
- For an account with 2FA, ask for the password and finish with `Telixir.Auth.check_password/3`.
  Don't store it or log it: filter the parameter in `:phoenix, :filter_parameters`.
- The person scans the code in their Telegram app, under Settings → Devices → Link Desktop
  Device. Your app then has full access to the account. Say so, and give them a way to log out
  (`Telixir.log_out/2`).

## Send from your app

Any process can use the client by its name, so a controller, a LiveView or an Oban job calls it
directly:

```elixir
case Telixir.send_message(MyApp.Bot, chat_id, "Your order is ready") do
  {:ok, _message} -> :ok
  {:error, %Telixir.Error{type: :flood_wait, value: seconds}} -> {:snooze, seconds}
  {:error, error} -> {:error, error}
end
```

A bot can only write to people who have started it.
