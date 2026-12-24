#!/usr/bin/env bash
# Regression: a connection of a client which has been closed is not used again
# under the number its descriptor had, and closing it does not wait for a client
# which does not read.  Compiles the daemon's own Socket.hs with a probe on
# socket pairs; no daemon or store is needed.
#
# Usage: closed-connection.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)}
here="$root/daemon/test/differential"
. "$root/daemon/test/lib.sh"
command -v ghc >/dev/null 2>&1 || { echo "no ghc"; exit 2; }
out=$(mktemp -d /tmp/closed-connection.XXXXXX)
trap 'rm -rf "$out"' EXIT
goonix_run_capped ghc -threaded -rtsopts -O0 -XGHC2024 -outputdir "$out/obj" \
  -o "$out/closed-connection" -i"$root/daemon/src" "$here/closed-connection.hs" \
  "$root/daemon/cbits/sockets.c"
goonix_run_capped "$out/closed-connection" +RTS -N2 -RTS
