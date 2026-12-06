#!/usr/bin/env bash
# A later dependant's output selection must rerun a completed or held input.
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=$(mktemp -d /tmp/goonix-wanted-outputs-runtime.XXXXXX)
trap 'rm -rf "$out"' EXIT
goonix_run_capped ghc --make -O0 -threaded -rtsopts -XGHC2024 -XStrictData \
  -package process -package directory \
  -i"$root/daemon/src" -outputdir "$out/obj" -o "$out/wanted-outputs-runtime" \
  "$root/daemon/test/wanted-outputs-runtime.hs" \
  "$root/daemon/cbits/files.c" "$root/daemon/cbits/helpers.c" \
  "$root/daemon/cbits/logs.c" "$root/daemon/cbits/sockets.c" \
  -lgcrypt -lsqlite3 -lz -lbz2
goonix_run_capped "$out/wanted-outputs-runtime" +RTS -N1 -RTS
