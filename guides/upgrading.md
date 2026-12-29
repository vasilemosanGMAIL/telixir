# Upgrading

Every breaking change is in the [changelog](../CHANGELOG.md), under **Breaking**. This page has
the longer instructions. Versions before 0.3.0 were development versions that were never
published on Hex: if you start with 0.3.0, there is nothing here to do.

## From 0.2 to 0.3

### Telemetry events

The events start with `:telixir` instead of `:tg`. Nothing else about them changed: the rest of
the name, the measurements and the metadata are the same.

| 0.2 | 0.3 |
| --- | --- |
| `[:tg, :request, :stop]` | `[:telixir, :request, :stop]` |
| `summary("tg.request.stop.duration")` | `summary("telixir.request.stop.duration")` |

Rename them in `:telemetry.attach/4` and `:telemetry.attach_many/4`, in your `Telemetry.Metrics`
definitions, and in the dashboards and alerts that use the metric names. An old name raises no
error: the handler just never runs. `Telixir.Telemetry.events/0` lists the current names.

### Process messages

The messages the library sends to your processes are renamed the same way. Their other elements
are unchanged.

| 0.2 | 0.3 | Sent by |
| --- | --- | --- |
| `{:tg_update, name, update, entities}` | `{:telixir_update, name, update, entities}` | `Telixir.subscribe/1` |
| `{:tg_login, login, event}` | `{:telixir_login, login, event}` | `Telixir.Auth.start_qr_login/2` |

Rename them in every `receive` and `handle_info/2` clause. The compiler can't point at an old
one, and a catch-all clause such as `handle_info(_other, state)` drops the new messages without a
warning, so search your code for `:tg_`. `Telixir.Handler` modules need no change.

The environment variables (`TG_API_ID`, `TG_API_HASH`, `TG_SESSION_KEY`), the session file format and
the default folder of test accounts (`~/.tg_test`) keep their names, so nobody logs in again.

## From 0.1 to 0.2

### New names

| 0.1 | 0.2 |
| --- | --- |
| `tg_client` / `TG` | `telixir` / `Telixir` |
| `tg_test` / `TgTest` | `telixir_test` / `Telixir.Test` |
| `mtproto` / `MTProto` | `telixir_mtproto` / `Telixir.MTProto` |
| `tl` / `TL` | `telixir_tl` / `Telixir.TL` |

Update dependencies, lockfiles, module references and configuration
(`config :telixir_test, accounts: ...`). The login command is `mix telixir.login NAME`, in
the Mix environment that has the package, and the ExUnit context has `telixir_client` instead of
`tg_client`. There are no aliases for the old names.

The environment variables (`TG_API_ID`, `TG_API_HASH`, `TG_SESSION_KEY`), the session file paths
(`~/.tg_test` included) and the `{:tg_update, ...}` and `{:tg_login, ...}` messages stayed the same.

### Sessions, and rolling back

0.2 and later open the sessions of earlier versions with the same key, so nobody logs in again.
Reading doesn't change a file. The first save does: it writes the new module names, and older
versions then stop at startup with `{:storage, :invalid_data}` or `{:storage, :decrypt_failed}`,
leaving the file as it is. A running client saves within seconds, so back up before the first
start if you may want to go back:

1. Stop every client that uses the session. Two clients on one session make Telegram drop
   updates.
2. Copy each session file and the `.peers` file next to it to a folder only you can read. They
   give access to the account, like a password.
3. Upgrade and start. Don't rename session files: the name is part of their encryption, and a
   renamed file no longer opens. Moving one to another folder is fine.

To roll back, stop the client, put both copies back under their original names, and start the
older version. Without a copy, delete both files and log in again. Session strings follow the
same rule: keep the old string.

A custom storage that keeps `Telixir.Storage.Data` as an Erlang term has to rename the structs
itself; `Telixir.Storage.File` and `Telixir.Storage.String` do it for you.
