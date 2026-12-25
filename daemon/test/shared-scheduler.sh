#!/usr/bin/env bash
# The state one daemon shares among its clients: one goal per derivation, the
# slot limits, and the line of those who wait for a slot.
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=$(mktemp -d /tmp/goonix-shared-scheduler.XXXXXX)
trap 'rm -rf "$out"' EXIT
goonix_run_capped ghc --make -O0 -threaded -rtsopts -XGHC2024 -XStrictData \
  -package process -package directory \
  -i"$root/daemon/src" -i"$root/daemon/test/shared-scheduler" \
  -outputdir "$out/obj" -o "$out/shared-scheduler" \
  "$root/daemon/test/shared-scheduler/Main.hs" \
  "$root/daemon/cbits/files.c" "$root/daemon/cbits/helpers.c" \
  "$root/daemon/cbits/logs.c" "$root/daemon/cbits/sockets.c" \
  -lgcrypt -lsqlite3 -lz -lbz2
goonix_run_capped "$out/shared-scheduler" +RTS -N4 -RTS
