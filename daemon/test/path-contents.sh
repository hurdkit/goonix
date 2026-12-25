#!/usr/bin/env bash
# What the check of a path's contents answers, and when it answers nothing.
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
out=$(mktemp -d /tmp/goonix-path-contents.XXXXXX)
trap 'chmod -R u+w "$out" 2>/dev/null || true; rm -rf "$out"' EXIT
goonix_run_capped ghc --make -threaded -rtsopts -O0 -XGHC2024 -XStrictData \
  -package process -package directory \
  -i"$root/daemon/src" -outputdir "$out/obj" -o "$out/path-contents" \
  "$root/daemon/test/path-contents.hs" \
  "$root/daemon/cbits/files.c" "$root/daemon/cbits/helpers.c" \
  "$root/daemon/cbits/logs.c" "$root/daemon/cbits/sockets.c" \
  -lgcrypt -lsqlite3 -lz -lbz2
goonix_run_capped "$out/path-contents" "$out/run"
