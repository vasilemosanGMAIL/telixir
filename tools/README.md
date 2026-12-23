# Tools

`packages.sh` builds the four Hex packages as they are published, and checks that they install and
work outside the umbrella. It also publishes them. CI and the release steps in [CONTRIBUTING.md](../CONTRIBUTING.md) both use it:

```sh
tools/packages.sh check       # build, install in a new project, run a bot conversation
tools/packages.sh build DIR   # only build the tarballs
tools/packages.sh publish APP # for maintainers: publish one package and its docs
```

`check` builds the packages from the dev, test and prod environments too, and fails if any byte
differs. It then serves them from a registry on localhost that stands in for hex.pm, for one
temporary project (`hex_consumer/mix.exs`) with its own Hex settings, and runs
`hex_consumer_smoke.exs` there. Before that, it goes through the steps of `publish`, up to the upload. It
needs Bash, curl, OpenSSL and Python 3, changes no Hex settings of
yours, and publishes nothing.

`publish` runs only on a clean checkout of the version's tag.

`release_check.exs` checks the rest of what a release publishes. It builds the docs of the four packages
from their own `mix.exs` files, and fails if a link inside them, between them or to this repository
leads nowhere, or if the version, the changelog and the install examples disagree:

```sh
elixir tools/release_check.exs          # any time; CI runs it on every change
elixir tools/release_check.exs v0.3.0   # before pushing that tag, or on it
```

Source links point to the tag of the version. Before the tag exists, they're checked against the files
here. With a tag, the changelog entry must have a date, and the README must no longer say that the
package isn't on Hex. Links to other sites aren't followed.
