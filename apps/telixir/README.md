# telixir

The `Telixir` client: Telegram user and bot accounts as supervised processes, over the `telixir_mtproto`
and `telixir_tl` apps of this repository.

```elixir
children = [
  {Telixir, name: :agent_42, api_id: api_id, api_hash: api_hash,
   storage: {Telixir.Storage.File, path: "agent_42.session", key: session_key}}
]

{:ok, message} = Telixir.send_message(:agent_42, "@ana", "Lunch at 13:00?")
```

Login, sessions and storage, the updates engine, handlers (`Telixir.Handler`), conversations,
files, and raw calls (`Telixir.invoke/3`). Start with the [introduction and guides](https://github.com/vasilemosanGMAIL/telixir); the
`Telixir.Client.*` modules are internals.
