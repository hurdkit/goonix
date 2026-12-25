#!/usr/bin/env bash
# Regression: registration-time deduplication honours build-deduplicate.
#
# Compiles daemon/test/dedup-settings/Main.hs against the daemon modules.
# It registers two paths holding an identical file with the defaults (they
# must be hard-linked, as C++ optimisePath does with autoOptimiseStore on)
# and two more with build-deduplicate=false (they must not be linked).
# FAILS when registration deduplicates unconditionally (the second pair is
# linked despite the setting), PASSES after.  No daemon or namespace is
# needed, so this runs in the pre-daemon regressions.sh (through the dev
# shell, which has ghc + the C libraries).
#
# Usage: dedup-settings.sh [TREE]
set -euo pipefail
root=${1:-$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)}
. "$root/daemon/test/lib.sh"
command -v ghc >/dev/null 2>&1 || { echo "no ghc"; exit 2; }
out=$(mktemp -d /tmp/dedup-settings.XXXXXX)
trap 'chmod -R u+w "$out" 2>/dev/null; rm -rf "$out"' EXIT
gcrypt_libs=$(pkg-config --libs libgcrypt 2>/dev/null || echo "-lgcrypt")
goonix_run_capped ghc --make -threaded -rtsopts -O0 -XGHC2024 -XOverloadedStrings -XStrictData \
  -package process -package directory \
  -outputdir "$out/obj" -o "$out/dedup-settings" \
  -i"$root/daemon/src" "$root/daemon/test/dedup-settings/Main.hs" \
  "$root/daemon/cbits/sockets.c" "$root/daemon/cbits/files.c" \
  "$root/daemon/cbits/helpers.c" "$root/daemon/cbits/logs.c" \
  $gcrypt_libs -lsqlite3 -lz -lbz2
goonix_run_capped "$out/dedup-settings" "$out/run"
