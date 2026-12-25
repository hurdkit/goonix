#!/usr/bin/env bash
# Regression: copyLog must tolerate the build thread closing its read
# handle under it on client cancel (and EPIPE from a vanished client's
# trace), without swallowing real log failures.
# Before the fix the detached logger thread died with an uncaught
# IllegalOperation backtrace after otherwise successful builds; after it,
# only closed-handle/EPIPE end the loop quietly and real errors surface.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/lib.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/goonix-copylog-cancel.XXXXXX")
trap 'find "$tmp" -type d -exec chmod u+rwx {} + 2>/dev/null || true; rm -rf "$tmp"' EXIT
sources=$(find "$here/../src" -name '*.hs' -print)
goonix_run_capped ghc -threaded -O0 -outputdir "$tmp/obj" -o "$tmp/copylog-cancel" \
  -i"$here/../src" "$here/copylog-cancel.hs" \
  "$here/../cbits/sockets.c" "$here/../cbits/files.c" "$here/../cbits/helpers.c" "$here/../cbits/logs.c" \
  $sources -lgcrypt -lsqlite3 -lz -lbz2
goonix_run_capped "$tmp/copylog-cancel" +RTS -N2
echo "copylog-cancel: PASS"
