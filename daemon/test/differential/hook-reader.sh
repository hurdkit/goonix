#!/usr/bin/env bash
# Regression: the thread which reads a build hook's output does not go on to
# read what has the number of that descriptor after the hook is stopped.
# Compiles the daemon's own Offload.hs with a probe; no daemon or store is
# needed.  One capability: the runtime keeps the waits of each apart, and the
# reader is woken for the new owner when both wait on the same one.
#
# Usage: hook-reader.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)}
here="$root/daemon/test/differential"
. "$root/daemon/test/lib.sh"
command -v ghc >/dev/null 2>&1 || { echo "no ghc"; exit 2; }
out=$(mktemp -d /tmp/hook-reader.XXXXXX)
trap 'rm -rf "$out"' EXIT
goonix_run_capped ghc --make -O0 -threaded -rtsopts -XGHC2024 -XStrictData \
  -package process -outputdir "$out/obj" -o "$out/hook-reader" \
  -i"$root/daemon/src" "$here/hook-reader.hs" "$root/daemon/cbits/sockets.c" \
  "$root/daemon/cbits/files.c" "$root/daemon/cbits/helpers.c" \
  -lgcrypt -lsqlite3 -lz -lbz2
goonix_run_capped "$out/hook-reader" +RTS -N1 -RTS
