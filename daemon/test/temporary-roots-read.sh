#!/usr/bin/env bash
# The names in a temporary-roots file larger than one chunk are read whole.
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=$(mktemp -d /tmp/goonix-temporary-roots.XXXXXX)
trap 'rm -rf "$out"' EXIT
goonix_run_capped ghc --make -O1 -threaded -rtsopts -XGHC2024 -XStrictData \
  -i"$root/daemon/src" -outputdir "$out/obj" -o "$out/temporary-roots-read" \
  "$root/daemon/test/temporary-roots-read.hs" \
  "$root/daemon/cbits/files.c" "$root/daemon/cbits/helpers.c" \
  "$root/daemon/cbits/logs.c" "$root/daemon/cbits/sockets.c" \
  -lgcrypt -lsqlite3 -lz -lbz2
goonix_run_capped "$out/temporary-roots-read" "$out/roots"
