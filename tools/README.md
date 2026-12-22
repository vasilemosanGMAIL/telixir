# Local Hex packages

`local_hex.exs` builds the four packages as real Hex tarballs and serves them from a signed local
registry. It publishes nothing. CI uses it to check that the packages build the same bytes every
time and install on their own, outside the umbrella.

## Build and install locally

You need the pinned Elixir and OTP, Hex, OpenSSL and Python 3. From the repository's root, with a
directory outside it:

```sh
mix run --no-start tools/local_hex.exs --directory /tmp/telixir_hex --version 0.3.0-local.1
python3 -m http.server 8767 --bind 127.0.0.1 --directory /tmp/telixir_hex/public
```

In another terminal, tell Hex about the registry:

```sh
mix hex.repo add telixir_local http://127.0.0.1:8767 --public-key /tmp/telixir_hex/public/public_key
```

Then, in a separate project:

```elixir
{:telixir_test, "0.3.0-local.1", repo: "telixir_local"}
```

`mix run --no-start /path/to/telixir/tools/hex_consumer_smoke.exs` in that project checks that the four
packages come from the registry, and has a conversation with a bot on the fake server.
`mix hex.repo remove telixir_local` undoes the registration.

- The signing key stays outside `public/`, readable by its owner only. Serve `public/` alone, and
  only on localhost.
- A version never changes: building other content under the same version fails. Raise `--version`.
- Without `--directory`, everything goes to `~/.local/share/telixir_local_hex`.

## In CI

The workflow builds one version from the dev, test and prod environments, and the
never-changes rule above fails the build if the bytes differ. It then installs the packages in a new
project (`hex_consumer/mix.exs`) and runs the smoke script. The version, registry and key exist for
that run only.
