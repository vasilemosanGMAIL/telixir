#!/usr/bin/env bash
# The four Hex packages, exactly as they are published (CONTRIBUTING.md, "Releasing").
#
#   tools/packages.sh build DIR   builds the four tarballs into DIR
#   tools/packages.sh check       builds them, installs them in a new project from a local copy of
#                                 hex.pm, and has a bot conversation there. Nothing is published.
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

# What the packages need from the real hex.pm, at the locked versions.
fetch_external() {
  local app version
  for app in telemetry eqrcode; do
    version="$(sed -n "s/^  \"$app\": {:hex, :$app, \"\([^\"]*\)\".*/\1/p" "$root/mix.lock")"
    mix hex.package fetch "$app" "$version" --output "$1"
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

  mkdir "$work/consumer"
  cp "$root/tools/hex_consumer/mix.exs" "$work/consumer/"
  [ -z "${ASDF_DIR:-}${ASDF_DATA_DIR:-}" ] && ! command -v asdf >/dev/null ||
    cp "$root/.tool-versions" "$work/consumer/"
  cd "$work/consumer"
  export TELIXIR_VERSION
  TELIXIR_VERSION="$(version telixir)"
  mix deps.get
  mix compile --warnings-as-errors
  mix run --no-start "$root/tools/hex_consumer_smoke.exs"
}

case "${1:-}" in
  build) build "${2:?usage: tools/packages.sh build DIR}" ;;
  check) check ;;
  *) sed -n '2,7p' "${BASH_SOURCE[0]}" >&2; exit 2 ;;
esac
