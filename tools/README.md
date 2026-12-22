# Tools

`packages.sh` builds the four Hex packages as they are published, and checks that they install and
work outside the umbrella. CI and the release steps in [CONTRIBUTING.md](../CONTRIBUTING.md) both use it:

```sh
tools/packages.sh check       # build, install in a new project, run a bot conversation
tools/packages.sh build DIR   # only build the tarballs
```

`check` builds the packages from the dev, test and prod environments too, and fails if any byte
differs. It then serves them from a registry on localhost that stands in for hex.pm, for one
temporary project (`hex_consumer/mix.exs`) with its own Hex settings, and runs
`hex_consumer_smoke.exs` there. It needs Bash, curl, OpenSSL and Python 3, changes no Hex settings of
yours, and publishes nothing.
