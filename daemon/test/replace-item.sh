#!/usr/bin/env bash
# Regression: an item made beside a valid path takes its place only together
# with its registration, where two names can be exchanged and where they
# cannot.  Compiles daemon/test/replace-item/Main.hs against the daemon
# modules; no daemon or namespace is needed.
#
# Usage: replace-item.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
command -v ghc >/dev/null 2>&1 || { echo "no ghc"; exit 2; }
out=$(mktemp -d /tmp/replace-item.XXXXXX)
trap 'chmod -R u+w "$out" 2>/dev/null; rm -rf "$out"' EXIT
gcrypt_libs=$(pkg-config --libs libgcrypt 2>/dev/null || echo "-lgcrypt")
platform=()
if test "$(uname -s)" = GNU; then platform+=("$root/daemon/cbits/hurd.c"); fi
goonix_run_capped ghc --make -threaded -rtsopts -O0 -XGHC2024 -XOverloadedStrings -XStrictData \
  -package process -package directory \
  -outputdir "$out/obj" -o "$out/replace-item" \
  -i"$root/daemon/src" "$root/daemon/test/replace-item/Main.hs" \
  "$root/daemon/cbits/sockets.c" "$root/daemon/cbits/files.c" \
  "$root/daemon/cbits/helpers.c" "$root/daemon/cbits/logs.c" \
  "${platform[@]}" $gcrypt_libs -lsqlite3 -lz -lbz2
if test "$(uname -s)" = GNU; then
  echo 'SKIP: exchange (no renameat2 on the Hurd)'
  echo 'SKIP: forced renameat2 denial (no seccomp on the Hurd)'
  goonix_run_capped "$out/replace-item" move "$out/move"
  echo 'replace-item move: PASS'
  exit 0
fi
goonix_run_capped "${CC:-gcc}" -Wall -Wextra -o "$out/deny-renameat2" "$root/daemon/test/deny-renameat2.c"
goonix_run_capped "$out/replace-item" exchange "$out/exchange"
goonix_run_capped "$out/deny-renameat2" "$out/replace-item" move "$out/move"
echo 'replace-item: PASS'
