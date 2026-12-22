# telixir

A Telegram client for Elixir, for user accounts and bots. It speaks Telegram's own protocol, MTProto,
directly: no Bot API server, no Python or Node process, and no NIFs. Each account is a supervised
process.

**This is the package to start with.** It brings `telixir_mtproto` and `telixir_tl` with it. Add
[`telixir_test`](https://hexdocs.pm/telixir_test) to test your bots offline.

## Installation

```elixir
{:telixir, "~> 0.3.0"}
```

It needs Elixir 1.18 or later on OTP 27 or later.

## Example

An account goes in your supervision tree, and its `:name` is how you refer to it. `api_id` and
`api_hash` are from [my.telegram.org](https://my.telegram.org), and the key is 32 random bytes that
encrypt the session file:

```elixir
children = [
  {Telixir,
   name: :agent_42,
   api_id: api_id,
   api_hash: api_hash,
   storage: {Telixir.Storage.File, path: "agent_42.session", key: session_key}}
]
```

Once it's [logged in](https://hexdocs.pm/telixir/accounts-and-storage.html):

```elixir
{:ok, message} = Telixir.send_message(:agent_42, "@ana", "Lunch at 13:00?")
{:ok, _reply} = Telixir.reply(message, "Same place", silent: true)
```

The [documentation](https://hexdocs.pm/telixir) has a quick start and guides for bots, files, Phoenix
and testing.

## Stability

Version 0.3 is an early release: a minor version may change the API, and the
[changelog](https://github.com/vasilemosanGMAIL/telixir/blob/main/CHANGELOG.md) says what to do. The `Telixir.Client.*` modules are internals,
and can change in any release. [What is supported](https://hexdocs.pm/telixir/protocol-support.html)
lists what works, what was tested only offline, and what is missing.
