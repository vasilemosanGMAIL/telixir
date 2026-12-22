# Accounts and storage

Each Telegram account is one `Telixir` child in your supervision tree: a small tree of its own
with the connection, the updates engine and the peer cache. Its `:name` (any term) is the
`client` argument of every `Telixir` function.

## One account

```elixir
children = [
  {Telixir,
   name: :agent_42,
   api_id: String.to_integer(System.fetch_env!("TG_API_ID")),
   api_hash: System.fetch_env!("TG_API_HASH"),
   storage: {Telixir.Storage.File, path: "/var/lib/my_app/agent_42.session", key: session_key()}}
]

defp session_key, do: Base.decode64!(System.fetch_env!("TG_SESSION_KEY"))
```

### Log in with a QR code

QR login is the recommended way. Since 2026, Telegram often doesn't deliver login codes to
third-party apps. The user scans the code in a Telegram app where they're already logged in
(Settings → Devices → Link Desktop Device):

```elixir
{:ok, user} =
  Telixir.qr_login(:agent_42,
    qr: fn %Telixir.Auth.QrCode{url: url} -> show_qr(url) end,
    password: fn hint -> ask_password(hint) end
  )
```

- `show_qr/1` displays `url` as a QR code. In a LiveView, render it with a QR library such
  as `eqrcode` (`url |> EQRCode.encode() |> EQRCode.svg()`).
- The callback runs again with each new code, about every 30 seconds.
- `:password` is only needed when the account has 2FA. Without it, such an account returns
  `{:password_required, %{hint: hint}}`, and `Telixir.Auth.check_password/3` finishes the login.
- In a LiveView, `Telixir.Auth.start_qr_login/2` runs it without blocking and sends each code,
  then the result, to the view.

The session is stored, so after a restart the client is logged in again.

Code login (`Telixir.login/2`) and step-by-step login for forms (`Telixir.Auth.send_code/3`,
`sign_in/4`, ...) are documented in `Telixir.Auth`.

## Many accounts

Start the accounts you know at boot as children with different names, or start them as
they're needed under a `DynamicSupervisor`:

```elixir
# In your application's children:
{DynamicSupervisor, name: MyApp.Accounts, strategy: :one_for_one}

# When an agent connects their Telegram account:
DynamicSupervisor.start_child(MyApp.Accounts, {Telixir,
  name: {:agent, agent.id},
  api_id: api_id,
  api_hash: api_hash,
  storage: {Telixir.Storage.File, path: session_path(agent.id), key: session_key()}})

Telixir.send_message({:agent, agent.id}, "@ana", "Lunch at 13:00?")
```

- **Accounts don't wait on each other.** Requests run in the calling process and go straight
  to that account's session; there's no shared process on the request path.
- **Idle accounts are cheap.** An account with no traffic hibernates, and an empty peer cache
  is a few KB: the client is built for many accounts in one node.
- **Per-account settings** go in each child's options: `:flood_sleep_threshold`,
  `:device_model` (what the account's Devices list shows), and the others in the options
  table of `Telixir`.
- **Stopping** an account (`DynamicSupervisor.terminate_child/2`) saves where its updates
  stand; it isn't a logout. `Telixir.log_out/2` ends the login at Telegram, and the client
  forgets the user, the peers and the other DCs' keys (the home DC's key stays: once logged
  out, it's only a connection).

## Connect through a proxy

On networks that block Telegram, connect through a SOCKS5 proxy or an MTProxy, or obfuscate
the connection so it doesn't look like MTProto:

```elixir
# SOCKS5, optionally with a username and password:
{Telixir, name: :me, api_id: 12345, api_hash: "...", proxy: {:socks5, "10.0.0.5", 1080}}
{Telixir, name: :me, api_id: 12345, api_hash: "...",
 proxy: {:socks5, "10.0.0.5", 1080, username: "me", password: "..."}}

# An MTProxy, with the secret as its link shows it (32 hex digits, or 34 starting with dd):
{Telixir, name: :me, api_id: 12345, api_hash: "...",
 proxy: {:mtproxy, "proxy.example", 443, "dd0123456789abcdef0123456789abcdef"}}

# A fake-TLS MTProxy (its secret starts with ee in hex, 7 in base64): the connection looks
# like HTTPS to the domain in the secret.
{Telixir, name: :me, api_id: 12345, api_hash: "...",
 proxy: {:mtproxy, "proxy.example", 443, "ee0123456789abcdef0123456789abcdef6578616d706c652e636f6d"}}

# Obfuscated, straight to Telegram (also on top of SOCKS5):
{Telixir, name: :me, api_id: 12345, api_hash: "...", obfuscated: true}
```

Every DC session of the account goes the same way. The proxy and its secret are hidden from
`inspect/1`.

When a DC's address doesn't answer, the next connection tries its other addresses from
Telegram's config in turn: IPv4, then IPv6, or IPv6 first when Telegram asks for it. Each client
keeps that config up to date while it runs. A connection that works stays on its address.

## Choosing a storage

| Storage | When |
|---|---|
| `Telixir.Storage.File` | Production on a server with a disk: one encrypted file per account (plus `.peers`) |
| `Telixir.Storage.Memory` | Tests and short-lived scripts: gone when the VM stops (or share an `Agent` to survive a client restart) |
| `Telixir.Storage.String` | A session exported with `Telixir.Session.export/2`, from a secrets manager or an environment variable: nothing is written back |
| Your own `Telixir.Storage` | Accounts that move between nodes, or a database you already back up (the Ecto recipe below) |

The session holds the account's auth key, which is as good as a password: anyone with it is
logged in as the account. Keep the files out of backups you don't trust, and the key in your
secrets manager, not in the repository or the environment of a shared machine.

## Exporting a session

`Telixir.Session.export/2` turns a logged-in account into one encrypted string, sealed with a
32-byte key; `Telixir.Storage.String` starts a client from it. Log in once on your machine, put
the string in the secrets manager, and run the account anywhere without a disk:

```elixir
{:ok, session} = Telixir.Session.export(:agent_42, key: session_key())

# Elsewhere, with the same key:
{Telixir,
 name: :agent_42,
 api_id: ...,
 api_hash: ...,
 storage: {Telixir.Storage.String, session: System.fetch_env!("TG_SESSION"), key: session_key()}}
```

The string holds the auth key: treat it like a password. A client started from it keeps
its changes (salts, update positions) in memory only, so it catches up from the exported
point after a restart.

## Writing a storage (Ecto)

The library has no database dependency: a database storage is a module of your own. A
storage implements three callbacks, `init/1`, `load/1` and `save/2`; `save/2` gets the whole
`Telixir.Storage.Data` each time. Encrypt it at rest. A recipe on Ecto, with `MyApp.Vault`
standing for your own encryption (Cloak, a KMS):

```elixir
defmodule MyApp.TelegramStorage do
  @behaviour Telixir.Storage
  import Ecto.Query, only: [from: 2]

  @impl true
  def init(opts), do: {:ok, Keyword.fetch!(opts, :account_id)}

  @impl true
  def load(account_id) do
    case MyApp.Repo.get(MyApp.TelegramSession, account_id) do
      nil -> {:ok, nil}
      row -> {:ok, row.data |> MyApp.Vault.decrypt!() |> :erlang.binary_to_term([:safe])}
    end
  end

  @impl true
  def save(account_id, %Telixir.Storage.Data{} = data) do
    encrypted = data |> :erlang.term_to_binary() |> MyApp.Vault.encrypt!()
    row = %MyApp.TelegramSession{account_id: account_id, data: encrypted}

    case MyApp.Repo.insert(row, on_conflict: {:replace, [:data]}, conflict_target: :account_id) do
      {:ok, _row} -> :ok
      {:error, changeset} -> {:error, changeset}
    end
  end
end
```

`save/2` is called every few seconds while updates arrive (unless the storage has the
optional `save_progress/2` for those saves), and on stop. The three optional
peer callbacks (`load_peers/1`, `put_peers/2`, `clear_peers/1`) keep the peer cache across
restarts; without them, ids seen in an earlier run may need a username or phone again.
`put_peers/2` gets only the peers that changed since the last call, so it's an upsert:

```elixir
  # In MyApp.TelegramStorage. A table telegram_peers with a unique index on
  # [:account_id, :type, :id], and access_hash as a bigint. Phones are personal data.
  @impl true
  def load_peers(account_id) do
    query = from p in MyApp.TelegramPeer, where: p.account_id == ^account_id
    {:ok, query |> MyApp.Repo.all() |> Enum.map(&to_peer/1)}
  end

  @impl true
  def put_peers(account_id, peers) do
    rows =
      for %Telixir.Storage.Peer{} = peer <- peers do
        peer
        |> Map.take([:id, :access_hash, :min?, :usernames, :phone])
        |> Map.merge(%{account_id: account_id, type: Atom.to_string(peer.type)})
      end

    MyApp.Repo.insert_all(MyApp.TelegramPeer, rows,
      on_conflict: {:replace_all_except, [:account_id, :type, :id]},
      conflict_target: [:account_id, :type, :id]
    )

    :ok
  end

  @impl true
  def clear_peers(account_id) do
    MyApp.Repo.delete_all(from p in MyApp.TelegramPeer, where: p.account_id == ^account_id)
    :ok
  end

  defp to_peer(row) do
    type = if row.type == "channel", do: :channel, else: :user
    %Telixir.Storage.Peer{type: type, id: row.id, access_hash: row.access_hash, min?: row.min?,
      usernames: row.usernames, phone: row.phone}
  end
```

Batch the insert for large saves (Postgres takes up to 65,535 parameters a query, about
9,000 rows of these 7 columns). See `Telixir.Storage`.
