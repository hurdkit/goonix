#!/usr/bin/env bash
# Run sandbox-removal.hs, in a tree that is configured.
#
# Usage: sandbox-removal.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
command -v ghc >/dev/null 2>&1 || { echo "no ghc"; exit 2; }
out=$(mktemp -d /tmp/goonix-sandbox-removal.XXXXXX)
trap 'rm -rf "$out"' EXIT
cd "$root"
goonix_run_capped ghc --make -O0 -threaded -XGHC2024 -XStrictData \
  -package process -package directory -package stm -package time \
  -idaemon/src -outputdir "$out/obj" -o "$out/sandbox-removal" \
  daemon/test/sandbox-removal.hs daemon/cbits/files.c daemon/cbits/helpers.c \
  daemon/cbits/logs.c daemon/cbits/sockets.c -lgcrypt -lsqlite3 -lz -lbz2
goonix_run_capped "$out/sandbox-removal" "$out/state" +RTS -N2
