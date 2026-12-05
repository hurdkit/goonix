#!/usr/bin/env bash
# A worker started by a failing job's freed slot must still report completion
# when dispatch cancels it, and the client must receive the original failure.
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=$(mktemp -d /tmp/goonix-runtime-cancellation.XXXXXX)
trap 'rm -rf "$out"' EXIT
goonix_run_capped ghc --make -O0 -threaded -rtsopts -XGHC2024 -XStrictData \
  -package process -package directory \
  -i"$root/daemon/src" -i"$root/daemon/test" \
  -outputdir "$out/obj" -o "$out/runtime-cancellation" \
  "$root/daemon/test/runtime-cancellation.hs" \
  "$root/daemon/cbits/files.c" "$root/daemon/cbits/helpers.c" \
  "$root/daemon/cbits/logs.c" "$root/daemon/cbits/sockets.c" \
  -lgcrypt -lsqlite3 -lz -lbz2
goonix_run_capped "$out/runtime-cancellation" +RTS -N1 -RTS
