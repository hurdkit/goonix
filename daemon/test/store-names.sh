#!/usr/bin/env bash
# Regression: no store path is made from what is not a store name.  Compiles
# daemon/test/store-names/Main.hs against the daemon modules; no daemon or
# namespace is needed.
#
# Usage: store-names.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
command -v ghc >/dev/null 2>&1 || { echo "no ghc"; exit 2; }
out=$(mktemp -d /tmp/store-names.XXXXXX)
trap 'chmod -R u+w "$out" 2>/dev/null; rm -rf "$out"' EXIT
gcrypt_libs=$(pkg-config --libs libgcrypt 2>/dev/null || echo "-lgcrypt")
goonix_run_capped ghc --make -threaded -rtsopts -O0 -XGHC2024 -XOverloadedStrings -XStrictData \
  -package process -package directory \
  -outputdir "$out/obj" -o "$out/store-names" \
  -i"$root/daemon/src" "$root/daemon/test/store-names/Main.hs" \
  "$root/daemon/cbits/sockets.c" "$root/daemon/cbits/files.c" \
  "$root/daemon/cbits/helpers.c" "$root/daemon/cbits/logs.c" \
  $gcrypt_libs -lsqlite3 -lz -lbz2
goonix_run_capped "$out/store-names" "$out/run"
