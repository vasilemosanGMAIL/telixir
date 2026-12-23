#!/usr/bin/env bash
# The four Hex packages, exactly as they are published (CONTRIBUTING.md, "Releasing").
#
#   tools/packages.sh build DIR   builds the four tarballs into DIR
#   tools/packages.sh check       builds them, installs them in a new project from a local copy of
#                                 hex.pm, has a bot conversation there, and rehearses the
#                                 publishing. Nothing is published.
#   tools/packages.sh publish APP publishes one package and its docs on hex.pm. For maintainers.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
apps=(telixir_tl telixir_mtproto telixir telixir_test) # the order they are published in

version() { sed -n 's/^  @version "\(.*\)"$/\1/p' "$root/apps/$1/mix.exs"; }

build() {
  mkdir -p "$1"
  local out app
  out="$(cd "$1" && pwd)"
  for app in "${apps[@]}"; do
    (cd "$root/apps/$app" &&
      TELIXIR_PUBLISH=1 mix hex.build --output "$out/$app-$(version "$app").tar")
  done
}

# Versions must match: the packages require each other's.
check_versions() {
  local app
  for app in "${apps[@]}"; do
    grep -q "version: \"$(version "$app")\"" "$root/mix.exs" ||
      { echo "$app: @version differs from the root mix.exs" >&2; exit 1; }
  done
}

# Everything mix.lock takes from the real hex.pm: what the packages need, and the tools that
# `mix hex.publish` loads.
fetch_external() {
  local app version
  sed -n 's/^  "\([^"]*\)": {:hex, :[^,]*, "\([^"]*\)".*/\1 \2/p' "$root/mix.lock" |
    while read -r app version; do
      mix hex.package fetch "$app" "$version" --output "$1" </dev/null >/dev/null
    done
  # The oldest one telixir_test accepts; mix.lock has the newest.
  mix hex.package fetch eqrcode 0.2.1 --output "$1"
}

# A copy of the repository in $1, with the dependencies of $2 from Hex. `mix hex.publish` needs
# them there; in the repository itself they would land in deps/ and mix.lock, next to the
# umbrella's own apps. A package published a moment ago can take a while to show up.
publishing_copy() {
  local try
  mkdir -p "$1"
  (cd "$root" && git ls-files -z | tar --null -T - -cf -) | tar -xf - -C "$1"
  cd "$1/apps/$2"
  export TELIXIR_PUBLISH=1
  for try in 1 2 3 4 5 6; do
    mix deps.get && return
    [ "$try" = 6 ] || { echo "Trying again in ${RETRY_AFTER:=10} s"; sleep "$RETRY_AFTER"; }
  done
  exit 1
}

publish() {
  local app="$1" tag
  tag="v$(version "$app")"
  [ "$tag" != v ] || { echo "no app $app" >&2; exit 2; }
  check_versions
  [ -z "$(git -C "$root" status --porcelain)" ] || { echo "uncommitted changes" >&2; exit 1; }
  [ "$(git -C "$root" rev-parse HEAD)" = "$(git -C "$root" rev-parse "refs/tags/$tag^{commit}")" ] ||
    { echo "check out the tag $tag first" >&2; exit 1; }
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  publishing_copy "$work/copy" "$app"
  mix hex.publish package
  mix hex.publish docs
}

# The package steps of `publish`, up to the upload. Hex wants a key even then: this one is made
# up, and the address is the local registry's.
rehearse() {
  local app
  for app in "${apps[@]}"; do
    (publishing_copy "$work/publish-$app" "$app" &&
      echo y | HEX_API_KEY=none HEX_API_URL="http://127.0.0.1:$1/api" \
        mix hex.publish package --dry-run) >"$work/rehearsal.log" 2>&1 ||
      { cat "$work/rehearsal.log"; echo "$app can't be published" >&2; exit 1; }
    echo "$app is ready to publish"
  done
}

check() {
  check_versions
  work="$(mktemp -d)"
  server=""
  trap '[ -z "$server" ] || kill "$server" 2>/dev/null || true; rm -rf "$work"' EXIT
  local tarballs="$work/public/tarballs" env port

  build "$tarballs"
  # A package must not depend on the environment it's built in.
  for env in dev test prod; do
    MIX_ENV="$env" build "$work/$env" >/dev/null
    for tarball in "$work/$env"/*.tar; do cmp "$tarball" "$tarballs/$(basename "$tarball")"; done
  done
  fetch_external "$tarballs"

  # A registry that answers as hex.pm does, for this project only: the tarballs name no other.
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$work/key.pem" 2>/dev/null
  (cd "$root" && mix hex.registry build "$work/public" --name hexpm --private-key "$work/key.pem")
  port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  python3 -m http.server "$port" --bind 127.0.0.1 --directory "$work/public" \
    >"$work/server.log" 2>&1 &
  server=$!
  curl --fail --silent --show-error --retry 10 --retry-connrefused --retry-delay 1 \
    --max-time 5 --output /dev/null "http://127.0.0.1:$port/public_key"

  export HEX_HOME="$work/hex" MIX_ENV=dev
  mix hex.repo set hexpm --url "http://127.0.0.1:$port" --public-key "$work/public/public_key"

  RETRY_AFTER=0 rehearse "$port"

  mkdir "$work/consumer"
  # .tool-versions is for asdf and mise; without them it has no effect.
  cp "$root/tools/hex_consumer/mix.exs" "$root/.tool-versions" "$work/consumer/"
  cd "$work/consumer"
  export TELIXIR_VERSION
  TELIXIR_VERSION="$(version telixir)"
  consume
  # QR codes are optional: again with each eqrcode that telixir_test accepts.
  EQRCODE_VERSION=0.2.1 consume
  EQRCODE_VERSION="~> 0.3.0" consume
}

consume() {
  rm -f mix.lock
  mix deps.get
  mix compile --warnings-as-errors
  mix run --no-start "$root/tools/hex_consumer_smoke.exs"
}

case "${1:-}" in
  build) build "${2:?usage: tools/packages.sh build DIR}" ;;
  check) check ;;
  publish) publish "${2:?usage: tools/packages.sh publish APP}" ;;
  *) sed -n '2,9p' "${BASH_SOURCE[0]}" >&2; exit 2 ;;
esac
